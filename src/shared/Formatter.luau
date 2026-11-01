--!strict
--[[
	Formatter
	=========
	Turns BigNumbers into player-facing strings.

	Modes:
	  "Suffix"     1.23K, 4.56Qa, 7.89UDc, 1.00Ce ... up to 10^3002, then scientific.
	  "Name"       1.23 Thousand, 4.56 Quadrillion, 1.00 Unquinquagintillion ... up to 10^3002.
	  "Scientific" 1.23e50,000 (always available, used beyond the naming range).

	Suffixes/names are generated with the Conway–Wechsler system instead of a hand-typed table,
	so there are no gaps or typos between 10^33 and 10^3002 and nothing to maintain.

	Digits are TRUNCATED, never rounded. Rounding produces "1000.00K" style glitches at boundaries
	and, worse, makes a player think they can afford something they can't (999.996 -> "1.00K").
]]

local BigNumber = require("./BigNumber")
type BigNumber = BigNumber.BigNumber

export type Mode = "Suffix" | "Name" | "Scientific"

local Formatter = {}

-- Short suffixes for illion indices 1..9 (million..nonillion).
local SHORT_BASIC = { "M", "B", "T", "Qa", "Qi", "Sx", "Sp", "Oc", "No" }
local SHORT_UNITS = { "U", "D", "T", "Qa", "Qi", "Sx", "Sp", "Oc", "No" }
local SHORT_TENS = { "Dc", "Vg", "Tg", "Qag", "Qig", "Sxg", "Spg", "Ocg", "Nog" }
local SHORT_HUNDREDS = { "Ce", "Dce", "Tce", "Qac", "Qic", "Sxc", "Spc", "Occ", "Noc" }

-- Long names (Conway–Wechsler). Markers drive the euphonic unit changes (tre->tres, se->sex, ...).
local LONG_BASIC =
	{ "million", "billion", "trillion", "quadrillion", "quintillion", "sextillion", "septillion", "octillion", "nonillion" }
local LONG_UNITS = { "un", "duo", "tre", "quattuor", "quinqua", "se", "septe", "octo", "nove" }
local LONG_TENS: { { string } } = {
	{ "deci", "n" },
	{ "viginti", "ms" },
	{ "triginta", "ns" },
	{ "quadraginta", "ns" },
	{ "quinquaginta", "ns" },
	{ "sexaginta", "n" },
	{ "septuaginta", "n" },
	{ "octoginta", "mx" },
	{ "nonaginta", "" },
}
local LONG_HUNDREDS: { { string } } = {
	{ "centi", "nx" },
	{ "ducenti", "n" },
	{ "trecenti", "ns" },
	{ "quadringenti", "ns" },
	{ "quingenti", "ns" },
	{ "sescenti", "n" },
	{ "septingenti", "n" },
	{ "octingenti", "mx" },
	{ "nongenti", "" },
}

-- Largest illion index we name (999 -> 10^3000 .. 10^3002). Beyond that, scientific notation.
local MAX_ILLION = 999

local shortCache: { [number]: string } = {}
local longCache: { [number]: string } = {}

-- n = illion index (1 = million, 2 = billion, ...). Valid for 1..999.
function Formatter.shortSuffix(n: number): string
	local cached = shortCache[n]
	if cached then
		return cached
	end
	local result: string
	if n < 10 then
		result = SHORT_BASIC[n]
	else
		local u, t, h = n % 10, (n // 10) % 10, n // 100
		result = (SHORT_UNITS[u] or "") .. (SHORT_TENS[t] or "") .. (SHORT_HUNDREDS[h] or "")
	end
	shortCache[n] = result
	return result
end

function Formatter.longName(n: number): string
	local cached = longCache[n]
	if cached then
		return cached
	end
	local result: string
	if n < 10 then
		result = LONG_BASIC[n]
	else
		local u, t, h = n % 10, (n // 10) % 10, n // 100
		local prefix = ""
		if u > 0 then
			-- The unit is modified by the marker of the component that immediately follows it.
			local marker = if t > 0 then LONG_TENS[t][2] elseif h > 0 then LONG_HUNDREDS[h][2] else ""
			local unit = LONG_UNITS[u]
			if u == 3 and (string.find(marker, "[sx]") ~= nil) then
				unit = "tres"
			elseif u == 6 then
				if string.find(marker, "s", 1, true) then
					unit = "ses"
				elseif string.find(marker, "x", 1, true) then
					unit = "sex"
				end
			elseif u == 7 or u == 9 then
				if string.find(marker, "m", 1, true) then
					unit ..= "m"
				elseif string.find(marker, "n", 1, true) then
					unit ..= "n"
				end
			end
			prefix = unit
		end
		if t > 0 then
			prefix ..= LONG_TENS[t][1]
		end
		if h > 0 then
			prefix ..= LONG_HUNDREDS[h][1]
		end
		-- Drop the final vowel, then add "illion": quinquaginta -> quinquagintillion.
		prefix = string.gsub(prefix, "[ai]$", "")
		result = prefix .. "illion"
	end
	result = string.upper(string.sub(result, 1, 1)) .. string.sub(result, 2)
	longCache[n] = result
	return result
end

-- 1234567 -> "1,234,567". Integers only (used for exponents and small whole numbers).
function Formatter.commas(n: number): string
	local s = string.format("%d", n)
	local negative = string.sub(s, 1, 1) == "-"
	if negative then
		s = string.sub(s, 2)
	end
	local formatted = string.reverse((string.gsub(string.reverse(s), "(%d%d%d)", "%1,")))
	formatted = string.gsub(formatted, "^,", "")
	return if negative then "-" .. formatted else formatted
end

-- Truncate (not round) `value` to `decimals` places and render with exactly that many places.
local function truncate(value: number, decimals: number): string
	local scale = 10 ^ decimals
	-- The epsilon absorbs binary representation error (1.23 * 100 = 122.99999999999999).
	local t = math.floor(value * scale + 1e-9) / scale
	return string.format("%." .. decimals .. "f", t)
end

local function stripZeros(s: string): string
	if string.find(s, ".", 1, true) then
		s = string.gsub(s, "0+$", "")
		s = string.gsub(s, "%.$", "")
	end
	return s
end

local function scientific(a: BigNumber): string
	return truncate(a.m, 2) .. "e" .. Formatter.commas(a.e)
end

--[[
	Main entry point.
	  Formatter.format(BigNumber.fromNumber(1234))                 --> "1.23K"
	  Formatter.format(x, "Name")                                   --> "1.23 Unquinquagintillion"
	  Formatter.format(BigNumber.fromString("1e50000") :: any)      --> "1.00e50,000"
]]
function Formatter.format(a: BigNumber, mode: Mode?): string
	local selected: Mode = mode or "Suffix"

	if a.m < 0 then
		return "-" .. Formatter.format(BigNumber.abs(a), selected)
	end
	if a.m == 0 then
		return "0"
	end
	if a.e < 3 then
		-- Below 1,000 show up to two decimals, trimmed: 12.5, 999.99, 7
		return stripZeros(truncate(a.m * 10 ^ a.e, 2))
	end
	if selected == "Scientific" then
		return scientific(a)
	end

	local group = a.e // 3 -- 1 = thousands, 2 = millions, ...
	local illion = group - 1
	if illion > MAX_ILLION then
		return scientific(a)
	end

	-- 1-3 integer digits, always 2 decimals: 1.23K, 12.34M, 999.99B (stable width, no jitter).
	local shown = truncate(a.m * 10 ^ (a.e % 3), 2)

	if selected == "Name" then
		local name = if illion == 0 then "Thousand" else Formatter.longName(illion)
		return shown .. " " .. name
	end
	local suffix = if illion == 0 then "K" else Formatter.shortSuffix(illion)
	return shown .. suffix
end

-- "1 in 50,000" style odds strings for announcements and the drop-rate panel.
function Formatter.oneIn(chance: number): string
	if chance <= 0 then
		return "never"
	end
	local oneIn = 1 / chance
	if oneIn < 10 then
		return "1 in " .. stripZeros(truncate(oneIn, 1))
	end
	return "1 in " .. Formatter.commas(math.floor(oneIn + 0.5))
end

function Formatter.percent(chance: number): string
	local pct = chance * 100
	if pct >= 1 then
		return stripZeros(truncate(pct, 2)) .. "%"
	end
	return stripZeros(string.format("%.4f", pct)) .. "%"
end

return table.freeze(Formatter)
