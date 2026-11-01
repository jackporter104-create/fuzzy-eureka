--!strict
--[[
	EconomyService
	==============
	* Authoritative RP accrual tick (1 Hz, per-player os.clock delta).
	* Offline earnings on join (server os.time only; see Economy.offlineEarnings).
	* Egg purchase + hatching (species rolled on the server at purchase time).
	* Evolution (prestige) and Statue purchases.

	Every handler re-derives prices from GameConfig and the server profile. The client only
	names *what* it wants; it never supplies a price, an amount, or a result.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local BigNumber = require(ReplicatedStorage.Shared.BigNumber)
local Economy = require(ReplicatedStorage.Shared.Economy)
local GameConfig = require(ReplicatedStorage.Shared.GameConfig)
local MergeRules = require(ReplicatedStorage.Shared.MergeRules)
local Types = require(ReplicatedStorage.Shared.Types)
local ClientSync = require(script.Parent.ClientSync)
local DataManager = require(script.Parent.DataManager)
local Escrow = require(script.Parent.Escrow)
local Guard = require(script.Parent.Guard)
local MergeService = require(script.Parent.MergeService)
local Monetization = require(script.Parent.Monetization)

type BigNumber = BigNumber.BigNumber
type Profile = Types.Profile

local EconomyService = {}

local rng = Random.new()
-- os.clock() of each player's last accrual; set on load so pre-load time is never double-paid.
local lastAccrual: { [Player]: number } = {}

local MAX_TICK_GAP_SECONDS = 60 -- server hitch protection

local function credit(profile: Profile, amount: BigNumber)
	profile.rp = BigNumber.add(profile.rp, amount)
	profile.runRp = BigNumber.add(profile.runRp, amount)
	profile.lifetimeRp = BigNumber.add(profile.lifetimeRp, amount)
end

local function addHatchling(profile: Profile, species: string)
	local id = MergeService.newMutantId()
	profile.mutants[id] = {
		id = id,
		genes = { species, species },
		tier = 1,
		rarity = "Common",
		createdAt = os.time(),
	}
	profile.stats.hatches += 1
end

-- Moves finished eggs into the lab. Slots were reserved at purchase, so capacity can't overflow.
local function hatchReady(profile: Profile, now: number): boolean
	local changed = false
	local i = 1
	while i <= #profile.incubator do
		local egg = profile.incubator[i]
		if egg.readyAt <= now then
			table.remove(profile.incubator, i)
			addHatchling(profile, egg.species)
			changed = true
		else
			i += 1
		end
	end
	return changed
end

--------------------------------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------------------------------

function EconomyService.onProfileLoaded(player: Player, profile: Profile)
	local now = os.time()
	local earned, seconds = Economy.offlineEarnings(profile, now)
	if seconds > 0 then
		credit(profile, earned)
	end
	hatchReady(profile, now)
	profile.lastSeen = now
	lastAccrual[player] = os.clock()

	ClientSync.markDirty(player)
	ClientSync.sendSnapshot(player, profile.rp, Economy.incomePerSecond(profile))
	if seconds >= 60 then
		ClientSync.notify(player, "OfflineEarnings", { rp = BigNumber.serialize(earned), seconds = seconds })
	end
end

function EconomyService.onPlayerRemoving(player: Player)
	lastAccrual[player] = nil
end

--------------------------------------------------------------------------------------------------
-- Authoritative tick
--------------------------------------------------------------------------------------------------

task.spawn(function()
	while true do
		task.wait(GameConfig.Economy.TickSeconds)
		local clock = os.clock()
		local now = os.time()
		for _, player in Players:GetPlayers() do
			local profile = DataManager.get(player)
			local last = lastAccrual[player]
			if profile and last then
				local dt = math.clamp(clock - last, 0, MAX_TICK_GAP_SECONDS)
				lastAccrual[player] = clock
				local rate = Economy.incomePerSecond(profile)
				credit(profile, BigNumber.mulNumber(rate, dt))
				if hatchReady(profile, now) then
					ClientSync.markDirty(player)
				end
				ClientSync.sendSnapshot(player, profile.rp, rate)
			end
		end
	end
end)

--------------------------------------------------------------------------------------------------
-- Request handlers (wrapped by Guard.bind)
--------------------------------------------------------------------------------------------------

function EconomyService.onHatch(player: Player, eggId: any)
	if type(eggId) ~= "string" or GameConfig.Eggs[eggId] == nil then
		Guard.strike(player, "hatch:args")
		return
	end
	local profile = DataManager.get(player)
	if not profile then
		return
	end
	local egg = GameConfig.Eggs[eggId]
	if Economy.occupiedSlots(profile) >= Monetization.capacity(player) then
		ClientSync.notify(player, "HatchFailed", "LabFull")
		return
	end
	local cost = Economy.eggCost(eggId, profile.eggsBought)
	if cost == nil or BigNumber.lt(profile.rp, cost) then
		ClientSync.notify(player, "HatchFailed", "CannotAfford")
		return
	end
	local species = MergeRules.pickWeighted(egg.pool, rng:NextNumber())
	if species == nil then
		return
	end

	profile.rp = BigNumber.sub(profile.rp, cost)
	profile.eggsBought += 1
	local hatchSeconds = if Monetization.hasPass(player, "InstantHatch") then 0 else egg.hatchSeconds
	if hatchSeconds <= 0 then
		addHatchling(profile, species)
	else
		table.insert(profile.incubator, { species = species, readyAt = os.time() + hatchSeconds })
	end
	ClientSync.markDirty(player)
	ClientSync.sendSnapshot(player, profile.rp, Economy.incomePerSecond(profile))
end

function EconomyService.onPrestige(player: Player)
	local profile = DataManager.get(player)
	if not profile then
		return
	end
	if Escrow.hasAny(player) then
		ClientSync.notify(player, "PrestigeFailed", "InTrade")
		return
	end
	local gain = Economy.investorGain(profile.runRp)
	if BigNumber.lt(gain, BigNumber.ONE) then
		ClientSync.notify(player, "PrestigeFailed", "NotEnough")
		return
	end

	profile.investors = BigNumber.add(profile.investors, gain)
	profile.evolution = math.min(profile.evolution + 1, GameConfig.Prestige.MaxEvolution)
	-- Reset the run. Statues, catalysts, receipts, settings and stats persist by design.
	profile.mutants = {}
	profile.incubator = {}
	profile.rp = BigNumber.fromNumber(GameConfig.Economy.StartingRp)
	profile.runRp = BigNumber.ZERO
	profile.eggsBought = 0
	profile.stats.evolutions += 1

	ClientSync.markDirty(player)
	ClientSync.sendSnapshot(player, profile.rp, Economy.incomePerSecond(profile))
	ClientSync.notify(player, "Evolved", { investors = BigNumber.serialize(gain), evolution = profile.evolution })
	-- Checkpoint big milestones immediately rather than waiting for autosave.
	task.spawn(DataManager.saveAsync, player, false)
end

function EconomyService.onBuyStatue(player: Player, species: any)
	if type(species) ~= "string" or GameConfig.Species[species] == nil then
		Guard.strike(player, "statue:args")
		return
	end
	local profile = DataManager.get(player)
	if not profile then
		return
	end
	local owned = profile.statues[species] or 0
	if owned >= GameConfig.Statues.MaxPerSpecies then
		ClientSync.notify(player, "StatueFailed", "Max")
		return
	end
	local cost = Economy.statueCost(species, owned)
	if BigNumber.lt(profile.rp, cost) then
		ClientSync.notify(player, "StatueFailed", "CannotAfford")
		return
	end
	profile.rp = BigNumber.sub(profile.rp, cost)
	profile.statues[species] = owned + 1
	ClientSync.markDirty(player)
	ClientSync.sendSnapshot(player, profile.rp, Economy.incomePerSecond(profile))
end

local SETTINGS_KEYS = { autoMerge = true, autoCatalyst = true }

function EconomyService.onSettings(player: Player, key: any, value: any)
	if type(key) ~= "string" or SETTINGS_KEYS[key] == nil or type(value) ~= "boolean" then
		Guard.strike(player, "settings:args")
		return
	end
	local profile = DataManager.get(player)
	if not profile then
		return
	end
	if key == "autoMerge" then
		profile.settings.autoMerge = value
	else
		profile.settings.autoCatalyst = value
	end
	ClientSync.markDirty(player)
end

return EconomyService
