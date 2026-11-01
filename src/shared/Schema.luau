--!strict
--[[
	Schema
	======
	Defaults, validation, migration and serialisation of the save file.

	Two entry points with deliberately different strictness:
	  * sanitize(raw)      — LOAD path. Untrusted, possibly old or partially corrupt data.
	                         Repairs what it can (drops bad mutants, defaults missing fields),
	                         reports what it changed, refuses data from a NEWER schema version
	                         (so an old server can never overwrite a newer save).
	  * validateForSave(p) — SAVE path. Strict. If the in-memory profile is invalid we refuse to
	                         write and keep the last good save — a bug can lose minutes of progress,
	                         never the whole file.
]]

local BigNumber = require("./BigNumber")
local GameConfig = require("./GameConfig")
local Types = require("./Types")

type BigNumber = BigNumber.BigNumber
type Profile = Types.Profile
type Mutant = Types.Mutant
type Incubating = Types.Incubating
type RarityId = Types.RarityId

local Schema = {}

Schema.VERSION = 1
Schema.MAX_RECEIPTS = 50
Schema.MAX_CATALYSTS = 1_000_000
Schema.MAX_ID_LENGTH = 64

local function isInteger(x: any, min: number, max: number): boolean
	return type(x) == "number" and x == x and x == math.floor(x) and x >= min and x <= max
end

function Schema.isValidId(x: any): boolean
	return type(x) == "string" and #x > 0 and #x <= Schema.MAX_ID_LENGTH and string.match(x, "^[%w%-{}]+$") ~= nil
end

local function isRarity(x: any): boolean
	return type(x) == "string" and GameConfig.RarityById[x] ~= nil
end

local function isSpecies(x: any): boolean
	return type(x) == "string" and GameConfig.Species[x] ~= nil
end

function Schema.isValidMutant(m: any): boolean
	return type(m) == "table"
		and Schema.isValidId(m.id)
		and type(m.genes) == "table"
		and #m.genes == 2
		and isSpecies(m.genes[1])
		and isSpecies(m.genes[2])
		and isInteger(m.tier, 1, GameConfig.Merge.MaxTier)
		and isRarity(m.rarity)
		and type(m.createdAt) == "number"
end

function Schema.default(now: number): Profile
	return {
		version = Schema.VERSION,
		rp = BigNumber.fromNumber(GameConfig.Economy.StartingRp),
		runRp = BigNumber.ZERO,
		lifetimeRp = BigNumber.ZERO,
		investors = BigNumber.ZERO,
		evolution = 0,
		mutants = {},
		incubator = {},
		eggsBought = 0,
		statues = {},
		catalysts = 0,
		receipts = {},
		settings = { autoMerge = false, autoCatalyst = false },
		stats = { merges = 0, hatches = 0, evolutions = 0, bestRarity = "Common" },
		lastSeen = now,
	}
end

-- Versioned migrations: MIGRATIONS[n] upgrades a raw v(n) table to v(n+1) in place.
local MIGRATIONS: { [number]: (raw: { [string]: any }) -> () } = {
	-- [1] = function(raw) raw.newField = ... end,
}

local function bigOr(raw: any, fallback: BigNumber, field: string, issues: { string }): BigNumber
	if raw == nil then
		return fallback
	end
	local value = BigNumber.deserialize(raw)
	if value == nil or BigNumber.isNegative(value) then
		table.insert(issues, "invalid " .. field)
		return fallback
	end
	return value
end

--[[
	LOAD path. Returns (profile, issues) or (nil, reason) when the data must not be used.
	`raw == nil` means a brand-new player.
]]
function Schema.sanitize(raw: any, now: number): (Profile?, { string })
	local issues: { string } = {}
	if raw == nil then
		return Schema.default(now), issues
	end
	if type(raw) ~= "table" then
		return nil, { "record is not a table" }
	end
	local version = raw.version
	if type(version) ~= "number" then
		return nil, { "missing version" }
	end
	if version > Schema.VERSION then
		-- Written by a newer server build. Never downgrade-and-overwrite it.
		return nil, { "future version " .. tostring(version) }
	end
	while version < Schema.VERSION do
		local migrate = MIGRATIONS[version]
		if not migrate then
			return nil, { "no migration from v" .. tostring(version) }
		end
		migrate(raw)
		version += 1
	end

	local p = Schema.default(now)
	p.rp = bigOr(raw.rp, BigNumber.ZERO, "rp", issues)
	p.runRp = bigOr(raw.runRp, BigNumber.ZERO, "runRp", issues)
	p.lifetimeRp = bigOr(raw.lifetimeRp, BigNumber.ZERO, "lifetimeRp", issues)
	p.investors = BigNumber.floor(bigOr(raw.investors, BigNumber.ZERO, "investors", issues))

	if isInteger(raw.evolution, 0, GameConfig.Prestige.MaxEvolution) then
		p.evolution = raw.evolution
	elseif raw.evolution ~= nil then
		table.insert(issues, "invalid evolution")
	end

	if type(raw.mutants) == "table" then
		local count = 0
		for key, m in raw.mutants do
			if count >= GameConfig.Lab.HardCap then
				table.insert(issues, "mutant hard cap exceeded")
				break
			end
			if Schema.isValidMutant(m) and key == m.id then
				p.mutants[m.id] = {
					id = m.id,
					genes = { m.genes[1], m.genes[2] },
					tier = m.tier,
					rarity = m.rarity :: RarityId,
					createdAt = m.createdAt,
				}
				count += 1
			else
				table.insert(issues, "dropped invalid mutant " .. tostring(key))
			end
		end
	end

	if type(raw.incubator) == "table" then
		for _, egg in raw.incubator do
			if type(egg) == "table" and isSpecies(egg.species) and type(egg.readyAt) == "number" then
				if #p.incubator < GameConfig.Lab.HardCap then
					table.insert(p.incubator, { species = egg.species, readyAt = egg.readyAt })
				end
			else
				table.insert(issues, "dropped invalid egg")
			end
		end
	end

	if isInteger(raw.eggsBought, 0, 1e9) then
		p.eggsBought = raw.eggsBought
	end

	if type(raw.statues) == "table" then
		for species, count in raw.statues do
			if isSpecies(species) and isInteger(count, 0, GameConfig.Statues.MaxPerSpecies) then
				if count > 0 then
					p.statues[species] = count
				end
			else
				table.insert(issues, "dropped invalid statue entry")
			end
		end
	end

	if isInteger(raw.catalysts, 0, Schema.MAX_CATALYSTS) then
		p.catalysts = raw.catalysts
	end

	if type(raw.receipts) == "table" then
		for _, r in raw.receipts do
			if type(r) == "string" and #r <= 128 and #p.receipts < Schema.MAX_RECEIPTS then
				table.insert(p.receipts, r)
			end
		end
	end

	if type(raw.settings) == "table" then
		p.settings.autoMerge = raw.settings.autoMerge == true
		p.settings.autoCatalyst = raw.settings.autoCatalyst == true
	end

	if type(raw.stats) == "table" then
		local s = raw.stats
		if isInteger(s.merges, 0, 1e15) then
			p.stats.merges = s.merges
		end
		if isInteger(s.hatches, 0, 1e15) then
			p.stats.hatches = s.hatches
		end
		if isInteger(s.evolutions, 0, 1e15) then
			p.stats.evolutions = s.evolutions
		end
		if isRarity(s.bestRarity) then
			p.stats.bestRarity = s.bestRarity
		end
	end

	-- lastSeen in the future (server clock skew) would otherwise suppress offline earnings forever.
	if type(raw.lastSeen) == "number" and raw.lastSeen == raw.lastSeen then
		p.lastSeen = math.min(raw.lastSeen, now)
	else
		table.insert(issues, "invalid lastSeen")
	end

	return p, issues
end

local function bigOk(x: any): boolean
	return BigNumber.isBigNumber(x) and not BigNumber.isNegative(x) and x.e == math.floor(x.e)
end

-- SAVE path: strict, no repairs.
function Schema.validateForSave(p: Profile): (boolean, string?)
	if p.version ~= Schema.VERSION then
		return false, "version"
	end
	for _, field in { "rp", "runRp", "lifetimeRp", "investors" } do
		if not bigOk((p :: any)[field]) then
			return false, field
		end
	end
	if not isInteger(p.evolution, 0, GameConfig.Prestige.MaxEvolution) then
		return false, "evolution"
	end
	local count = 0
	for key, m in p.mutants do
		if key ~= m.id or not Schema.isValidMutant(m) then
			return false, "mutant " .. tostring(key)
		end
		count += 1
	end
	if count + #p.incubator > GameConfig.Lab.HardCap then
		return false, "hard cap"
	end
	for species, n in p.statues do
		if not isSpecies(species) or not isInteger(n, 0, GameConfig.Statues.MaxPerSpecies) then
			return false, "statues"
		end
	end
	if not isInteger(p.catalysts, 0, Schema.MAX_CATALYSTS) then
		return false, "catalysts"
	end
	if not isInteger(p.eggsBought, 0, 1e9) then
		return false, "eggsBought"
	end
	if #p.receipts > Schema.MAX_RECEIPTS then
		return false, "receipts"
	end
	if type(p.lastSeen) ~= "number" or p.lastSeen ~= p.lastSeen then
		return false, "lastSeen"
	end
	return true, nil
end

-- Deep copy into plain JSON-safe tables (BigNumbers are frozen tables; we write fresh ones).
function Schema.serialize(p: Profile): { [string]: any }
	local mutants: { [string]: any } = {}
	for id, m in p.mutants do
		mutants[id] = { id = m.id, genes = { m.genes[1], m.genes[2] }, tier = m.tier, rarity = m.rarity, createdAt = m.createdAt }
	end
	local incubator = {}
	for i, egg in p.incubator do
		incubator[i] = { species = egg.species, readyAt = egg.readyAt }
	end
	return {
		version = p.version,
		rp = BigNumber.serialize(p.rp),
		runRp = BigNumber.serialize(p.runRp),
		lifetimeRp = BigNumber.serialize(p.lifetimeRp),
		investors = BigNumber.serialize(p.investors),
		evolution = p.evolution,
		mutants = mutants,
		incubator = incubator,
		eggsBought = p.eggsBought,
		statues = table.clone(p.statues),
		catalysts = p.catalysts,
		receipts = table.clone(p.receipts),
		settings = table.clone(p.settings),
		stats = table.clone(p.stats),
		lastSeen = p.lastSeen,
	}
end

return table.freeze(Schema)
