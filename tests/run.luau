--!strict
-- Pure-Luau unit tests. Run with:  luau tests/run.luau

local BigNumber = require("../src/shared/BigNumber")
local Formatter = require("../src/shared/Formatter")
local MergeRules = require("../src/shared/MergeRules")
local Economy = require("../src/shared/Economy")
local Schema = require("../src/shared/Schema")
local NetCodec = require("../src/shared/NetCodec")
local GameConfig = require("../src/shared/GameConfig")
local RateLimiter = require("../src/server/Services/RateLimiter")
local Types = require("../src/shared/Types")

type Mutant = Types.Mutant

local passed, failed = 0, 0

local function test(name: string, fn: () -> ...any)
	local ok, err = pcall(fn)
	if ok then
		passed += 1
	else
		failed += 1
		print("FAIL  " .. name .. "\n      " .. tostring(err))
	end
end

local function eq(actual: any, expected: any, label: string?)
	if actual ~= expected then
		error(string.format("%sexpected %s, got %s", if label then label .. ": " else "", tostring(expected), tostring(actual)), 2)
	end
end

local function near(actual: number, expected: number, tol: number, label: string?)
	if math.abs(actual - expected) > tol then
		error(string.format("%sexpected ~%s, got %s", if label then label .. ": " else "", tostring(expected), tostring(actual)), 2)
	end
end

local B = BigNumber.fromNumber
local S = function(s: string)
	local v = BigNumber.fromString(s)
	assert(v, "parse " .. s)
	return v
end

---------------------------------------------------------------------------- BigNumber
test("normalize", function()
	local x = B(12345)
	near(x.m, 1.2345, 1e-12)
	eq(x.e, 4)
	eq(B(0).m, 0)
	eq(B(-0.5).e, -1)
	near(B(-0.5).m, -5, 1e-12)
end)

test("fromString scientific and long digits", function()
	local x = S("1.5e50000")
	near(x.m, 1.5, 1e-12)
	eq(x.e, 50000)
	local long = "7" .. string.rep("0", 60000)
	local y = S(long)
	eq(y.e, 60000)
	near(y.m, 7, 1e-12)
	eq(BigNumber.fromString("abc"), nil)
	eq(BigNumber.fromString("1e"), nil)
	eq(BigNumber.fromString("nan"), nil)
	eq(S("-2.5E-3").e, -3)
end)

test("add beyond 1e308", function()
	local a = S("1e400")
	local r = BigNumber.add(a, a)
	near(r.m, 2, 1e-12)
	eq(r.e, 400)
	-- 9e400 + 2e400 = 1.1e401 (carry)
	local c = BigNumber.add(S("9e400"), S("2e400"))
	near(c.m, 1.1, 1e-12)
	eq(c.e, 401)
	-- precision gap: tiny addend ignored
	eq(BigNumber.add(S("1e500"), B(1)).e, 500)
	-- mixed magnitudes within gap
	local d = BigNumber.add(S("1e100"), S("1e99"))
	near(d.m, 1.1, 1e-12)
end)

test("sub and negatives", function()
	local r = BigNumber.sub(S("1e400"), S("1e399"))
	near(r.m, 9, 1e-9)
	eq(r.e, 399)
	eq(BigNumber.sub(S("5e300"), S("5e300")).m, 0)
	assert(BigNumber.isNegative(BigNumber.sub(B(1), B(2))))
end)

test("mul / div / 10^50000", function()
	local r = BigNumber.mul(S("1e25000"), S("1e25000"))
	eq(r.e, 50000)
	near(r.m, 1, 1e-12)
	local q = BigNumber.div(r, S("2e49999"))
	near(q.m, 5, 1e-12)
	eq(q.e, 0)
	assert(not pcall(BigNumber.div, B(1), B(0)))
end)

test("pow exact integer & fractional", function()
	local p = BigNumber.pow(B(42), 8) -- 9,682,651,996,416
	near(BigNumber.toNumber(p) / 9682651996416, 1, 1e-14)
	local big = BigNumber.pow(B(10), 50000)
	eq(big.e, 50000)
	local root = BigNumber.pow(S("1e100"), 0.5)
	eq(root.e, 50)
	near(root.m, 1, 1e-9)
end)

test("compare", function()
	assert(BigNumber.gt(S("1e400"), S("9e399")))
	assert(BigNumber.lt(S("-1e400"), S("-9e399")))
	assert(BigNumber.lt(B(-1), B(0)))
	assert(BigNumber.eq(S("1e10"), B(1e10)))
	assert(BigNumber.gte(B(5), B(5)))
end)

test("floor", function()
	eq(BigNumber.toNumber(BigNumber.floor(B(12.9))), 12)
	eq(BigNumber.toNumber(BigNumber.floor(B(0.5))), 0)
	eq(BigNumber.floor(S("1.23456e500")).e, 500)
end)

test("non-finite rejected", function()
	assert(not pcall(BigNumber.fromNumber, 0 / 0))
	assert(not pcall(BigNumber.fromNumber, math.huge))
	eq(BigNumber.deserialize({ m = 0 / 0, e = 1 }), nil)
	eq(BigNumber.deserialize({ m = 1, e = 1.5 }), nil)
	eq(BigNumber.deserialize("1e5"), nil)
	eq(BigNumber.deserialize({ m = 1, e = 1e300 }), nil)
end)

test("saturates at MAX instead of overflowing", function()
	local huge = BigNumber.fromLog10(1e17)
	eq(huge, BigNumber.MAX)
	eq(BigNumber.mul(BigNumber.MAX, BigNumber.MAX), BigNumber.MAX)
end)

test("serialize roundtrip", function()
	local x = S("3.14159e12345")
	local y = BigNumber.deserialize(BigNumber.serialize(x))
	assert(y and BigNumber.eq(x, y))
end)

---------------------------------------------------------------------------- Formatter
test("format small", function()
	eq(Formatter.format(B(0)), "0")
	eq(Formatter.format(B(7)), "7")
	eq(Formatter.format(B(12.5)), "12.5")
	eq(Formatter.format(B(999.999)), "999.99")
end)

test("format suffixes truncate not round", function()
	eq(Formatter.format(B(1234)), "1.23K")
	eq(Formatter.format(B(999999)), "999.99K")
	eq(Formatter.format(B(1e6)), "1.00M")
	eq(Formatter.format(B(12.3456e9)), "12.34B")
	eq(Formatter.format(B(1e15)), "1.00Qa")
	eq(Formatter.format(B(1e33)), "1.00Dc")
	eq(Formatter.format(B(1e36)), "1.00UDc")
	eq(Formatter.format(S("1e303")), "1.00Ce")
	eq(Formatter.format(S("4.5678e305")), "456.78Ce")
	eq(Formatter.format(B(-1234)), "-1.23K")
end)

test("format long names (Conway-Wechsler)", function()
	eq(Formatter.longName(1), "Million")
	eq(Formatter.longName(10), "Decillion")
	eq(Formatter.longName(16), "Sedecillion")
	eq(Formatter.longName(17), "Septendecillion")
	eq(Formatter.longName(20), "Vigintillion")
	eq(Formatter.longName(23), "Tresvigintillion")
	eq(Formatter.longName(50), "Quinquagintillion")
	eq(Formatter.longName(51), "Unquinquagintillion")
	eq(Formatter.longName(100), "Centillion")
	eq(Formatter.longName(106), "Sexcentillion")
	eq(Formatter.format(S("1e156"), "Name"), "1.00 Unquinquagintillion")
	eq(Formatter.format(B(4321), "Name"), "4.32 Thousand")
end)

test("format scientific beyond naming range", function()
	eq(Formatter.format(S("1.5e50000")), "1.50e50,000")
	eq(Formatter.format(S("2e3005")), "2.00e3,005")
	eq(Formatter.format(S("4.56e100"), "Scientific"), "4.56e100")
end)

test("odds strings", function()
	eq(Formatter.oneIn(1 / 50000), "1 in 50,000")
	eq(Formatter.percent(0.8), "80%")
end)

---------------------------------------------------------------------------- MergeRules
test("odds sum to 1 and catalyst boosts", function()
	for _, boost in { 1, GameConfig.Merge.CatalystBoost, GameConfig.Merge.CoopBoost, 1000 } do
		local sum = 0
		for _, e in MergeRules.getOdds(boost) do
			sum += e.chance
		end
		near(sum, 1, 1e-12, "boost " .. boost)
	end
	near(MergeRules.chanceOf("Cosmic", 1), 1 / 50000, 1e-15)
	near(MergeRules.chanceOf("Cosmic", 2), 2 / 50000, 1e-15)
	-- extreme boost never pushes Common below 10%
	near(MergeRules.chanceOf("Common", 1000), 0.1, 1e-12)
	-- relative odds among rare tiers preserved
	near(MergeRules.chanceOf("Cosmic", 1000) / MergeRules.chanceOf("Glitched", 1000), 0.02, 1e-12)
end)

test("roll distribution & edges", function()
	local odds = MergeRules.getOdds(1)
	eq(MergeRules.rollRarity(odds, 0), "Cosmic")
	eq(MergeRules.rollRarity(odds, 0.99999999), "Common")
	eq(MergeRules.rollRarity(odds, 1), "Common")
	eq(MergeRules.rollRarity(odds, -1), "Common")
	eq(MergeRules.rollRarity(odds, 0 / 0), "Common")
	-- Deterministic sweep: counts should match weights exactly.
	local counts: { [string]: number } = {}
	local N = 1_000_000
	for i = 0, N - 1 do
		local r = MergeRules.rollRarity(odds, (i + 0.5) / N)
		counts[r] = (counts[r] or 0) + 1
	end
	eq(counts.Cosmic, 20)
	eq(counts.Glitched, 1000)
	eq(counts.Rainbow, 28980)
	eq(counts.Gold, 170000)
	eq(counts.Common, 800000)
end)

local function mk(id: string, g1: string, g2: string, tier: number, rarity: Types.RarityId): Mutant
	return { id = id, genes = { g1, g2 }, tier = tier, rarity = rarity, createdAt = 0 }
end

test("merge rules", function()
	local shark = mk("a", "Shark", "Shark", 1, "Common")
	local banana = mk("b", "Banana", "Banana", 1, "Gold")
	assert(MergeRules.canMerge(shark, banana))
	eq(select(2, MergeRules.canMerge(shark, shark)), "SameMutant")
	eq(select(2, MergeRules.canMerge(shark, mk("c", "Cat", "Cat", 2, "Common"))), "TierMismatch")
	local child = MergeRules.buildChild(shark, banana, "Common", "c", 1)
	eq(MergeRules.displayName(child.genes), "Sharnana")
	eq(child.tier, 2)
	-- rarity floor: weaker parent is Common, so Common stays Common
	eq(child.rarity, "Common")
	local r1 = mk("r1", "Cat", "Cat", 3, "Rainbow")
	local r2 = mk("r2", "Cat", "Cat", 3, "Glitched")
	eq(MergeRules.buildChild(r1, r2, "Common", "x", 1).rarity, "Rainbow")
	eq(MergeRules.buildChild(r1, r2, "Cosmic", "x", 1).rarity, "Cosmic")
end)

---------------------------------------------------------------------------- Economy
test("income and prestige", function()
	local p = Schema.default(1000)
	p.mutants.a = mk("a", "Shark", "Shark", 1, "Common")
	eq(BigNumber.toNumber(Economy.incomePerSecond(p)), 1)
	p.mutants.b = mk("b", "Shark", "Banana", 3, "Gold") -- 1 * 3^2 * 3 = 27
	near(BigNumber.toNumber(Economy.incomePerSecond(p)), 28, 1e-9)
	p.evolution = 2 -- x42^2 = 1764
	p.investors = B(100) -- x2
	near(BigNumber.toNumber(Economy.incomePerSecond(p)), 28 * 1764 * 2, 1e-6)
	p.statues.Shark = 2 -- both mutants carry Shark: x1e10
	near(BigNumber.log10(Economy.incomePerSecond(p)), math.log10(28 * 1764 * 2 * 1e10), 1e-9)
	eq(BigNumber.toNumber(Economy.investorGain(B(1e8))), 0)
	eq(BigNumber.toNumber(Economy.investorGain(B(4e12))), 63) -- sqrt(4000)=63.2
	eq(Economy.investorGain(S("1e50000")).e, 24995)
end)

test("offline earnings uses server time and clamps", function()
	local p = Schema.default(1000)
	p.mutants.a = mk("a", "Shark", "Shark", 1, "Common")
	local earned, secs = Economy.offlineEarnings(p, 1000 + 3600)
	eq(secs, 3600)
	eq(BigNumber.toNumber(earned), 3600)
	local _, skew = Economy.offlineEarnings(p, 500) -- lastSeen in the future
	eq(skew, 0)
	local _, capped = Economy.offlineEarnings(p, 1000 + 365 * 86400)
	eq(capped, GameConfig.Economy.OfflineCapSeconds)
end)

test("egg + statue costs", function()
	eq(BigNumber.toNumber(Economy.eggCost("Basic", 0) :: any), 10)
	eq(Economy.eggCost("Nope", 0), nil)
	eq(Economy.statueCost("Shark", 0).e, 100)
	eq(Economy.statueCost("Shark", 2).e, 150)
	assert((Economy.eggCost("Basic", 100000) :: any).e > 6000)
end)

---------------------------------------------------------------------------- Schema
test("schema roundtrip & strict save", function()
	local p = Schema.default(1000)
	p.mutants.a = mk("a", "Shark", "Banana", 2, "Rainbow")
	p.rp = S("1e50000")
	assert(Schema.validateForSave(p))
	local q, issues = Schema.sanitize(Schema.serialize(p), 2000)
	assert(q)
	eq(#issues, 0)
	assert(BigNumber.eq(q.rp, p.rp))
	eq(q.mutants.a.rarity, "Rainbow")
	-- strict save rejects corruption
	p.catalysts = -1
	assert(not Schema.validateForSave(p))
end)

test("schema sanitizes hostile data", function()
	local raw = {
		version = 1,
		rp = { m = 0 / 0, e = 5 },
		mutants = {
			good = { id = "good", genes = { "Cat", "Cat" }, tier = 1, rarity = "Common", createdAt = 0 },
			bad1 = { id = "bad1", genes = { "Dragon", "Cat" }, tier = 1, rarity = "Common", createdAt = 0 },
			bad2 = { id = "mismatch", genes = { "Cat", "Cat" }, tier = 1, rarity = "Common", createdAt = 0 },
			bad3 = { id = "bad3", genes = { "Cat", "Cat" }, tier = 1.5, rarity = "Common", createdAt = 0 },
			bad4 = { id = "bad4", genes = { "Cat", "Cat" }, tier = 1, rarity = "Mythic", createdAt = 0 },
		},
		catalysts = 1e12,
		evolution = 99,
		lastSeen = 9e9,
	}
	local p, issues = Schema.sanitize(raw, 5000)
	assert(p)
	assert(#issues >= 5)
	eq(p.rp.m, 0)
	assert(p.mutants.good)
	local n = 0
	for _ in p.mutants do
		n += 1
	end
	eq(n, 1)
	eq(p.catalysts, 0)
	eq(p.evolution, 0)
	eq(p.lastSeen, 5000)
end)

test("schema refuses future versions", function()
	local p = Schema.sanitize({ version = 999 }, 0)
	eq(p, nil)
	local fresh = Schema.sanitize(nil, 0)
	assert(fresh)
end)

---------------------------------------------------------------------------- NetCodec / RateLimiter
test("snapshot codec", function()
	local rp, rate = S("1.23e50000"), B(42)
	local b = NetCodec.encodeSnapshot(rp, rate, 12345.5)
	eq(buffer.len(b), 40)
	local rp2, rate2, t = NetCodec.decodeSnapshot(b)
	assert(rp2 and rate2 and BigNumber.eq(rp, rp2) and BigNumber.eq(rate, rate2))
	eq(t, 12345.5)
	eq(NetCodec.decodeSnapshot(buffer.create(8)), nil)
	eq(NetCodec.decodeSnapshot("nope"), nil)
end)

test("token bucket", function()
	local t = 0
	local limiter = RateLimiter.new(3, 1, function()
		return t
	end)
	assert(limiter.consume(1))
	assert(limiter.consume(1))
	assert(limiter.consume(1))
	assert(not limiter.consume(1))
	assert(limiter.consume(2)) -- separate key
	t = 1
	assert(limiter.consume(1))
	assert(not limiter.consume(1))
	t = 100
	for _ = 1, 3 do
		assert(limiter.consume(1))
	end
	assert(not limiter.consume(1)) -- capped at capacity
end)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
