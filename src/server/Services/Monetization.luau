--!strict
--[[
	Monetization
	============
	Game-pass ownership cache + idempotent developer-product receipts.

	Passes:  AutoMerge, ExtraSlots (+4 lab slots), InstantHatch (permanent).
	Products: Mutation Catalysts (consumable). Drop rates with/without a catalyst are published to
	          the client through MergeRules.getOdds (the same table the server rolls against).

	ProcessReceipt rules (Roblox requires these to avoid double-grants / lost purchases):
	  * Never return PurchaseGranted until the grant is durably saved.
	  * Record PurchaseId inside the profile so a retried receipt is recognised and not re-granted.
	  * If the profile is not loaded, return NotProcessedYet. Roblox retries on next join.
]]

local MarketplaceService = game:GetService("MarketplaceService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Economy = require(ReplicatedStorage.Shared.Economy)
local GameConfig = require(ReplicatedStorage.Shared.GameConfig)
local Schema = require(ReplicatedStorage.Shared.Schema)
local DataManager = require(script.Parent.DataManager)

local Monetization = {}

-- Set by Main to push UI refreshes without a circular require.
Monetization.onChanged = nil :: ((player: Player) -> ())?

local owned: { [Player]: { [string]: boolean } } = {}

function Monetization.loadPassesAsync(player: Player)
	local result: { [string]: boolean } = {}
	for name, passId in GameConfig.GamePasses do
		result[name] = false
		if passId ~= 0 then
			local ok, has = pcall(function()
				return MarketplaceService:UserOwnsGamePassAsync(player.UserId, passId)
			end)
			result[name] = ok and has == true
		end
	end
	owned[player] = result
end

function Monetization.hasPass(player: Player, name: string): boolean
	local passes = owned[player]
	return passes ~= nil and passes[name] == true
end

function Monetization.passes(player: Player): { [string]: boolean }
	return table.clone(owned[player] or {})
end

function Monetization.capacity(player: Player): number
	return Economy.capacity(Monetization.hasPass(player, "ExtraSlots"))
end

function Monetization.forget(player: Player)
	owned[player] = nil
end

MarketplaceService.PromptGamePassPurchaseFinished:Connect(function(player: Player, passId: number, purchased: boolean)
	if not purchased then
		return
	end
	for name, id in GameConfig.GamePasses do
		if id == passId and id ~= 0 then
			local passes = owned[player]
			if passes then
				passes[name] = true
			end
			if Monetization.onChanged then
				Monetization.onChanged(player)
			end
		end
	end
end)

local function processReceipt(receipt: any): Enum.ProductPurchaseDecision
	local player = Players:GetPlayerByUserId(receipt.PlayerId)
	if not player then
		return Enum.ProductPurchaseDecision.NotProcessedYet
	end
	local profile = DataManager.get(player)
	if not profile then
		return Enum.ProductPurchaseDecision.NotProcessedYet
	end

	local purchaseId = tostring(receipt.PurchaseId)
	if table.find(profile.receipts, purchaseId) then
		return Enum.ProductPurchaseDecision.PurchaseGranted -- already granted on a previous attempt
	end

	local amount = GameConfig.DevProducts.Catalysts[receipt.ProductId]
	if amount == nil then
		warn("[Monetization] unknown product " .. tostring(receipt.ProductId))
		return Enum.ProductPurchaseDecision.NotProcessedYet
	end

	local before = profile.catalysts
	profile.catalysts = math.min(before + amount, Schema.MAX_CATALYSTS)
	local granted = profile.catalysts - before
	table.insert(profile.receipts, purchaseId)
	while #profile.receipts > Schema.MAX_RECEIPTS do
		table.remove(profile.receipts, 1)
	end

	if DataManager.saveAsync(player, false) then
		if Monetization.onChanged then
			Monetization.onChanged(player)
		end
		return Enum.ProductPurchaseDecision.PurchaseGranted
	end

	-- Save failed: roll back so Roblox's retry doesn't double-grant.
	local live = DataManager.get(player)
	if live then
		live.catalysts = math.max(live.catalysts - granted, 0)
		local index = table.find(live.receipts, purchaseId)
		if index then
			table.remove(live.receipts, index)
		end
	end
	return Enum.ProductPurchaseDecision.NotProcessedYet
end

MarketplaceService.ProcessReceipt = processReceipt

return Monetization
