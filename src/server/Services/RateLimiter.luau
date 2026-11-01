--!strict
--[[
	RateLimiter
	===========
	Token bucket per key (UserId). Each bucket holds up to `capacity` tokens and refills at
	`refillPerSecond`. A request costs 1 token (or `cost`). This permits short human bursts
	(double-clicking merge) while hard-capping sustained spam from exploit scripts.

	Pure (no Roblox APIs) — the clock is injectable so it is unit-testable.
]]

export type RateLimiter = {
	consume: (key: number, cost: number?) -> boolean,
	forget: (key: number) -> (),
}

type Bucket = { tokens: number, last: number }

local RateLimiter = {}

function RateLimiter.new(capacity: number, refillPerSecond: number, clock: (() -> number)?): RateLimiter
	local now = clock or os.clock
	local buckets: { [number]: Bucket } = {}

	local function consume(key: number, cost: number?): boolean
		local c = cost or 1
		local t = now()
		local bucket = buckets[key]
		if not bucket then
			bucket = { tokens = capacity, last = t }
			buckets[key] = bucket
		else
			local elapsed = math.max(t - bucket.last, 0)
			bucket.tokens = math.min(capacity, bucket.tokens + elapsed * refillPerSecond)
			bucket.last = t
		end
		if bucket.tokens >= c then
			bucket.tokens -= c
			return true
		end
		return false
	end

	local function forget(key: number)
		buckets[key] = nil
	end

	return table.freeze({ consume = consume, forget = forget })
end

return table.freeze(RateLimiter)
