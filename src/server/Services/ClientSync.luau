--!strict
--[[
	ClientSync — the replication layer
	==================================
	Two channels, matched to how the data changes:

	1. Snapshot (UnreliableRemoteEvent, 1 Hz, 40-byte buffer)
	   { rp, ratePerSecond, serverTime }. The client extrapolates
	       shown = rp + rate * (GetServerTimeNow() - serverTime)
	   every frame, so the counter visibly spins at 60–240 FPS while the server only does 1 Hz of
	   authoritative maths. The server never sends a number per "nanosecond tick"; it sends the
	   *function* (value + slope) and the client evaluates it.

	2. ProfileSync (RemoteEvent, on change, coalesced to at most once per frame)
	   The lab contents (mutants, costs, multipliers) with income PRE-COMPUTED by the server.
	   Many changes in one frame (e.g. auto-merge + hatch) produce one packet.

	All BigNumbers travel as { m, e } doubles — exact, compact, and decodable without parsing.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local BigNumber = require(ReplicatedStorage.Shared.BigNumber)
local Economy = require(ReplicatedStorage.Shared.Economy)
local GameConfig = require(ReplicatedStorage.Shared.GameConfig)
local MergeRules = require(ReplicatedStorage.Shared.MergeRules)
local NetCodec = require(ReplicatedStorage.Shared.NetCodec)
local Types = require(ReplicatedStorage.Shared.Types)
local DataManager = require(script.Parent.DataManager)
local Monetization = require(script.Parent.Monetization)
local Remotes = require(script.Parent.Remotes)

type BigNumber = BigNumber.BigNumber
type Profile = Types.Profile

local ClientSync = {}

local dirty: { [Player]: boolean } = {}

function ClientSync.markDirty(player: Player)
	dirty[player] = true
end

function ClientSync.forget(player: Player)
	dirty[player] = nil
end

function ClientSync.notify(player: Player, kind: string, data: any?)
	Remotes.Notify:FireClient(player, kind, data)
end

function ClientSync.sendSnapshot(player: Player, rp: BigNumber, rate: BigNumber)
	Remotes.Snapshot:FireClient(player, NetCodec.encodeSnapshot(rp, rate, workspace:GetServerTimeNow()))
end

function ClientSync.buildView(player: Player, profile: Profile): Types.ClientView
	local globalMult = Economy.globalMultiplier(profile)
	local mutants: { Types.ClientMutant } = {}
	for _, m in profile.mutants do
		table.insert(mutants, {
			id = m.id,
			genes = { m.genes[1], m.genes[2] },
			name = MergeRules.displayName(m.genes),
			tier = m.tier,
			rarity = m.rarity,
			income = BigNumber.serialize(Economy.mutantIncome(profile, m, globalMult)),
		})
	end
	table.sort(mutants, function(a, b)
		if a.tier ~= b.tier then
			return a.tier > b.tier
		end
		return a.id < b.id
	end)

	local eggCosts: { [string]: { m: number, e: number } } = {}
	for eggId in GameConfig.Eggs do
		local cost = Economy.eggCost(eggId, profile.eggsBought)
		if cost then
			eggCosts[eggId] = BigNumber.serialize(cost)
		end
	end
	local statueCosts: { [string]: { m: number, e: number } } = {}
	for species in GameConfig.Species do
		statueCosts[species] = BigNumber.serialize(Economy.statueCost(species, profile.statues[species] or 0))
	end

	return {
		mutants = mutants,
		incubator = table.clone(profile.incubator),
		capacity = Monetization.capacity(player),
		catalysts = profile.catalysts,
		investors = BigNumber.serialize(profile.investors),
		evolution = profile.evolution,
		evolutionMultiplier = BigNumber.serialize(Economy.evolutionMultiplier(profile.evolution)),
		investorGain = BigNumber.serialize(Economy.investorGain(profile.runRp)),
		statues = table.clone(profile.statues),
		eggCosts = eggCosts,
		statueCosts = statueCosts,
		settings = table.clone(profile.settings),
		passes = Monetization.passes(player),
	}
end

RunService.Heartbeat:Connect(function()
	if next(dirty) == nil then
		return
	end
	for player in dirty do
		dirty[player] = nil
		local profile = DataManager.get(player)
		if profile and player.Parent == Players then
			Remotes.ProfileSync:FireClient(player, ClientSync.buildView(player, profile))
		end
	end
end)

return ClientSync
