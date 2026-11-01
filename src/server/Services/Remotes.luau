--!strict
--[[
	Remotes
	=======
	Creates every network endpoint from the server, so the client can't introduce new ones and
	there is exactly one list to audit.

	Naming convention:
	  Request*  client -> server. Treated as untrusted *intent* only ("I'd like to merge A and B").
	  others    server -> client. The server never listens on these.

	Snapshot is an UnreliableRemoteEvent: each snapshot fully supersedes the previous one, so a
	dropped or reordered packet is harmless. Unreliable delivery skips the ordering queue and
	saves bandwidth.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local folder = Instance.new("Folder")
folder.Name = "Remotes"

local function event(name: string): RemoteEvent
	local remote = Instance.new("RemoteEvent")
	remote.Name = name
	remote.Parent = folder
	return remote
end

local function unreliable(name: string): UnreliableRemoteEvent
	local remote = Instance.new("UnreliableRemoteEvent")
	remote.Name = name
	remote.Parent = folder
	return remote
end

local Remotes = {
	-- client -> server
	RequestHatch = event("RequestHatch"), -- (eggId: string)
	RequestMerge = event("RequestMerge"), -- (mutantIdA: string, mutantIdB: string, useCatalyst: boolean?)
	RequestPrestige = event("RequestPrestige"), -- ()
	RequestBuyStatue = event("RequestBuyStatue"), -- (species: string)
	RequestSettings = event("RequestSettings"), -- (key: string, value: boolean)
	RequestTrade = event("RequestTrade"), -- (action: string, arg: any)

	-- server -> client
	Snapshot = unreliable("Snapshot"), -- (buffer) see NetCodec
	ProfileSync = event("ProfileSync"), -- (ClientView)
	Announcement = event("Announcement"), -- (Announcement)
	Notify = event("Notify"), -- (kind: string, data: any)
	TradeUpdate = event("TradeUpdate"), -- (payload)
}

folder.Parent = ReplicatedStorage

return Remotes
