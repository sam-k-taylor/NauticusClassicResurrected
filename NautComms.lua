
-- declare colour codes for console messages
local RED     = "|cffff0000"
local GREEN   = "|cff00ff00"
local YELLOW  = "|cffffff00"
local WHITE   = "|cffffffff"
local GREY    = "|cffbababa"

local DATA_VERSION = 4 -- route calibration versioning
local CMD_VERSION = "VER"
local CMD_KNOWN = "KWN4"

local NauticusClassic = NauticusClassic
local L = LibStub("AceLocale-3.0"):GetLocale("NauticusClassic")

-- Forever marks some CHAT_MSG_* arguments as "secret" values (confirmed live:
-- CHAT_MSG_CHANNEL text/sender), and any addon-side string op on one throws
-- ("attempt to perform string conversion on a secret string value"). They
-- can't be read at all, so the only option is to skip them. issecretvalue is
-- in both clients' API dumps, but nil-guarded anyway; on Era nothing is ever
-- secret here, so this is a no-op there.
local function isSecret(v)
	return issecretvalue ~= nil and issecretvalue(v)
end

-- /nautwide diagnostics; declared up here so the request/send path above the
-- WIDE section can count into it too
local wideStats = {
	updateChannel = 0, doRequestWide = 0, sendMsgWide = 0, sendMsgBlocked = 0,
	enqueued = 0, expired = 0, skipDungeon = 0, skipThrottle = 0,
	sent = 0, sendFail = 0, skipCooldown = 0, skipSlot = 0,
	rxSlot = 0, rxBaseSecret = 0, rxOurChannel = 0, rxSecret = 0, rxBadTag = 0, rxSelf = 0, rxThrottled = 0, rxOk = 0,
}

local requests = {
	["ALL"] = nil,
	["RAID"] = nil,
	["GUILD"] = nil,
	["YELL"] = nil,
	["WIDE"] = nil
}
local requestLists = {
	["ALL"] = {},
	["RAID"] = {},
	["GUILD"] = {},
	["YELL"] = {},
	["WIDE"] = {}
}
local requestVersions = {
	["ALL"] = false,
	["RAID"] = false,
	["GUILD"] = false,
	["YELL"] = false,
	["WIDE"] = false
}

-- distribution -> transit -> GetTime() we last queued a response. Pre-recency
-- clients still rank hop count above age, so one can keep answering our newer
-- data with its older-but-fewer-hops copy, and we'd answer back, forever; this
-- caps that exchange to once per cooldown per transport.
local respondTimes = {}
local RESPOND_COOLDOWN = 120 -- seconds

function NauticusClassic:CancelRequest(distribution)
	if requests[distribution] then
		self:CancelTimer(requests[distribution], true)
		requests[distribution] = nil
	end
end

function NauticusClassic:DoRequest(wait, distribution)
	self:CancelRequest(distribution)

	if wait and wait > 0 then
		requests[distribution] = self:ScheduleTimer("DoRequest", wait, 0, distribution)
		return
	end
	if distribution == "WIDE" then
		wideStats.doRequestWide = wideStats.doRequestWide + 1
		wideStats.lastWideReq = format("list=%s ver=%s", tostring(next(requestLists.WIDE) ~= nil), tostring(requestVersions.WIDE))
	end

	if next(requestLists[distribution]) then
		self:BroadcastTransportData(distribution)

		if requestVersions[distribution] or next(requestLists[distribution]) then
			self:DoRequest(2.5, distribution)
			return
		end
	end

	if requestVersions[distribution] then
		requestVersions[distribution] = false
		local version = self.versionNum
		if self.version then version = version.." "..self.version; end
		self:SendMessage(CMD_VERSION.." "..version, distribution)
	end
end

local function GetLag()
	local _,_,lag = GetNetStats()
	return lag / 1000.0
end

-- printable-only alphabet: safe to send as literal chat text (WIDE distribution).
-- excludes: space, comma, colon, s, S, %, tab (\009) — same reserved set as below
local SAFE_MAP =
	"0123456789ABCDEFGHIJKLMNOPQRTUVWXYZabcdefghijklmnopqrtuvwxyz!\"#$&'()*+-./;<=>?@[\\]^_`{}~"

-- adds non-printable control bytes: fine over SendAddonMessage (raw byte transport),
-- unsafe over literal SendChatMessage text. excludes: nul (\000), line feed (\010), bar (\124), >\127
local FULL_MAP = SAFE_MAP..
	"\001\002\003\004\005\006\007\008\011\012"..
	"\014\015\016\017\018\019\020\021\022\023\024\025\026\027\028\029\030\031\127"

-- longest legit field is a hash (< 2^32, 5 digits in base 88); since is ~6
local MAX_FIELD_LEN = 8

local function buildCodec(map)
	local _base = strlen(map)
	local digits = {}
	local chrmap = {}

	for i = 1, _base do
		local c = strbyte(map, i)
		chrmap[c] = i-1
		digits[i-1] = strchar(c)
	end

	local function crunch(num)
		if 0 > num then error("negative number"); end -- shouldn't happen, but just in case
		local s = ""
		local remain
		repeat
			remain = num % _base -- faster than fmod
			s = s..digits[remain]
			num = (num-remain) / _base -- faster than floor
		until 0 == num
		return s
	end

	local function uncrunch(s)
		-- every field arrives from another player, possibly hand-typed; a long
		-- enough run of digits overflows to inf, which then gets saved to
		-- SavedVariables and NaNs every schedule calculation from then on
		if type(s) ~= "string" or strlen(s) > MAX_FIELD_LEN then return end
		local num = 0
		local base = 1
		local c
		for i = 1, strlen(s) do
			c = chrmap[strbyte(s, i)]
			if not c then
				NauticusClassic:DebugMessage("FECK: "..s.." ; i: "..i.." ; strbyte: "..strbyte(s, i))
				return
			end
			num = num + c * base
			base = base * _base -- faster than power (^)
		end
		return num
	end

	return crunch, uncrunch
end

local crunch, uncrunch = buildCodec(FULL_MAP)
local crunchSafe, uncrunchSafe = buildCodec(SAFE_MAP)

-- by Mikk; from http://www.wowwiki.com/StringHash
local function StringHash(text)
	local counter = 1
	local len = strlen(text)
	for i = 1, len, 3 do
		counter = (counter * 8161) % 4294967279 +
		 (strbyte(text, i) * 16776193) +
		((strbyte(text, i+1) or (len-i+256)) * 8372226) +
		((strbyte(text, i+2) or (len-i+256)) * 3932164)
	end
	return counter % 4294967291
end

function NauticusClassic:BroadcastTransportData(distribution)
	local enc = (distribution == "WIDE") and crunchSafe or crunch
	local since, boots, swaps
	local lag = GetLag()
	local trans_str = ""

	for transit in pairs(requestLists[distribution]) do
		since, boots, swaps = self:GetKnownCycle(transit)
		trans_str = trans_str..enc(transit)

		if since ~= nil then
			trans_str = trans_str..":"..enc(math.floor((since+lag)*1000.0+.5))

			if swaps ~= 1 then
				trans_str = trans_str..":"..enc(swaps)
			end

			if boots ~= 0 then
				if swaps == 1 then
					trans_str = trans_str..":"
				end

				trans_str = trans_str..":"..enc(boots)
			end
		end

		trans_str = trans_str..","
		requestLists[distribution][transit] = nil
		if 229 < strlen(trans_str) then break; end
	end

	if trans_str ~= "" then
		trans_str = strsub(trans_str, 1, -2) -- remove the last comma
		self:SendMessage(CMD_KNOWN.." "..DATA_VERSION.." "..trans_str.." "..enc(StringHash(trans_str)), distribution)
		self:DebugMessage("tell our transports ; length: "..strlen(trans_str))
	else
		self:DebugMessage("nothing to tell")
	end
end

--[===[@debug@
function NauticusClassic:RequestAllTransports()
	local trans_str = ""
	for transit in ipairs(self.transports) do
		trans_str = trans_str..crunch(transit)..","
		requestList[transit] = nil
	end
	trans_str = strsub(trans_str, 1, -2) -- remove the last comma
	self:SendMessage(CMD_KNOWN.." "..crunch(DATA_VERSION).." "..trans_str.." "..crunch(StringHash(trans_str)))
end
--@end-debug@]===]

function NauticusClassic:RequestTransport(t, distribution)
	requestLists[distribution][t] = true
end

function NauticusClassic:SendMessage(msg, distribution)
	if distribution == "WIDE" then
		wideStats.sendMsgWide = wideStats.sendMsgWide + 1
		if self.comm_disable or self:InDungeon() then wideStats.sendMsgBlocked = wideStats.sendMsgBlocked + 1 end
	end
	if not self.comm_disable and not self:InDungeon() then
		self:DebugMessage("sending msg dist: "..distribution.." ; length: "..strlen(msg))
		if distribution == "ALL" then
			if IsInRaid() then
				self:SendCommMessage(self.DEFAULT_PREFIX, msg, "RAID")
			elseif IsInGroup() then
				self:SendCommMessage(self.DEFAULT_PREFIX, msg, "PARTY")
			end
			if IsInGuild() then
				self:SendCommMessage(self.DEFAULT_PREFIX, msg, "GUILD")
			end
			self:SendCommMessage(self.DEFAULT_PREFIX, msg, "YELL")
		elseif distribution == "WIDE" then
			self:EnqueueWideMessage(msg)
		else
			self:SendCommMessage(self.DEFAULT_PREFIX, msg, distribution)
		end
	end
end

-- extract key/value from message
local function GetArgs(message, separator)
	local args = { strsplit(separator, message) }
	for t = 1, #(args), 1 do
		if args[t] == "" then
			args[t] = nil
		end
	end
	return args
end

-- shared dispatch for a decoded protocol message, regardless of transport
-- (AceComm addon message vs. literal WIDE chat text)
local function ProcessMessage(msg, distribution, sender)
	if 254 <= strlen(msg) then return; end -- message too big, probably corrupted

	local args = GetArgs(msg, " ")

	-- anyone can type these, so a missing/garbled field is dropped here rather
	-- than reaching a handler that assumes it's there
	if args[1] == CMD_VERSION then -- version, num
		local clientversion = tonumber(args[2])
		if not clientversion then return end
		NauticusClassic:ReceiveMessage_version(clientversion, distribution, sender)
	elseif args[1] == CMD_KNOWN then -- known, { transports }
		if type(args[3]) ~= "string" then return end
		NauticusClassic:ReceiveMessage_known(tonumber(args[2]), args[3], args[4], distribution, sender)
	end
end

function NauticusClassic:OnCommReceived(prefix, msg, distribution, sender)
	if sender ~= UnitName("player") and strlower(prefix) == strlower(self.DEFAULT_PREFIX) and
		(distribution == "PARTY" or distribution == "RAID" or distribution == "GUILD" or distribution == "YELL") then
		if distribution == "PARTY" then
			distribution = "RAID"
		end
		self:DebugMessage("received sender: "..sender.." ; dist: "..distribution.." ; length: "..strlen(msg))
		ProcessMessage(msg, distribution, sender)
	end
end

---------------------------------------------------------------------------
-- WIDE distribution: realm-wide reach over a hidden custom chat channel.
--
-- SendAddonMessage over "CHANNEL" distribution is rejected by the Classic
-- client (confirmed: returns didSend=false for both custom and built-in
-- channels). So instead of an addon message, WIDE messages are sent as
-- literal chat text (SendChatMessage) on a hidden custom channel, tagged
-- with WIDE_TAG to identify them and suppressed from the chat UI.
--
-- Classic also requires a real hardware event (mouse click / key press) to
-- send a chat message — sends are queued and only flushed from those event
-- handlers, never sent immediately from a timer or slash command.
---------------------------------------------------------------------------

-- no password: a prior test build joined "NauticusSync118" with no password, and a
-- channel's password is fixed at creation, so later joins supplying one against that
-- already-existing unpassworded channel could silently misbehave. Renamed to a fresh
-- name to avoid inheriting that contaminated state.
local WIDE_CHANNEL_BASE = "NauticusSync119" -- do not change; must match across all clients to interoperate
local WIDE_CHANNEL_PW = nil
local WIDE_TAG = "NST1 " -- identifies our messages on the shared channel; also versions the wire format

local wideChannelName = WIDE_CHANNEL_BASE
local wideChannelId
local wideQueue = {} -- FIFO of { text, enqueueTime }
local WIDE_QUEUE_MAX_AGE = 30 -- seconds; drop stale queued sends rather than trickle out outdated data

local widePlayerThrottle = {}
local wideShadowbanned = {}
local WIDE_SHADOWBAN_THRESHOLD = 200 -- messages from one sender before we stop listening to them
local WIDE_THROTTLE_RESET_INTERVAL = 600 -- seconds

-- name -> GetTime() last heard on WIDE; session-only by design (resets on reload/login).
-- Only counts users whose addon actually sent something, so it undercounts quiet clients.
local wideSeenUsers = {}
local WIDE_RECENT_WINDOW = 600 -- seconds


function NauticusClassic:GetWideUserCounts()
	local total, recent, now = 0, 0, GetTime()
	for _, lastSeen in pairs(wideSeenUsers) do
		total = total + 1
		if now - lastSeen <= WIDE_RECENT_WINDOW then
			recent = recent + 1
		end
	end
	return total, recent
end

local function wideThrottleCheck(sender)
	if wideShadowbanned[sender] then return true; end
	widePlayerThrottle[sender] = (widePlayerThrottle[sender] or 0) + 1
	if widePlayerThrottle[sender] > WIDE_SHADOWBAN_THRESHOLD then
		wideShadowbanned[sender] = true
	end
	return false
end

C_Timer.NewTicker(WIDE_THROTTLE_RESET_INTERVAL, function()
	wipe(widePlayerThrottle)
end)

-- ChatFrame_RemoveChannel only exists via Blizzard_DeprecatedChatInfo on both
-- clients, which skips loading when the loadDeprecationFallbacks CVar is off;
-- it's just an alias of the frame method, so call that and keep the global
-- only as a fallback
local function hideWideChannelFromChatFrames()
	for i = 1, 10 do
		local frame = _G["ChatFrame"..i]
		if frame then
			if frame.RemoveChannel then
				frame:RemoveChannel(wideChannelName)
			elseif ChatFrame_RemoveChannel then
				ChatFrame_RemoveChannel(frame, wideChannelName)
			end
		end
	end
end

-- suppress our channel's traffic from the chat UI entirely (join/leave/notice/text);
-- also avoids Blizzard's HistoryKeeper building up permanent per-sender entries
-- on a channel with many unique senders
-- matched on any one of three args, each independently secret-guarded: a
-- secret channelBaseName alone used to make the filter give up and let our
-- traffic through to General
local function wideChatFilter(self, event, text, playerName, languageName, channelName, playerName2, specialFlags, zoneChannelID, channelIndex, channelBaseName, ...)
	local wideUpper = strupper(wideChannelName)
	if not isSecret(channelBaseName) and type(channelBaseName) == "string" and strupper(channelBaseName) == wideUpper then
		return true
	end
	-- "7. NauticusSync119"
	if not isSecret(channelName) and type(channelName) == "string" then
		local upper = strupper(channelName)
		if upper == wideUpper or strsub(upper, -(strlen(wideUpper) + 2)) == ". "..wideUpper then
			return true
		end
	end
	if not isSecret(channelIndex) and type(channelIndex) == "number" and channelIndex > 0 then
		local ourId = GetChannelName(wideChannelName)
		if ourId and ourId > 0 and channelIndex == ourId then
			return true
		end
	end
	return false
end

do
	local addFilter = ChatFrameUtil and ChatFrameUtil.AddMessageEventFilter or ChatFrame_AddMessageEventFilter
	addFilter("CHAT_MSG_CHANNEL", wideChatFilter)
	addFilter("CHAT_MSG_CHANNEL_NOTICE", wideChatFilter)
	addFilter("CHAT_MSG_CHANNEL_NOTICE_USER", wideChatFilter)
	addFilter("CHAT_MSG_CHANNEL_JOIN", wideChatFilter)
	addFilter("CHAT_MSG_CHANNEL_LEAVE", wideChatFilter)
end

local wideJoinPending = false

-- the client auto-rejoins previously-joined custom channels on login on its own,
-- independent of any addon code, and does so before OnEnable ever runs — so by the
-- time our own JoinWideChannel() runs, we may already be sitting in a low slot
-- (e.g. 1) that we grabbed before Blizzard's default channels (General/Trade/etc.)
-- loaded. Call this once, immediately, at the start of OnEnable to drop that early
-- auto-rejoin and free the slot before we rejoin ourselves further down.
function NauticusClassic:LeaveWideChannel()
	LeaveChannelByName(wideChannelName)

	-- older builds fell back to WIDE_CHANNEL_BASE.."b" (then "bb", ...) after a
	-- slow join; the client keeps auto-rejoining those on login, unfiltered and
	-- unshuffled, so they could still take /1. Nothing joins them any more.
	local channels = { GetChannelList() } -- flat id/name/disabled triples
	local base = strupper(WIDE_CHANNEL_BASE)
	for i = 2, #channels, 3 do
		local name = channels[i]
		if type(name) == "string" and not isSecret(name) then
			local upper = strupper(name)
			if strsub(upper, 1, strlen(base)) == base and string.match(strsub(upper, strlen(base) + 1), "^B+$") then
				LeaveChannelByName(name)
			end
		end
	end
end

-- Waiting for Blizzard's default channels to "finish loading" before joining (an
-- earlier version of this code tried both a fixed delay and a couple of polling
-- heuristics) is inherently a guessing game against server timing, and kept losing
-- the race on some logins (e.g. a freshly-created character) -- landing us in slot
-- 1 anyway. Instead, don't bother guessing: join whenever, then use
-- C_ChatInfo.SwapChatChannelsByChannelIndex to walk our channel past whatever
-- currently occupies the highest slot, landing us at the end deterministically
-- regardless of join order. wideReshuffleWatcher (below) re-runs this any time
-- another channel joins later in the session (e.g. Trade on entering a city),
-- so we stay at the end even then.
local lastWideSwapTime = 0
local WIDE_SWAP_SEND_COOLDOWN = 5 -- seconds

local function moveWideChannelToEnd()
	local ourId = GetChannelName(wideChannelName)
	if not ourId or ourId == 0 then return end

	local channels = { GetChannelList() } -- flat id/name/disabled triples
	local highestId = ourId
	for i = 1, #channels, 3 do
		local channelId = channels[i]
		if channelId and channelId > highestId then
			highestId = channelId
		end
	end

	local startId = ourId
	while ourId < highestId do
		C_ChatInfo.SwapChatChannelsByChannelIndex(ourId, ourId + 1)
		ourId = ourId + 1
		lastWideSwapTime = GetTime()
	end

	wideChannelId = GetChannelName(wideChannelName)
	-- previously only done once at join; re-hide on every pass so a later
	-- shuffle/rejoin that puts the channel back on a chat tab doesn't stick
	hideWideChannelFromChatFrames()
	if startId ~= ourId then
		NauticusClassic:DebugMessage(format("wide channel shuffled %d -> %d (highest seen: %d)", startId, wideChannelId or -1, highestId))
	end
end

-- belt-and-suspenders alongside wideReshuffleWatcher below: on a freshly-created
-- character, Blizzard's default channels (General/etc.) may not generate an
-- observable CHAT_MSG_CHANNEL_NOTICE YOU_JOINED the watcher can react to (their
-- one-time initial provisioning for a brand new character appears to differ from
-- a normal mid-session channel join), which left the WIDE channel stuck in an
-- early slot with nothing to trigger a re-shuffle. Re-run the shuffle on a plain
-- timer for a while after our own join instead of trusting only the event.
local WIDE_RESHUFFLE_POLL_INTERVAL = 3 -- seconds
local WIDE_RESHUFFLE_POLL_ATTEMPTS = 10 -- ~30s total
local widePollStarted = false
local function startWideReshufflePoll()
	if widePollStarted then return end
	widePollStarted = true
	local attempts = 0
	local ticker
	ticker = C_Timer.NewTicker(WIDE_RESHUFFLE_POLL_INTERVAL, function()
		attempts = attempts + 1
		moveWideChannelToEnd()
		if attempts >= WIDE_RESHUFFLE_POLL_ATTEMPTS then
			ticker:Cancel()
		end
	end)
end

-- drainWideQueue calls JoinWideChannel() on every hardware event while unjoined
-- (mouse clicks can fire many times a second); wideJoinPending avoids spamming
-- JoinChannelByName while a join attempt is already in flight
function NauticusClassic:JoinWideChannel()
	local id = GetChannelName(wideChannelName)
	if id and id > 0 then
		wideChannelId = id
		moveWideChannelToEnd()
		startWideReshufflePoll()
		hideWideChannelFromChatFrames()
		return
	end

	if wideJoinPending then return end
	wideJoinPending = true

	JoinChannelByName(wideChannelName, WIDE_CHANNEL_PW, nil, false)

	local remainingAttempts = 5
	C_Timer.NewTicker(4, function(ticker)
		local channelNum = GetChannelName(wideChannelName)
		if channelNum and channelNum > 0 then
			wideChannelId = channelNum
			moveWideChannelToEnd()
			startWideReshufflePoll()
			hideWideChannelFromChatFrames()
			wideJoinPending = false
			ticker:Cancel()
			return
		end

		remainingAttempts = remainingAttempts - 1
		if remainingAttempts < 1 then
			ticker:Cancel()
			-- don't fall back to a differently-named channel (an older build did):
			-- that cut us off from every peer still on the base name, and left the
			-- base channel unfiltered if its join landed late. Just let the next
			-- hardware event (drainWideQueue) retry the same name; this ~20s
			-- window is the backoff.
			self:DebugMessage("wide channel join not confirmed after 20s; will retry")
			wideJoinPending = false
		end
	end)
end

-- Blizzard channels aren't only joined at login -- Trade only becomes available on
-- entering a city, LookingForGroup on grouping, etc. Whenever any channel other than
-- ours joins later in the session, re-run the shuffle so we don't drift back to
-- occupying a slot number a player would reasonably expect to be a real channel.
local wideReshuffleWatcher = CreateFrame("Frame")
wideReshuffleWatcher:RegisterEvent("CHAT_MSG_CHANNEL_NOTICE")
wideReshuffleWatcher:SetScript("OnEvent", function(_, _, noticeType, _, _, _, _, _, _, _, channelBaseName)
	if isSecret(noticeType) or isSecret(channelBaseName) then return end
	if noticeType == "YOU_JOINED" and (not channelBaseName or strupper(channelBaseName) ~= strupper(wideChannelName)) then
		NauticusClassic:DebugMessage("wide reshuffle watcher: YOU_JOINED "..tostring(channelBaseName))
		moveWideChannelToEnd()
	end
end)

function NauticusClassic:EnqueueWideMessage(msg)
	table.insert(wideQueue, { WIDE_TAG..msg, GetServerTime() })
	wideStats.enqueued = wideStats.enqueued + 1
end

local function trimStaleWideMessages()
	local now = GetServerTime()
	while #wideQueue > 0 and (now - wideQueue[1][2]) >= WIDE_QUEUE_MAX_AGE do
		table.remove(wideQueue, 1)
		wideStats.expired = wideStats.expired + 1
	end
end

local function drainWideQueue()
	trimStaleWideMessages()
	if NauticusClassic:InDungeon() then -- anything queued just ages out
		if #wideQueue > 0 then wideStats.skipDungeon = wideStats.skipDungeon + 1 end
		return
	end
	if #wideQueue == 0 then return; end

	-- re-resolve the channel id on every attempt rather than trusting the cached
	-- value: channel ids are just slot numbers in the player's channel list, and
	-- they get renumbered whenever that list changes (joining/leaving a channel,
	-- or the user reordering channels). Sending on a stale id silently dumps our
	-- encoded payload into whatever real channel now occupies that slot.
	local currentId = GetChannelName(wideChannelName)
	if not currentId or currentId == 0 then
		wideChannelId = nil
		NauticusClassic:JoinWideChannel()
		return
	end
	-- a swap may not be reflected in GetChannelName straight away, so the id
	-- above can still point at whatever channel we just swapped with -- that
	-- put our payload in a real channel. Hold off briefly after any swap, and
	-- confirm the slot maps back to our channel's name before sending to it.
	if GetTime() - lastWideSwapTime < WIDE_SWAP_SEND_COOLDOWN then
		wideStats.skipCooldown = wideStats.skipCooldown + 1
		return
	end
	-- Forever's GetChannelName(id) gives back no usable name for our slot
	-- (confirmed live), so it can't be compared; fall back to trusting the by-name
	-- id lookup above, as before this check existed; the swap cooldown still
	-- covers the renumbering window. Refusing instead silently blocked every WIDE
	-- send there. Only a readable name that doesn't match blocks the send.
	local _, slotName = GetChannelName(currentId)
	if not isSecret(slotName) and type(slotName) == "string" and strupper(slotName) ~= strupper(wideChannelName) then
		wideStats.skipSlot = wideStats.skipSlot + 1
		wideStats.lastSkipSlot = currentId.."="..slotName
		NauticusClassic:DebugMessage("wide send skipped: slot "..currentId.." is "..tostring(not isSecret(slotName) and slotName or "?"))
		return
	end
	wideChannelId = currentId

	local CTL = _G.ChatThrottleLib
	local text = wideQueue[1][1]
	if CTL then
		local cost = strlen(text) + (CTL.MSG_OVERHEAD or 40)
		if CTL.bQueueing or cost >= CTL:UpdateAvail() then
			wideStats.skipThrottle = wideStats.skipThrottle + 1
			wideStats.lastThrottle = format("%s/%.0f<%d", tostring(CTL.bQueueing), CTL:UpdateAvail(), cost)
			return -- try again on the next hardware event
		end
	end

	local ok, err = pcall(C_ChatInfo.SendChatMessage, text, "CHANNEL", nil, wideChannelId)
	if ok then
		wideStats.sent = wideStats.sent + 1
		table.remove(wideQueue, 1)
	else
		wideStats.sendFail = wideStats.sendFail + 1
		wideStats.lastSendErr = tostring(err)
	end
end

-- Classic requires a genuine hardware event (mouse click / key press) to send
-- a chat message; a slash command or timer callback does not qualify and the
-- send is silently rejected. Piggyback outbound sends on the player's own
-- ambient input instead of sending immediately.
WorldFrame:HookScript("OnMouseDown", drainWideQueue)

local wideInputFrame = CreateFrame("Frame", nil, UIParent)
wideInputFrame:SetScript("OnKeyDown", drainWideQueue)
wideInputFrame:SetPropagateKeyboardInput(true)

local wideChannelWatcher = CreateFrame("Frame")
wideChannelWatcher:RegisterEvent("CHAT_MSG_CHANNEL")
wideChannelWatcher:SetScript("OnEvent", function(_, _, text, sender, _, channelName, _, _, _, channelIndex, channelBaseName)
	-- diagnostic: anything arriving on our slot number, whatever name it claims
	if not isSecret(channelIndex) and channelIndex and channelIndex == GetChannelName(wideChannelName) then
		wideStats.rxSlot = wideStats.rxSlot + 1
		wideStats.lastSlotEvent = format("name=%s base=%s",
			isSecret(channelName) and "<secret>" or tostring(channelName),
			isSecret(channelBaseName) and "<secret>" or tostring(channelBaseName))
	end
	if isSecret(channelBaseName) then
		wideStats.rxBaseSecret = wideStats.rxBaseSecret + 1
		return
	end
	-- only our hidden channel: otherwise anyone without the addon could type
	-- protocol messages into General/Trade and every addon user would act on them
	if not channelBaseName or strupper(channelBaseName) ~= strupper(wideChannelName) then return end
	wideStats.rxOurChannel = wideStats.rxOurChannel + 1
	if isSecret(text) or isSecret(sender) then
		wideStats.rxSecret = wideStats.rxSecret + 1
		return
	end
	if strsub(text, 1, strlen(WIDE_TAG)) ~= WIDE_TAG then -- not ours / different protocol version
		wideStats.rxBadTag = wideStats.rxBadTag + 1
		return
	end

	local senderName = strsplit("-", sender) -- strip realm suffix
	if senderName == UnitName("player") then
		wideStats.rxSelf = wideStats.rxSelf + 1
		return
	end
	if wideThrottleCheck(senderName) then
		wideStats.rxThrottled = wideStats.rxThrottled + 1
		return
	end
	wideStats.rxOk = wideStats.rxOk + 1
	wideSeenUsers[senderName] = GetTime()

	local msg = strsub(text, strlen(WIDE_TAG) + 1)
	NauticusClassic:DebugMessage("wide received sender: "..senderName.." ; length: "..strlen(msg))
	ProcessMessage(msg, "WIDE", senderName)
end)

SLASH_NAUTWIDE1 = "/nautwide"
SlashCmdList["NAUTWIDE"] = function()
	print(format("|cff33ff99[NauticusWide]|r channel=%s ; id=%s ; queued=%d ; oldest_age=%s",
		wideChannelName, tostring(wideChannelId), #wideQueue,
		#wideQueue > 0 and tostring(GetServerTime() - wideQueue[1][2]).."s" or "n/a"))
	local st = wideStats
	print(format("|cff33ff99[NauticusWide]|r req: updateChannel=%d doRequestWide=%d lastWideReq=%s sendMsgWide=%d blocked=%d",
		st.updateChannel, st.doRequestWide, tostring(st.lastWideReq), st.sendMsgWide, st.sendMsgBlocked))
	print(format("|cff33ff99[NauticusWide]|r q: enqueued=%d expired=%d skipDungeon=%d skipThrottle=%d lastThrottle=%s",
		st.enqueued, st.expired, st.skipDungeon, st.skipThrottle, tostring(st.lastThrottle)))
	print(format("|cff33ff99[NauticusWide]|r tx: sent=%d fail=%d skipCooldown=%d skipSlot=%d lastSkipSlot=%s lastErr=%s",
		st.sent, st.sendFail, st.skipCooldown, st.skipSlot, tostring(st.lastSkipSlot), tostring(st.lastSendErr)))
	print(format("|cff33ff99[NauticusWide]|r rx slot: count=%d last=%s", st.rxSlot, tostring(st.lastSlotEvent)))
	print(format("|cff33ff99[NauticusWide]|r rx: baseSecret=%d ourChannel=%d secret=%d badTag=%d self=%d throttled=%d ok=%d",
		st.rxBaseSecret, st.rxOurChannel, st.rxSecret, st.rxBadTag, st.rxSelf, st.rxThrottled, st.rxOk))
end

-- sender -> the newer-than-ours version they claimed this session
local newerVersionClaims = {}

-- highest version at least two distinct senders vouch for (i.e. the second-highest
-- claim), so one player typing a fake VER can't raise the banner on their own
local function corroboratedNewerVersion()
	local best, second = 0, 0
	for _, v in pairs(newerVersionClaims) do
		if v > best then
			best, second = v, best
		elseif v > second then
			second = v
		end
	end
	return second
end

function NauticusClassic:ReceiveMessage_version(clientversion, distribution, sender)
	if clientversion <= 0 or clientversion > self.MAX_VERSION_NUM or clientversion ~= math.floor(clientversion) then
		-- clientversion packs "MAJOR.MINOR.PATCH" assuming each segment is a single digit
		-- (see NautCore.lua); a build with a segment >= 10 produces a bogus huge number that
		-- would otherwise look like a permanent "major update" to everyone who hears it
		self:DebugMessage(sender.." broadcast an implausible version ("..clientversion.."); ignoring")
		return
	end

	self:DebugMessage(sender.." says: version "..clientversion)

	if clientversion > self.versionNum then
		-- at most one major version ahead; anything further is far more likely
		-- forged than real
		if clientversion <= self.versionNum + self.MAX_VERSION_AHEAD then
			newerVersionClaims[sender] = clientversion
			local vouched = corroboratedNewerVersion()
			if vouched > self.versionNum then
				if not self.db.global.newerVersion or vouched > self.db.global.newerVersion then
					self.db.global.newerVersion = vouched
				end
				-- refreshed on every corroborated sighting; InitialiseConfig expires
				-- the banner once nobody has reported it for a while
				self.db.global.newerVerAge = time()
			end
		end
	elseif clientversion < self.versionNum then
		requestVersions[distribution] = true
		self:DoRequest(5 + math.random() * 15, distribution)
		return
	end

	requestVersions[distribution] = false

	-- if we don't need to send back any data, cancel our scheduler immediately
	if not next(requestLists[distribution]) then
		self:DebugMessage("received: version; no more to send")
		self:CancelRequest(distribution)
	end
end

function NauticusClassic:ReceiveMessage_known(version, transports, hash, distribution, sender)
	if version ~= DATA_VERSION then return; end

	local lag = GetLag()
	local set, respond, since, boots, swaps
	local safe = (distribution == "WIDE")
	local dec = safe and uncrunchSafe or uncrunch

	--[===[@debug@
	if hash and self.debug then
		local rehash = StringHash(transports)
		hash = dec(hash)
		if hash ~= rehash then
			self:DebugMessage("wrong hash: "..hash.." (supplied) vs "..rehash.." (computed)")
		end
	end
	--@end-debug@]===]

	for transit, values in pairs(self:StringToKnown(transports, safe)) do
		since, boots, swaps = values.since, values.boots, values.swaps

		if since ~= nil then
			since = since/1000.0 + lag
			boots = tonumber(boots)
			swaps = swaps + 1 --imagine data is being transmitted (+1)
		end

		set, respond = self:IsBetter(transit, since, boots, swaps)

		--[===[@debug@
		if self.debug then
			local ourSince, ourBoots, ourSwaps = self:GetKnownCycle(transit)
			local debugColour
			if set == nil then
				debugColour = RED
			elseif set then
				debugColour = GREEN
			elseif respond then
				debugColour = YELLOW
			else
				debugColour = GREY
			end
			local output = sender.." knows "..transit.." "..debugColour..
				(since and since.."|r (b:"..boots..",s:"..swaps..")" or "nil|r").." vs our "..
				(ourSince and format("%0.3f", ourSince).." (b:"..ourBoots..",s:"..ourSwaps..")" or "nil")
			if ourSince and since then
				output = output.." ; diff: "..format("%0.3f", ourSince-since)..
					" ; cycles: "..format("%0.6f", (ourSince-since) / self.rtts[transit])
			end
			self:DebugMessage(output)
		end
		--@end-debug@]===]

		if set ~= nil then -- true or false...
			if set then
				self:SetKnownCycle(transit, since, boots, swaps)
			end
			local inCooldown = false
			if respond then
				respondTimes[distribution] = respondTimes[distribution] or {}
				local now, last = GetTime(), respondTimes[distribution][transit]
				if last and now - last < RESPOND_COOLDOWN then
					inCooldown = true
				else
					respondTimes[distribution][transit] = now
				end
			end
			-- in cooldown, leave any still-pending response alone rather than
			-- clearing it: it may be the answer to an earlier, different sender
			if not inCooldown then
				requestLists[distribution][transit] = respond
			end
		end
	end

	-- if we don't need to send back any data, cancel our scheduler immediately
	if next(requestLists[distribution]) then
		self:DoRequest(5 + math.random() * 15, distribution)
	elseif not requestVersions[distribution] then
		self:DebugMessage("received: known; no more to send")
		self:CancelRequest(distribution)
	end
end

-- returns a, b
-- where a is if we should set our data to theirs (true or false) and b is how we should respond with ours (true or nil)
function NauticusClassic:IsBetter(transit, since, boots, swaps)
	local ourSince, ourBoots, ourSwaps = self:GetKnownCycle(transit)

	if since == nil then
		if ourSince == nil then
			return false -- no set, no response
		else
			return false, true -- no set, respond
		end
	else
		if ourSince == nil then
			return true -- set, no response
		elseif 0 <= since then
			-- recency first: a cycle-start anchor from a later sighting beats any
			-- hop/boot count. Ranking hops first meant a relayed fresh copy could
			-- never replace a stale copy holding as few or fewer hops, so a player
			-- logging in with old data stayed wrong until the next live sighting.
			-- whole cycles, positive = theirs is newer
			local ageDiff = math.floor((ourSince - since) / self.rtts[transit] + .5)

			if 0 < ageDiff then
				return true -- set, no response
			elseif 0 > ageDiff then
				return false, true -- no set, respond
			end

			-- same cycle: fall back to whichever copy is likely more precise
			if boots < ourBoots then
				return true -- set, no response
			elseif boots > ourBoots then
				return false, true -- no set, respond
			else
				-- swap difference; positive = better, less than -2 = worse
				local swapDiff = ourSwaps - swaps

				if 0 < swapDiff then -- (swaps < ourSwaps)
					return true -- set, no response
				elseif -2 > swapDiff then -- (swaps > ourSwaps+2); imagine data is being transmitted
					return false, true -- no set, respond
				else
					return false -- no set, no response
				end
			end
		end
	end
end

-- sanity caps on values another player hands us; legit ones sit far below
local MAX_SINCE_MS = 3.2e10 -- ~1 year of age
local MAX_BOOTS_SWAPS = 10000

function NauticusClassic:StringToKnown(transports, safe)
	local dec = safe and uncrunchSafe or uncrunch
	local args_tmp, transit, since, swaps, boots
	-- not GetArgs: it nils out empty entries, and "#" over a table with holes
	-- (e.g. "a,,b") is undefined, so a garbled list could skip or misread entries
	local args = { strsplit(",", transports) }
	local trans_tab = {}

	for t = 1, #(args), 1 do
		if args[t] ~= "" then
			args_tmp = GetArgs(args[t], ":")
			transit = dec(args_tmp[1])

			if transit and self.transports[transit] then
				since = args_tmp[2]
				if since then
					since, swaps, boots = dec(since), args_tmp[3], args_tmp[4]
					swaps = (swaps == nil) and 1 or dec(swaps)
					boots = (boots == nil) and 0 or dec(boots)
					if since and swaps and boots and since <= MAX_SINCE_MS and
						swaps <= MAX_BOOTS_SWAPS and boots <= MAX_BOOTS_SWAPS then
						trans_tab[transit] = {
							['since'] = since,
							['boots'] = boots,
							['swaps'] = swaps,
						}
					end
				else
					trans_tab[transit] = {}
				end
			elseif transit then
				self:DebugMessage("unknown transit: "..transit)
			end
		end
	end

	return trans_tab
end

local updateChannel

function NauticusClassic:UpdateChannel(wait)
	if updateChannel then self:CancelTimer(updateChannel, true); updateChannel = nil; end

	if wait then
		updateChannel = self:ScheduleTimer("UpdateChannel", wait)
		return
	end
	wideStats.updateChannel = wideStats.updateChannel + 1

	--[===[@debug@
	if self.debug then
		self:ScheduleTimer("RequestAllTransports", 5)
		return
	end
	--@end-debug@]===]

	for id in pairs(self.transports) do
		requestLists["ALL"][id] = true
		requestLists["WIDE"][id] = true
	end

	requestVersions["ALL"] = true
	self:DoRequest(5 + math.random() * 15, "ALL")

	requestVersions["WIDE"] = true
	self:DoRequest(5 + math.random() * 15, "WIDE")
end
