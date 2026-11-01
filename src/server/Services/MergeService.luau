--!strict
--[[
	MergeService — the RNG Merge Engine
	===================================
	Client sends:  RequestMerge(mutantIdA, mutantIdB, useCatalyst?)
	Server does, in order:
	  1. Guard: profile loaded + token bucket (see Guard.bind)
	  2. Argument types/shape (ids are bounded strings, flag is boolean or nil)
	  3. Ownership: both ids exist in THIS player's server-side profile and are distinct
	  4. Escrow: neither mutant is committed to a trade / co-op
	  5. Rules: same tier, below max tier
	  6. Catalyst: player actually owns one (consumed only after every check passes)
	  7. Roll on the server's own Random, build child, commit, sync, announce

	Atomicity: performMerge contains NO yielding calls. Luau runs one thread at a time, so between
	the first check and the commit nothing else (another request, a trade, auto-merge) can touch
	this profile. Do not add yields here without re-checking state after them.
]]

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local GameConfig = require(ReplicatedStorage.Shared.GameConfig)
local MergeRules = require(ReplicatedStorage.Shared.MergeRules)
local Schema = require(ReplicatedStorage.Shared.Schema)
local Types = require(ReplicatedStorage.Shared.Types)
local Announcements = require(script.Parent.Announcements)
local ClientSync = require(script.Parent.ClientSync)
local DataManager = require(script.Parent.DataManager)
local Escrow = require(script.Parent.Escrow)
local Guard = require(script.Parent.Guard)
local Monetization = require(script.Parent.Monetization)

type Mutant = Types.Mutant
type Profile = Types.Profile
type RarityId = Types.RarityId

local MergeService = {}

-- Server-only RNG, seeded from engine entropy. Never replicated, never derived from client input.
local rng = Random.new()

function MergeService.newMutantId(): string
	return HttpService:GenerateGUID(false)
end

local function recordBest(profile: Profile, rarity: RarityId)
	if MergeRules.rarityOrder(rarity) > MergeRules.rarityOrder(profile.stats.bestRarity) then
		profile.stats.bestRarity = rarity
	end
end
MergeService.recordBest = recordBest

-- NON-YIELDING. Returns the child or a failure code.
function MergeService.performMerge(player: Player, profile: Profile, idA: string, idB: string, useCatalyst: boolean): (Mutant?, string?)
	if idA == idB then
		return nil, "SameMutant"
	end
	local a = profile.mutants[idA]
	local b = profile.mutants[idB]
	if a == nil or b == nil then
		return nil, "NotOwned"
	end
	if Escrow.isLocked(player, idA) or Escrow.isLocked(player, idB) then
		return nil, "InTrade"
	end
	local allowed, reason = MergeRules.canMerge(a, b)
	if not allowed then
		return nil, reason
	end
	local boost = 1
	if useCatalyst then
		if profile.catalysts < 1 then
			return nil, "NoCatalyst"
		end
		boost = GameConfig.Merge.CatalystBoost
	end

	local rolled: RarityId = MergeRules.rollRarity(MergeRules.getOdds(boost), rng:NextNumber())
	local child = MergeRules.buildChild(a, b, rolled, MergeService.newMutantId(), os.time())

	-- Commit (all checks passed).
	if useCatalyst then
		profile.catalysts -= 1
	end
	profile.mutants[idA] = nil
	profile.mutants[idB] = nil
	profile.mutants[child.id] = child
	profile.stats.merges += 1
	recordBest(profile, child.rarity)

	ClientSync.markDirty(player)
	ClientSync.notify(player, "MergeResult", {
		id = child.id,
		name = MergeRules.displayName(child.genes),
		tier = child.tier,
		rarity = child.rarity,
		rolled = rolled,
		usedCatalyst = useCatalyst,
	})
	Announcements.broadcastMerge(player.DisplayName, player.UserId, child, rolled, MergeRules.chanceOf(rolled, boost))
	return child, nil
end

-- RemoteEvent handler (wrapped by Guard.bind).
function MergeService.onRequest(player: Player, idA: any, idB: any, useCatalyst: any)
	if not Schema.isValidId(idA) or not Schema.isValidId(idB) or (useCatalyst ~= nil and type(useCatalyst) ~= "boolean") then
		Guard.strike(player, "merge:args")
		return
	end
	local profile = DataManager.get(player)
	if not profile then
		return
	end
	local child, failure = MergeService.performMerge(player, profile, idA :: string, idB :: string, useCatalyst == true)
	if not child then
		ClientSync.notify(player, "MergeFailed", failure)
	end
end

--------------------------------------------------------------------------------------------------
-- Auto-Merge (game pass). Runs entirely on the server through the same performMerge path.
--------------------------------------------------------------------------------------------------

-- Lowest-tier pair first (cheapest progress), deterministic ordering, skipping escrowed mutants.
local function findPair(player: Player, profile: Profile): (string?, string?)
	local byTier: { [number]: { string } } = {}
	for id, m in profile.mutants do
		if m.tier < GameConfig.Merge.MaxTier and not Escrow.isLocked(player, id) then
			local list = byTier[m.tier]
			if not list then
				list = {}
				byTier[m.tier] = list
			end
			table.insert(list, id)
		end
	end
	local bestTier: number? = nil
	for tier, ids in byTier do
		if #ids >= 2 and (bestTier == nil or tier < bestTier) then
			bestTier = tier
		end
	end
	if bestTier == nil then
		return nil, nil
	end
	local ids = byTier[bestTier]
	table.sort(ids)
	return ids[1], ids[2]
end

task.spawn(function()
	while true do
		task.wait(GameConfig.AutoMergeIntervalSeconds)
		for _, player in Players:GetPlayers() do
			local profile = DataManager.get(player)
			if profile and profile.settings.autoMerge and Monetization.hasPass(player, "AutoMerge") then
				local a, b = findPair(player, profile)
				if a and b then
					local useCatalyst = profile.settings.autoCatalyst and profile.catalysts > 0
					MergeService.performMerge(player, profile, a, b, useCatalyst)
				end
			end
		end
	end
end)

return MergeService
