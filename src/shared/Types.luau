--!strict
--[[
	Types
	=====
	Single source of truth for the data schema shared by server and client.

	Design rule: we persist only *facts* (what the player owns), never *derived values*
	(what it earns). Income per second, costs and multipliers are recomputed from GameConfig on
	the server. That means:
	  * balance patches apply retroactively without a data migration;
	  * a corrupted/tampered income field cannot exist, because there is no income field.
]]

local BigNumber = require("./BigNumber")
export type BigNumber = BigNumber.BigNumber

export type RarityId = "Common" | "Gold" | "Rainbow" | "Glitched" | "Cosmic"

--[[
	A mutant. Kept deliberately tiny so a lab of dozens of mutants costs a few KB of save data.
	  id        server-generated GUID (client can reference it, never create it)
	  genes     exactly 2 base species ids; {"Shark","Shark"} is a pure Shark,
	            {"Shark","Banana"} is a Sharnana. Display name is derived from genes.
	  tier      merge generation (hatched = 1). Base income scales with tier.
	  rarity    rolled on merge; scales income via GameConfig.Rarities[rarity].incomeMult
	  createdAt server os.time() — useful for audits and "first discovered" UX
]]
export type Mutant = {
	id: string,
	genes: { string },
	tier: number,
	rarity: RarityId,
	createdAt: number,
}

-- An egg that has been paid for and is hatching. Species is rolled at purchase time on the server.
export type Incubating = {
	species: string,
	readyAt: number, -- server os.time()
}

export type Settings = {
	autoMerge: boolean,
	autoCatalyst: boolean,
}

export type Stats = {
	merges: number,
	hatches: number,
	evolutions: number,
	bestRarity: RarityId,
}

--[[
	The player's save file (in-memory form). See Schema.luau for validation, defaults,
	serialisation and versioned migrations.
]]
export type Profile = {
	version: number,

	-- Currency
	rp: BigNumber, -- spendable Research Points
	runRp: BigNumber, -- RP earned since last Evolution (prestige basis)
	lifetimeRp: BigNumber, -- analytics / leaderboards, never spent

	-- Prestige
	investors: BigNumber, -- each = +1% base RP
	evolution: number, -- 0..GameConfig.Prestige.MaxEvolution; multiplier = 42^evolution

	-- Lab
	mutants: { [string]: Mutant }, -- keyed by Mutant.id
	incubator: { Incubating },
	eggsBought: number, -- this run; drives egg cost scaling

	-- End-game (survives Evolution)
	statues: { [string]: number }, -- species id -> count; each = x100,000 to mutants with that gene

	-- Monetisation
	catalysts: number, -- consumable Mutation Catalysts
	receipts: { string }, -- recent processed PurchaseIds (ProcessReceipt idempotency)

	settings: Settings,
	stats: Stats,

	-- Server os.time() of the last successful save. Basis for offline earnings.
	lastSeen: number,
}

-- What the client receives in a ProfileSync. Income is precomputed by the server.
export type ClientMutant = {
	id: string,
	genes: { string },
	name: string,
	tier: number,
	rarity: RarityId,
	income: { m: number, e: number },
}

export type ClientView = {
	mutants: { ClientMutant },
	incubator: { Incubating },
	capacity: number,
	catalysts: number,
	investors: { m: number, e: number },
	evolution: number,
	evolutionMultiplier: { m: number, e: number },
	investorGain: { m: number, e: number },
	statues: { [string]: number },
	eggCosts: { [string]: { m: number, e: number } },
	statueCosts: { [string]: { m: number, e: number } },
	settings: Settings,
	passes: { [string]: boolean },
}

-- Announcement payload (server -> all clients). Clients localise/format it themselves.
export type Announcement = {
	playerName: string,
	userId: number,
	rarity: RarityId,
	mutantName: string,
	oneIn: number,
	crossServer: boolean,
}

return {}
