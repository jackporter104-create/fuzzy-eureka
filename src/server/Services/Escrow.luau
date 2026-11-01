--!strict
--[[
	Escrow
	======
	Marks mutants as committed to a trade / co-op session. A locked mutant cannot be merged,
	auto-merged, re-offered in another session, or wiped by Evolution. This is what prevents the
	classic duplication exploit of "offer it in a trade, then merge it before the trade executes".
]]

local Escrow = {}

-- locks[player][mutantId] = owning session id
local locks: { [Player]: { [string]: string } } = {}

function Escrow.lock(player: Player, mutantId: string, sessionId: string): boolean
	local playerLocks = locks[player]
	if not playerLocks then
		playerLocks = {}
		locks[player] = playerLocks
	end
	local current = playerLocks[mutantId]
	if current ~= nil and current ~= sessionId then
		return false
	end
	playerLocks[mutantId] = sessionId
	return true
end

function Escrow.owner(player: Player, mutantId: string): string?
	local playerLocks = locks[player]
	return if playerLocks then playerLocks[mutantId] else nil
end

function Escrow.isLocked(player: Player, mutantId: string): boolean
	return Escrow.owner(player, mutantId) ~= nil
end

function Escrow.hasAny(player: Player): boolean
	local playerLocks = locks[player]
	return playerLocks ~= nil and next(playerLocks) ~= nil
end

-- Releases every lock held by `sessionId` for this player.
function Escrow.releaseSession(player: Player, sessionId: string)
	local playerLocks = locks[player]
	if not playerLocks then
		return
	end
	for id, owner in playerLocks do
		if owner == sessionId then
			playerLocks[id] = nil
		end
	end
end

function Escrow.forget(player: Player)
	locks[player] = nil
end

return Escrow
