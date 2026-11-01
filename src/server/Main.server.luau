--!strict
--[[
	Server bootstrap. Wires remotes -> Guard -> services, and owns the player lifecycle.

	Join:  passes -> load+lock profile -> offline earnings -> first sync
	Leave: cancel trades -> save+release profile -> drop per-player caches
]]

local Players = game:GetService("Players")

local Services = script.Parent.Services
local ClientSync = require(Services.ClientSync)
local DataManager = require(Services.DataManager)
local EconomyService = require(Services.EconomyService)
local Guard = require(Services.Guard)
local MergeService = require(Services.MergeService)
local Monetization = require(Services.Monetization)
local Remotes = require(Services.Remotes)
local TradeService = require(Services.TradeService)
require(Services.Announcements)

Monetization.onChanged = ClientSync.markDirty

Guard.bind(Remotes.RequestHatch, Guard.limiter("Hatch"), EconomyService.onHatch)
Guard.bind(Remotes.RequestMerge, Guard.limiter("Merge"), MergeService.onRequest)
Guard.bind(Remotes.RequestPrestige, Guard.limiter("Prestige"), EconomyService.onPrestige)
Guard.bind(Remotes.RequestBuyStatue, Guard.limiter("Statue"), EconomyService.onBuyStatue)
Guard.bind(Remotes.RequestSettings, Guard.limiter("Settings"), EconomyService.onSettings)
Guard.bind(Remotes.RequestTrade, Guard.limiter("Trade"), TradeService.onRequest)

local function onPlayerAdded(player: Player)
	Monetization.loadPassesAsync(player)
	local profile = DataManager.loadAsync(player)
	if profile and player.Parent == Players then
		EconomyService.onProfileLoaded(player, profile)
	end
end

local function onPlayerRemoving(player: Player)
	TradeService.onPlayerRemoving(player)
	EconomyService.onPlayerRemoving(player)
	DataManager.releaseAsync(player)
	ClientSync.forget(player)
	Guard.forget(player)
	Monetization.forget(player)
end

Players.PlayerAdded:Connect(onPlayerAdded)
Players.PlayerRemoving:Connect(onPlayerRemoving)
for _, player in Players:GetPlayers() do
	task.spawn(onPlayerAdded, player)
end
