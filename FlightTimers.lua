local _, ns = ...
local mod = DBM:NewMod("FlightTimers", "DBM-FlightTimers")
mod:GetLocalizedStrings() -- also sets the mod name in its strings; nothing here uses them

mod:SetRevision("20231208180000")
mod:SetZone(DBM_DISABLE_ZONE_DETECTION)
mod:RegisterEvents(
	"PLAYER_CONTROL_LOST",
	"PLAYER_CONTROL_GAINED",
	"TAXIMAP_OPENED",
	"GOSSIP_SHOW",
	"GOSSIP_OPTIONS_REFRESHED"
)

mod.state = "IDLE" -- IDLE | WAIT_FOR_START | IN_FLIGHT | LEARNING
mod.flightPath = {}
mod.flightRequestTime = 0
mod.controlLostTime = 0

local timer = mod:NewIntermissionTimer(0, nil, "%s", true, "TimerOption", nil, "136106")
local timerVia = mod:NewIntermissionTimer(0, nil, "Via %s", true, "TimerViaOption", nil, "136106")
timer.startLarge = true
timerVia.startLarge = true

-- Flight times measured and prices seen in game, account-wide: see Data/import-learned.sh for turning times into a data file.
-- DBMFlightTimers_Learned = {
--   routes = {[faction] = {[routeKey] = seconds}}, routeKey is the node IDs of start, stops and destination ("26-28-64")
--   times  = {[faction] = {[fromNodeId] = {[toNodeId] = seconds}}}, without the route: learned before routes were saved,
--            or when the stops of a route couldn't be resolved
--   prices = {[faction] = {[fromNodeId] = {[toNodeId] = copper}}},
--   special = {[faction] = {[gossipKey] = {time = seconds, destination = subzone}}}, flights started from a gossip
--             option (the druid flight from Moonglade), gossipKey is the NPC's creature ID and the option ID ("11800:97066")
--   names  = {[nodeId] = name},
-- }
-- SavedVariables load after this file runs, so only read the global lazily.
---@param kind "routes"|"times"|"prices"|"special"
---@param create boolean?
local function learnedData(kind, create)
	local faction = UnitFactionGroup("player")
	if not faction then return nil end
	if create then
		DBMFlightTimers_Learned = DBMFlightTimers_Learned or {}
		DBMFlightTimers_Learned[kind] = DBMFlightTimers_Learned[kind] or {}
		DBMFlightTimers_Learned.names = DBMFlightTimers_Learned.names or {}
		DBMFlightTimers_Learned[kind][faction] = DBMFlightTimers_Learned[kind][faction] or {}
	end
	return DBMFlightTimers_Learned and DBMFlightTimers_Learned[kind] and DBMFlightTimers_Learned[kind][faction]
end

-- No data file for unknown clients, learned times still work there
local flightCalc = ns.FlightCalc:New(ns.FlightTimes or {}, learnedData, ns.FlightRoutes)

-- Special flights start from a gossip option instead of the taxi map (the druid flight from Moonglade): choosing the
-- option is followed directly by PLAYER_CONTROL_LOST, without TakeTaxiNode. A flight master's "I need a ride" option
-- opens the taxi map instead, and that flight goes through TakeTaxiNode as usual.
local GOSSIP_FLIGHT_WINDOW = 2 -- seconds from choosing the option to takeoff
local TAXI_CHECK_DELAY = 1     -- UnitOnTaxi is still false at PLAYER_CONTROL_LOST, true a second later
local issecretvalue = issecretvalue or function() return false end
local pendingGossip -- {key = "<npcID>:<optionID>", time = GetTime()}
-- The open gossip window, read when it opens: choosing an option clears the client's option list
local gossipNpcID, gossipOptionIDs -- gossipOptionIDs[orderIndex] = gossipOptionID

local function npcID()
	local ok, guid = pcall(UnitGUID, "npc")
	if not ok or type(guid) ~= "string" or issecretvalue(guid) then return nil end
	return guid:match("^%a+%-%d+%-%d+%-%d+%-%d+%-(%d+)%-")
end

function mod:GOSSIP_SHOW()
	gossipNpcID, gossipOptionIDs = npcID(), {}
	for _, option in ipairs(C_GossipInfo.GetOptions() or {}) do
		gossipOptionIDs[option.orderIndex] = option.gossipOptionID
	end
end
mod.GOSSIP_OPTIONS_REFRESHED = mod.GOSSIP_SHOW

local function onGossipOptionSelected(optionID)
	pendingGossip = nil
	local npc = npcID() or gossipNpcID
	DBM:Debug(("Gossip option %s chosen at NPC %s"):format(tostring(optionID), tostring(npc)))
	if npc and optionID then
		pendingGossip = {key = npc .. ":" .. optionID, time = GetTime()}
	end
end

---@return {time: number, destination: string}?
local function specialFlightTime(key)
	local learned = learnedData("special")
	local shipped = ns.SpecialFlights
	return learned and learned[key] or shipped and shipped[key]
end

---Sets up a special flight if a gossip option was chosen just before control was lost
---@return boolean
function mod:PrepareSpecialFlight()
	local pending = pendingGossip
	pendingGossip = nil
	if self.state ~= "IDLE" or not pending or GetTime() - pending.time > GOSSIP_FLIGHT_WINDOW then
		return false
	end
	local known = specialFlightTime(pending.key)
	DBM:Debug(("Special flight from gossip option %s, %s"):format(
		pending.key, known and ("%s %d s"):format(known.destination, known.time) or "time unknown"
	))
	self.special, self.specialConfirmed = pending.key, false
	self.flightRequestTime = pending.time
	self.flightPath = known and {{time = known.time, name = known.destination}} or {}
	self.flightFrom, self.flightTo, self.flightRoute = nil, nil, nil
	local key = pending.key
	C_Timer.After(TAXI_CHECK_DELAY, function()
		if self.state ~= "IN_FLIGHT" or self.special ~= key then return end
		if UnitOnTaxi("player") then
			self.specialConfirmed = true
		else
			DBM:Debug("Not on a taxi after gossip option " .. key .. ", not a flight")
			self:CancelFlight()
		end
	end)
	return true
end

function mod:PLAYER_CONTROL_LOST()
	if self.state ~= "WAIT_FOR_START" and not self:PrepareSpecialFlight() then return end
	local delay = GetTime() - self.flightRequestTime
	if delay > 5 then
		DBM:Debug("PLAYER_CONTROL_LOST " .. delay .. " seconds after TakeTaxiNodes, ignoring")
		self.state = "IDLE"
		return
	end
	self.state = "IN_FLIGHT"
	self.controlLostTime = GetTime()
	self.earlyLandingRequested = nil
	local started = {}
	for i, hop in ipairs(self.flightPath) do
		local isFinal = i == #self.flightPath
		if isFinal then
			hop.timer = timer:Start(hop.time, hop.name)
		else
			hop.timer = timerVia:Start(hop.time, hop.name)
		end
		started[i] = ("%s%s %d s%s"):format(isFinal and "" or "via ", hop.name, hop.time, hop.timer and "" or " (not shown)")
	end
	DBM:Debug("Flight timers: " .. (#started > 0 and table.concat(started, ", ") or "none"))
end

function mod:CancelFlight()
	timer:Stop()
	timerVia:Stop()
	self.state = "IDLE"
	self.special, self.specialConfirmed = nil, nil
end

function mod:OnEarlyLandingRequest()
	if self.earlyLandingRequested then return end
	self.earlyLandingRequested = true
	if self.state ~= "IN_FLIGHT" then return end
	local elapsed = GetTime() - self.controlLostTime
	local newLastHopIndex = #self.flightPath
	local newLastHop
	for i, hop in ipairs(self.flightPath) do
		if elapsed < hop.time then
			newLastHopIndex = i
			newLastHop = hop
			break
		end
	end
	DBM:Debug(("Early landing requested after %d seconds, new final destination is %s, new total flight time %d"):format(
		elapsed,
		newLastHop and newLastHop.name or "nil",
		newLastHop and newLastHop.time or 0
	))
	if newLastHopIndex == #self.flightPath then
		 -- Cancel before final destination doesn't do anything
		 -- But we still want to set the earlyLanding flag above in case we messed up timers
		return
	end
	local lastHopTimer = self.flightPath[#self.flightPath].timer
	if lastHopTimer then
		-- We have to update the actual final destination timer because the viaTimers may be disabled
		lastHopTimer:SetText(newLastHop.name)
		-- Raw DBT objects are a bit weird, SetTimer preserves remaining time
		-- We need to call both to make bar fill state and remaining time correct
		lastHopTimer:SetTimer(newLastHop.time)
		lastHopTimer:SetElapsed(elapsed)
	end
	-- Cancel via timer for the new final destination but not the final stop
	for i = newLastHopIndex, #self.flightPath - 1 do
		if self.flightPath[i].timer then
			self.flightPath[i].timer:Cancel()
		end
	end
end

---@param routeIds number[]? Node IDs of start, stops and destination, nil if the stops are unknown
function mod:LearnFlightTime(from, to, time, routeIds)
	if routeIds then
		local routes = learnedData("routes", true)
		if not routes then return end
		routes[ns.FlightCalc.RouteKey(routeIds)] = time
	else
		local times = learnedData("times", true)
		if not times then return end
		times[from.id] = times[from.id] or {}
		times[from.id][to.id] = time
	end
	DBMFlightTimers_Learned.names[from.id] = from.fullName
	DBMFlightTimers_Learned.names[to.id] = to.fullName
end

-- Learn the price of every destination the taxi map offers, so prices can be gathered without flying every route
function mod:TAXIMAP_OPENED()
	if not TaxiNodeCost then return end
	local map = flightCalc:getFlightMap()
	if not map then return end
	local from
	for _, entry in pairs(map) do
		if entry.isCurrent then
			from = entry
		end
	end
	local prices = from and learnedData("prices", true)
	if not prices then return end
	prices[from.id] = prices[from.id] or {}
	local names = DBMFlightTimers_Learned.names
	for slot, to in pairs(map) do
		local price = to ~= from and not to.isUnreachable and TaxiNodeCost(slot)
		if price and prices[from.id][to.id] ~= price then
			DBM:Debug(("Flight price from %s (id %s) to %s (id %s): %d copper (%s)"):format(
				from.name, from.id, to.name, to.id, price, prices[from.id][to.id] and "was " .. prices[from.id][to.id] or "new"
			))
			prices[from.id][to.id] = price
			names[from.id] = from.fullName
			names[to.id] = to.fullName
		end
	end
end

function mod:LandSpecialFlight(actualTime)
	local lastHop = self.flightPath[#self.flightPath]
	local destination = GetSubZoneText()
	if destination == "" then
		destination = GetZoneText()
	end
	DBM:Debug(("Special flight %s to %s took %.1f seconds (%s predicted)"):format(
		self.special, destination, actualTime, lastHop and lastHop.time or "none"
	))
	if self.specialConfirmed and not self.earlyLandingRequested and actualTime >= 5 then
		local special = learnedData("special", true)
		if special then
			special[self.special] = {time = math.floor(actualTime + 0.5), destination = destination}
		end
	end
end

function mod:PLAYER_CONTROL_GAINED()
	if self.state ~= "IN_FLIGHT" then return end
	local actualTime = GetTime() - self.controlLostTime
	if self.special then
		self:LandSpecialFlight(actualTime)
		self:CancelFlight()
		return
	end
	local lastHop = self.flightPath[#self.flightPath]
	DBM:Debug(("Flight from %s to %s took %.1f seconds (%s predicted)"):format(
		self.flightFrom.name, self.flightTo.name, actualTime, lastHop and lastHop.time or "none"
	))
	-- An early landing ends somewhere else; cancelled flights (summons, battlegrounds) never get here.
	if not self.earlyLandingRequested and actualTime >= 5 then
		self:LearnFlightTime(self.flightFrom, self.flightTo, math.floor(actualTime + 0.5), self.flightRoute)
	end
	self:CancelFlight()
end

local function TakeTaxiNodeHook(slot)
	pendingGossip = nil -- the gossip option opened the taxi map, this is a normal flight
	local flightPath, from, to, routeIds = flightCalc:PathToSlot(slot)
	if flightPath then
		mod.flightRequestTime = GetTime()
		mod.flightPath = flightPath
		mod.flightFrom, mod.flightTo, mod.flightRoute = from, to, routeIds
		mod.state = "WAIT_FOR_START"
	else
		DBM:Debug("Failed to calculate flight path to slot " .. tostring(slot))
	end
end
hooksecurefunc("TakeTaxiNode", TakeTaxiNodeHook)


local function TaxiRequestEarlyLandingHook()
	mod:OnEarlyLandingRequest()
end
hooksecurefunc("TaxiRequestEarlyLanding", TaxiRequestEarlyLandingHook)

if C_GossipInfo then
	if C_GossipInfo.SelectOption then
		hooksecurefunc(C_GossipInfo, "SelectOption", onGossipOptionSelected)
	end
	if C_GossipInfo.SelectOptionByIndex then
		-- The gossip window chooses by position (orderIndex)
		hooksecurefunc(C_GossipInfo, "SelectOptionByIndex", function(index)
			onGossipOptionSelected(gossipOptionIDs and gossipOptionIDs[index])
		end)
	end
end

local function AcceptBattlefieldPortHook(index, acceptFlag)
	if acceptFlag then
		mod:CancelFlight()
	end
end
hooksecurefunc("AcceptBattlefieldPort", AcceptBattlefieldPortHook)

local function ConfirmSummonHook()
	mod:CancelFlight()
end
hooksecurefunc(C_SummonInfo, "ConfirmSummon", ConfirmSummonHook)

local function getAllContinents()
	local r = {}
	for i = 1, 5000 do -- highest number currently: 2225
		local mapInfo = C_Map.GetMapInfo(i)
		if mapInfo and mapInfo.mapType == Enum.UIMapType.Continent then
			r[#r + 1] = i
			DBM:Debug(("Found continent %d: %s"):format(i, mapInfo.name))
		end
	end
	return r
end

local function dumpTaxiNodes()
	local ids = {}
	local nodes = {}
	for _, mapId in ipairs(getAllContinents()) do
		for _, node in ipairs(C_TaxiMap.GetTaxiNodesForMap(mapId)) do
			local entry = {
				id = node.nodeID,
				name = node.name,
				continent = mapId,
				faction = node.faction == Enum.FlightPathFaction.Neutral and "Neutral"
					or node.faction == Enum.FlightPathFaction.Horde and "Horde"
					or node.faction == Enum.FlightPathFaction.Alliance and "Alliance"
			}
			if ids[node.nodeID] and ids[node.nodeID].name ~= entry.name then
				-- All continents are duplicated in Classic for some reason, so only trigger on name conflict
				DBM:Debug(("Duplicate nodeID: %d, used by %s and %s"):format(
					node.nodeID, entry.name, ids[node.nodeID].name
				))
			elseif not ids[node.nodeID] then
				ids[node.nodeID] = entry
				nodes[#nodes + 1] = entry
			end
		end
	end
	table.sort(nodes, function (a, b)
		return a.id < b.id
	end)
	return nodes
end

local function getMetadata()
	return ("-- Release: %s (Season: %d)"):format(
		WOW_PROJECT_ID == WOW_PROJECT_MAINLINE and "Retail"
		or WOW_PROJECT_ID == WOW_PROJECT_CLASSIC and "Classic"
		or WOW_PROJECT_ID == WOW_PROJECT_WRATH_CLASSIC and "Classic-WotLK"
		or WOW_PROJECT_ID == WOW_PROJECT_CAMELOT and "Forever"
		or "Unknown",
		(C_Seasons and C_Seasons.GetActiveSeason() or 0)
	)
end

local function numLength(x)
	return math.floor(math.log10(x)) + 1
end

function mod:DumpFlightPoints()
	local metadata = getMetadata()
	local file =
[[-- This file is auto-generated, DO NOT EDIT BY HAND.
-- Run this in game to re-generate: /run DBM:GetModByName("FlightTimers"):DumpFlightPoints()
-- Do not translate this file, these strings are only used to generate the data files for the AddOn.
-- The AddOn itself gets the localized name from the client.

%s
return {
%s
}
]]
	local lines = {}
	local nodes = dumpTaxiNodes()
	local longestId = numLength(nodes[#nodes].id)
	for _, node in ipairs(nodes) do
		local idLen = numLength(node.id)
		local idPad = (" "):rep(longestId - idLen)
		local factionPad = (" "):rep(#"Alliance" - #node.faction)
		local line = ("\t{id = %d,%s faction = %q,%s name = %q},"):format(
			node.id,
			idPad,
			node.faction,
			factionPad,
			node.name
		)
		lines[#lines + 1] = line
	end
	file = file:format(metadata, table.concat(lines, "\n"))
	DBM:ShowUpdateReminder(nil, nil, "Copy and paste this into the appropriate file\n" .. metadata, file)
end