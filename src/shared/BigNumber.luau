--!strict
--!native
--[[
	BigNumber
	=========
	Table-based scientific representation for numbers far beyond the double limit (~1.8e308).

		value = m * 10^e      with 1 <= |m| < 10, e an integer   (zero is { m = 0, e = 0 })

	Why mantissa/exponent instead of arbitrary-precision digit strings:
	  * An idle economy only ever needs ~15 significant digits. Nobody can see the 50,000th digit
	    of their RP total, but they WILL feel a server that spends milliseconds per player per tick
	    doing schoolbook multiplication on 50k-digit strings.
	  * Every operation here is O(1): a handful of float ops, no allocation beyond the result.
	  * The exponent is a double holding an integer, so it is exact up to 2^53. That caps us at
	    roughly 10^(9,007,199,254,740,991). The requirement is 10^50,000; we have ~11 orders of
	    magnitude of headroom *in the exponent*.
	  * The shape is plain data ({m, e}), so it serialises to DataStore JSON and RemoteEvents for free.

	Values are frozen (immutable). This makes aliasing safe: `profile.rp = BigNumber.add(profile.rp, x)`
	can never accidentally mutate a shared constant or a value another system is holding on to.

	Non-finite input (NaN / inf) raises an error instead of silently propagating. In an economy a
	NaN that reaches a save file is unrecoverable, so failing the request loudly is the safe choice.
]]

export type BigNumber = { m: number, e: number }

local BigNumber = {}

-- Exponent saturation point. Integer doubles stop being exact at 2^53.
local MAX_EXP = 9_007_199_254_740_991
-- If two addends differ by more than this many orders of magnitude, the smaller one is below
-- double precision of the larger and contributes nothing.
local PRECISION_GAP = 17
-- Below this, |m| is effectively zero for our purposes (also avoids subnormal maths in normalise).
local EPSILON = 1e-300

local function newRaw(m: number, e: number): BigNumber
	return table.freeze({ m = m, e = e })
end

local ZERO = newRaw(0, 0)
local ONE = newRaw(1, 0)
local NEG_ONE = newRaw(-1, 0)
local MAX = newRaw(9.999999999999999, MAX_EXP)
local NEG_MAX = newRaw(-9.999999999999999, MAX_EXP)

BigNumber.ZERO = ZERO
BigNumber.ONE = ONE
BigNumber.MAX = MAX
BigNumber.MAX_EXPONENT = MAX_EXP

local function isFiniteNumber(x: number): boolean
	return x == x and x ~= math.huge and x ~= -math.huge
end
BigNumber.isFiniteNumber = isFiniteNumber

-- Brings (m, e) into canonical form. All constructors and operations funnel through here.
local function normalize(m: number, e: number): BigNumber
	if not isFiniteNumber(m) or not isFiniteNumber(e) then
		error(string.format("BigNumber: non-finite component (m=%s, e=%s)", tostring(m), tostring(e)), 3)
	end
	local absM = math.abs(m)
	if absM < EPSILON then
		return ZERO
	end

	local shift = math.floor(math.log10(absM))
	if shift ~= 0 then
		m /= 10 ^ shift
		e += shift
	end
	-- log10 rounding can leave |m| at exactly 10 or a hair under 1.
	absM = math.abs(m)
	if absM >= 10 then
		m /= 10
		e += 1
	elseif absM < 1 then
		m *= 10
		e -= 1
	end

	if e > MAX_EXP then
		return if m > 0 then MAX else NEG_MAX
	elseif e < -MAX_EXP then
		return ZERO
	end
	return newRaw(m, e)
end

--------------------------------------------------------------------------------------------------
-- Construction
--------------------------------------------------------------------------------------------------

function BigNumber.fromNumber(n: number): BigNumber
	return normalize(n, 0)
end

-- Explicit mantissa/exponent. `e` must be an integer.
function BigNumber.new(m: number, e: number): BigNumber
	if e ~= math.floor(e) then
		error("BigNumber.new: exponent must be an integer", 2)
	end
	return normalize(m, e)
end

-- 10^l for an arbitrary (possibly fractional) base-10 logarithm.
function BigNumber.fromLog10(l: number): BigNumber
	if not isFiniteNumber(l) then
		error("BigNumber.fromLog10: non-finite input", 2)
	end
	if l > MAX_EXP then
		return MAX
	elseif l < -MAX_EXP then
		return ZERO
	end
	local e = math.floor(l)
	return normalize(10 ^ (l - e), e)
end

--[[
	Parses "123", "-4.5", "1.5e50000", "2E-3", or arbitrarily long digit strings
	("1000...000" with 60k digits). Returns nil for anything else — never errors on bad input,
	because this is used on untrusted data (e.g. admin commands, legacy saves).
]]
function BigNumber.fromString(s: string): BigNumber?
	if #s > 100_000 then
		return nil
	end

	local mantissa, exponent = string.match(s, "^%s*([%+%-]?%d*%.?%d+)[eE]([%+%-]?%d+)%s*$")
	if mantissa and exponent then
		local mn, en = tonumber(mantissa), tonumber(exponent)
		if mn == nil or en == nil or not isFiniteNumber(mn) or math.abs(en) > MAX_EXP then
			return nil
		end
		return normalize(mn, en)
	end

	local plain = string.match(s, "^%s*([%+%-]?%d*%.?%d+)%s*$")
	if plain then
		local sign, digits = string.match(plain, "^([%+%-]?)(.*)$")
		assert(sign and digits)
		local intPart = string.match(digits, "^(%d*)") or ""
		intPart = string.gsub(intPart, "^0+", "")
		if #intPart <= 300 then
			local n = tonumber(plain)
			return if n and isFiniteNumber(n) then normalize(n, 0) else nil
		end
		-- Too long for a double: keep the leading 17 significant digits as the mantissa.
		local lead = tonumber(string.sub(intPart, 1, 17))
		assert(lead)
		local m = lead / 1e16
		return normalize(if sign == "-" then -m else m, #intPart - 1)
	end

	return nil
end

--------------------------------------------------------------------------------------------------
-- Arithmetic
--------------------------------------------------------------------------------------------------

function BigNumber.add(a: BigNumber, b: BigNumber): BigNumber
	if a.m == 0 then
		return b
	elseif b.m == 0 then
		return a
	end
	local diff = a.e - b.e
	if diff > PRECISION_GAP then
		return a
	elseif diff < -PRECISION_GAP then
		return b
	elseif diff >= 0 then
		return normalize(a.m + b.m / 10 ^ diff, a.e)
	else
		return normalize(b.m + a.m / 10 ^ -diff, b.e)
	end
end

function BigNumber.negate(a: BigNumber): BigNumber
	if a.m == 0 then
		return ZERO
	end
	return newRaw(-a.m, a.e)
end

function BigNumber.sub(a: BigNumber, b: BigNumber): BigNumber
	return BigNumber.add(a, BigNumber.negate(b))
end

function BigNumber.mul(a: BigNumber, b: BigNumber): BigNumber
	if a.m == 0 or b.m == 0 then
		return ZERO
	end
	return normalize(a.m * b.m, a.e + b.e)
end

function BigNumber.div(a: BigNumber, b: BigNumber): BigNumber
	if b.m == 0 then
		error("BigNumber.div: division by zero", 2)
	end
	if a.m == 0 then
		return ZERO
	end
	return normalize(a.m / b.m, a.e - b.e)
end

-- Convenience: multiply by a plain Luau number without allocating an intermediate BigNumber.
function BigNumber.mulNumber(a: BigNumber, n: number): BigNumber
	if a.m == 0 or n == 0 then
		return ZERO
	end
	return normalize(a.m * n, a.e)
end

function BigNumber.addNumber(a: BigNumber, n: number): BigNumber
	return BigNumber.add(a, normalize(n, 0))
end

-- log10 of a positive value. Exact enough to drive pow/fromLog10 and prestige formulas.
function BigNumber.log10(a: BigNumber): number
	if a.m <= 0 then
		error("BigNumber.log10: argument must be positive", 2)
	end
	return a.e + math.log10(a.m)
end

--[[
	a^p for a >= 0.
	Small non-negative integer powers use exponentiation by squaring so that values like 42^8
	(prestige multipliers) are exact to full double precision rather than going through log/exp.
]]
function BigNumber.pow(a: BigNumber, p: number): BigNumber
	if not isFiniteNumber(p) then
		error("BigNumber.pow: non-finite exponent", 2)
	end
	if p == 0 then
		return ONE
	end
	if a.m == 0 then
		if p < 0 then
			error("BigNumber.pow: zero to a negative power", 2)
		end
		return ZERO
	end
	if a.m < 0 then
		error("BigNumber.pow: negative base is not supported", 2)
	end

	if p > 0 and p <= 1024 and p == math.floor(p) then
		local result = ONE
		local base = a
		local n = p
		while n > 0 do
			if n % 2 == 1 then
				result = BigNumber.mul(result, base)
			end
			n = n // 2
			if n > 0 then
				base = BigNumber.mul(base, base)
			end
		end
		return result
	end

	return BigNumber.fromLog10(BigNumber.log10(a) * p)
end

function BigNumber.floor(a: BigNumber): BigNumber
	-- With ~16 significant digits in m, anything >= 1e16 has no fractional part to drop.
	if a.e >= 16 then
		return a
	end
	if a.e < -20 then
		return if a.m < 0 then NEG_ONE else ZERO
	end
	return normalize(math.floor(a.m * 10 ^ a.e), 0)
end

function BigNumber.abs(a: BigNumber): BigNumber
	return if a.m < 0 then newRaw(-a.m, a.e) else a
end

--------------------------------------------------------------------------------------------------
-- Comparison
--------------------------------------------------------------------------------------------------

local function sign(x: number): number
	return if x > 0 then 1 elseif x < 0 then -1 else 0
end

-- Returns -1, 0 or 1.
function BigNumber.compare(a: BigNumber, b: BigNumber): number
	local sa, sb = sign(a.m), sign(b.m)
	if sa ~= sb then
		return if sa < sb then -1 else 1
	end
	if sa == 0 then
		return 0
	end
	if a.e ~= b.e then
		-- Larger exponent means larger magnitude; for negatives that means smaller value.
		local magnitude = if a.e > b.e then 1 else -1
		return magnitude * sa
	end
	if a.m == b.m then
		return 0
	end
	return if a.m > b.m then 1 else -1
end

function BigNumber.eq(a: BigNumber, b: BigNumber): boolean
	return BigNumber.compare(a, b) == 0
end
function BigNumber.lt(a: BigNumber, b: BigNumber): boolean
	return BigNumber.compare(a, b) < 0
end
function BigNumber.lte(a: BigNumber, b: BigNumber): boolean
	return BigNumber.compare(a, b) <= 0
end
function BigNumber.gt(a: BigNumber, b: BigNumber): boolean
	return BigNumber.compare(a, b) > 0
end
function BigNumber.gte(a: BigNumber, b: BigNumber): boolean
	return BigNumber.compare(a, b) >= 0
end
function BigNumber.isZero(a: BigNumber): boolean
	return a.m == 0
end
function BigNumber.isNegative(a: BigNumber): boolean
	return a.m < 0
end
function BigNumber.max(a: BigNumber, b: BigNumber): BigNumber
	return if BigNumber.compare(a, b) >= 0 then a else b
end
function BigNumber.min(a: BigNumber, b: BigNumber): BigNumber
	return if BigNumber.compare(a, b) <= 0 then a else b
end

--------------------------------------------------------------------------------------------------
-- Conversion & serialisation
--------------------------------------------------------------------------------------------------

-- Lossy: returns +/-math.huge beyond the double range. For UI tweening / analytics only.
function BigNumber.toNumber(a: BigNumber): number
	if a.e > 308 then
		return if a.m > 0 then math.huge else -math.huge
	end
	return a.m * 10 ^ a.e
end

-- Debug representation, e.g. "1.2345e50000".
function BigNumber.toString(a: BigNumber): string
	return string.format("%.15ge%d", a.m, a.e)
end

-- Plain (unfrozen) copy for DataStore / RemoteEvent payloads.
function BigNumber.serialize(a: BigNumber): { m: number, e: number }
	return { m = a.m, e = a.e }
end

--[[
	Validating decoder for UNTRUSTED data (DataStore records, client payloads, legacy saves).
	Returns nil instead of erroring so callers can decide how to recover.
]]
function BigNumber.deserialize(raw: any): BigNumber?
	if type(raw) ~= "table" then
		return nil
	end
	local m, e = raw.m, raw.e
	if type(m) ~= "number" or type(e) ~= "number" then
		return nil
	end
	if not isFiniteNumber(m) or not isFiniteNumber(e) or e ~= math.floor(e) or math.abs(e) > MAX_EXP then
		return nil
	end
	-- Re-normalise rather than trusting the stored mantissa range.
	return normalize(m, e)
end

function BigNumber.isBigNumber(x: any): boolean
	return type(x) == "table"
		and type(x.m) == "number"
		and type(x.e) == "number"
		and isFiniteNumber(x.m)
		and isFiniteNumber(x.e)
end

return table.freeze(BigNumber)
