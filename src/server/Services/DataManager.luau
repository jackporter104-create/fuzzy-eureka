--!strict
--[[
	DataManager
	===========
	Session-locked persistence on DataStoreService.

	Guarantees:
	  1. ONE server owns a profile at a time. The record carries a lock { jobId, at }. Loading
	     acquires it atomically inside UpdateAsync; every save verifies we still own it. This is
	     what stops "join server B before server A finished saving" duplication.
	  2. Stale locks (crashed server) are stolen after LOCK_STALE_SECONDS, or on the final load
	     attempt. Stealing is safe because the old owner's next save sees a foreign lock and aborts.
	  3. Every DataStore call is wrapped in pcall with retries and backoff.
	  4. LOAD: data goes through Schema.sanitize (repairs, rejects newer versions).
	     SAVE: data goes through Schema.validateForSave (strict). Invalid in-memory state is never
	     written; the last good save is kept.
	  5. A player whose data fails to load is kicked. Never hand out a blank profile, because the
	     next autosave would overwrite their real progress with it.
	  6. Saves for one player are serialised so two UpdateAsync calls never race.

	Record layout in the DataStore:  { data = <Schema.serialize(profile)>, lock = { jobId, at }? }
]]

local DataStoreService = game:GetService("DataStoreService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Schema = require(ReplicatedStorage.Shared.Schema)
local Types = require(ReplicatedStorage.Shared.Types)

type Profile = Types.Profile

local STORE_NAME = "MutantLab_Profiles_v1"
local LOCK_STALE_SECONDS = 30 * 60
local LOAD_ATTEMPTS = 6
local LOAD_RETRY_SECONDS = 5
local SAVE_ATTEMPTS = 3
local AUTOSAVE_SECONDS = 60
local SHUTDOWN_BUDGET_SECONDS = 25

local JOB_ID = if game.JobId ~= "" then game.JobId else "studio-" .. HttpService:GenerateGUID(false)

-- Minimal structural type so the Studio in-memory fallback is interchangeable with a DataStore.
type Store = {
	UpdateAsync: (self: any, key: string, transform: (any) -> any) -> any,
}

type Session = {
	profile: Profile,
	key: string,
	saving: boolean,
	released: boolean,
}

local DataManager = {}

local sessions: { [Player]: Session } = {}

--------------------------------------------------------------------------------------------------
-- Store selection
--------------------------------------------------------------------------------------------------

local function createMemoryStore(): Store
	local data: { [string]: string } = {}
	local store = {}
	function store.UpdateAsync(_self: any, key: string, transform: (any) -> any): any
		-- JSON round-trip emulates DataStore copy semantics (no shared references).
		local current = data[key]
		local result = transform(if current then HttpService:JSONDecode(current) else nil)
		if result ~= nil then
			data[key] = HttpService:JSONEncode(result)
		end
		return result
	end
	return store :: Store
end

local function resolveStore(): Store
	local ok, ds = pcall(function()
		return DataStoreService:GetDataStore(STORE_NAME)
	end)
	if ok and ds then
		if RunService:IsStudio() then
			local probeOk = pcall(function()
				ds:GetAsync("__probe")
			end)
			if not probeOk then
				warn("[DataManager] Studio has no DataStore API access; using an in-memory store. Progress is NOT saved.")
				return createMemoryStore()
			end
		end
		return (ds :: any) :: Store
	end
	if RunService:IsStudio() then
		return createMemoryStore()
	end
	error("[DataManager] DataStoreService unavailable: " .. tostring(ds))
end

local store = resolveStore()

local function keyFor(userId: number): string
	return "Player_" .. tostring(userId)
end

local function isForeignLiveLock(lock: any): boolean
	return type(lock) == "table"
		and lock.jobId ~= JOB_ID
		and type(lock.at) == "number"
		and os.time() - lock.at < LOCK_STALE_SECONDS
end

local function releaseLockAsync(key: string)
	pcall(function()
		store:UpdateAsync(key, function(old: any): any
			if type(old) ~= "table" or type(old.lock) ~= "table" or old.lock.jobId ~= JOB_ID then
				return nil -- not ours; leave untouched
			end
			old.lock = nil
			return old
		end)
	end)
end

--------------------------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------------------------

function DataManager.get(player: Player): Profile?
	local session = sessions[player]
	return if session and not session.released then session.profile else nil
end

--[[
	Loads and locks a player's profile. Yields. Returns nil if the player left or was kicked.
]]
function DataManager.loadAsync(player: Player): Profile?
	local key = keyFor(player.UserId)

	for attempt = 1, LOAD_ATTEMPTS do
		if not player.Parent then
			return nil
		end
		local force = attempt == LOAD_ATTEMPTS
		local lockedElsewhere = false
		local rawData: any = nil

		local ok, err = pcall(function()
			store:UpdateAsync(key, function(old: any): any
				-- UpdateAsync may invoke the transform more than once; reset outputs each time.
				lockedElsewhere = false
				rawData = nil
				local record = if type(old) == "table" then old else {}
				if not force and isForeignLiveLock(record.lock) then
					lockedElsewhere = true
					return nil -- abort: another live server owns this profile
				end
				rawData = record.data
				record.lock = { jobId = JOB_ID, at = os.time() }
				return record
			end)
		end)

		if ok and not lockedElsewhere then
			local profile, issues = Schema.sanitize(rawData, os.time())
			if profile == nil then
				warn(string.format("[DataManager] refusing profile for %d: %s", player.UserId, table.concat(issues, "; ")))
				releaseLockAsync(key)
				player:Kick("Your save could not be read safely and has NOT been changed. Please rejoin later.")
				return nil
			end
			if #issues > 0 then
				warn(string.format("[DataManager] repaired profile for %d: %s", player.UserId, table.concat(issues, "; ")))
			end
			if not player.Parent then
				-- Left while we were loading. We wrote nothing but the lock; give it back.
				releaseLockAsync(key)
				return nil
			end
			sessions[player] = { profile = profile, key = key, saving = false, released = false }
			return profile
		end

		if not ok then
			warn(string.format("[DataManager] load attempt %d for %d failed: %s", attempt, player.UserId, tostring(err)))
		end
		task.wait(LOAD_RETRY_SECONDS)
	end

	if player.Parent then
		player:Kick("We couldn't load your lab right now. Your progress is safe — please rejoin.")
	end
	return nil
end

--[[
	Saves (and optionally releases) a profile. Yields. Returns true on a confirmed write.
	Used by autosave, PlayerRemoving, BindToClose, and ProcessReceipt (which must not report a
	purchase as granted until it is durably saved).
]]
function DataManager.saveAsync(player: Player, release: boolean): boolean
	local session = sessions[player]
	if not session then
		return false
	end
	while session.saving do
		task.wait()
	end
	if session.released then
		return false
	end

	local profile = session.profile
	profile.lastSeen = os.time()

	local valid, reason = Schema.validateForSave(profile)
	if not valid then
		-- Keep the last good save. Loud log: this is a server bug that needs fixing.
		warn(string.format("[DataManager] NOT saving invalid profile for %d (%s)", player.UserId, tostring(reason)))
		if release then
			session.released = true
			sessions[player] = nil
			releaseLockAsync(session.key)
		end
		return false
	end

	session.saving = true
	local payload = Schema.serialize(profile)
	local lostLock = false
	local written = false

	for attempt = 1, SAVE_ATTEMPTS do
		local ok, err = pcall(function()
			store:UpdateAsync(session.key, function(old: any): any
				lostLock = false
				local record = if type(old) == "table" then old else {}
				local lock = record.lock
				if type(lock) ~= "table" or lock.jobId ~= JOB_ID then
					lostLock = true
					return nil -- another server stole the lock; our copy is stale
				end
				record.data = payload
				record.lock = if release then nil else { jobId = JOB_ID, at = os.time() }
				return record
			end)
		end)
		if ok then
			written = not lostLock
			break
		end
		warn(string.format("[DataManager] save attempt %d for %d failed: %s", attempt, player.UserId, tostring(err)))
		if attempt < SAVE_ATTEMPTS then
			task.wait(2 ^ attempt)
		end
	end

	session.saving = false

	if lostLock then
		session.released = true
		sessions[player] = nil
		if player.Parent then
			player:Kick("Your lab was opened on another server.")
		end
	elseif release then
		session.released = true
		sessions[player] = nil
	end
	return written
end

function DataManager.releaseAsync(player: Player)
	DataManager.saveAsync(player, true)
end

--------------------------------------------------------------------------------------------------
-- Autosave & shutdown
--------------------------------------------------------------------------------------------------

task.spawn(function()
	while true do
		task.wait(AUTOSAVE_SECONDS)
		for player in sessions do
			task.spawn(DataManager.saveAsync, player, false)
			task.wait(0.25) -- spread write budget usage across the interval
		end
	end
end)

game:BindToClose(function()
	local pending = 0
	for player in sessions do
		pending += 1
		task.spawn(function()
			DataManager.saveAsync(player, true)
			pending -= 1
		end)
	end
	local deadline = os.clock() + SHUTDOWN_BUDGET_SECONDS
	while pending > 0 and os.clock() < deadline do
		task.wait(0.1)
	end
end)

return DataManager
