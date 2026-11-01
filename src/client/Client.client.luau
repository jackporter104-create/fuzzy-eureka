--!strict
--[[
	Client bootstrap — DISPLAY ONLY.

	The client never computes an authoritative value. It:
	  * receives { rp, rate, serverTime } snapshots and extrapolates them every frame, so the
	    counter churns visibly ("ticks every nanosecond") while the server ticks at 1 Hz;
	  * renders ProfileSync views and server Notify events;
	  * shows server-wide announcements in chat;
	  * displays the published drop rates (same MergeRules.getOdds table the server rolls on);
	  * sends Request* intents. The server decides everything.

	The HUD below is a minimal stand-in for the real UI layer.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TextChatService = game:GetService("TextChatService")

-- After game.Loaded the initial ReplicatedStorage snapshot is guaranteed to be present.
if not game:IsLoaded() then
	game.Loaded:Wait()
end

local Shared = ReplicatedStorage.Shared
local BigNumber = require(Shared.BigNumber)
local Formatter = require(Shared.Formatter)
local GameConfig = require(Shared.GameConfig)
local MergeRules = require(Shared.MergeRules)
local NetCodec = require(Shared.NetCodec)
local Types = require(Shared.Types)

type BigNumber = BigNumber.BigNumber
type ClientView = Types.ClientView

local remotesFolder = ReplicatedStorage:WaitForChild("Remotes")
local function remote(name: string): RemoteEvent
	return remotesFolder:WaitForChild(name) :: RemoteEvent
end
local SnapshotRemote = remotesFolder:WaitForChild("Snapshot") :: UnreliableRemoteEvent

local player = Players.LocalPlayer

--------------------------------------------------------------------------------------------------
-- State from the server
--------------------------------------------------------------------------------------------------

local snapRp: BigNumber = BigNumber.ZERO
local snapRate: BigNumber = BigNumber.ZERO
local snapTime = workspace:GetServerTimeNow()
local lastShown: BigNumber = BigNumber.ZERO
local view: ClientView? = nil
local joinTime = workspace:GetServerTimeNow()

-- Extrapolate at most this long without a fresh snapshot (stalled connection shouldn't run away).
local MAX_EXTRAPOLATION = 5

SnapshotRemote.OnClientEvent:Connect(function(payload: any)
	local rp, rate, t = NetCodec.decodeSnapshot(payload)
	if rp and rate and t and t >= snapTime then -- unreliable channel: ignore out-of-order packets
		snapRp, snapRate, snapTime = rp, rate, t
	end
end)

remote("ProfileSync").OnClientEvent:Connect(function(newView: ClientView)
	view = newView
end)

--------------------------------------------------------------------------------------------------
-- Minimal HUD
--------------------------------------------------------------------------------------------------

local gui = Instance.new("ScreenGui")
gui.Name = "LabHUD"
gui.ResetOnSpawn = false

local function label(name: string, y: number, size: number): TextLabel
	local l = Instance.new("TextLabel")
	l.Name = name
	l.BackgroundTransparency = 1
	l.Position = UDim2.new(0, 16, 0, y)
	l.Size = UDim2.new(0, 520, 0, size)
	l.Font = Enum.Font.FredokaOne
	l.TextColor3 = Color3.new(1, 1, 1)
	l.TextStrokeTransparency = 0.4
	l.TextScaled = true
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.RichText = true
	l.Parent = gui
	return l
end

local rpLabel = label("RP", 16, 48)
local rateLabel = label("Rate", 66, 24)
local clockLabel = label("LabClock", 92, 18)
local oddsLabel = label("Odds", 120, 120)
oddsLabel.TextScaled = false
oddsLabel.TextSize = 14
oddsLabel.TextYAlignment = Enum.TextYAlignment.Top
gui.Parent = player:WaitForChild("PlayerGui")

-- Published drop rates (base vs. with a Mutation Catalyst).
local function renderOdds()
	local lines = { "<b>Merge drop rates</b>  (base / with Catalyst)" }
	local base = MergeRules.getOdds(1)
	local boosted = MergeRules.getOdds(GameConfig.Merge.CatalystBoost)
	for i, entry in base do
		table.insert(
			lines,
			string.format(
				'<font color="%s">%s</font>  %s (%s)  /  %s',
				GameConfig.RarityById[entry.rarity].color,
				entry.rarity,
				Formatter.percent(entry.chance),
				Formatter.oneIn(entry.chance),
				Formatter.percent(boosted[i].chance)
			)
		)
	end
	oddsLabel.Text = table.concat(lines, "\n")
end
renderOdds()

RunService.RenderStepped:Connect(function()
	local now = workspace:GetServerTimeNow()
	local elapsed = math.clamp(now - snapTime, 0, MAX_EXTRAPOLATION)
	local shown = BigNumber.add(snapRp, BigNumber.mulNumber(snapRate, elapsed))

	-- Hide tiny backward corrections when a snapshot lands slightly below our extrapolation,
	-- but let real drops (spending) through immediately.
	if BigNumber.lt(shown, lastShown) and not BigNumber.isZero(lastShown) then
		local drop = BigNumber.div(BigNumber.sub(lastShown, shown), lastShown)
		if BigNumber.toNumber(drop) < 0.001 then
			shown = lastShown
		end
	end
	lastShown = shown

	rpLabel.Text = Formatter.format(shown) .. " RP"
	rateLabel.Text = Formatter.format(snapRate) .. " RP/s"
	-- Purely cosmetic "nanosecond tick" counter.
	clockLabel.Text = "Lab clock: " .. Formatter.format(BigNumber.fromNumber((now - joinTime) * 1e9)) .. " ticks"
end)

--------------------------------------------------------------------------------------------------
-- Announcements & notifications
--------------------------------------------------------------------------------------------------

local function escape(s: string): string
	return (string.gsub(s, "[&<>]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" }))
end

remote("Announcement").OnClientEvent:Connect(function(a: Types.Announcement)
	local def = GameConfig.RarityById[a.rarity]
	if not def then
		return
	end
	local text = string.format(
		'%s<b>%s</b> just merged a <font color="%s"><b>%s %s</b></font> (%s)!',
		if a.crossServer then "[GLOBAL] " else "",
		escape(a.playerName),
		def.color,
		string.upper(a.rarity),
		string.upper(escape(a.mutantName)),
		"1 in " .. Formatter.commas(a.oneIn)
	)
	local channels = TextChatService:FindFirstChild("TextChannels")
	local system = channels and channels:FindFirstChild("RBXSystem")
	if system and system:IsA("TextChannel") then
		system:DisplaySystemMessage(text)
	end
end)

remote("Notify").OnClientEvent:Connect(function(kind: string, data: any)
	if kind == "OfflineEarnings" and type(data) == "table" then
		local earned = BigNumber.deserialize(data.rp)
		if earned then
			print(string.format("Welcome back! Your lab made %s RP while you were away.", Formatter.format(earned)))
		end
	else
		print("[Lab]", kind, data)
	end
end)

--------------------------------------------------------------------------------------------------
-- Intent API for the UI layer (buttons call these; the server validates everything)
--------------------------------------------------------------------------------------------------

local LabRequests = {
	hatch = function(eggId: string)
		remote("RequestHatch"):FireServer(eggId)
	end,
	merge = function(idA: string, idB: string, useCatalyst: boolean?)
		remote("RequestMerge"):FireServer(idA, idB, useCatalyst == true)
	end,
	evolve = function()
		remote("RequestPrestige"):FireServer()
	end,
	buyStatue = function(species: string)
		remote("RequestBuyStatue"):FireServer(species)
	end,
	setSetting = function(key: string, value: boolean)
		remote("RequestSettings"):FireServer(key, value)
	end,
	trade = function(action: string, arg: any)
		remote("RequestTrade"):FireServer(action, arg)
	end,
	getView = function(): ClientView?
		return view
	end,
}

-- Expose to sibling UI LocalScripts without globals.
local api = Instance.new("BindableFunction")
api.Name = "LabRequests"
api.OnInvoke = function(method: string, ...: any): any
	local fn = (LabRequests :: any)[method]
	if type(fn) == "function" then
		return fn(...)
	end
	return nil
end
api.Parent = script
