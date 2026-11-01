--!strict
--[[
	Economy
	=======
	Pure income / cost / prestige formulas. Called by the server for authority and by the server
	when it builds the client view (the client never runs these to decide anything).

	Income formula per mutant:
	    avg(baseRp of both genes) * TierGrowth^(tier-1) * rarityMult * 100,000^(statues on its genes)
	Global:
	    sum(mutants) * (1 + 0.01 * investors) * 42^evolution
]]

local BigNumber = require("./BigNumber")
local GameConfig = require("./GameConfig")
local Types = require("./Types")

type BigNumber = BigNumber.BigNumber
type Mutant = Types.Mutant
type Profile = Types.Profile

local Economy = {}

local STATUE_MULT = BigNumber.fromNumber(GameConfig.Statues.Multiplier)
local PRESTIGE_BASE = BigNumber.fromNumber(GameConfig.Prestige.MultiplierBase)
local TIER_GROWTH = BigNumber.fromNumber(GameConfig.Merge.TierIncomeGrowth)

function Economy.mutantBaseIncome(m: Mutant): BigNumber
	local g1 = GameConfig.Species[m.genes[1]]
	local g2 = GameConfig.Species[m.genes[2]]
	local rarity = GameConfig.RarityById[m.rarity]
	if not g1 or not g2 or not rarity then
		return BigNumber.ZERO
	end
	local base = BigNumber.fromNumber((g1.baseRp + g2.baseRp) / 2 * rarity.incomeMult)
	return BigNumber.mul(base, BigNumber.pow(TIER_GROWTH, m.tier - 1))
end

-- Each statue on any of the mutant's (distinct) genes multiplies it by 100,000.
function Economy.statueMultiplier(statues: { [string]: number }, m: Mutant): BigNumber
	local count = statues[m.genes[1]] or 0
	if m.genes[2] ~= m.genes[1] then
		count += statues[m.genes[2]] or 0
	end
	if count <= 0 then
		return BigNumber.ONE
	end
	return BigNumber.pow(STATUE_MULT, count)
end

function Economy.evolutionMultiplier(evolution: number): BigNumber
	return BigNumber.pow(PRESTIGE_BASE, evolution)
end

function Economy.investorMultiplier(investors: BigNumber): BigNumber
	return BigNumber.add(BigNumber.ONE, BigNumber.mulNumber(investors, GameConfig.Prestige.InvestorBonus))
end

function Economy.globalMultiplier(profile: Profile): BigNumber
	return BigNumber.mul(Economy.investorMultiplier(profile.investors), Economy.evolutionMultiplier(profile.evolution))
end

-- Fully-multiplied income of a single mutant (used for UI and auto-merge decisions).
function Economy.mutantIncome(profile: Profile, m: Mutant, globalMult: BigNumber?): BigNumber
	local g = globalMult or Economy.globalMultiplier(profile)
	return BigNumber.mul(BigNumber.mul(Economy.mutantBaseIncome(m), Economy.statueMultiplier(profile.statues, m)), g)
end

function Economy.incomePerSecond(profile: Profile): BigNumber
	local total = BigNumber.ZERO
	for _, m in profile.mutants do
		total = BigNumber.add(total, BigNumber.mul(Economy.mutantBaseIncome(m), Economy.statueMultiplier(profile.statues, m)))
	end
	return BigNumber.mul(total, Economy.globalMultiplier(profile))
end

function Economy.eggCost(eggId: string, eggsBought: number): BigNumber?
	local egg = GameConfig.Eggs[eggId]
	if not egg then
		return nil
	end
	-- baseCost * growth^bought, done in log space so it never overflows a double.
	local log = math.log10(egg.baseCost) + eggsBought * math.log10(egg.costGrowth)
	return BigNumber.floor(BigNumber.fromLog10(log))
end

function Economy.statueCost(species: string, owned: number): BigNumber
	local cfg = GameConfig.Statues
	return BigNumber.fromLog10(cfg.BaseCostLog10 + owned * cfg.CostLog10Step)
end

-- Investors granted by Evolving now: floor((runRp / divisor) ^ 0.5)
function Economy.investorGain(runRp: BigNumber): BigNumber
	local cfg = GameConfig.Prestige
	local scaled = BigNumber.div(runRp, BigNumber.fromNumber(cfg.InvestorDivisor))
	if BigNumber.lt(scaled, BigNumber.ONE) then
		return BigNumber.ZERO
	end
	return BigNumber.floor(BigNumber.pow(scaled, cfg.InvestorExponent))
end

function Economy.capacity(hasSlotsPass: boolean): number
	local lab = GameConfig.Lab
	return math.min(lab.BaseSlots + (if hasSlotsPass then lab.SlotsPassBonus else 0), lab.HardCap)
end

-- Occupied slots include eggs still hatching, so you can't overbook by buying eggs.
function Economy.occupiedSlots(profile: Profile): number
	local n = #profile.incubator
	for _ in profile.mutants do
		n += 1
	end
	return n
end

--[[
	Offline earnings.
	`now` and `profile.lastSeen` are BOTH server os.time() values. lastSeen is written only by
	the server when a save succeeds, so a client clock can never influence this.
	Returns the RP earned and the number of seconds credited.
]]
function Economy.offlineEarnings(profile: Profile, now: number): (BigNumber, number)
	local elapsed = now - profile.lastSeen
	-- Negative elapsed = clock skew between servers; never pay out (or charge) for it.
	elapsed = math.clamp(elapsed, 0, GameConfig.Economy.OfflineCapSeconds)
	if elapsed <= 0 then
		return BigNumber.ZERO, 0
	end
	return BigNumber.mulNumber(Economy.incomePerSecond(profile), elapsed), elapsed
end

return table.freeze(Economy)
