--!strict
--[[
	MergeRules
	==========
	Pure merge maths shared by server (authority) and client (drop-rate display).

	The client uses getOdds() ONLY to render the drop-rate panel — the exact same function the
	server rolls against, so the published rates can never drift from the real ones (a legal
	requirement for paid random items in many regions, and Roblox policy for paid random items).

	The roll itself takes an injected uniform number in [0, 1) so the server owns the RNG
	(Random.new() on the server) and tests can be deterministic.
]]

local GameConfig = require("./GameConfig")
local Types = require("./Types")

type Mutant = Types.Mutant
type RarityId = Types.RarityId

export type OddsEntry = {
	rarity: RarityId,
	weight: number,
	chance: number, -- 0..1
}

local MergeRules = {}

local oddsCache: { [number]: { OddsEntry } } = {}

--[[
	Builds the effective odds table for a given boost (1 = base, CatalystBoost, CoopBoost, or
	their product). Every non-Common weight is multiplied by `boost`; Common absorbs the
	difference but is never allowed below MinCommonShare of the table.
]]
function MergeRules.getOdds(boost: number): { OddsEntry }
	if boost ~= boost or boost < 1 then
		boost = 1
	end
	local cached = oddsCache[boost]
	if cached then
		return cached
	end

	local total = GameConfig.WEIGHT_TOTAL
	local nonCommon = 0
	local weights: { [string]: number } = {}
	for _, def in GameConfig.Rarities do
		if def.id ~= "Common" then
			local w = def.weight * boost
			weights[def.id] = w
			nonCommon += w
		end
	end
	-- If the boost would eat into Common's floor, scale all non-Common weights down
	-- proportionally (keeps their relative odds) so Common keeps exactly its minimum share.
	local maxNonCommon = total * (1 - GameConfig.Merge.MinCommonShare)
	if nonCommon > maxNonCommon then
		local scale = maxNonCommon / nonCommon
		for id, w in weights do
			weights[id] = w * scale
		end
		nonCommon = maxNonCommon
	end
	weights.Common = total - nonCommon

	local sum = total
	local entries: { OddsEntry } = {}
	for _, def in GameConfig.Rarities do
		local w = weights[def.id]
		table.insert(entries, table.freeze({ rarity = def.id, weight = w, chance = w / sum }))
	end
	table.freeze(entries)
	oddsCache[boost] = entries
	return entries
end

function MergeRules.chanceOf(rarity: RarityId, boost: number): number
	for _, entry in MergeRules.getOdds(boost) do
		if entry.rarity == rarity then
			return entry.chance
		end
	end
	return 0
end

--[[
	Maps a uniform roll in [0, 1) onto the odds table.
	Iterates RAREST FIRST, so any floating-point slack at the end of the walk falls through to
	Common — an edge case can never mint a Cosmic.
]]
function MergeRules.rollRarity(odds: { OddsEntry }, roll: number): RarityId
	if roll ~= roll or roll < 0 or roll >= 1 then
		return "Common"
	end
	local sum = 0
	for _, entry in odds do
		sum += entry.weight
	end
	local target = roll * sum
	local acc = 0
	for i = #odds, 1, -1 do
		acc += odds[i].weight
		if target < acc then
			return odds[i].rarity
		end
	end
	return "Common"
end

function MergeRules.rarityOrder(rarity: RarityId): number
	local def = GameConfig.RarityById[rarity]
	return if def then def.order else 1
end

-- Validates that two mutants can be merged together. Ownership is checked by the caller.
function MergeRules.canMerge(a: Mutant, b: Mutant): (boolean, string?)
	if a.id == b.id then
		return false, "SameMutant"
	end
	if a.tier ~= b.tier then
		return false, "TierMismatch"
	end
	if a.tier >= GameConfig.Merge.MaxTier then
		return false, "MaxTier"
	end
	return true, nil
end

-- "Shark"+"Banana" -> "Sharnana"; a pure mutant keeps its species name.
function MergeRules.displayName(genes: { string }): string
	local first = GameConfig.Species[genes[1]]
	local second = GameConfig.Species[genes[2]]
	if not first or not second then
		return "???"
	end
	if first.id == second.id then
		return first.displayName
	end
	return first.prefix .. second.suffix
end

--[[
	Creates the child of a merge.
	  * genes: dominant gene of A + recessive gene of B, so pure Shark x pure Banana = Sharnana.
	  * rarity: never regresses below the weaker parent — merging two Rainbows can't produce a
	    Common. Announcements are driven by the *rolled* rarity so "1 in X" claims stay honest.
]]
function MergeRules.buildChild(a: Mutant, b: Mutant, rolled: RarityId, id: string, now: number): Mutant
	local floorRarity: RarityId = if MergeRules.rarityOrder(a.rarity) <= MergeRules.rarityOrder(b.rarity)
		then a.rarity
		else b.rarity
	local rarity: RarityId = if MergeRules.rarityOrder(rolled) >= MergeRules.rarityOrder(floorRarity)
		then rolled
		else floorRarity
	return {
		id = id,
		genes = { a.genes[1], b.genes[2] },
		tier = a.tier + 1,
		rarity = rarity,
		createdAt = now,
	}
end

-- Rarest-first picker for a { [key]: weight } table (egg pools). `roll` in [0, 1).
function MergeRules.pickWeighted(pool: { [string]: number }, roll: number): string?
	local keys: { string } = {}
	local sum = 0
	for key, weight in pool do
		if weight > 0 then
			table.insert(keys, key)
			sum += weight
		end
	end
	if sum <= 0 then
		return nil
	end
	-- Deterministic order regardless of hash iteration order.
	table.sort(keys)
	local target = math.clamp(roll, 0, 0.999999999) * sum
	local acc = 0
	for _, key in keys do
		acc += pool[key]
		if target < acc then
			return key
		end
	end
	return keys[#keys]
end

return table.freeze(MergeRules)
