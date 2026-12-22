local ADDON_NAME = ...
if type(ADDON_NAME) ~= "string" or ADDON_NAME == "" then
    ADDON_NAME = "AMCW"
end
local ADDON_VERSION = 6
local TEXTURE = "Interface\\AddOns\\" .. ADDON_NAME .. "\\Media\\watch_badge.tga"
local TEXTURE_RANKS_DIR = "Interface\\AddOns\\" .. ADDON_NAME .. "\\Media\\Ranks\\"
local GUILD_KEYS = { "night", "day", "twilight" }
local DEFAULT_GUILDS = { "Ночная Стража", "Дневная Стража", "Сумеречная стража" }
local DEFAULTS = {
    enabled = true,
    size = 28,
    offsetY = 8,
    alpha = 1,
    interpolation = true,
    smoothSpeed = 20,
    scaleWithPlate = true,
    hideInCombat = false,
    iconSet = "standard",
}
local KNOWN_TTL = 120 * 24 * 60 * 60
local REFRESH_INTERVAL = 0.12
local SCAN_INTERVAL = 0.25
local OVERLAY_TEXTURE = "Interface\\TargetingFrame\\UI-TargetingFrame-Flash"
local NAMEPLATE_BORDER_TEXTURE = "Interface\\Tooltips\\Nameplate-Border"

local db
local trackedGuilds = {}
local ownGuildMembers = {}
local plateList = {}
local knownPlates = {}
local plateMarkers = {}
local activeMarkers = {}
local markerPool = {}
local testMarkerFrame
local testMarkerExpires = 0
local optionsPanel
local optionRefresh
local updatingOptions = false
local nextScan = 0
local nextNameRefresh = 0
local lastWorldChildren = -1
local lastRosterRequest = 0
local nextRosterRefresh = 0
local forcingCvar = false
local vHidden = false
local plateBuffsSuppressed = false
local plateBuffsOriginal = nil

local function Trim(s)
    s = s:gsub("^%s+", "")
    s = s:gsub("%s+$", "")
    return s
end

local function LowerText(s)
    s = s:gsub("\208([\144-\159])", function(c)
        return "\208" .. string.char(string.byte(c) + 32)
    end)
    s = s:gsub("\208([\160-\175])", function(c)
        return "\209" .. string.char(string.byte(c) - 32)
    end)
    s = s:gsub("\208\129", "\209\145")
    local lower = strlower or string.lower
    return lower(s)
end

local function CleanText(text)
    if not text then return nil end
    text = text:gsub("|c%x%x%x%x%x%x%x%x", "")
    text = text:gsub("|r", "")
    text = text:gsub("|T.-|t", "")
    text = text:gsub("|A.-|a", "")
    text = text:gsub("\194\160", " ")
    text = Trim(text)
    if text == "" then return nil end
    return text
end

local function NormalizeGuild(name)
    name = CleanText(name) or ""
    name = LowerText(name)
    name = name:gsub("%s+", "")
    return name
end

local function NormalizePlayer(name)
    if not name then return "" end
    name = CleanText(name) or ""
    name = name:match("^([^%-]+)") or name
    name = LowerText(name)
    name = name:gsub("%s+", "")
    return name
end

local function Clamp(value, low, high)
    if value < low then return low end
    if value > high then return high end
    return value
end

local function Round(value)
    return math.floor(value + 0.5)
end

local function WBPrint(message)
    print("|cffc08040WatchBadges|r: " .. tostring(message))
end

local function GetPlateBuffsCore()
    local LibStub = _G.LibStub
    if not LibStub then return nil end
    local AceAddon = LibStub("AceAddon-3.0", true)
    if not AceAddon then return nil end
    return AceAddon:GetAddon("PlateBuffs", true)
end

local function SuppressPlateBuffsUnknown()
    if not db or not db.enabled then return end
    local core = GetPlateBuffsCore()
    if not core or not core.db or not core.db.profile then return end
    if not plateBuffsSuppressed then
        plateBuffsOriginal = core.db.profile.unknownSpellDataIcon
        if plateBuffsOriginal == nil then
            plateBuffsOriginal = true
        end
        plateBuffsSuppressed = true
    end
    if core.db.profile.unknownSpellDataIcon then
        core.db.profile.unknownSpellDataIcon = false
        if core.ResetAllPlateIcons then
            pcall(core.ResetAllPlateIcons, core)
        end
    end
end

local function RestorePlateBuffsUnknown()
    if not plateBuffsSuppressed then return end
    local core = GetPlateBuffsCore()
    if core and core.db and core.db.profile and plateBuffsOriginal ~= nil then
        core.db.profile.unknownSpellDataIcon = plateBuffsOriginal
    end
    plateBuffsSuppressed = false
    plateBuffsOriginal = nil
end

local function RebuildTrackedGuilds()
    trackedGuilds = {}
    for i = 1, #db.guilds do
        local raw = db.guilds[i]
        local key = NormalizeGuild(raw)
        if key ~= "" then
            trackedGuilds[key] = raw
        end
    end
end

local function IsTrackedGuild(guildName)
    if not guildName then return false end
    local key = NormalizeGuild(guildName)
    return key ~= "" and trackedGuilds[key] ~= nil
end

local function SetShowFriendsCVar(value)
    if forcingCvar then return end
    value = tostring(value or "0")
    if GetCVar("nameplateShowFriends") ~= value then
        forcingCvar = true
        pcall(SetCVar, "nameplateShowFriends", value)
        forcingCvar = false
    end
end

local function HidePlateVisual(plate)
    if plate:GetAlpha() ~= 0 then
        plate:SetAlpha(0)
    end
    local unitFrame = plate.UnitFrame
    if unitFrame and unitFrame:IsShown() then
        unitFrame:Hide()
    end
    plate.wbHiddenByUs = true
end

local function RestorePlateVisual(plate)
    if plate:GetAlpha() ~= 1 then
        plate:SetAlpha(1)
    end
    local unitFrame = plate.UnitFrame
    if unitFrame and not unitFrame:IsShown() then
        unitFrame:Show()
    end
    plate.wbHiddenByUs = nil
end

local function RestoreHiddenPlates()
    for i = 1, #plateList do
        local plate = plateList[i]
        if plate.wbHiddenByUs then
            RestorePlateVisual(plate)
        end
    end
end

local function EnforceNameplateCVar()
    if not db or not db.enabled then return end
    SetShowFriendsCVar("1")
end

local function SetAddonEnabled(enabled)
    db.enabled = enabled and true or false
    vHidden = false
    if db.enabled then
        EnforceNameplateCVar()
        SuppressPlateBuffsUnknown()
        nextScan = 0
        nextNameRefresh = 0
    else
        RestorePlateBuffsUnknown()
        RestoreHiddenPlates()
        SetShowFriendsCVar(db.baseShowFriends or "0")
    end
end

local function InitDB()
    local hadExisting = type(WatchBadgesDB) == "table" and WatchBadgesDB.enabled ~= nil
    local previousVersion = hadExisting and (tonumber(WatchBadgesDB.version) or 1) or nil

    WatchBadgesDB = WatchBadgesDB or {}
    db = WatchBadgesDB

    for key, value in pairs(DEFAULTS) do
        if db[key] == nil then
            db[key] = value
        end
    end

    if previousVersion == nil then
        db.version = ADDON_VERSION
        if db.baseShowFriends == nil then
            db.baseShowFriends = hadExisting and "0" or (GetCVar("nameplateShowFriends") or "0")
        end
    elseif previousVersion < ADDON_VERSION then
        db.version = ADDON_VERSION
        if db.baseShowFriends == nil then
            db.baseShowFriends = (previousVersion == 1 and hadExisting) and "0" or "0"
        end
        db.enabled = true
    elseif db.baseShowFriends == nil then
        db.baseShowFriends = GetCVar("nameplateShowFriends") or "0"
    end

    db.hidePlates = nil

    if type(db.guilds) ~= "table" then
        db.guilds = {}
        for i = 1, #DEFAULT_GUILDS do
            db.guilds[i] = DEFAULT_GUILDS[i]
        end
    end

    local cleanedGuilds = {}
    for i = 1, #db.guilds do
        local name = CleanText(tostring(db.guilds[i] or ""))
        if name and NormalizeGuild(name) ~= "" then
            cleanedGuilds[#cleanedGuilds + 1] = name
        end
    end
    db.guilds = cleanedGuilds

    if type(db.known) ~= "table" then
        db.known = {}
    end

    local now = time()
    for key, record in pairs(db.known) do
        if type(record) ~= "table" or type(record.seen) ~= "number" or (now - record.seen) > KNOWN_TTL then
            db.known[key] = nil
        end
    end

    db.size = Clamp(Round(tonumber(db.size) or DEFAULTS.size), 12, 64)
    db.offsetY = Clamp(Round(tonumber(db.offsetY) or DEFAULTS.offsetY), 0, 80)
    db.alpha = Clamp(tonumber(db.alpha) or DEFAULTS.alpha, 0.1, 1)
    db.smoothSpeed = Clamp(Round(tonumber(db.smoothSpeed) or DEFAULTS.smoothSpeed), 4, 40)
    db.enabled = db.enabled and true or false
    db.interpolation = db.interpolation and true or false
    db.scaleWithPlate = db.scaleWithPlate and true or false
    db.hideInCombat = db.hideInCombat and true or false
    if db.iconSet ~= "ranks" then
        db.iconSet = "standard"
    end

    RebuildTrackedGuilds()
end

local function RefreshOwnGuildRoster()
    ownGuildMembers = {}
    local guildName = GetGuildInfo("player")
    if not guildName or not IsTrackedGuild(guildName) then
        return
    end

    local total = GetNumGuildMembers() or 0
    for i = 1, total do
        local name, rank = GetGuildRosterInfo(i)
        if name then
            local key = NormalizePlayer(name)
            if key ~= "" then
                ownGuildMembers[key] = {
                    guild = guildName,
                    rank = rank or "",
                }
            end
        end
    end
end

local function RequestGuildRoster(force)
    local inGuild = (IsInGuild and IsInGuild()) or GetGuildInfo("player")
    if not inGuild then return end
    local now = GetTime()
    if not force and (now - lastRosterRequest) < 15 then
        return
    end
    lastRosterRequest = now
    GuildRoster()
end

local function SetKnown(name, guildName, rankName)
    local key = NormalizePlayer(name)
    if key == "" then return end
    db.known[key] = {
        name = CleanText(name) or name,
        guild = guildName,
        rank = rankName or "",
        seen = time(),
    }
end

local function RemoveKnown(name)
    local key = NormalizePlayer(name)
    if key ~= "" then
        db.known[key] = nil
    end
end

local function IsMemberKey(key)
    if not key or key == "" then return false end
    return ownGuildMembers[key] ~= nil or db.known[key] ~= nil
end

local function GetMemberInfo(key)
    if not key or key == "" then return nil, nil end
    local own = ownGuildMembers[key]
    if own then
        return own.guild, own.rank or ""
    end
    local known = db.known[key]
    if known then
        return known.guild, known.rank or ""
    end
    return nil, nil
end

local function GetGuildVariant(guildName)
    if not guildName then return 0 end
    local key = NormalizeGuild(guildName)
    if string.find(key, "дневн", 1, true) then return 1 end
    if string.find(key, "сумереч", 1, true) then return 2 end
    return 0
end

local function GetRankVariant(rankName)
    if not rankName or rankName == "" then return 0 end
    local key = LowerText(CleanText(rankName) or "")
    key = key:gsub("%s+", ""):gsub("%.", "")
    if string.find(key, "ио", 1, true) or string.find(key, "acting", 1, true) or string.find(key, "исполняющ", 1, true) then
        return 0
    end
    if string.find(key, "мл", 1, true) or string.find(key, "младш", 1, true) or string.find(key, "lance", 1, true) then
        return 1
    end
    if string.find(key, "капитан", 1, true) or string.find(key, "captain", 1, true) then
        return 5
    end
    if string.find(key, "лейтенант", 1, true) or string.find(key, "lieutenant", 1, true) then
        return 4
    end
    if string.find(key, "сержант", 1, true) or string.find(key, "sergeant", 1, true) then
        return 3
    end
    if string.find(key, "констебль", 1, true) or string.find(key, "constable", 1, true) then
        return 2
    end
    return 0
end

local function FindMemberKey(text)
    if not text then return nil end
    local cleaned = CleanText(text)
    if not cleaned then return nil end
    local full = NormalizePlayer(cleaned)
    if IsMemberKey(full) then
        return full
    end
    for token in cleaned:gmatch("[^%s<>%(%)%[%]{},%.\r\n]+") do
        local key = NormalizePlayer(token)
        if key ~= "" and IsMemberKey(key) then
            return key
        end
    end
    return nil
end

local function TextMatchesKey(text, targetKey)
    if not text or not targetKey or targetKey == "" then return false end
    local cleaned = CleanText(text)
    if not cleaned then return false end
    if NormalizePlayer(cleaned) == targetKey then return true end
    local withoutLevel = cleaned:gsub("%[%d+%]", ""):gsub("%[%?%?%]", "")
    if NormalizePlayer(withoutLevel) == targetKey then return true end
    for token in cleaned:gmatch("[^%s<>%(%)%[%]{},%.\r\n]+") do
        if NormalizePlayer(token) == targetKey then
            return true
        end
    end
    return false
end

local function ScanUnit(unit)
    if not unit or not UnitExists(unit) then return end
    if not UnitIsPlayer(unit) then return end
    local name = UnitName(unit)
    if not name then return end
    local guild, rank = GetGuildInfo(unit)
    if not guild or guild == "" then
        RemoveKnown(name)
        return
    end
    if IsTrackedGuild(guild) then
        SetKnown(name, guild, rank)
    else
        RemoveKnown(name)
    end
end

local function ScanGroupUnits()
    ScanUnit("player")
    local raidCount = GetNumRaidMembers() or 0
    if raidCount > 0 then
        for i = 1, raidCount do
            ScanUnit("raid" .. i)
        end
    else
        local partyCount = GetNumPartyMembers() or 0
        for i = 1, partyCount do
            ScanUnit("party" .. i)
        end
    end
end

local function ScanActiveUnits()
    ScanUnit("player")
    ScanUnit("target")
    ScanUnit("mouseover")
    ScanUnit("focus")
    ScanGroupUnits()
end

local function GetFontStringText(fontString)
    if not fontString or not fontString.GetObjectType or not fontString.IsShown then
        return nil
    end
    if fontString:GetObjectType() ~= "FontString" then return nil end
    if not fontString:IsShown() then return nil end
    local text = CleanText(fontString:GetText())
    if not text then return nil end
    if text == "??" then return nil end
    if text:match("^[%d%s%+%-%.,/%%:]+$") then return nil end
    return text
end

local function GetPlateName(plate)
    local unitFrame = plate.UnitFrame
    if unitFrame and unitFrame.UnitName and unitFrame.UnitName ~= "" then
        local text = CleanText(unitFrame.UnitName)
        if text and text ~= "??" then
            return text
        end
    end

    local extended = plate.extended
    if extended and extended.regions and extended.regions.name then
        local text = GetFontStringText(extended.regions.name)
        if text then return text end
    end

    local aloft = plate.aloftData
    if aloft and aloft.nameTextRegion then
        local text = GetFontStringText(aloft.nameTextRegion)
        if text then return text end
    end

    local defaultRegion = select(7, plate:GetRegions())
    local text = GetFontStringText(defaultRegion)
    if text then return text end

    local regions = { plate:GetRegions() }
    local best
    for i = 1, #regions do
        local region = regions[i]
        if region.GetObjectType and region:GetObjectType() == "FontString" then
            local candidate = GetFontStringText(region)
            if candidate then
                if FindMemberKey(candidate) then
                    return candidate
                end
                if not best then
                    best = candidate
                end
            end
        end
    end
    return best
end

local function IsNameplateFrame(frame)
    if not frame or frame == WorldFrame then return false end
    if frame:GetParent() ~= WorldFrame then return false end
    if frame:GetObjectType() ~= "Frame" then return false end
    if frame:GetName() then return false end
    local id = frame:GetID()
    if id and id ~= 0 then return false end
    if frame:GetNumRegions() < 3 then return false end

    local children = { frame:GetChildren() }
    for i = 1, #children do
        if children[i]:GetObjectType() == "StatusBar" then
            return true
        end
    end

    local first = select(1, frame:GetRegions())
    if first and first.GetTexture then
        local texture = first:GetTexture()
        if texture == OVERLAY_TEXTURE or texture == NAMEPLATE_BORDER_TEXTURE then
            return true
        end
    end
    return false
end

local function GetPlateHealthBar(plate)
    local bar = plate.wbHealthBar
    if bar then return bar end
    local children = { plate:GetChildren() }
    for i = 1, #children do
        local child = children[i]
        if child:GetObjectType() == "StatusBar" then
            plate.wbHealthBar = child
            return child
        end
    end
    return nil
end

local function IsFriendlyReactionColor(r, g, b)
    if not r or not g or not b then return false end
    if r < 0.15 and b > 0.85 and g < 0.15 then return true end
    if r < 0.15 and g > 0.85 and b < 0.15 then return true end
    return false
end

local function IsFriendlyNameColor(r, g, b)
    if not r or not g or not b then return false end
    if b > 0.5 and b > r + 0.12 and b > g + 0.05 then return true end
    if g > 0.5 and g > r + 0.12 and g > b + 0.12 then return true end
    return false
end

local function IsFriendlyPlate(plate)
    local unitFrame = plate.UnitFrame
    if unitFrame then
        if unitFrame.UnitType then
            return string.find(unitFrame.UnitType, "FRIENDLY", 1, true) == 1
        end
        local elvHealth = unitFrame.oldHealthBar
        if elvHealth and elvHealth.GetStatusBarColor then
            local r, g, b = elvHealth:GetStatusBarColor()
            if IsFriendlyReactionColor(r, g, b) then return true end
        end
    end

    local bar = GetPlateHealthBar(plate)
    if bar and bar.GetStatusBarColor then
        local r, g, b = bar:GetStatusBarColor()
        if IsFriendlyReactionColor(r, g, b) then return true end
    end

    if not unitFrame then
        local nameRegion = select(7, plate:GetRegions())
        if nameRegion and nameRegion.GetTextColor then
            local r, g, b = nameRegion:GetTextColor()
            if IsFriendlyNameColor(r, g, b) then return true end
        end
    end
    return false
end

local function ScanWorldPlates(now)
    local count = WorldFrame:GetNumChildren()
    local children = { WorldFrame:GetChildren() }
    local foundNew = false
    for i = 1, #children do
        local frame = children[i]
        if not knownPlates[frame] and IsNameplateFrame(frame) then
            knownPlates[frame] = true
            plateList[#plateList + 1] = frame
            foundNew = true
        end
    end
    if foundNew then
        nextNameRefresh = 0
    end

    for i = #plateList, 1, -1 do
        local plate = plateList[i]
        if plate:GetParent() ~= WorldFrame then
            knownPlates[plate] = nil
            table.remove(plateList, i)
            local marker = plateMarkers[plate]
            if marker then
                marker.dying = true
            end
        end
    end

    lastWorldChildren = count
    nextScan = (now or GetTime()) + SCAN_INTERVAL
end

local function RefreshPlateNames(now)
    for i = 1, #plateList do
        local plate = plateList[i]
        if plate:IsShown() and plate:GetParent() == WorldFrame then
            local name = GetPlateName(plate)
            if name then
                plate.wbName = name
                plate.wbKey = FindMemberKey(name)
            else
                plate.wbName = nil
                plate.wbKey = nil
            end
        else
            plate.wbName = nil
            plate.wbKey = nil
        end
    end
    nextNameRefresh = now + REFRESH_INTERVAL
end

local function IsPlateEligible(plate)
    return plate and plate.wbKey and IsMemberKey(plate.wbKey) or false
end

local function UpdatePlateVisibility()
    local baseShowsFriends = (db.baseShowFriends == "1")
    local targetName = UnitName("target")
    local targetKey = targetName and NormalizePlayer(targetName) or ""
    for i = 1, #plateList do
        local plate = plateList[i]
        if plate:IsShown() and plate:GetParent() == WorldFrame then
            local hide = false
            if IsFriendlyPlate(plate) then
                local isTarget = plate.wbName and TextMatchesKey(plate.wbName, targetKey)
                if isTarget then
                    hide = false
                elseif vHidden then
                    hide = true
                elseif not baseShowsFriends then
                    hide = not IsPlateEligible(plate)
                end
            end
            if hide then
                HidePlateVisual(plate)
            elseif plate.wbHiddenByUs then
                RestorePlateVisual(plate)
            end
        end
    end
end

local function GetMarkerSize(plate)
    local size = db.size
    if db.scaleWithPlate then
        local uiScale = UIParent:GetEffectiveScale()
        local plateScale = plate:GetEffectiveScale()
        if uiScale and uiScale > 0 and plateScale then
            local plateWidth = (plate:GetWidth() or 100) * (plateScale / uiScale)
            size = Clamp(plateWidth * (db.size / 100), 10, db.size * 1.6)
        end
    end
    return size
end

local function ApplyMarkerStyle(marker, styleKey, texturePath, left, right, top, bottom)
    local frame = marker.frame
    if not frame or not frame.texture then return end
    if marker.styleKey ~= styleKey then
        frame.texture:SetTexture(texturePath)
        frame.texture:SetTexCoord(left, right, top, bottom)
        marker.styleKey = styleKey
    end
end

local function GetRankTexturePath(row, col)
    local guildKey = GUILD_KEYS[row + 1] or "night"
    return TEXTURE_RANKS_DIR .. guildKey .. "_" .. col .. ".tga"
end

local function ApplyMemberStyle(marker, key)
    if db.iconSet ~= "ranks" then
        ApplyMarkerStyle(marker, "standard", TEXTURE, 0, 1, 0, 1)
        return
    end
    local guildName, rankName = GetMemberInfo(key)
    local row = GetGuildVariant(guildName)
    local col = GetRankVariant(rankName)
    ApplyMarkerStyle(marker, "r" .. row .. "c" .. col, GetRankTexturePath(row, col), 0, 1, 0, 1)
end

local function CreateMarkerFrame()
    local frame = CreateFrame("Frame", nil, UIParent)
    frame:SetFrameStrata("BACKGROUND")
    frame:SetFrameLevel(0)
    frame:EnableMouse(false)
    local texture = frame:CreateTexture(nil, "ARTWORK")
    texture:SetAllPoints(frame)
    texture:SetTexture(TEXTURE)
    texture:SetBlendMode("BLEND")
    texture:SetTexCoord(0, 1, 0, 1)
    frame.texture = texture
    frame:Hide()
    return frame
end

local function AcquireMarker(plate)
    local frame = table.remove(markerPool)
    if not frame then
        frame = CreateMarkerFrame()
    end
    local marker = {
        frame = frame,
        plate = plate,
        curSize = db.size,
        curAlpha = 0,
        targetSize = db.size,
        targetAlpha = 0,
        anchorOffset = db.offsetY,
        dying = false,
        missingSince = nil,
        initialized = false,
    }
    plateMarkers[plate] = marker
    activeMarkers[#activeMarkers + 1] = marker
    frame:SetFrameStrata("BACKGROUND")
    frame:SetFrameLevel(0)
    frame:ClearAllPoints()
    frame:SetPoint("BOTTOM", plate, "TOP", 0, db.offsetY)
    frame:SetWidth(db.size)
    frame:SetHeight(db.size)
    frame:SetAlpha(0)
    frame:Show()
    return marker
end

local function ReleaseMarker(marker)
    local frame = marker.frame
    if frame then
        frame:Hide()
        frame:ClearAllPoints()
        frame:SetAlpha(1)
    end
    if marker.plate and plateMarkers[marker.plate] == marker then
        plateMarkers[marker.plate] = nil
    end
    marker.plate = nil
    marker.frame = nil
    if frame then
        markerPool[#markerPool + 1] = frame
    end
end

local function ShowTestMarker()
    if not testMarkerFrame then
        testMarkerFrame = CreateMarkerFrame()
    end
    testMarkerFrame:SetFrameStrata("MEDIUM")
    testMarkerFrame:SetFrameLevel(50)
    testMarkerExpires = GetTime() + 5
    testMarkerFrame:Show()
    WBPrint("тестовый значок показан на 5 секунд.")
end

local function UpdateTestMarker(now)
    if not testMarkerFrame or not testMarkerFrame:IsShown() then return end
    if now >= testMarkerExpires or not db.enabled then
        testMarkerFrame:Hide()
        return
    end
    local texture = testMarkerFrame.texture
    if db.iconSet == "ranks" then
        texture:SetTexture(GetRankTexturePath(0, 5))
        texture:SetTexCoord(0, 1, 0, 1)
    else
        texture:SetTexture(TEXTURE)
        texture:SetTexCoord(0, 1, 0, 1)
    end
    local x = UIParent:GetWidth() * 0.5
    local y = UIParent:GetHeight() * 0.62
    testMarkerFrame:ClearAllPoints()
    testMarkerFrame:SetPoint("CENTER", UIParent, "BOTTOMLEFT", x, y)
    testMarkerFrame:SetWidth(db.size)
    testMarkerFrame:SetHeight(db.size)
    testMarkerFrame:SetAlpha(db.alpha)
end

local function UpdateMarkers(now, elapsed)
    if now >= nextScan or WorldFrame:GetNumChildren() ~= lastWorldChildren then
        ScanWorldPlates(now)
    end
    if now >= nextNameRefresh then
        RefreshPlateNames(now)
    end
    UpdatePlateVisibility()

    local inCombat = db.hideInCombat and InCombatLockdown()

    for i = 1, #plateList do
        local plate = plateList[i]
        local marker = plateMarkers[plate]
        local shown = plate:IsShown() and plate:GetParent() == WorldFrame
        if shown and IsPlateEligible(plate) then
            if not marker then
                marker = AcquireMarker(plate)
            end
            marker.dying = false
            marker.missingSince = nil
            ApplyMemberStyle(marker, plate.wbKey)
            if marker.anchorOffset ~= db.offsetY and marker.frame then
                marker.frame:ClearAllPoints()
                marker.frame:SetPoint("BOTTOM", plate, "TOP", 0, db.offsetY)
                marker.anchorOffset = db.offsetY
            end

            local size = GetMarkerSize(plate)
            if not marker.initialized then
                marker.curSize = size
                marker.curAlpha = 0
                marker.initialized = true
            end
            marker.targetSize = size
            marker.targetAlpha = inCombat and 0 or db.alpha
        elseif marker then
            if shown then
                marker.dying = true
            elseif marker.missingSince == nil then
                marker.missingSince = now
            elseif now - marker.missingSince >= 0.12 then
                marker.dying = true
            end
        end
    end

    local alphaFactor = 1
    if db.interpolation then
        alphaFactor = 1 - math.exp(-(db.smoothSpeed or 20) * elapsed)
    end
    local dyingFactor = db.interpolation and (1 - math.exp(-35 * elapsed)) or 1

    for i = #activeMarkers, 1, -1 do
        local marker = activeMarkers[i]
        if marker.dying then
            marker.targetAlpha = 0
        end

        local frame = marker.frame
        if marker.initialized and frame then
            marker.curSize = marker.targetSize
            local factor = marker.dying and dyingFactor or alphaFactor
            marker.curAlpha = marker.curAlpha + (marker.targetAlpha - marker.curAlpha) * factor
            local alpha = Clamp(marker.curAlpha, 0, 1)

            if marker.dying and alpha <= 0.02 then
                ReleaseMarker(marker)
                table.remove(activeMarkers, i)
            else
                frame:SetWidth(marker.curSize)
                frame:SetHeight(marker.curSize)
                frame:SetAlpha(alpha)
                if (not marker.dying) and marker.targetAlpha <= 0.005 and alpha <= 0.01 then
                    if frame:IsShown() then
                        frame:Hide()
                    end
                elseif not frame:IsShown() then
                    frame:Show()
                end
            end
        elseif marker.dying then
            ReleaseMarker(marker)
            table.remove(activeMarkers, i)
        end
    end
end

local function ResetSettings()
    for key, value in pairs(DEFAULTS) do
        db[key] = value
    end
    db.guilds = {}
    for i = 1, #DEFAULT_GUILDS do
        db.guilds[i] = DEFAULT_GUILDS[i]
    end
    RebuildTrackedGuilds()
    RequestGuildRoster(true)
    RefreshOwnGuildRoster()
    vHidden = false
    if db.enabled then
        EnforceNameplateCVar()
    else
        RestoreHiddenPlates()
        SetShowFriendsCVar(db.baseShowFriends or "0")
    end
    nextScan = 0
    nextNameRefresh = 0
    WBPrint("настройки сброшены.")
end

local function GetOptionsPanel()
    if optionsPanel then return optionsPanel end

    local panel = CreateFrame("Frame", "WatchBadgesOptionsFrame", UIParent)
    panel:SetWidth(380)
    panel:SetHeight(496)
    panel:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
    panel:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true,
        tileSize = 32,
        edgeSize = 32,
        insets = { left = 11, right = 12, top = 12, bottom = 11 },
    })
    panel:SetBackdropColor(0, 0, 0, 0.92)
    panel:SetMovable(true)
    panel:EnableMouse(true)
    panel:RegisterForDrag("LeftButton")
    panel:SetScript("OnDragStart", function(self) self:StartMoving() end)
    panel:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
    panel:SetFrameStrata("DIALOG")
    panel:SetClampedToScreen(true)
    panel:SetToplevel(true)
    panel:Hide()

    local title = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOP", panel, "TOP", 0, -18)
    title:SetText("Значки Страж")

    local subtitle = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    subtitle:SetPoint("TOP", title, "BOTTOM", 0, -6)
    subtitle:SetText("Значки над nameplates игроков выбранных гильдий")

    local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -2, -2)
    close:SetScript("OnClick", function() panel:Hide() end)

    local function CreateCheck(label, y, key)
        local check = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
        check:SetWidth(24)
        check:SetHeight(24)
        check:SetPoint("TOPLEFT", panel, "TOPLEFT", 28, y)
        local text = check:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
        text:SetPoint("LEFT", check, "RIGHT", 2, 0)
        text:SetText(label)
        check:SetScript("OnClick", function(self)
            if updatingOptions then return end
            local checked = self:GetChecked() and true or false
            if key == "iconSet" then
                db.iconSet = checked and "ranks" or "standard"
            else
                db[key] = checked
                if key == "enabled" then
                    SetAddonEnabled(db.enabled)
                end
            end
        end)
        panel[key .. "Check"] = check
    end

    local function CreateSlider(name, label, y, minValue, maxValue, step, key, fmt)
        local slider = CreateFrame("Slider", name, panel, "OptionsSliderTemplate")
        slider:SetWidth(260)
        slider:SetHeight(16)
        slider:SetPoint("TOPLEFT", panel, "TOPLEFT", 34, y)
        slider:SetMinMaxValues(minValue, maxValue)
        slider:SetValueStep(step)
        slider:SetOrientation("HORIZONTAL")
        slider.key = key
        slider.fmt = fmt
        slider.step = step

        local labelText = _G[name .. "Text"]
        if labelText then
            labelText:SetText(label)
            labelText:SetFontObject(GameFontNormal)
            labelText:ClearAllPoints()
            labelText:SetPoint("BOTTOMLEFT", slider, "TOPLEFT", 0, 2)
        end
        local lowText = _G[name .. "Low"]
        if lowText then lowText:SetText("") end
        local highText = _G[name .. "High"]
        if highText then highText:SetText("") end

        local valueText = slider:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
        valueText:SetPoint("BOTTOMRIGHT", slider, "TOPRIGHT", 0, 2)
        valueText:SetJustifyH("RIGHT")
        slider.valueText = valueText

        slider:EnableMouseWheel(true)
        slider:SetScript("OnMouseWheel", function(self, delta)
            local current = self:GetValue() or minValue
            local minV, maxV = self:GetMinMaxValues()
            local newValue = current + (delta > 0 and self.step or -self.step)
            self:SetValue(Clamp(newValue, minV, maxV))
        end)
        slider:SetScript("OnValueChanged", function(self, value)
            value = tonumber(value) or self:GetValue() or 0
            if not updatingOptions then
                if self.fmt == "int" then
                    value = Round(value)
                end
                db[self.key] = value
            end
            if self.fmt == "alpha" then
                self.valueText:SetText(string.format("%.2f", value))
            else
                self.valueText:SetText(string.format("%d", Round(value)))
            end
        end)

        panel[key .. "Slider"] = slider
    end

    CreateCheck("Включить значки", -70, "enabled")
    CreateCheck("Масштабировать по nameplate", -98, "scaleWithPlate")
    CreateCheck("Плавное появление и затухание", -126, "interpolation")
    CreateCheck("Набор по гильдиям и званиям", -154, "iconSet")

    CreateSlider("WatchBadgesSizeSlider", "Размер значка", -208, 12, 64, 1, "size", "int")
    CreateSlider("WatchBadgesOffsetSlider", "Смещение над головой", -248, 0, 80, 1, "offsetY", "int")
    CreateSlider("WatchBadgesAlphaSlider", "Прозрачность", -288, 0.1, 1, 0.05, "alpha", "alpha")
    CreateSlider("WatchBadgesSpeedSlider", "Скорость появления и затухания", -328, 4, 40, 1, "smoothSpeed", "int")

    local testButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    testButton:SetWidth(220)
    testButton:SetHeight(22)
    testButton:SetPoint("TOPLEFT", panel, "TOPLEFT", 80, -366)
    testButton:SetText("Показать тестовый значок")
    testButton:SetScript("OnClick", function() ShowTestMarker() end)

    local resetButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    resetButton:SetWidth(220)
    resetButton:SetHeight(22)
    resetButton:SetPoint("TOPLEFT", panel, "TOPLEFT", 80, -396)
    resetButton:SetText("Сбросить настройки")
    resetButton:SetScript("OnClick", function()
        ResetSettings()
        if optionRefresh then optionRefresh() end
    end)

    local info = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    info:SetPoint("BOTTOM", panel, "BOTTOM", 0, 16)
    info:SetWidth(340)
    info:SetJustifyH("CENTER")
    info:SetText("")
    panel.info = info

    optionRefresh = function()
        if not optionsPanel then return end
        updatingOptions = true
        optionsPanel.enabledCheck:SetChecked(db.enabled and true or false)
        optionsPanel.scaleWithPlateCheck:SetChecked(db.scaleWithPlate and true or false)
        optionsPanel.interpolationCheck:SetChecked(db.interpolation and true or false)
        optionsPanel.iconSetCheck:SetChecked(db.iconSet == "ranks")
        optionsPanel.sizeSlider:SetValue(db.size)
        optionsPanel.offsetYSlider:SetValue(db.offsetY)
        optionsPanel.alphaSlider:SetValue(db.alpha)
        optionsPanel.smoothSpeedSlider:SetValue(db.smoothSpeed)

        local knownCount = 0
        for _ in pairs(db.known) do knownCount = knownCount + 1 end
        local shown = 0
        for i = 1, #activeMarkers do
            if not activeMarkers[i].dying then shown = shown + 1 end
        end
        local guildText = (#db.guilds > 0) and table.concat(db.guilds, ", ") or "список пуст"
        optionsPanel.info:SetText("Гильдии: " .. guildText .. "\nЗначков сейчас: " .. shown .. " | Известно игроков: " .. knownCount)
        updatingOptions = false
    end

    panel:SetScript("OnShow", function()
        if optionRefresh then optionRefresh() end
    end)

    optionsPanel = panel
    return panel
end

local function ToggleOptionsPanel()
    local panel = GetOptionsPanel()
    if panel:IsShown() then
        panel:Hide()
    else
        panel:Show()
    end
end

local function ListGuilds()
    if #db.guilds == 0 then
        WBPrint("список гильдий пуст.")
    else
        WBPrint("отслеживаемые гильдии (" .. #db.guilds .. "): " .. table.concat(db.guilds, ", "))
    end
end

local function AddGuild(name)
    name = CleanText(name)
    if not name then
        WBPrint("укажите название гильдии: /wb guild add <название>")
        return
    end
    local key = NormalizeGuild(name)
    if trackedGuilds[key] then
        WBPrint("гильдия уже в списке: " .. trackedGuilds[key])
        return
    end
    db.guilds[#db.guilds + 1] = name
    trackedGuilds[key] = name
    RequestGuildRoster(true)
    RefreshOwnGuildRoster()
    nextNameRefresh = 0
    WBPrint("добавлена гильдия: " .. name)
end

local function RemoveGuild(name)
    name = CleanText(name)
    if not name then
        WBPrint("укажите название гильдии: /wb guild remove <название>")
        return
    end
    local key = NormalizeGuild(name)
    local removed
    for i = #db.guilds, 1, -1 do
        if NormalizeGuild(db.guilds[i]) == key then
            removed = db.guilds[i]
            table.remove(db.guilds, i)
        end
    end
    if not removed then
        WBPrint("гильдия не найдена: " .. name)
        return
    end
    trackedGuilds[key] = nil
    for memberKey, record in pairs(db.known) do
        if type(record) == "table" and record.guild and NormalizeGuild(record.guild) == key then
            db.known[memberKey] = nil
        end
    end
    RefreshOwnGuildRoster()
    nextNameRefresh = 0
    WBPrint("удалена гильдия: " .. removed)
end

local function ListKnown()
    local list = {}
    for key, record in pairs(db.known) do
        local name = (type(record) == "table" and record.name) or key
        local guild = (type(record) == "table" and record.guild) and (" [" .. record.guild .. "]") or ""
        list[#list + 1] = name .. guild
    end
    table.sort(list)
    if #list == 0 then
        WBPrint("известных игроков нет.")
        return
    end
    WBPrint("известно игроков: " .. #list)
    local limit = 25
    for i = 1, math.min(#list, limit) do
        print("  " .. list[i])
    end
    if #list > limit then
        print("  ... и ещё " .. (#list - limit))
    end
end

local function ShowStatus()
    local visiblePlates = 0
    local matched = 0
    for i = 1, #plateList do
        local plate = plateList[i]
        if plate:IsShown() and plate:GetParent() == WorldFrame then
            visiblePlates = visiblePlates + 1
            if IsPlateEligible(plate) then
                matched = matched + 1
            end
        end
    end
    local knownCount = 0
    for _ in pairs(db.known) do knownCount = knownCount + 1 end
    local ownCount = 0
    for _ in pairs(ownGuildMembers) do ownCount = ownCount + 1 end

    WBPrint("статус:")
    print("  включено: " .. (db.enabled and "да" or "нет") .. ", скрыто по V: " .. (vHidden and "да" or "нет") .. ", набор: " .. tostring(db.iconSet) .. ", версия БД: " .. tostring(db.version))
    print("  nameplateShowFriends=" .. tostring(GetCVar("nameplateShowFriends")) .. " (база " .. tostring(db.baseShowFriends) .. "), nameplateShowEnemies=" .. tostring(GetCVar("nameplateShowEnemies")))
    print("  гильдий в списке: " .. #db.guilds .. ", участников своей гильдии: " .. ownCount .. ", известных игроков: " .. knownCount)
    print("  nameplates: найдено " .. #plateList .. ", видно " .. visiblePlates .. ", подходит под фильтр " .. matched .. ", значков " .. #activeMarkers)

    local names = {}
    for i = 1, #plateList do
        local plate = plateList[i]
        if plate:IsShown() and plate.wbName then
            names[#names + 1] = plate.wbName .. (IsPlateEligible(plate) and "*" or "")
            if #names >= 12 then break end
        end
    end
    if #names > 0 then
        print("  видимые: " .. table.concat(names, ", "))
    end
end

local function PrintHelp()
    WBPrint("команды:")
    print("  /wb — открыть настройки")
    print("  /wb on | off — включить или выключить значки")
    print("  /wb size <12-64>, /wb offset <0-80>, /wb alpha <0.1-1>, /wb speed <4-40>")
    print("  /wb interp on|off, /wb scale on|off, /wb combat on|off")
    print("  /wb set standard|ranks — стандартный значок или набор по гильдиям и званиям")
    print("  /wb test — показать тестовый значок")
    print("  /wb guilds — список гильдий")
    print("  /wb guild add <название>, /wb guild remove <название>")
    print("  /wb known — известные игроки, /wb known clear — очистить")
    print("  /wb scan — обновить ростер и nameplates")
    print("  /wb status — диагностика")
    print("  /wb reset — сбросить настройки")
end

SLASH_WATCHBADGES1 = "/wb"
SLASH_WATCHBADGES2 = "/watchbadges"
SlashCmdList["WATCHBADGES"] = function(message)
    if not db then return end
    message = message or ""
    local command, rest = message:match("^%s*(%S*)%s*(.-)%s*$")
    command = string.lower(command or "")
    rest = rest or ""

    if command == "" or command == "options" or command == "config" then
        ToggleOptionsPanel()
    elseif command == "help" then
        PrintHelp()
    elseif command == "on" then
        SetAddonEnabled(true)
        WBPrint("значки включены.")
    elseif command == "off" then
        SetAddonEnabled(false)
        WBPrint("значки выключены.")
    elseif command == "size" then
        local value = tonumber(rest)
        if value then
            db.size = Clamp(Round(value), 12, 64)
            WBPrint("размер: " .. db.size)
        else
            WBPrint("использование: /wb size <12-64>")
        end
    elseif command == "offset" then
        local value = tonumber(rest)
        if value then
            db.offsetY = Clamp(Round(value), 0, 80)
            WBPrint("смещение: " .. db.offsetY)
        else
            WBPrint("использование: /wb offset <0-80>")
        end
    elseif command == "alpha" then
        local value = tonumber(rest)
        if value then
            db.alpha = Clamp(value, 0.1, 1)
            WBPrint(string.format("прозрачность: %.2f", db.alpha))
        else
            WBPrint("использование: /wb alpha <0.1-1>")
        end
    elseif command == "speed" then
        local value = tonumber(rest)
        if value then
            db.smoothSpeed = Clamp(Round(value), 4, 40)
            WBPrint("скорость появления/затухания: " .. db.smoothSpeed)
        else
            WBPrint("использование: /wb speed <4-40>")
        end
    elseif command == "interp" then
        local sub = string.lower(Trim(rest))
        if sub == "on" then
            db.interpolation = true
        elseif sub == "off" then
            db.interpolation = false
        else
            db.interpolation = not db.interpolation
        end
        WBPrint("плавное появление/затухание: " .. (db.interpolation and "вкл" or "выкл"))
    elseif command == "scale" then
        local sub = string.lower(Trim(rest))
        if sub == "on" then
            db.scaleWithPlate = true
        elseif sub == "off" then
            db.scaleWithPlate = false
        else
            db.scaleWithPlate = not db.scaleWithPlate
        end
        WBPrint("масштаб по nameplate: " .. (db.scaleWithPlate and "вкл" or "выкл"))
    elseif command == "combat" then
        local sub = string.lower(Trim(rest))
        if sub == "on" then
            db.hideInCombat = true
        elseif sub == "off" then
            db.hideInCombat = false
        else
            db.hideInCombat = not db.hideInCombat
        end
        WBPrint("скрывать в бою: " .. (db.hideInCombat and "да" or "нет"))
    elseif command == "set" or command == "iconset" or command == "ranks" then
        local sub = string.lower(Trim(rest))
        if sub == "ranks" or sub == "on" then
            db.iconSet = "ranks"
        elseif sub == "standard" or sub == "off" then
            db.iconSet = "standard"
        else
            db.iconSet = (db.iconSet == "ranks") and "standard" or "ranks"
        end
        WBPrint("набор значков: " .. (db.iconSet == "ranks" and "по гильдиям и званиям" or "стандартный"))
        if db.iconSet == "ranks" then
            WBPrint("если вместо значка виден обрезанный кусок текстуры — полностью перезапусти клиент (новые файлы Media\\Ranks не подхватываются через /reload).")
        end
    elseif command == "test" then
        ShowTestMarker()
    elseif command == "guilds" then
        ListGuilds()
    elseif command == "guild" then
        local sub, name = rest:match("^(%S+)%s*(.-)$")
        sub = string.lower(sub or "")
        if sub == "add" then
            AddGuild(name)
        elseif sub == "remove" or sub == "del" then
            RemoveGuild(name)
        else
            WBPrint("использование: /wb guild add|remove <название>")
        end
    elseif command == "known" then
        local sub = string.lower(Trim(rest))
        if sub == "clear" or sub == "очистить" then
            db.known = {}
            nextNameRefresh = 0
            WBPrint("список известных игроков очищен.")
        else
            ListKnown()
        end
    elseif command == "scan" then
        RequestGuildRoster(true)
        RefreshOwnGuildRoster()
        ScanActiveUnits()
        nextScan = 0
        nextNameRefresh = 0
        WBPrint("ростер и nameplates обновлены.")
    elseif command == "status" or command == "debug" then
        ShowStatus()
    elseif command == "reset" then
        ResetSettings()
    else
        WBPrint("неизвестная команда. /wb help")
    end

    if optionsPanel and optionsPanel:IsShown() and optionRefresh then
        optionRefresh()
    end
end

local updater = CreateFrame("Frame")
updater:SetScript("OnUpdate", function(_, elapsed)
    if not db then return end

    if not db.enabled then
        if #activeMarkers > 0 then
            for i = #activeMarkers, 1, -1 do
                ReleaseMarker(activeMarkers[i])
                table.remove(activeMarkers, i)
            end
        end
        if testMarkerFrame and testMarkerFrame:IsShown() then
            testMarkerFrame:Hide()
        end
        return
    end

    EnforceNameplateCVar()

    elapsed = tonumber(elapsed) or 0
    if elapsed < 0 then
        elapsed = 0
    elseif elapsed > 0.1 then
        elapsed = 0.1
    end
    local now = GetTime()
    if now >= nextRosterRefresh then
        nextRosterRefresh = now + 60
        if GetGuildInfo("player") then
            RequestGuildRoster(false)
            RefreshOwnGuildRoster()
            nextNameRefresh = 0
        end
    end
    UpdateMarkers(now, elapsed)
    UpdateTestMarker(now)
end)

local eventFrame = CreateFrame("Frame")
eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("PLAYER_LOGIN")
eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
eventFrame:RegisterEvent("GUILD_ROSTER_UPDATE")
eventFrame:RegisterEvent("PLAYER_GUILD_UPDATE")
eventFrame:RegisterEvent("UPDATE_MOUSEOVER_UNIT")
eventFrame:RegisterEvent("PLAYER_TARGET_CHANGED")
eventFrame:RegisterEvent("PLAYER_FOCUS_CHANGED")
eventFrame:RegisterEvent("PARTY_MEMBERS_CHANGED")
eventFrame:RegisterEvent("RAID_ROSTER_UPDATE")
eventFrame:RegisterEvent("ZONE_CHANGED_NEW_AREA")
eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
eventFrame:RegisterEvent("CVAR_UPDATE")
eventFrame:RegisterEvent("PLAYER_LOGOUT")
eventFrame:SetScript("OnEvent", function(_, event, arg1, arg2)
    if event == "ADDON_LOADED" then
        if arg1 == ADDON_NAME then
            InitDB()
            SuppressPlateBuffsUnknown()
        elseif arg1 == "PlateBuffs" then
            SuppressPlateBuffsUnknown()
        end
        return
    end

    if not db then return end

    if event == "PLAYER_LOGIN" then
        RebuildTrackedGuilds()
        RequestGuildRoster(true)
        RefreshOwnGuildRoster()
        ScanActiveUnits()
        if db.enabled then
            EnforceNameplateCVar()
            SuppressPlateBuffsUnknown()
        end
        nextScan = 0
        nextNameRefresh = 0
        nextRosterRefresh = GetTime() + 1
        WBPrint("загружен. Настройки: /wb, помощь: /wb help.")
    elseif event == "PLAYER_ENTERING_WORLD" then
        RequestGuildRoster(false)
        RefreshOwnGuildRoster()
        ScanActiveUnits()
        if db.enabled then
            EnforceNameplateCVar()
            SuppressPlateBuffsUnknown()
        end
        nextScan = 0
        nextNameRefresh = 0
        nextRosterRefresh = GetTime() + 1
    elseif event == "PLAYER_LOGOUT" then
        RestorePlateBuffsUnknown()
    elseif event == "GUILD_ROSTER_UPDATE" then
        RefreshOwnGuildRoster()
        nextNameRefresh = 0
        nextRosterRefresh = GetTime() + 60
    elseif event == "PLAYER_GUILD_UPDATE" then
        RequestGuildRoster(false)
        RefreshOwnGuildRoster()
        nextNameRefresh = 0
        nextRosterRefresh = GetTime() + 60
    elseif event == "UPDATE_MOUSEOVER_UNIT" then
        ScanUnit("mouseover")
    elseif event == "PLAYER_TARGET_CHANGED" then
        ScanUnit("target")
    elseif event == "PLAYER_FOCUS_CHANGED" then
        ScanUnit("focus")
    elseif event == "PARTY_MEMBERS_CHANGED" or event == "RAID_ROSTER_UPDATE" then
        ScanGroupUnits()
    elseif event == "ZONE_CHANGED_NEW_AREA" then
        ScanGroupUnits()
    elseif event == "PLAYER_REGEN_ENABLED" then
        RequestGuildRoster(false)
    elseif event == "CVAR_UPDATE" then
        if type(arg1) == "string" then
            if arg1 == "nameplateShowFriends" and not forcingCvar and db.enabled then
                local value = arg2 or GetCVar("nameplateShowFriends")
                if tostring(value) == "0" then
                    vHidden = not vHidden
                end
            end
            local lower = string.lower(arg1)
            if string.find(lower, "nameplate", 1, true) then
                EnforceNameplateCVar()
            end
        end
    end
end)
