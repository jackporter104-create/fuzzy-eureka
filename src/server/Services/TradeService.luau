--!strict
--[[
	TradeService — trading & co-op merge framework
	===============================================
	Both features share one session state machine:

	    Invite ──Accept──▶ Negotiating ──both Ready──▶ Countdown (3 s) ──▶ Execute
	                         ▲   │ any offer change resets both Ready flags and cancels countdown
	                         └───┘
	    Cancel / leave / timeout at any point ──▶ Ended (escrow released)

	Kinds:
	  "Trade" — each side offers 0..MAX_OFFER mutants; on execute they swap owners.
	  "Coop"  — each side offers exactly 1 mutant of the same tier. One shared roll at
	            CoopBoost odds; BOTH players receive a child (A gets A×B, B gets B×A). Two in,
	            two out, so co-op never creates mutants from nothing.

	Anti-dupe / anti-scam:
	  * Offered mutants are locked in Escrow. Merge, auto-merge, Evolution and other sessions
	    can't touch them.
	  * Changing an offer clears both Ready flags (stops bait-and-switch), and the countdown only
	    executes if the session `version` is unchanged.
	  * Execute re-validates ownership, escrow ownership and slot capacity with NO yields between
	    validation and commit. Both profiles are then saved immediately to shrink the crash window.

	Client protocol: RequestTrade(action, arg)
	  "InviteTrade" | "InviteCoop"  arg = target UserId
	  "Accept" | "Decline"          arg = inviter UserId
	  "SetOffer"                    arg = { mutantId }
	  "Ready"                       arg = boolean
	  "Cancel"                      arg = nil
]]

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Economy = require(ReplicatedStorage.Shared.Economy)
local GameConfig = require(ReplicatedStorage.Shared.GameConfig)
local MergeRules = require(ReplicatedStorage.Shared.MergeRules)
local Schema = require(ReplicatedStorage.Shared.Schema)
local Types = require(ReplicatedStorage.Shared.Types)
local Announcements = require(script.Parent.Announcements)
local ClientSync = require(script.Parent.ClientSync)
local DataManager = require(script.Parent.DataManager)
local Escrow = require(script.Parent.Escrow)
local Guard = require(script.Parent.Guard)
local MergeService = require(script.Parent.MergeService)
local Monetization = require(script.Parent.Monetization)
local Remotes = require(script.Parent.Remotes)

type Mutant = Types.Mutant
type RarityId = Types.RarityId
type Kind = "Trade" | "Coop"

type Session = {
	id: string,
	kind: Kind,
	a: Player,
	b: Player,
	offers: { [Player]: { string } },
	ready: { [Player]: boolean },
	countingDown: boolean,
	version: number,
	ended: boolean,
}

type Invite = { kind: Kind, expires: number }

local MAX_OFFER = 8
local INVITE_TTL_SECONDS = 30
local COUNTDOWN_SECONDS = 3

local TradeService = {}

local sessionOf: { [Player]: Session } = {}
-- invites[target][inviter]
local invites: { [Player]: { [Player]: Invite } } = {}
local rng = Random.new()

local function other(session: Session, player: Player): Player
	return if session.a == player then session.b else session.a
end

local function publish(session: Session)
	for _, player in { session.a, session.b } do
		local partner = other(session, player)
		Remotes.TradeUpdate:FireClient(player, {
			type = "State",
			id = session.id,
			kind = session.kind,
			partner = partner.UserId,
			yourOffer = session.offers[player],
			theirOffer = session.offers[partner],
			youReady = session.ready[player] == true,
			theyReady = session.ready[partner] == true,
			countingDown = session.countingDown,
			version = session.version,
		})
	end
end

local function endSession(session: Session, reason: string)
	if session.ended then
		return
	end
	session.ended = true
	for _, player in { session.a, session.b } do
		Escrow.releaseSession(player, session.id)
		if sessionOf[player] == session then
			sessionOf[player] = nil
		end
		if player.Parent == Players then
			Remotes.TradeUpdate:FireClient(player, { type = "Ended", id = session.id, reason = reason })
		end
	end
end

local function resetReady(session: Session)
	session.ready[session.a] = false
	session.ready[session.b] = false
	session.countingDown = false
	session.version += 1
end

--------------------------------------------------------------------------------------------------
-- Execution (NON-YIELDING from validation through commit)
--------------------------------------------------------------------------------------------------

local function validateSide(session: Session, player: Player): { Mutant }?
	local profile = DataManager.get(player)
	if not profile then
		return nil
	end
	local list: { Mutant } = {}
	for _, id in session.offers[player] do
		local m = profile.mutants[id]
		if m == nil or Escrow.owner(player, id) ~= session.id then
			return nil
		end
		table.insert(list, m)
	end
	return list
end

local function executeTrade(session: Session, giveA: { Mutant }, giveB: { Mutant }): string?
	local a, b = session.a, session.b
	local pa, pb = DataManager.get(a), DataManager.get(b)
	if not pa or not pb then
		return "PlayerLeft"
	end
	if Economy.occupiedSlots(pa) - #giveA + #giveB > Monetization.capacity(a) then
		return "LabFull"
	end
	if Economy.occupiedSlots(pb) - #giveB + #giveA > Monetization.capacity(b) then
		return "LabFull"
	end
	for _, m in giveA do
		pa.mutants[m.id] = nil
		pb.mutants[m.id] = m
	end
	for _, m in giveB do
		pb.mutants[m.id] = nil
		pa.mutants[m.id] = m
	end
	return nil
end

local function executeCoop(session: Session, giveA: { Mutant }, giveB: { Mutant }): string?
	local pa, pb = DataManager.get(session.a), DataManager.get(session.b)
	if not pa or not pb then
		return "PlayerLeft"
	end
	if #giveA ~= 1 or #giveB ~= 1 then
		return "NeedOneEach"
	end
	local ma, mb = giveA[1], giveB[1]
	local ok, reason = MergeRules.canMerge(ma, mb)
	if not ok then
		return reason
	end
	local boost = GameConfig.Merge.CoopBoost
	local rolled: RarityId = MergeRules.rollRarity(MergeRules.getOdds(boost), rng:NextNumber())
	local now = os.time()
	local childA = MergeRules.buildChild(ma, mb, rolled, MergeService.newMutantId(), now)
	local childB = MergeRules.buildChild(mb, ma, rolled, MergeService.newMutantId(), now)

	pa.mutants[ma.id] = nil
	pa.mutants[childA.id] = childA
	pb.mutants[mb.id] = nil
	pb.mutants[childB.id] = childB
	pa.stats.merges += 1
	pb.stats.merges += 1
	MergeService.recordBest(pa, childA.rarity)
	MergeService.recordBest(pb, childB.rarity)

	Announcements.broadcastMerge(
		session.a.DisplayName .. " & " .. session.b.DisplayName,
		session.a.UserId,
		childA,
		rolled,
		MergeRules.chanceOf(rolled, boost)
	)
	return nil
end

local function execute(session: Session)
	if session.ended then
		return
	end
	local giveA = validateSide(session, session.a)
	local giveB = validateSide(session, session.b)
	if not giveA or not giveB then
		endSession(session, "Invalid")
		return
	end
	local failure = if session.kind == "Trade" then executeTrade(session, giveA, giveB) else executeCoop(session, giveA, giveB)
	if failure then
		resetReady(session)
		publish(session)
		ClientSync.notify(session.a, "TradeFailed", failure)
		ClientSync.notify(session.b, "TradeFailed", failure)
		return
	end

	local a, b = session.a, session.b
	endSession(session, "Completed")
	ClientSync.markDirty(a)
	ClientSync.markDirty(b)
	task.spawn(DataManager.saveAsync, a, false)
	task.spawn(DataManager.saveAsync, b, false)
end

--------------------------------------------------------------------------------------------------
-- Actions
--------------------------------------------------------------------------------------------------

local function invite(player: Player, kind: Kind, targetId: any)
	if type(targetId) ~= "number" then
		Guard.strike(player, "trade:args")
		return
	end
	local target = Players:GetPlayerByUserId(targetId)
	if not target or target == player or DataManager.get(target) == nil then
		ClientSync.notify(player, "TradeFailed", "TargetUnavailable")
		return
	end
	if sessionOf[player] or sessionOf[target] then
		ClientSync.notify(player, "TradeFailed", "Busy")
		return
	end
	local inbox = invites[target]
	if not inbox then
		inbox = {}
		invites[target] = inbox
	end
	inbox[player] = { kind = kind, expires = os.clock() + INVITE_TTL_SECONDS }
	Remotes.TradeUpdate:FireClient(target, { type = "Invite", kind = kind, from = player.UserId, name = player.DisplayName })
end

local function accept(player: Player, inviterId: any)
	if type(inviterId) ~= "number" then
		Guard.strike(player, "trade:args")
		return
	end
	local inviter = Players:GetPlayerByUserId(inviterId)
	local inbox = invites[player]
	local pending = if inbox and inviter then inbox[inviter] else nil
	if not inviter or not pending or pending.expires < os.clock() then
		ClientSync.notify(player, "TradeFailed", "InviteExpired")
		return
	end
	if inbox then
		inbox[inviter] = nil
	end
	if sessionOf[player] or sessionOf[inviter] or DataManager.get(inviter) == nil then
		ClientSync.notify(player, "TradeFailed", "Busy")
		return
	end
	local session: Session = {
		id = HttpService:GenerateGUID(false),
		kind = pending.kind,
		a = inviter,
		b = player,
		offers = { [inviter] = {}, [player] = {} },
		ready = { [inviter] = false, [player] = false },
		countingDown = false,
		version = 0,
		ended = false,
	}
	sessionOf[inviter] = session
	sessionOf[player] = session
	publish(session)
end

local function setOffer(player: Player, ids: any)
	local session = sessionOf[player]
	if not session then
		return
	end
	if type(ids) ~= "table" or #ids > MAX_OFFER then
		Guard.strike(player, "trade:offer")
		return
	end
	local profile = DataManager.get(player)
	if not profile then
		return
	end
	local maxCount = if session.kind == "Coop" then 1 else MAX_OFFER
	local seen: { [string]: boolean } = {}
	local clean: { string } = {}
	for i, id in ids do
		-- Must be a proper array of valid, unique, owned, un-escrowed ids.
		if type(i) ~= "number" or not Schema.isValidId(id) or seen[id] then
			Guard.strike(player, "trade:offer")
			return
		end
		seen[id] = true
		local owner = Escrow.owner(player, id)
		if profile.mutants[id] == nil or (owner ~= nil and owner ~= session.id) then
			ClientSync.notify(player, "TradeFailed", "NotOwned")
			return
		end
		table.insert(clean, id)
	end
	if #clean > maxCount then
		ClientSync.notify(player, "TradeFailed", "TooMany")
		return
	end

	Escrow.releaseSession(player, session.id)
	for _, id in clean do
		Escrow.lock(player, id, session.id)
	end
	session.offers[player] = clean
	resetReady(session)
	publish(session)
end

local function setReady(player: Player, value: any)
	local session = sessionOf[player]
	if not session then
		return
	end
	if type(value) ~= "boolean" then
		Guard.strike(player, "trade:args")
		return
	end
	session.ready[player] = value
	if not value then
		session.countingDown = false
		session.version += 1
	elseif session.ready[session.a] and session.ready[session.b] and not session.countingDown then
		session.countingDown = true
		local version = session.version
		task.delay(COUNTDOWN_SECONDS, function()
			if not session.ended and session.countingDown and session.version == version then
				execute(session)
			end
		end)
	end
	publish(session)
end

function TradeService.onRequest(player: Player, action: any, arg: any)
	if action == "InviteTrade" then
		invite(player, "Trade", arg)
	elseif action == "InviteCoop" then
		invite(player, "Coop", arg)
	elseif action == "Accept" then
		accept(player, arg)
	elseif action == "Decline" then
		local inviter = if type(arg) == "number" then Players:GetPlayerByUserId(arg) else nil
		local inbox = invites[player]
		if inbox and inviter then
			inbox[inviter] = nil
		end
	elseif action == "SetOffer" then
		setOffer(player, arg)
	elseif action == "Ready" then
		setReady(player, arg)
	elseif action == "Cancel" then
		local session = sessionOf[player]
		if session then
			endSession(session, "Cancelled")
		end
	else
		Guard.strike(player, "trade:action")
	end
end

function TradeService.onPlayerRemoving(player: Player)
	local session = sessionOf[player]
	if session then
		endSession(session, "PlayerLeft")
	end
	invites[player] = nil
	for _, inbox in invites do
		inbox[player] = nil
	end
	Escrow.forget(player)
end

return TradeService
