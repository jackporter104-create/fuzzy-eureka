--!strict
--[[
	Guard
	=====
	The single choke point every client request passes through:
	  1. profile must be loaded (no actions during load / after release)
	  2. per-player, per-action token bucket (RateLimiter)
	  3. handler runs inside pcall so a malformed request can't take the connection down
	Plus a strike counter: clients that repeatedly send malformed or throttled requests are
	almost certainly running scripts. Past STRIKE_LIMIT in a window they are kicked.

	Handlers still validate their own argument TYPES. Never trust anything after `player`.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local GameConfig = require(ReplicatedStorage.Shared.GameConfig)
local DataManager = require(script.Parent.DataManager)
local RateLimiter = require(script.Parent.RateLimiter)

type RateLimiter = RateLimiter.RateLimiter

local Guard = {}

local STRIKE_LIMIT = 60
local STRIKE_WINDOW_SECONDS = 60

type StrikeState = { count: number, windowStart: number }
local strikes: { [Player]: StrikeState } = {}
local limiters: { RateLimiter } = {}

function Guard.strike(player: Player, reason: string)
	local now = os.clock()
	local state: StrikeState = strikes[player] or { count = 0, windowStart = now }
	if now - state.windowStart > STRIKE_WINDOW_SECONDS then
		state = { count = 0, windowStart = now }
	end
	strikes[player] = state
	state.count += 1
	if state.count == STRIKE_LIMIT then
		warn(string.format("[Guard] kicking %d after repeated invalid requests (last: %s)", player.UserId, reason))
		player:Kick("Too many invalid requests.")
	end
end

function Guard.limiter(name: string): RateLimiter
	local cfg = (GameConfig.RateLimits :: any)[name]
	assert(cfg, "unknown rate limit " .. name)
	local limiter = RateLimiter.new(cfg.capacity, cfg.refill)
	table.insert(limiters, limiter)
	return limiter
end

function Guard.bind(remote: RemoteEvent, limiter: RateLimiter, handler: (Player, ...any) -> ...any)
	remote.OnServerEvent:Connect(function(player: Player, ...: any)
		if DataManager.get(player) == nil then
			return
		end
		if not limiter.consume(player.UserId) then
			Guard.strike(player, "rate:" .. remote.Name)
			return
		end
		local ok, err = pcall(handler, player, ...)
		if not ok then
			warn(string.format("[Guard] %s handler error for %d: %s", remote.Name, player.UserId, tostring(err)))
		end
	end)
end

function Guard.forget(player: Player)
	strikes[player] = nil
	for _, limiter in limiters do
		limiter.forget(player.UserId)
	end
end

return Guard
