local addon = ...
local events = CreateFrame("Frame")
local queue, rows = {}, {}
local window, settings, position, render
local db, initialize, manualOpen, enqueue
local function enabled()
    return not db.warlockOnly or select(2, UnitClass("player")) == "WARLOCK"
end
local width, height = 192, 21
local white = "Interface\\Buttons\\WHITE8X8"

local function normalize(text)
    return strtrim(text):lower()
end

local defaultOutput = "Summoning {target}, Please Assist!"

local function defaultRules()
    return {
        {pattern="^123", enabled=true},
        {pattern="^summon", enabled=false},
        {pattern="^sum$", enabled=false},
    }
end

local function migrateRules()
    if db.rules then return end
    db.rules = defaultRules()
    local old = db.triggers or "123"
    db.rules[1].enabled = false
    for raw in old:gmatch("[^,]+") do
        local phrase = normalize(raw)
        if phrase == "123" then
            db.rules[1].enabled = true
        elseif phrase ~= "" then
            local literal = phrase:gsub("([^%w ])", "%%%1")
            table.insert(db.rules, {pattern="^"..literal.."$", enabled=true})
        end
    end
    db.triggers = nil
end

local secret = issecretvalue or function() return false end

local function matches(message)
    if message:find("[SwiftSummon] ",1,true) == 1 then return false end
    local lower = message:lower()
    for _, rule in ipairs(db.rules) do
        if rule.enabled and rule.pattern ~= "" then
            local ok, start = pcall(string.find, lower, rule.pattern)
            if ok and start then return true end
        end
    end
    return false
end

local function bagShards()
    local count = C_Item and C_Item.GetItemCount or GetItemCount
    return count(6265, false)
end

local function announcement(name)
    local values = {
        target=name, shards=tostring(bagShards()),
        zone=GetRealZoneText() or "", subzone=GetSubZoneText() or "",
    }
    local body = db.output:gsub("{(%a+)}", values)
    local message = "[SwiftSummon] "..body
    -- Keep the chat payload within 255 bytes without splitting a UTF-8 character.
    if #message > 255 then
        local cut = 256
        while cut > 1 and message:byte(cut) >= 128 and message:byte(cut) < 192 do cut = cut-1 end
        message = message:sub(1,cut-1)
    end
    return message
end


local function roster()
    local members = {}
    local raid = IsInRaid()
    for i = 1, GetNumGroupMembers() do
        local unit = raid and ("raid"..i) or (i == 1 and "player" or "party"..(i-1))
        local guid = UnitGUID(unit)
        if guid then
            members[guid] = unit
        end
    end
    return members
end

local function zone(unit)
    local index = unit:match("^raid(%d+)$")
    if index then
        local location = select(7, GetRaidRosterInfo(tonumber(index)))
        if location and location ~= "" then return location end
    end
    if C_Map and C_Map.GetBestMapForUnit then
        local id = C_Map.GetBestMapForUnit(unit)
        local info = id and C_Map.GetMapInfo(id)
        if info then return info.name end
    end
    if UnitIsVisible(unit) then return GetRealZoneText() end
    return UNKNOWN or "Unknown"
end

local prefix = "SwiftSummon"
local tag = "|cffd1b8ff[SwiftSummon]|r |cffffffff"
local active = {}
local clicked, pending, casting
local chatAPI = C_ChatInfo or {}
local sendAddon = chatAPI.SendAddonMessage or SendAddonMessage
local groupEvents = {"CHAT_MSG_PARTY", "CHAT_MSG_PARTY_LEADER", "CHAT_MSG_RAID",
    "CHAT_MSG_RAID_LEADER", "CHAT_MSG_INSTANCE_CHAT", "CHAT_MSG_INSTANCE_CHAT_LEADER"}

local function channel()
    return IsInRaid() and "RAID" or "PARTY"
end

local function broadcast(action, guid, extra)
    if GetNumGroupMembers() > 0 then
        local instance = LE_PARTY_CATEGORY_INSTANCE and IsInGroup(LE_PARTY_CATEGORY_INSTANCE)
        sendAddon(prefix, action.." "..guid.." "..UnitGUID("player")..(extra or ""), instance and "INSTANCE_CHAT" or channel())
    end
end

-- Keep wire text plain for players without the addon.
local function colorAnnouncement(_, _, message, ...)
    if secret(message) or not enabled() then return false end
    local body = message:match("^%[SwiftSummon%] (.+)$")
    if body then return false, tag..body.."|r", ... end
    return false
end

local function findEntry(guid)
    for i, entry in ipairs(queue) do
        if entry.guid == guid then return entry, i end
    end
end

local recovery, replies = nil, {}
local removed = {}
local function removeRequest(guid, localClick, sender, reason)
    if recovery and recovery.token then recovery.removed[guid] = true end
    local entry, index = findEntry(guid)
    if not entry then return end
    table.remove(queue, index)
    removed[guid] = GetTime()
    for caster, state in pairs(active) do
        if state.guid == guid then active[caster] = nil end
    end
    if enabled() and reason then
        DEFAULT_CHAT_FRAME:AddMessage(tag.."Removed "..entry.name.." from the summon queue because they "..reason..".|r")
    elseif enabled() and (localClick or sender) then
        local by = sender and (" by "..sender) or ""
        DEFAULT_CHAT_FRAME:AddMessage(tag.."Removed "..entry.name.." from the summon queue"..by.."|r")
    end
    if localClick then broadcast("REMOVE", guid) end
    -- Roster cleanup refreshes all affected rows in one pass.
    if not reason then render() end
end

local function pruneQueue(members, disconnected)
    local group = IsInRaid() and "raid" or "party"
    for i = #queue, 1, -1 do
        local entry = queue[i]
        local unit = members[entry.guid]
        if not unit then
            removeRequest(entry.guid, false, nil, "left the "..(entry.group or group))
        elseif entry.guid == disconnected or not UnitIsConnected(unit) then
            removeRequest(entry.guid, false, nil, "went offline")
        else
            entry.group = group
        end
    end
end

local function summoning(guid)
    for _, state in pairs(active) do
        if state.guid == guid then return true end
    end
    return false
end

local function updateIndicator(row)
    local entry = row.entry
    row.pendingBorder:SetShown(entry.pending)
    row.pendingIcon:SetShown(entry.pending)
    row.indicator:SetShown(not entry.pending and summoning(entry.guid))
end

local function refreshIcons()
    for _, row in ipairs(rows) do
        updateIndicator(row)
    end
end

-- Track each caster separately so one interrupted ritual cannot clear another.
local function mark(caster, guid)
    local state = {guid=guid}
    active[caster] = state
    refreshIcons()
    -- Recover from a disconnected caster or a missed STOP packet.
    C_Timer.After(150, function()
        if active[caster] == state then
            active[caster] = nil
            refreshIcons()
        end
    end)
end

local function playerName(unit)
    local name, realm = UnitName(unit)
    if realm and realm ~= "" then return name.."-"..realm end
    return name
end

local function resolveName(name)
    if not name or name == "" then return end
    local match
    for guid, unit in pairs(roster()) do
        local first, realm = UnitName(unit)
        if first then
            if UnitFullName then
                local full, server = UnitFullName(unit)
                if full and server and name == full.."-"..server then return guid end
            end
            if not realm or realm == "" then realm = GetNormalizedRealmName() end
            if realm and name == first.."-"..realm then return guid end
            if name == first then
                if match then return end
                match = guid
            end
        end
    end
    return match
end

local function updateCount(entry, count)
    if count <= entry.count then return end
    local firstRepeat = entry.count == 1
    entry.count = count
    if firstRepeat and db.repeatsLast then render() end
end

-- Requests and replies share the group channel. Only the requester imports
-- rows. Other peers listen briefly to avoid sending the same rows again.
local function checkGroup()
    if GetNumGroupMembers() < 2 then
        recovery, replies = nil, {}
        return
    end
    if recovery then return end
    local session = {removed={}, stopped={}}
    recovery = session
    C_Timer.After(1.5,function()
        if recovery ~= session then return end
        if GetNumGroupMembers() < 2 then recovery = nil return end
        session.token = tostring(math.floor(GetTime()*1000))
        broadcast("FETCH",UnitGUID("player")," "..session.token)
        -- Retry once if the group roster was not ready for the first request.
        C_Timer.After(6,function()
            if recovery == session and not session.received and #queue == 0 and GetNumGroupMembers() >= 2 then
                broadcast("FETCH",UnitGUID("player")," "..session.token)
            end
        end)
        C_Timer.After(12,function()
            if recovery == session then session.token, session.removed, session.stopped = nil, nil, nil end
        end)
    end)
end

local function offerQueue(requester, token)
    if replies[requester] then return end
    local offer = {token=token, seen={}}
    replies[requester] = offer
    C_Timer.After(5,function()
        if replies[requester] == offer then replies[requester] = nil end
    end)
    C_Timer.After(.2 + math.random()*2,function()
        if replies[requester] ~= offer then return end
        local members = roster()
        if not members[requester] then return end
        local header = " "..token
        local packet = header
        local limit = 245 - #requester - #UnitGUID("player")
        for _, entry in ipairs(queue) do
            local guid = entry.guid
            local caster = "-"
            for id, state in pairs(active) do
                if state.guid == guid and members[id] then caster = id break end
            end
            local seen = offer.seen[guid]
            if members[guid] and UnitIsConnected(members[guid]) and
                (not seen or seen.count < entry.count or (caster ~= "-" and seen.caster == "-")) then
                local age = math.max(0,math.floor((GetTime()-entry.time)*1000))
                local record = (" %s,%d,%d,%s"):format(guid,entry.count,age,caster)
                if #packet + #record > limit then
                    broadcast("QUEUE",requester,packet)
                    packet = header
                end
                packet = packet..record
            end
        end
        if packet ~= header then broadcast("QUEUE",requester,packet) end
    end)
end

local function restoreQueue(requester, token, data, members)
    local offer = replies[requester]
    local session = recovery
    local importing = requester == UnitGUID("player") and session and session.token == token
    if not importing and not (offer and offer.token == token) then return end
    for record in data:gmatch("%S+") do
        local guid, count, age, caster = record:match("^([^,]+),(%d+),(%d+),([^,]+)$")
        count, age = tonumber(count), tonumber(age)
        if members[guid] and count >= 1 and count <= 100000 and age <= 86400000 then
            if not importing then
                offer.seen[guid] = {count=count, caster=caster}
            elseif not session.removed[guid] and UnitIsConnected(members[guid])
                and not (db.ignoreOwn and guid == requester) then
                local entry = findEntry(guid) or enqueue(guid,true)
                if entry then
                    session.received = true
                    entry.time = math.min(entry.time,GetTime()-age/1000)
                    entry.count = math.max(entry.count,count)
                    entry.observed = math.max(entry.observed,entry.count)
                    if members[caster] and not active[caster] and not session.stopped[caster] then
                        mark(caster,guid)
                    end
                end
            end
        end
    end
    if importing then render() end
end


local probe
local function receive(key, payload, distribution, sender)
    if key ~= prefix or (distribution ~= "PARTY" and distribution ~= "RAID" and distribution ~= "INSTANCE_CHAT") then return end
    local action, guid, source, total, age = payload:match("^(COUNT) (%S+) (%S+) (%d+) (%d+)$")
    local token, data
    if not action then action, guid, source, token = payload:match("^(FETCH) (%S+) (%S+) (%d+)$") end
    if not action then action, guid, source, token, data = payload:match("^(QUEUE) (%S+) (%S+) (%d+) (.+)$") end
    if not action then action, guid, source = payload:match("^(%u+) (%S+) (%S+)$") end
    if not action then
        -- Accept older clients that sent only the target GUID.
        action, guid = payload:match("^(%u+) (%S+)$")
    end
    local members = roster()
    if not guid or not members[guid] then return end
    local caster = resolveName(sender)
    if source and not caster and members[source] then
        -- Chat may append a server suffix to the two-part character name.
        local first = UnitName(members[source])
        if first and sender and (sender:match("^[^%- ]+") or ""):lower() == first:match("^[^%- ]+"):lower() then
            caster = source
        end
    end
    if not caster or caster == UnitGUID("player") or (source and source ~= caster) then return end
    if db.ignoreOwn and guid == UnitGUID("player") and (action == "COUNT" or action == "START") then return end
    if action == "FETCH" and caster == guid and #token <= 16 then
        offerQueue(guid,token)
    elseif action == "QUEUE" then
        restoreQueue(guid,token,data,members)
    elseif action == "COUNT" then
        total, age = tonumber(total), tonumber(age)
        if total < 2 or total > 100000 or age > 86400 then return end
        -- A delayed count must not recreate a removed request.
        if removed[guid] and GetTime()-removed[guid] < 5 and age >= math.floor(GetTime()-removed[guid]) then return end
        local entry = findEntry(guid) or enqueue(guid)
        if entry then
            -- Merge absolute counts, never add a peer's tally to our own.
            updateCount(entry, total)
            entry.time = math.min(entry.time,GetTime()-age)
            -- Allow the matching local chat event to arrive before adopting
            -- a higher baseline from a peer who saw earlier requests.
            if entry.observed < total then
                C_Timer.After(1,function()
                    entry.observed = math.max(entry.observed,total)
                end)
            end
        end
    elseif action == "PING" and caster == guid then
        broadcast("PONG", caster)
    elseif action == "PONG" and probe and guid == UnitGUID("player") then
        probe[caster] = playerName(members[caster])
    elseif action == "REMOVE" then
        removeRequest(guid, false, playerName(members[caster]))
    elseif action == "START" and roster()[guid] then
        if not findEntry(guid) then enqueue(guid) end
        mark(caster, guid)
    elseif action == "STOP" then
        if recovery and recovery.token then recovery.stopped[caster] = true end
        if not active[caster] or active[caster].guid ~= guid then return end
        active[caster] = nil
        refreshIcons()
    end
end

local function finishCast()
    if not casting then return end
    if casting.queued then broadcast("STOP", casting.guid) end
    casting = nil
    active[UnitGUID("player")] = nil
    refreshIcons()
end

local function spellEvent(event, unit, a, b, c)
    if unit ~= "player" then return end
    if event == "UNIT_SPELLCAST_SENT" then
        if c ~= 698 then return end
        local guid = resolveName(a)
        if not guid and clicked and clicked.untilTime >= GetTime() then guid = clicked.guid end
        if not guid and (not a or a == "") then guid = UnitGUID("target") end
        pending = {id=b, guid=guid, untilTime=GetTime()+5}
        clicked = nil
        return
    end
    if b ~= 698 then return end
    local channelStart = event == "UNIT_SPELLCAST_CHANNEL_START"
    if event == "UNIT_SPELLCAST_START" or channelStart then
        if casting and (casting.id == a or (channelStart and not casting.channel)) then
            casting.channel = casting.channel or channelStart
            casting.id = a
            return
        end
        local guid
        if pending and pending.untilTime >= GetTime() and (pending.id == a or channelStart) then
            guid = pending.guid
        elseif clicked and clicked.untilTime >= GetTime() then
            guid = clicked.guid
        else
            guid = UnitGUID("target")
        end
        pending, clicked = nil, nil
        local entry = findEntry(guid)
        local targetUnit = guid and roster()[guid]
        if not entry and not (db.announceManual and targetUnit) then return end
        local name = entry and entry.name or playerName(targetUnit)
        if not name then return end
        finishCast()
        casting = {id=a, guid=guid, channel=channelStart, queued=entry ~= nil}
        -- START creates a queue entry on peers, so only send it for requests.
        if entry then
            mark(UnitGUID("player"), guid)
            broadcast("START", guid)
        end
        local send = chatAPI.SendChatMessage or SendChatMessage
        send(announcement(name), channel())
    elseif casting and (casting.id == a or event == "UNIT_SPELLCAST_CHANNEL_STOP") then
        if event == "UNIT_SPELLCAST_STOP" then
            -- The initial cast can stop just before its channel begins.
            local current = casting
            C_Timer.After(.5, function()
                if casting == current and not current.channel then finishCast() end
            end)
        else
            finishCast()
        end
    elseif pending and pending.id == a then
        pending = nil
    end
end

local function makeIndicator(row)
    local frame = CreateFrame("Frame", nil, row)
    frame:SetSize(16,16)
    frame:SetPoint("CENTER",row,"RIGHT",-13,0)
    local dots = {}
    for i=1,32 do
        local angle = i*math.pi/16
        local dot = frame:CreateTexture(nil,"OVERLAY")
        dot:SetSize(2,2)
        dot:SetPoint("CENTER", 7*math.cos(angle), -7*math.sin(angle))
        dot:SetColorTexture(.82,.72,1,1)
        dots[i] = dot
    end
    -- Move the bright edge clockwise.
    local elapsed, last = 0, -1
    frame:SetScript("OnUpdate", function(_, dt)
        elapsed = (elapsed + dt) % 1.1
        local head = math.floor(elapsed * 32 / 1.1)
        if head == last then return end
        last = head
        for i, dot in ipairs(dots) do
            local distance = (head - i) % 32
            dot:SetAlpha(.08 + .92 * math.max(0, 1 - distance/20)^2)
        end
    end)
    frame:Hide()
    return frame
end


local function tooltip(row)
    local entry = row.entry
    local members = roster()
    local unit = members[entry.guid]
    local seconds = math.floor(GetTime() - entry.time)
    local color = entry.color
    GameTooltip:ClearLines()
    GameTooltip:AddLine(entry.name, color.r, color.g, color.b)
    GameTooltip:AddDoubleLine("Zone", unit and zone(unit) or "Unavailable", 1,.82,0, 1,1,1)
    GameTooltip:AddDoubleLine("Requested", ("%dm %02ds ago"):format(math.floor(seconds/60), seconds%60), 1,.82,0, 1,1,1)
    if entry.count > 1 then
        GameTooltip:AddDoubleLine("Requests", tostring(entry.count), 1,.82,0, 1,1,1)
    end
    local casters = {}
    for caster, state in pairs(active) do
        if state.guid == entry.guid and members[caster] then
            casters[#casters+1] = playerName(members[caster])
        end
    end
    local own = active[UnitGUID("player")]
    if entry.pending then
        GameTooltip:AddLine("Summon pending", .82,.72,1)
    elseif own and own.guid == entry.guid then
        GameTooltip:AddLine("Summoning...", .82,.72,1)
    elseif #casters > 0 then
        table.sort(casters)
        GameTooltip:AddLine("Summoned by "..table.concat(casters,", "), .82,.72,1,false)
    end
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Left-click to target", .82,.72,1)
    GameTooltip:AddLine("Right-click to summon", .82,.72,1)
    GameTooltip:AddLine("Shift-click to remove", .82,.72,1)
    GameTooltip:Show()
end

local function addRowArt(row)
    row.label = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    row.label:SetPoint("LEFT", 8, 0)
    row.label:SetPoint("RIGHT", -26, 0)
    row.indicator = makeIndicator(row)
    local icon = row:CreateTexture(nil,"ARTWORK")
    icon:SetSize(16,16)
    icon:SetPoint("CENTER",row,"RIGHT",-13,0)
    icon:SetTexture(136223)
    icon:SetTexCoord(.08,.92,.08,.92)
    local mask = row:CreateMaskTexture()
    mask:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask")
    mask:SetAllPoints(icon)
    icon:AddMaskTexture(mask)
    row.pendingIcon = icon
    local border = row:CreateTexture(nil,"BORDER")
    border:SetSize(18,18)
    border:SetPoint("CENTER",icon,"CENTER")
    border:SetColorTexture(1,1,1,.2)
    local ringMask = row:CreateMaskTexture()
    ringMask:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask")
    ringMask:SetAllPoints(border)
    border:AddMaskTexture(ringMask)
    row.pendingBorder = border
    row.label:SetJustifyH("LEFT")
    row.label:SetWordWrap(false)
    row.label:SetMaxLines(1)
    row.label:SetHeight(height)
end

local function makeRow(i)
    local row = CreateFrame("Button", nil, window, "SecureActionButtonTemplate,SecureHandlerStateTemplate")
    row:SetSize(width-2, height)
    row:SetPoint("TOPLEFT", 1, -25-(i-1)*height)
    row:RegisterForClicks("AnyUp", "AnyDown")
    row:SetAttribute("type1", "target")
    row:SetAttribute("type2", "spell")
    row:SetAttribute("shift-type1", "none")
    row:SetAttribute("shift-type2", "none")
    -- Only a secure state handler can change protected actions in combat.
    row:SetAttribute("_onstate-combat", [[
        self:SetAttribute("type1", newstate == "locked" and "none" or "target")
        self:SetAttribute("type2", newstate == "locked" and "none" or "spell")
    ]])
    RegisterStateDriver(row, "combat", "[combat] locked; ready")
    local highlight = row:CreateTexture(nil, "HIGHLIGHT")
    row.highlight = highlight
    highlight:SetAllPoints()
    highlight:SetColorTexture(.94,.90,1,.18)
    addRowArt(row)
    row:SetScript("OnEnter", function(self)
        if InCombatLockdown() then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        tooltip(self)
        self.elapsed = 0
    end)
    row:SetScript("OnUpdate", function(self, dt)
        if InCombatLockdown() then return end
        if not GameTooltip:IsOwned(self) then return end
        self.elapsed = (self.elapsed or 0) + dt
        if self.elapsed >= 1 then
            self.elapsed = 0
            tooltip(self)
        end
    end)
    row:SetScript("OnLeave", function(self)
        if GameTooltip:IsOwned(self) then GameTooltip:Hide() end
    end)
    row:SetScript("PreClick", function(self, button)
        if InCombatLockdown() then return end
        if button == "RightButton" and not IsShiftKeyDown() and not casting then
            clicked = {guid=self.entry.guid, untilTime=GetTime()+2}
        end
    end)
    row:SetScript("PostClick", function(self, button, down)
        if down or not IsShiftKeyDown() or InCombatLockdown() then return end
        removeRequest(self.entry.guid, true)
    end)
    return row
end

local sequence = 0
local function priority(entry)
    if db.repeatsLast and entry.count > 1 then return 3 end
    if db.warlocksFirst and entry.class == "WARLOCK" then return 1 end
    return 2
end

local function queueOrder(a,b)
    local left, right = priority(a), priority(b)
    if left == right then
        if a.time ~= b.time then return a.time < b.time end
        return a.order < b.order
    end
    return left < right
end

-- Secure buttons cannot be rebound or resized during combat.
render = function()
    if InCombatLockdown() then return end
    local members = roster()
    pruneQueue(members)
    if not window or not enabled() then return end
    table.sort(queue, queueOrder)
    if #queue > 0 then manualOpen = false end
    window:SetHeight(26 + #queue*height)
    window:SetShown(#queue > 0 or manualOpen == true)
    local spell = C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(698)
        or (GetSpellInfo and GetSpellInfo(698)) or "Ritual of Summoning"
    for i, entry in ipairs(queue) do
        local row = rows[i] or makeRow(i)
        rows[i], row.entry = row, entry
        local color = entry.color
        row.label:SetText(entry.name)
        row.label:SetTextColor(color.r, color.g, color.b)
        -- Resolve the requester's current group slot on every roster update.
        row:SetAttribute("unit", members[entry.guid])
        row:SetAttribute("spell2", spell)
        updateIndicator(row)
        row:Show()
        if GameTooltip:IsOwned(row) then tooltip(row) end
    end
    for i = #queue+1, #rows do
        if GameTooltip:IsOwned(rows[i]) then GameTooltip:Hide() end
        rows[i]:Hide()
    end
end

local pendingStatus = Enum and Enum.SummonStatus and Enum.SummonStatus.Pending or 1
local function hasPending(unit)
    return C_IncomingSummon and C_IncomingSummon.HasIncomingSummon(unit)
        and C_IncomingSummon.IncomingSummonStatus(unit) == pendingStatus or false
end

local function updatePending()
    local members, finished = roster(), {}
    for i = #queue, 1, -1 do
        local entry = queue[i]
        local unit = members[entry.guid]
        if unit and UnitIsConnected(unit) then
            local wasPending = entry.pending
            entry.pending = hasPending(unit)
            if wasPending and not entry.pending then
                finished[#finished+1] = entry.guid
            end
        end
    end
    for _, guid in ipairs(finished) do removeRequest(guid, false) end
    refreshIcons()
    for _, row in ipairs(rows) do
        if not InCombatLockdown() and GameTooltip:IsOwned(row) then tooltip(row) end
    end
end

enqueue = function(guid, deferRender)
    local unit = roster()[guid]
    if not unit or not UnitIsConnected(unit) then return end
    local _, class = UnitClass(unit)
    sequence = sequence + 1
    local entry = {
        class=class, order=sequence, group=IsInRaid() and "raid" or "party",
        guid=guid, name=playerName(unit), pending=hasPending(unit), time=GetTime(), count=1, observed=0,
        color=RAID_CLASS_COLORS[class] or {r=1,g=1,b=1},
    }
    queue[#queue+1] = entry
    if not deferRender then render() end
    return entry
end

local function request(guid, received)
    if not guid or (removed[guid] and received and removed[guid] >= received) then return end
    removed[guid] = nil
    local entry = findEntry(guid) or enqueue(guid)
    if not entry then return end
    if received then entry.time = math.min(entry.time, received) end
    entry.observed = entry.observed + 1
    updateCount(entry, entry.observed)
    if entry.observed > 1 and not entry.scheduled then
        entry.scheduled = true
        C_Timer.After(.4, function()
            entry.scheduled = nil
            if findEntry(guid) == entry then
                local age = math.floor(GetTime()-entry.time)
                broadcast("COUNT",guid," "..entry.count.." "..age)
            end
        end)
    end
end

-- Chat lockdown can outlast combat. Save only readable values and use the
-- original line ID to look up missing fields once the client allows it.
local deferred, retryPending = {}, false
local function lookup(api, id)
    if not api or not id then return end
    local ok, value = pcall(api, id)
    if ok and not secret(value) then return value end
end

local function replayChat()
    if InCombatLockdown() then return end
    local waiting = {}
    for _, line in ipairs(deferred) do
        local text = line.text or lookup(chatAPI.GetChatLineText, line.id)
        if not text or matches(text) then
            local guid = line.guid or lookup(chatAPI.GetChatLineSenderGUID, line.id)
            if not guid and line.sender then guid = resolveName(line.sender) end
            if text and guid and roster()[guid] then
                if not db.ignoreOwn or guid ~= UnitGUID("player") then
                    request(guid, line.time)
                end
            elseif line.tries < 6 then
                line.tries = line.tries + 1
                waiting[#waiting+1] = line
            end
        end
    end
    deferred = waiting
    if #waiting > 0 and not retryPending then
        retryPending = true
        C_Timer.After(.5,function()
            retryPending = false
            replayChat()
        end)
    end
end

local function groupChat(text, sender, id, guid)
    if secret(text) then text = nil end
    if secret(guid) then guid = nil end
    if secret(sender) then sender = nil end
    if secret(id) then id = nil end
    if text and not matches(text) then return end
    if text and guid and not InCombatLockdown() then
        if not db.ignoreOwn or guid ~= UnitGUID("player") then request(guid) end
        return
    end
    deferred[#deferred+1] = {text=text, sender=sender, guid=guid, id=id, time=GetTime(), tries=0}
    if not InCombatLockdown() and not retryPending then replayChat() end
end

local function panel(parent, w, h)
    local frame = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    frame:SetSize(w,h)
    frame:SetBackdrop({bgFile=white, edgeFile=white, edgeSize=1})
    frame:SetBackdropColor(.082,.073,.105,.94)
    frame:SetBackdropBorderColor(.31,.29,.36,1)
    return frame
end

local function label(parent, text, x, y)
    local font = parent:CreateFontString(nil,"OVERLAY","GameFontHighlightSmall")
    font:SetPoint("TOPLEFT",x,y)
    font:SetText(text)
    return font
end

local defaults = {warlockOnly=true, warlocksFirst=true, repeatsLast=true, opacity=90, combatOpacity=20, scale=100}

local function fade(combat)
    if not window then return end
    local target = (combat and db.combatOpacity or db.opacity)/100
    local start, elapsed = window:GetAlpha(), 0
    window:SetScript("OnUpdate", function(self, dt)
        elapsed = math.min(1, elapsed + dt/.25)
        self:SetAlpha(start + (target-start)*elapsed)
        if elapsed >= 1 then self:SetScript("OnUpdate", nil) end
    end)
end

local shardCount
local function updateShards()
    if not shardCount then return end
    shardCount:SetText(tostring(bagShards()))
end

local function applyDisplay()
    if InCombatLockdown() then return end
    if not enabled() then
        if window then window:Hide() end
        manualOpen = false
        pending, clicked, casting = nil, nil, nil
        return
    end
    initialize()
    updateShards()
    window:SetScale(db.scale/100)
    fade(false)
    render()
end

local function createSettings()
    local root = CreateFrame("Frame")
    local category = Settings.RegisterCanvasLayoutCategory(root, addon)
    Settings.RegisterAddOnCategory(category)
    local function page(name)
        local frame = CreateFrame("Frame")
        local child = Settings.RegisterCanvasLayoutSubcategory(category, frame, name)
        Settings.RegisterAddOnCategory(child)
        return frame, child
    end
    local display, child = page("Display")
    local phrases = page("Trigger Phrases")
    local output = page("Output Messages")
    settings = child

    local function text(parent, value, x, y, font)
        local line = parent:CreateFontString(nil,"ARTWORK",font or "GameFontHighlight")
        line:SetPoint("TOPLEFT",x,y)
        line:SetText(value)
        return line
    end
    text(root, addon, 16,-16,"GameFontNormalLarge")
    text(root, "A Summon Queue for Minimalists",16,-52)
    text(display, "Display",16,-16,"GameFontNormalLarge")
    local check = CreateFrame("CheckButton",nil,display,"UICheckButtonTemplate")
    check:SetPoint("TOPLEFT",12,-46)
    check:SetChecked(db.warlockOnly)
    text(display,"Only load for Warlock characters",50,-55)
    check:SetScript("OnClick", function(self)
        db.warlockOnly = self:GetChecked() and true or false
        applyDisplay()
    end)

    local priorities = {}
    local function priorityCheck(key, caption, y)
        local toggle = CreateFrame("CheckButton",nil,display,"UICheckButtonTemplate")
        toggle:SetPoint("TOPLEFT",12,y)
        toggle:SetChecked(db[key])
        text(display,caption,50,y-9)
        toggle:SetScript("OnClick",function(self)
            db[key] = self:GetChecked() and true or false
            render()
        end)
        priorities[key] = toggle
    end
    priorityCheck("warlocksFirst","Move Warlocks to the top of the queue",-80)
    priorityCheck("repeatsLast","Move repeat requesters to the bottom of the queue",-114)

    local sliders = {}
    local function slider(key, title, y, low, high, step)
        text(display, title,16,y)
        local value = text(display,db[key].."%",472,y,"GameFontNormal")
        local control = CreateFrame("Slider",nil,display,"BackdropTemplate")
        control:SetPoint("TOPLEFT",200,y+2)
        control:SetSize(252,18)
        control:SetOrientation("HORIZONTAL")
        control:SetMinMaxValues(low,high)
        control:SetValueStep(step)
        control:SetObeyStepOnDrag(true)
        control:SetBackdrop({bgFile=white,edgeFile=white,edgeSize=1})
        control:SetBackdropColor(.08,.07,.11,.9)
        control:SetBackdropBorderColor(.4,.38,.45,1)
        control:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Horizontal")
        control:GetThumbTexture():SetSize(28,28)
        control:SetValue(db[key])
        control:SetScript("OnValueChanged",function(_, n)
            db[key] = math.floor(n+.5)
            value:SetText(db[key].."%")
            if key == "scale" then
                if window and not InCombatLockdown() then window:SetScale(db.scale/100) end
            elseif window then
                window:SetScript("OnUpdate",nil)
                window:SetAlpha((InCombatLockdown() and db.combatOpacity or db.opacity)/100)
            end
        end)
        sliders[key] = control
    end
    slider("opacity","Window opacity",-178,0,100,1)
    slider("combatOpacity","Window combat opacity",-224,0,100,1)
    slider("scale","Window scale",-270,50,200,5)
    local function addResetButton(parent, reset, y, footer)
        parent.OnDefault = reset
        local button = CreateFrame("Button",nil,parent,"UIPanelButtonTemplate")
        button:SetSize(160,26)
        button:SetPoint("TOPLEFT",footer or parent,"TOPLEFT",footer and 348 or 16,y or -326)
        button:SetText("Reset to Defaults")
        button:SetScript("OnClick",reset)
    end
    addResetButton(display, function()
        db.warlockOnly = true
        check:SetChecked(true)
        for key, toggle in pairs(priorities) do
            db[key] = defaults[key]
            toggle:SetChecked(db[key])
        end
        for key, control in pairs(sliders) do control:SetValue(defaults[key]) end
        applyDisplay()
    end)
    local function button(parent, caption, x, y, width, run)
        local b = CreateFrame("Button",nil,parent,"UIPanelButtonTemplate")
        b:SetSize(width,24)
        b:SetPoint("TOPLEFT",x,y)
        b:SetText(caption)
        b:SetScript("OnClick",run)
        return b
    end
    local function field(parent, x, y, width, limit)
        local input = CreateFrame("EditBox",nil,parent,"InputBoxTemplate")
        input:SetPoint("TOPLEFT",x,y)
        input:SetSize(width,26)
        input:SetAutoFocus(false)
        input:SetMaxLetters(limit)
        input:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
        input:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
        return input
    end

    text(phrases,"Trigger Phrases",16,-16,"GameFontNormalLarge")
    text(phrases,"Lua patterns match lowercase chat text. Use lowercase words.",16,-50)
    text(phrases,"^ anchors the start, $ anchors the end. Unanchored text matches anywhere.",16,-72)
    text(phrases,'For help with more complex patterns, search for "Lua pattern matching".',16,-94)
    local ignoreOwn = CreateFrame("CheckButton",nil,phrases,"UICheckButtonTemplate")
    ignoreOwn:SetPoint("TOPLEFT",12,-116)
    ignoreOwn:SetChecked(db.ignoreOwn == true)
    text(phrases,"Ignore my own triggers",50,-125)
    ignoreOwn:SetScript("OnClick",function(self)
        db.ignoreOwn = self:GetChecked() and true or false
    end)
    text(phrases,"Enabled",16,-162,"GameFontNormal")
    text(phrases,"Pattern",104,-162,"GameFontNormal")
    local scroll = CreateFrame("ScrollFrame",nil,phrases,"UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT",16,-184)
    scroll:SetPoint("BOTTOMRIGHT",-36,88)
    local list = CreateFrame("Frame",nil,scroll)
    list:SetSize(510,1)
    scroll:SetScrollChild(list)
    local footer = CreateFrame("Frame",nil,phrases)
    footer:SetPoint("BOTTOMLEFT",0,0)
    footer:SetSize(530,80)
    local status = text(footer,"",16,-4,"GameFontNormal")
    local editors, refresh = {}
    local function createEditor(i)
        local row = CreateFrame("Frame",nil,list)
        row:SetPoint("TOPLEFT",0,-(i-1)*36)
        row:SetSize(510,32)
        local editor = {row=row}
        editors[i] = editor
        local toggle = CreateFrame("CheckButton",nil,row,"UICheckButtonTemplate")
        toggle:SetPoint("TOPLEFT",10,0)
        editor.check = toggle
        toggle:SetScript("OnClick",function(self) editor.rule.enabled = self:GetChecked() and true or false end)
        local input = field(row,88,-3,290,128)
        editor.input = input
        input:SetScript("OnTextChanged", function(self)
            if not editor.rule then return end
            local pattern = self:GetText()
            editor.rule.pattern = pattern
            local ok = pattern ~= "" and pcall(string.find, pattern, pattern)
            toggle:SetEnabled(ok)
            if not ok then
                editor.rule.enabled = false
                toggle:SetChecked(false)
                status:SetText("|cffff8888Enter a valid Lua pattern, then enable it.|r")
            else
                status:SetText("Changes saved")
            end
        end)
        button(row,"Remove",402,-3,90,function()
            table.remove(db.rules,i)
            refresh()
        end)
    end
    refresh = function()
        for i=#editors+1,#db.rules do createEditor(i) end
        for i, editor in ipairs(editors) do
            local rule = db.rules[i]
            editor.rule = rule
            editor.row:SetShown(rule ~= nil)
            if rule then
                editor.check:SetChecked(rule.enabled)
                editor.input:SetText(rule.pattern)
                editor.input:SetCursorPosition(0)
            end
        end
        list:SetHeight(math.max(1,#db.rules*36))
        status:SetText("")
    end
    button(footer,"Add Pattern",16,-34,132,function()
        table.insert(db.rules,{pattern="",enabled=false})
        refresh()
        editors[#db.rules].input:SetFocus()
        C_Timer.After(0,function()
            scroll:SetVerticalScroll(scroll:GetVerticalScrollRange())
        end)
    end)
    addResetButton(phrases,function()
        db.ignoreOwn = false
        ignoreOwn:SetChecked(false)
        db.rules = defaultRules()
        refresh()
        scroll:SetVerticalScroll(0)
    end,-34,footer)
    refresh()

    text(output,"Output Messages",16,-16,"GameFontNormalLarge")
    text(output,"Summon announcement",16,-56,"GameFontNormal")
    local template = field(output,22,-82,485,240)
    template:SetText(db.output)
    template:SetCursorPosition(0)
    local manual = CreateFrame("CheckButton",nil,output,"UICheckButtonTemplate")
    manual:SetPoint("TOPLEFT",12,-114)
    manual:SetChecked(db.announceManual)
    text(output,"Announce manual summons for players outside the queue",50,-123)
    manual:SetScript("OnClick",function(self)
        db.announceManual = self:GetChecked() and true or false
    end)
    text(output,"{target}     Player being summoned",16,-170)
    text(output,"{shards}    Number of Soul Shards in your bags",16,-198)
    text(output,"{zone}       Your current zone",16,-226)
    text(output,"{subzone}  Your current subzone",16,-254)
    local function saveOutput(self)
        local body = strtrim(self:GetText()):gsub("^%[SwiftSummon%]%s*", "")
        db.output = body ~= "" and body or defaultOutput
    end
    template:SetScript("OnTextChanged",saveOutput)
    template:SetScript("OnEditFocusLost",function(self) self:SetText(db.output) end)
    addResetButton(output,function()
        db.output = defaultOutput
        db.announceManual = true
        manual:SetChecked(true)
        template:SetText(db.output)
    end,-316)

end


initialize = function()
    if window or InCombatLockdown() then return end
    window = panel(UIParent, width, 26)
    window:Hide()
    window:SetMovable(true)
    window:SetClampedToScreen(true)
    window:SetPoint("TOPLEFT", UIParent, "CENTER", position.x or 180, position.y or 120)
    local bar = CreateFrame("Frame", nil, window)
    bar:SetPoint("TOPLEFT",1,-1)
    bar:SetSize(width-2,24)
    local bg = bar:CreateTexture(nil,"BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(.19,.17,.23,1)
    local title = label(bar,"SwiftSummon",8,-6)
    title:SetTextColor(1,1,1)
    local divider = bar:CreateFontString(nil,"OVERLAY","GameFontHighlightSmall")
    divider:SetPoint("LEFT",title,"RIGHT",4,0)
    divider:SetText("||")
    divider:SetTextColor(1,1,1,.2)
    shardCount = bar:CreateFontString(nil,"OVERLAY","GameFontHighlightSmall")
    shardCount:SetPoint("LEFT",divider,"RIGHT",4,0)
    shardCount:SetTextColor(.82,.72,1)
    bar:EnableMouse(true)
    bar:RegisterForDrag("LeftButton")
    bar:SetScript("OnDragStart", function()
        if not InCombatLockdown() then window:StartMoving() end
    end)
    bar:SetScript("OnDragStop", function()
        if InCombatLockdown() then return end
        window:StopMovingOrSizing()
        local x,y = UIParent:GetCenter()
        local scale = window:GetScale()
        position.x, position.y = window:GetLeft()-x/scale, window:GetTop()-y/scale
        window:ClearAllPoints()
        window:SetPoint("TOPLEFT", UIParent, "CENTER", position.x, position.y)
    end)
    window:SetAlpha(db.opacity/100)
    local gear = CreateFrame("Button", nil, bar)
    gear:SetSize(24,24)
    gear:SetPoint("RIGHT",-1,0)
    local icon = gear:CreateTexture(nil,"ARTWORK")
    icon:SetSize(19,19)
    icon:SetPoint("CENTER")
    icon:SetTexture("Interface\\AddOns\\SwiftSummon\\Media\\cogs.tga")
    icon:SetAlpha(.8)
    gear:SetScript("OnEnter", function() icon:SetAlpha(1) end)
    gear:SetScript("OnLeave", function() icon:SetAlpha(.8) end)
    gear:SetScript("OnClick", function() Settings.OpenToCategory(settings:GetID()) end)
end

events:RegisterEvent("ADDON_LOADED")
events:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        if ... ~= addon then return end
        self:UnregisterEvent(event)
        SwiftSummonDB = SwiftSummonDB or {}
        SwiftSummonCharacterDB = SwiftSummonCharacterDB or {}
        position = SwiftSummonCharacterDB
        db = SwiftSummonDB
        for key, value in pairs(defaults) do
            if db[key] == nil then db[key] = value end
        end
        migrateRules()
        db.output = db.output or defaultOutput
        if db.announceManual == nil then db.announceManual = true end
        createSettings()
        SLASH_SWIFTSUMMON1, SLASH_SWIFTSUMMON2, SLASH_SWIFTSUMMON3 = "/ss", "/swift", "/swiftsummon"
        SlashCmdList.SWIFTSUMMON = function(message)
            if normalize(message) == "sync" then
                if probe then return end
                probe = {}
                broadcast("PING", UnitGUID("player"))
                C_Timer.After(3, function()
                    local names = {}
                    for _, name in pairs(probe) do names[#names+1] = name end
                    table.sort(names)
                    DEFAULT_CHAT_FRAME:AddMessage(tag..(#names > 0 and "Sync replies from "..table.concat(names,", ") or "No sync replies received.").."|r")
                    probe = nil
                end)
                return
            end
            if not enabled() then Settings.OpenToCategory(settings:GetID()) return end
            if normalize(message) ~= "" then return end
            manualOpen = not manualOpen
            render()
        end
        local register = chatAPI.RegisterAddonMessagePrefix or RegisterAddonMessagePrefix
        register(prefix)
        local addFilter = ChatFrame_AddMessageEventFilter or (ChatFrameUtil and ChatFrameUtil.AddMessageEventFilter)
        for _, name in ipairs(groupEvents) do
            self:RegisterEvent(name)
            if addFilter then addFilter(name, colorAnnouncement) end
        end
        if C_IncomingSummon then self:RegisterEvent("INCOMING_SUMMON_CHANGED") end
        for _, name in ipairs({"BAG_UPDATE_DELAYED", "PLAYER_LOGIN", "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "GROUP_ROSTER_UPDATE", "UNIT_CONNECTION",
            "CHAT_MSG_ADDON", "UNIT_SPELLCAST_SENT", "UNIT_SPELLCAST_START",
            "UNIT_SPELLCAST_CHANNEL_START", "UNIT_SPELLCAST_CHANNEL_STOP",
            "UNIT_SPELLCAST_STOP", "UNIT_SPELLCAST_FAILED", "UNIT_SPELLCAST_INTERRUPTED"}) do
            self:RegisterEvent(name)
        end
    elseif event == "PLAYER_REGEN_DISABLED" then
        for _, row in ipairs(rows) do
            if GameTooltip:IsOwned(row) then GameTooltip:Hide() end
            row.highlight:SetAlpha(0)
        end
        fade(true)
    elseif event == "PLAYER_REGEN_ENABLED" or event == "PLAYER_LOGIN" then
        replayChat()
        checkGroup()
        for _, row in ipairs(rows) do row.highlight:SetAlpha(1) end
        applyDisplay()
    elseif event == "INCOMING_SUMMON_CHANGED" then
        updatePending()
    elseif event == "BAG_UPDATE_DELAYED" then
        updateShards()
    elseif event == "CHAT_MSG_ADDON" then
        local key, payload, distribution, sender = ...
        if not secret(key) and not secret(payload) and not secret(distribution) and not secret(sender) then
            receive(key, payload, distribution, sender)
        end
    elseif event:match("^UNIT_SPELLCAST") then
        if enabled() then spellEvent(event, ...) end
    elseif event:match("^CHAT_MSG") then
        groupChat((...), select(2,...), select(11,...), select(12,...))
    else
        local members = roster()
        checkGroup()
        local changedUnit, connected = ...
        local disconnected
        if event == "UNIT_CONNECTION" and not connected then disconnected = UnitGUID(changedUnit) end
        pruneQueue(members, disconnected)
        for guid, unit in pairs(members) do
            if guid == disconnected or not UnitIsConnected(unit) then members[guid] = nil end
        end
        for guid in pairs(removed) do if not members[guid] then removed[guid] = nil end end
        for caster, state in pairs(active) do
            if not members[caster] or not members[state.guid] then active[caster] = nil end
        end
        render()
    end
end)
