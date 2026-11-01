--!strict
--[[
	GameConfig
	==========
	All tunables in one place. Pure data, no Roblox APIs (so it is unit-testable and safe to
	replicate — anti-cheat comes from server authority, not from hiding config).
]]

local Types = require("./Types")
type RarityId = Types.RarityId

export type RarityDef = {
	id: RarityId,
	order: number, -- 1 = most common
	weight: number, -- parts per million (integers avoid float drift in the weight table)
	incomeMult: number,
	announce: boolean, -- server-wide broadcast when rolled
	crossServer: boolean, -- also broadcast to every server (MessagingService)
	color: string, -- hex, for UI
}

export type SpeciesDef = {
	id: string,
	displayName: string,
	prefix: string, -- used when this species is the first gene:  "Shar" + "nana"
	suffix: string, -- used when this species is the second gene: "Shar" + "nana"
	baseRp: number, -- RP/s of a tier-1 Common pure mutant
}

export type EggDef = {
	id: string,
	displayName: string,
	baseCost: number,
	costGrowth: number, -- cost *= growth per egg bought this run
	hatchSeconds: number,
	pool: { [string]: number }, -- species id -> weight
}

local GameConfig = {}

--------------------------------------------------------------------------------------------------
-- Rarities. Weights sum to exactly 1,000,000. Published to players via MergeRules.getOdds().
--------------------------------------------------------------------------------------------------
GameConfig.WEIGHT_TOTAL = 1_000_000

local RARITIES: { RarityDef } = {
	{ id = "Common", order = 1, weight = 800_000, incomeMult = 1, announce = false, crossServer = false, color = "#B0B0B0" },
	{ id = "Gold", order = 2, weight = 170_000, incomeMult = 3, announce = false, crossServer = false, color = "#FFD34D" },
	{ id = "Rainbow", order = 3, weight = 28_980, incomeMult = 10, announce = true, crossServer = false, color = "#FF6BD6" },
	{ id = "Glitched", order = 4, weight = 1_000, incomeMult = 100, announce = true, crossServer = false, color = "#39FF14" },
	{ id = "Cosmic", order = 5, weight = 20, incomeMult = 10_000, announce = true, crossServer = true, color = "#7B5CFF" },
}
GameConfig.Rarities = RARITIES

GameConfig.RarityById = {} :: { [string]: RarityDef }
for _, def in GameConfig.Rarities do
	GameConfig.RarityById[def.id] = def
end

--------------------------------------------------------------------------------------------------
-- Species (base genes)
--------------------------------------------------------------------------------------------------
GameConfig.Species = {
	Shark = { id = "Shark", displayName = "Shark", prefix = "Shar", suffix = "ark", baseRp = 1 },
	Banana = { id = "Banana", displayName = "Banana", prefix = "Ban", suffix = "nana", baseRp = 1 },
	Cat = { id = "Cat", displayName = "Cat", prefix = "Ca", suffix = "at", baseRp = 1.5 },
	Toaster = { id = "Toaster", displayName = "Toaster", prefix = "Toast", suffix = "oaster", baseRp = 2 },
	Octopus = { id = "Octopus", displayName = "Octopus", prefix = "Octo", suffix = "opus", baseRp = 3 },
	Cactus = { id = "Cactus", displayName = "Cactus", prefix = "Cact", suffix = "actus", baseRp = 5 },
} :: { [string]: SpeciesDef }

--------------------------------------------------------------------------------------------------
-- Eggs
--------------------------------------------------------------------------------------------------
GameConfig.Eggs = {
	Basic = {
		id = "Basic",
		displayName = "Goofy Egg",
		baseCost = 10,
		costGrowth = 1.15,
		hatchSeconds = 5,
		pool = { Shark = 30, Banana = 30, Cat = 25, Toaster = 15 },
	},
	Deep = {
		id = "Deep",
		displayName = "Deep Lab Egg",
		baseCost = 1e6,
		costGrowth = 1.2,
		hatchSeconds = 10,
		pool = { Octopus = 60, Cactus = 40 },
	},
} :: { [string]: EggDef }

--------------------------------------------------------------------------------------------------
-- Merging
--------------------------------------------------------------------------------------------------
GameConfig.Merge = {
	TierIncomeGrowth = 3, -- base income x3 per tier
	MaxTier = 60,
	CatalystBoost = 2, -- non-Common weights x2 when a catalyst is used
	CoopBoost = 1.5, -- non-Common weights x1.5 for co-op merges
	MinCommonShare = 0.10, -- boosts can never push Common below 10% of the table
}

--------------------------------------------------------------------------------------------------
-- Lab / slots
--------------------------------------------------------------------------------------------------
GameConfig.Lab = {
	BaseSlots = 12,
	SlotsPassBonus = 4,
	HardCap = 64, -- absolute schema cap, protects save size
}

--------------------------------------------------------------------------------------------------
-- Prestige (Evolution) & Statues
--------------------------------------------------------------------------------------------------
GameConfig.Prestige = {
	MultiplierBase = 42, -- evolution multiplier = 42^evolution
	MaxEvolution = 8,
	InvestorBonus = 0.01, -- +1% base RP per Investor
	InvestorDivisor = 1e9, -- investors gained = floor(sqrt(runRp / divisor))
	InvestorExponent = 0.5,
}

GameConfig.Statues = {
	Multiplier = 100_000,
	BaseCostLog10 = 100, -- first statue costs 1e100 RP
	CostLog10Step = 25, -- each additional statue of the same species costs 1e25x more
	MaxPerSpecies = 100,
}

--------------------------------------------------------------------------------------------------
-- Economy / time
--------------------------------------------------------------------------------------------------
GameConfig.Economy = {
	TickSeconds = 1, -- authoritative accrual tick (the client interpolates at frame rate)
	OfflineCapSeconds = 7 * 24 * 3600, -- 100% earnings, but capped at 7 days of absence
	StartingRp = 10, -- enough for the first egg
}

--------------------------------------------------------------------------------------------------
-- Monetisation. Replace the 0 ids with real asset ids from the Creator Dashboard.
--------------------------------------------------------------------------------------------------
GameConfig.GamePasses = {
	AutoMerge = 0,
	ExtraSlots = 0,
	InstantHatch = 0,
} :: { [string]: number }

GameConfig.DevProducts = {
	-- productId -> catalysts granted
	Catalysts = {
		[0] = 1,
	} :: { [number]: number },
}

--------------------------------------------------------------------------------------------------
-- Network rate limits (token buckets): capacity = burst, refill = sustained requests/second
--------------------------------------------------------------------------------------------------
GameConfig.RateLimits = {
	Hatch = { capacity = 6, refill = 3 },
	Merge = { capacity = 8, refill = 4 },
	Prestige = { capacity = 1, refill = 0.2 },
	Statue = { capacity = 3, refill = 1 },
	Settings = { capacity = 4, refill = 1 },
	Trade = { capacity = 10, refill = 3 },
}

GameConfig.AutoMergeIntervalSeconds = 1.5

return GameConfig
