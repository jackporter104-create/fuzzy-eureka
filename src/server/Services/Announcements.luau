--!strict
--[[
	Announcements
	=============
	"Player X just merged a COSMIC SHARNANA (1 in 50,000)!"

	* Fired for every rarity flagged `announce` (Rainbow+). Cosmic is also sent cross-server via
	  MessagingService so the whole game sees it.
	* The "1 in X" figure is computed from the odds table the roll ACTUALLY used (base, catalyst
	  or co-op). Clips get posted; the numbers must be honest.
	* A server-wide token bucket stops a lucky streak (or a bot farm) from flooding chat.
	* Payloads are structured data, not pre-built strings: clients build the text, so
	  localisation, colours and effects stay client-side.
]]

local HttpService = game:GetService("HttpService")
local MessagingService = game:GetService("MessagingService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local GameConfig = require(ReplicatedStorage.Shared.GameConfig)
local MergeRules = require(ReplicatedStorage.Shared.MergeRules)
local Types = require(ReplicatedStorage.Shared.Types)
local RateLimiter = require(script.Parent.RateLimiter)
local Remotes = require(script.Parent.Remotes)

type Mutant = Types.Mutant
type RarityId = Types.RarityId

local TOPIC = "MutantLab_Announcements"
local SERVER_TOKEN = HttpService:GenerateGUID(false)

local Announcements = {}

local localBudget = RateLimiter.new(5, 1) -- burst 5, then 1/s per server
local publishBudget = RateLimiter.new(2, 0.2) -- cross-server publishes from this server
local remoteBudget = RateLimiter.new(5, 0.5) -- incoming cross-server messages shown here

local function fire(payload: Types.Announcement)
	Remotes.Announcement:FireAllClients(payload)
end

-- `displayName` lets co-op merges announce "A & B".
function Announcements.broadcastMerge(displayName: string, userId: number, mutant: Mutant, rolled: RarityId, chance: number)
	local def = GameConfig.RarityById[rolled]
	if not def or not def.announce or chance <= 0 then
		return
	end
	local payload: Types.Announcement = {
		playerName = displayName,
		userId = userId,
		rarity = rolled,
		mutantName = MergeRules.displayName(mutant.genes),
		oneIn = math.floor(1 / chance + 0.5),
		crossServer = false,
	}
	if localBudget.consume(0) then
		fire(payload)
	end

	if def.crossServer and publishBudget.consume(0) then
		task.spawn(function()
			local ok, err = pcall(function()
				MessagingService:PublishAsync(TOPIC, {
					origin = SERVER_TOKEN,
					playerName = payload.playerName,
					userId = payload.userId,
					rarity = payload.rarity,
					mutantName = payload.mutantName,
					oneIn = payload.oneIn,
				})
			end)
			if not ok then
				warn("[Announcements] publish failed: " .. tostring(err))
			end
		end)
	end
end

-- Cross-server subscription. Messages are validated even though only our servers publish.
task.spawn(function()
	local ok, err = pcall(function()
		MessagingService:SubscribeAsync(TOPIC, function(message: any)
			local data = message.Data
			if type(data) ~= "table" or data.origin == SERVER_TOKEN then
				return
			end
			if
				type(data.playerName) ~= "string"
				or #data.playerName > 64
				or type(data.userId) ~= "number"
				or type(data.mutantName) ~= "string"
				or #data.mutantName > 64
				or type(data.oneIn) ~= "number"
				or type(data.rarity) ~= "string"
				or GameConfig.RarityById[data.rarity] == nil
			then
				return
			end
			if remoteBudget.consume(0) then
				local payload: Types.Announcement = {
					playerName = data.playerName,
					userId = data.userId,
					rarity = data.rarity :: RarityId,
					mutantName = data.mutantName,
					oneIn = data.oneIn,
					crossServer = true,
				}
				fire(payload)
			end
		end)
	end)
	if not ok then
		warn("[Announcements] subscribe failed (expected in Studio without API access): " .. tostring(err))
	end
end)

return Announcements
