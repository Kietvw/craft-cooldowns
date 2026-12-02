-- CraftCooldowns: tracks profession cooldowns on every character and reminds you when one is ready.
-- WoW Forever only. Spell and item IDs are from wowhead.com/forever.
--
-- Where cooldowns come from:
--   1. casting a tracked spell (however it is cast: profession window, macro, action bar)
--   2. the profession window, read when it opens or changes
--   3. the Salt Shaker's item cooldown, while it is in your bags
--   4. shortly after login, the remaining time on this character's tracked spells
-- A stored time only ever moves later: a reading of "no cooldown" or an earlier time never replaces it
-- (the client can report 0 at login before the server has sent cooldowns). A stored time simply runs out.
--
-- Performance: nothing polls and nothing runs in combat. Out of combat, a cast costs one table lookup
-- unless it is a tracked spell; reminders fire from one timer set for the soonest expiry; the window's
-- clock runs only while it is open and only touches text whose minute changed. In combat every event is
-- unregistered and reminders wait until combat ends.

local ADDON = ...
local DB_VERSION = 2
local MIN_CD = 3600         -- a cooldown's full duration must be at least this (skips the global cooldown)
local MAX_LEFT = 7 * 86400  -- no profession cooldown is longer; a reading beyond this is a bad timer

local pairs, ipairs = pairs, ipairs
local floor, max = math.floor, math.max
local format, concat, sort = string.format, table.concat, table.sort
local time, GetTime = time, GetTime
local After, NewTimer, NewTicker = C_Timer.After, C_Timer.NewTimer, C_Timer.NewTicker

local PROFESSIONS = {
  Alchemy = true, Blacksmithing = true, Enchanting = true, Engineering = true, Herbalism = true,
  Leatherworking = true, Mining = true, Skinning = true, Tailoring = true,
}

-- Tracked spells (wowhead.com/forever). `always`: listed as Ready for a character that has the recipe,
-- before its first use. The elemental transmutes appear once used, so an alchemist with all eight recipes
-- does not get eight lines. Iron to Gold, Mithril to Truesilver (1 hour) and Elemental Fire (10 minutes)
-- are too short to need a reminder.
local SPELLS = {
  [17187] = { always = true },  -- Transmute: Arcanite, ~47 hours
  [18560] = { always = true },  -- Mooncloth, ~95 hours
  [17559] = {},                 -- Transmute: Air to Fire, 23 hours
  [17560] = {},                 -- Transmute: Fire to Earth
  [17561] = {},                 -- Transmute: Earth to Water
  [17562] = {},                 -- Transmute: Water to Air
  [17563] = {},                 -- Transmute: Undeath to Water
  [17564] = {},                 -- Transmute: Water to Undeath
  [17565] = {},                 -- Transmute: Life to Earth
  [17566] = {},                 -- Transmute: Earth to Life
}

local ITEMS = {
  [15846] = "Salt Shaker",      -- fallback name while the item is not cached
}

local db, char
local inCombat = false  -- every scan and reminder waits for the end of combat
local function inBattleground()
    local inInstance, instanceType = IsInInstance()
    return inInstance and instanceType == "pvp"
end

-- ---------------------------------------------------------------------------------------------
-- API wrappers, resolved once

-- Secret values (Forever's restricted API): in combat, instances and battlegrounds the client can return
-- cooldown numbers an addon may not compare or do arithmetic on; doing so throws. Treat them as unknown.
local issecret = issecretvalue or function() return false end
local function plain(v)
  if v == nil or issecret(v) then return nil end
  return v
end

local spellName = (C_Spell and C_Spell.GetSpellName) or function(id) return (GetSpellInfo(id)) end
local spellIcon = (C_Spell and C_Spell.GetSpellTexture) or GetSpellTexture
local itemIcon = (C_Item and C_Item.GetItemIconByID) or GetItemIcon
local itemCount = (C_Item and C_Item.GetItemCount) or GetItemCount
local itemName = (C_Item and C_Item.GetItemNameByID) or function(id) return (GetItemInfo(id)) end
-- IsPlayerSpell is only a deprecation shim on Forever (gone when loadDeprecationFallbacks is off)
local knowsSpell = (C_SpellBook and C_SpellBook.IsSpellKnown) or IsPlayerSpell

-- Both cooldown readers return start, duration as plain numbers, or nothing when the values are secret.
local spellCooldown
if GetSpellCooldown then
  spellCooldown = function(id)
    local s, d = GetSpellCooldown(id)
    s, d = plain(s), plain(d)
    if s and d then return s, d end
  end
else
  local get = C_Spell.GetSpellCooldown
  spellCooldown = function(id)
    local info = get(id)
    if not info then return end
    local s, d = plain(info.startTime), plain(info.duration)
    if s and d then return s, d end
  end
end

local getItemCooldown = (C_Container and C_Container.GetItemCooldown) or GetItemCooldown
local function itemCooldown(id)
  local s, d = getItemCooldown(id)
  s, d = plain(s), plain(d)
  if s and d then return s, d end
end

-- Seconds left from a GetTime()-based start/duration. Long cooldowns can report a start in the future
-- after a long PC uptime (the 32-bit millisecond timer wraps); undo that.
local function remaining(start, duration)
  if not start or not duration or start == 0 or duration == 0 then return 0 end
  local now = GetTime()
  if start > now then start = start - 4294967.296 end
  return max(0, start + duration - now)
end

-- Wraps fn so calling it many times within `delay` seconds runs fn once, without allocating per call.
local function coalesce(fn, delay)
  local queued = false
  local function run()
    queued = false
    fn()
  end
  return function()
    if not queued then
      queued = true
      After(delay, run)
    end
  end
end

-- Filled in below; storing a cooldown asks for these.
local requestSchedule, changed

-- ---------------------------------------------------------------------------------------------
-- Storing cooldowns. Keys: "s<spellID>" and "i<itemID>".

local function setCooldown(key, name, icon, secondsLeft)
  if not char then return end
  local cd = char.cds[key]
  local dirty = false
  if not cd then
    cd = { expires = 0, notified = true }
    char.cds[key] = cd
    dirty = true
  end
  if name and cd.name ~= name then
    cd.name = name
    dirty = true
  end
  if icon and cd.icon ~= icon then
    cd.icon = icon
    dirty = true
  end
  if secondsLeft and secondsLeft > 0 and secondsLeft <= MAX_LEFT then
    local expires = time() + floor(secondsLeft + 0.5)
    -- later than stored (by more than a minute, which is the same cooldown read again): a new cooldown
    if expires > cd.expires + 60 then
      cd.expires = expires
      cd.notified = false
      requestSchedule()
      dirty = true
    end
  end
  if dirty then changed() end
end

-- Stores a tracked spell's cooldown, if it has one; `list` also lists it as Ready when it has none.
local function readSpell(id, list)
  if inBattleground() then return end
  local s, d = spellCooldown(id)
  local running = d and d >= MIN_CD
  if running or list then
    setCooldown("s" .. id, spellName(id), spellIcon(id), running and remaining(s, d) or nil)
  end
end

-- Login and catch-up: every tracked spell with a running cooldown, even one this character has never
-- been seen to cast (a cooldown started before the addon was installed); the always-listed ones it knows
-- are listed as Ready too.
local function scanSpells()
  if not char or inCombat or inBattleground() then return end
  for id, info in pairs(SPELLS) do
    readSpell(id, info.always and knowsSpell and knowsSpell(id))
  end
end

local function scanItems()
  if not char or inCombat then return end  -- leaving combat scans again
  for id, fallback in pairs(ITEMS) do
    local key = "i" .. id
    local s, d = itemCooldown(id)
    if d and d >= MIN_CD then
      setCooldown(key, itemName(id) or fallback, itemIcon(id), remaining(s, d))
    elseif not char.cds[key] and itemCount(id) > 0 then
      setCooldown(key, itemName(id) or fallback, itemIcon(id))
    end
  end
end

-- The open profession window: ask it for each tracked recipe the character has learned. A recipe ID is
-- its spell ID. GetRecipeCooldown returns the seconds left, or nil when there is no cooldown.
local TS = C_TradeSkillUI
local function scanTradeSkill()
  if not (char and TS and TS.GetRecipeCooldown) or inCombat or inBattleground() then return end
  for id, info in pairs(SPELLS) do
    local recipe = TS.GetRecipeInfo(id)
    if recipe and recipe.learned then
      local left = plain(TS.GetRecipeCooldown(id))
      if (left and left > 0) or info.always or char.cds["s" .. id] then
        setCooldown("s" .. id, recipe.name, recipe.icon, left)
      end
    end
  end
end

local SI = C_SkillInfo
local function scanProfessions()
  if not (char and SI and SI.GetNumSkillLines) or inCombat then return end
  local profs, n, same = char.profs, 0, true
  for i = 1, SI.GetNumSkillLines() do
    local line = SI.GetSkillLineInfo(i)
    local name, isHeader, rank, maxRank
    if line then name, isHeader, rank, maxRank = line.name, line.isHeader, line.rank, line.maxRank end
    -- a collapsed header hides its skills from addons too; keep what was stored rather than lose it
    if line and isHeader and line.isCollapsed then return end
    if name and not isHeader and PROFESSIONS[name] then
      n = n + 1
      local p = profs[n]
      if not p or p.name ~= name or p.rank ~= rank or p.max ~= maxRank then
        same = false
        profs[n] = { name = name, rank = rank, max = maxRank }
      end
    end
  end
  for i = #profs, n + 1, -1 do
    profs[i] = nil
    same = false
  end
  -- the game lists professions alphabetically under their header, so no sort is needed
  if not same then changed() end
end

-- Tracked spells just cast, read a moment later once the cooldown is set.
local pendingCasts = {}
local flushCasts = coalesce(function()
  if inCombat then return end  -- kept in pendingCasts; leaving combat flushes them
  for id in pairs(pendingCasts) do
    pendingCasts[id] = nil
    readSpell(id)
  end
end, 1)

-- ---------------------------------------------------------------------------------------------
-- Reminders

local nameCache = setmetatable({}, { __mode = "k" })  -- character table -> class-coloured name
local function coloredName(c)
  local s = nameCache[c]
  if not s then
    local col = c.class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[c.class]
    s = col and format("|cff%02x%02x%02x%s|r", col.r * 255, col.g * 255, col.b * 255, c.name) or c.name
    nameCache[c] = s
  end
  return s
end

local function print_(msg)
  DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffCraftCooldowns|r: " .. msg)
end

local function alert(msg)
  if db.alert then RaidNotice_AddMessage(RaidWarningFrame, msg, ChatTypeInfo["RAID_WARNING"]) end
  if db.sound then PlaySound(SOUNDKIT.RAID_WARNING, "Master") end
end

local readyTimer, checkReady

-- One timer for the soonest cooldown still to be announced; nothing runs until then.
local function schedule()
  if readyTimer then
    readyTimer:Cancel()
    readyTimer = nil
  end
  if not db or inCombat then return end  -- leaving combat schedules again
  local soonest
  for _, c in pairs(db.chars) do
    for _, cd in pairs(c.cds) do
      if not cd.notified and (not soonest or cd.expires < soonest) then soonest = cd.expires end
    end
  end
  if soonest then readyTimer = NewTimer(max(soonest - time(), 0) + 1, checkReady) end
end
requestSchedule = coalesce(schedule, 0)

checkReady = function()
  readyTimer = nil
  if inCombat then return end
  local now, ready = time(), nil
  for _, c in pairs(db.chars) do
    for _, cd in pairs(c.cds) do
      if not cd.notified and cd.expires <= now then
        cd.notified = true
        ready = ready or {}
        ready[#ready + 1] = (cd.name or "?") .. " (" .. coloredName(c) .. ")"
      end
    end
  end
  if ready then
    sort(ready)
    local msg = "Ready: " .. concat(ready, ", ")
    print_(msg)
    alert("CraftCooldowns " .. msg)
  end
  schedule()
end

-- ---------------------------------------------------------------------------------------------
-- Display helpers

local READY = "|cff40ff40Ready|r"
local function formatLeft(seconds)
  if seconds <= 0 then return READY end
  local d = floor(seconds / 86400)
  local h = floor(seconds % 86400 / 3600)
  if d > 0 then return format("%dd %dh", d, h) end
  local m = floor(seconds % 3600 / 60)
  if h > 0 then return format("%dh %dm", h, m) end
  return format("%dm", max(m, 1))
end

local function sortedChars()
  local list, me = {}, char
  for _, c in pairs(db.chars) do list[#list + 1] = c end
  sort(list, function(a, b)
    if (a == me) ~= (b == me) then return a == me end
    if a.realm ~= b.realm then return a.realm < b.realm end
    return a.name < b.name
  end)
  return list
end

local function sortedCooldowns(c)
  local list = {}
  for _, cd in pairs(c.cds) do list[#list + 1] = cd end
  sort(list, function(a, b) return (a.name or "") < (b.name or "") end)
  return list
end

local function profText(c)
  local parts = {}
  for i, p in ipairs(c.profs or {}) do parts[i] = p.name .. " " .. p.rank end
  return concat(parts, ", ")
end

-- ---------------------------------------------------------------------------------------------
-- Settings. Everything /ccd does is also a checkbox or button: in the window and in Options > AddOns.

local SETTINGS = {
  { key = "sound",   short = "Sound",          label = "Play a sound when a cooldown is ready" },
  { key = "alert",   short = "Warning text",   label = "Show raid warning text when a cooldown is ready" },
  { key = "minimap", short = "Minimap button", label = "Show the minimap button" },
}

local checks = {}  -- every settings checkbox, kept in step with the saved setting

local function getSetting(key)
  if key == "minimap" then return not db.minimap.hide end
  return db[key] and true or false
end

local function syncChecks()
  for _, cb in ipairs(checks) do cb:SetChecked(getSetting(cb.key)) end
end

local function setSetting(key, on)
  if key == "minimap" then
    db.minimap.hide = not on
    local icon = LibStub and LibStub("LibDBIcon-1.0", true)
    if icon then
      if on then icon:Show(ADDON) else icon:Hide(ADDON) end
    end
  else
    db[key] = on
  end
  syncChecks()
end

local function makeCheck(parent, key, text)
  local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
  cb:SetSize(22, 22)
  local label = cb.text or cb.Text or cb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  label:ClearAllPoints()
  label:SetPoint("LEFT", cb, "RIGHT", 2, 0)
  label:SetFontObject("GameFontHighlightSmall")
  label:SetText(text)
  cb.key = key
  cb:SetScript("OnClick", function(self) setSetting(self.key, self:GetChecked() and true or false) end)
  checks[#checks + 1] = cb
  return cb
end

local function makeButton(parent, text, width, onClick)
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetSize(width, 22)
  b:SetText(text)
  b:SetScript("OnClick", onClick)
  return b
end

-- Characters are stored as "Realm|Name". The one you are playing cannot be removed.
local function forgetChar(id)
  local c = db.chars[id]
  if not c or c == char then return false end
  db.chars[id] = nil
  changed()
  requestSchedule()
  return true
end

StaticPopupDialogs.CRAFTCOOLDOWNS_FORGET = {
  text = "Remove %s from CraftCooldowns?",
  button1 = YES,
  button2 = NO,
  OnAccept = function(_, id) forgetChar(id) end,
  timeout = 0,
  whileDead = true,
  hideOnEscape = true,
  preferredIndex = 3,
}

-- ---------------------------------------------------------------------------------------------
-- Window

local frame, ticker
local lines, timers, nTimers = {}, {}, 0
local LINE_H = 16
local WIDTH = 360

local function getLine(i)
  local l = lines[i]
  if l then return l end
  local parent = frame.content
  l = {}
  l.icon = parent:CreateTexture(nil, "ARTWORK")
  l.icon:SetSize(14, 14)
  l.left = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l.left:SetJustifyH("LEFT")
  l.right = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  l.right:SetJustifyH("RIGHT")
  -- remove-character button, shown on the name line of other characters
  l.del = CreateFrame("Button", nil, parent, "UIPanelCloseButton")
  l.del:SetSize(20, 20)
  l.del:SetScript("OnClick", function(self)
    StaticPopup_Show("CRAFTCOOLDOWNS_FORGET", self.label, nil, self.id)
  end)
  l.del:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText("Remove this character")
    GameTooltip:Show()
  end)
  l.del:SetScript("OnLeave", GameTooltip_Hide)
  lines[i] = l
  return l
end

-- Updates only the time texts, and only those whose displayed minute changed.
local function tick()
  local now = time()
  for i = 1, nTimers do
    local t = timers[i]
    local left = t.cd.expires - now
    local bucket = left <= 0 and -1 or floor(left / 60)
    if bucket ~= t.bucket then
      t.bucket = bucket
      t.fs:SetText(formatLeft(left))
    end
  end
end

-- Lays out every line; runs on open and when the data changes, not every second.
local function rebuild()
  if not (frame and frame:IsShown()) then return end
  for _, l in ipairs(lines) do
    l.icon:Hide()
    l.left:Hide()
    l.right:Hide()
    l.del:Hide()
  end
  nTimers = 0

  local content, n, y = frame.content, 0, 0
  local function add(icon, left, indent, font)
    n = n + 1
    local l = getLine(n)
    l.left:SetFontObject(font or "GameFontHighlightSmall")
    l.left:ClearAllPoints()
    if icon then
      l.icon:SetTexture(icon)
      l.icon:SetPoint("TOPLEFT", content, "TOPLEFT", indent, -y - 1)
      l.icon:Show()
      indent = indent + 18
    end
    l.left:SetPoint("TOPLEFT", content, "TOPLEFT", indent, -y - 2)
    l.left:SetPoint("RIGHT", content, "RIGHT", -70, 0)
    l.left:SetText(left)
    l.left:Show()
    l.right:ClearAllPoints()
    l.right:SetPoint("TOPRIGHT", content, "TOPRIGHT", 0, -y - 2)
    l.right:SetText("")
    y = y + LINE_H
    return l
  end

  local myRealm = GetRealmName()
  for _, c in ipairs(sortedChars()) do
    if n > 0 then y = y + 6 end
    local name = coloredName(c)
    if c.realm ~= myRealm then name = name .. " |cff808080- " .. c.realm .. "|r" end
    local top = y
    local head = add(nil, name, 0, "GameFontNormal")
    if c ~= char then
      head.del.id, head.del.label = c.realm .. "|" .. c.name, name
      head.del:ClearAllPoints()
      head.del:SetPoint("TOPRIGHT", content, "TOPRIGHT", 4, -top + 2)
      head.del:Show()
    end
    local profs = profText(c)
    add(nil, "|cffb0b0b0" .. (profs ~= "" and profs or "No professions") .. "|r", 10)
    for _, cd in ipairs(sortedCooldowns(c)) do
      local l = add(cd.icon, cd.name or "?", 10)
      l.right:Show()
      nTimers = nTimers + 1
      local t = timers[nTimers] or {}
      timers[nTimers] = t
      t.fs, t.cd, t.bucket = l.right, cd, nil
    end
  end
  if n == 0 then add(nil, "No characters yet.", 0) end
  for i = nTimers + 1, #timers do timers[i] = nil end

  content:SetHeight(max(y, 1))
  frame:SetHeight(math.min(y + 74, 600))
  tick()
end

local requestRebuild = coalesce(rebuild, 0)

changed = function()
  if frame and frame:IsShown() then requestRebuild() end
end

local function createWindow()
  frame = CreateFrame("Frame", "CraftCooldownsFrame", UIParent, "BasicFrameTemplateWithInset")
  frame:Hide()
  frame:SetSize(WIDTH, 200)
  frame:SetPoint("CENTER")
  frame:SetFrameStrata("DIALOG")
  frame:SetMovable(true)
  frame:EnableMouse(true)
  frame:SetClampedToScreen(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", frame.StartMoving)
  frame:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local p, _, rp, x, y = self:GetPoint()
    db.window = { p, rp, x, y }
  end)
  if db.window then
    frame:ClearAllPoints()
    frame:SetPoint(db.window[1], UIParent, db.window[2], db.window[3], db.window[4])
  end

  local title = frame.TitleText or frame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  if not frame.TitleText then title:SetPoint("TOP", 0, -5) end
  title:SetText("Craft Cooldowns")

  local scroll = CreateFrame("ScrollFrame", nil, frame, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", 12, -30)
  scroll:SetPoint("BOTTOMRIGHT", -30, 34)

  -- settings, one row
  makeCheck(frame, "sound", SETTINGS[1].short):SetPoint("BOTTOMLEFT", 10, 8)
  makeCheck(frame, "alert", SETTINGS[2].short):SetPoint("BOTTOMLEFT", 82, 8)
  makeCheck(frame, "minimap", SETTINGS[3].short):SetPoint("BOTTOMLEFT", 190, 8)

  frame.content = CreateFrame("Frame", nil, scroll)
  frame.content:SetSize(WIDTH - 42, 1)
  scroll:SetScrollChild(frame.content)

  -- the clock only runs while the window is open
  frame:SetScript("OnShow", function()
    syncChecks()
    rebuild()
    if not ticker then ticker = NewTicker(1, tick) end
  end)
  frame:SetScript("OnHide", function()
    if ticker then
      ticker:Cancel()
      ticker = nil
    end
  end)
  tinsert(UISpecialFrames, "CraftCooldownsFrame")
end

local function toggleWindow()
  if not frame then createWindow() end
  frame:SetShown(not frame:IsShown())
end

-- ---------------------------------------------------------------------------------------------
-- Minimap button

local function tooltip(tt)
  tt:AddLine("Craft Cooldowns")
  local now, any = time(), false
  for _, c in ipairs(sortedChars()) do
    for _, cd in ipairs(sortedCooldowns(c)) do
      any = true
      tt:AddDoubleLine((cd.name or "?") .. " - " .. coloredName(c), formatLeft(cd.expires - now), 1, 1, 1, 1, 1, 1)
    end
  end
  if not any then tt:AddLine("No cooldowns tracked yet.", 0.7, 0.7, 0.7) end
  tt:AddLine(" ")
  tt:AddLine("Left-click: show your characters", 0.5, 0.8, 1)
  tt:AddLine("Right-click: settings", 0.5, 0.8, 1)
end

-- ---------------------------------------------------------------------------------------------
-- Options > AddOns > CraftCooldowns: the same settings, plus a way back to the window when the minimap
-- button is hidden.

local optionsPanel, optionsCategory

local function setupOptions()
  local panel = CreateFrame("Frame")
  panel.name = "CraftCooldowns"
  local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", 16, -16)
  title:SetText("CraftCooldowns")
  local y = -50
  for _, s in ipairs(SETTINGS) do
    makeCheck(panel, s.key, s.label):SetPoint("TOPLEFT", 16, y)
    y = y - 28
  end
  local open = makeButton(panel, "Open window", 140, function()
    if not (frame and frame:IsShown()) then toggleWindow() end
  end)
  open:SetPoint("TOPLEFT", 20, y - 10)
  local hint = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  hint:SetPoint("TOPLEFT", 20, y - 48)
  hint:SetJustifyH("LEFT")
  hint:SetText("These settings, the window and the minimap button's position are the same on every character.\n"
    .. "Remove an old character with the X next to its name in the window.")
  panel:SetScript("OnShow", syncChecks)

  if Settings and Settings.RegisterCanvasLayoutCategory then
    optionsCategory = Settings.RegisterCanvasLayoutCategory(panel, panel.name)
    Settings.RegisterAddOnCategory(optionsCategory)
  elseif InterfaceOptions_AddCategory then
    InterfaceOptions_AddCategory(panel)
  end
  optionsPanel = panel
end

local function openOptions()
  if optionsCategory and Settings and Settings.OpenToCategory then
    Settings.OpenToCategory(optionsCategory:GetID())
  elseif optionsPanel and InterfaceOptionsFrame_OpenToCategory then
    -- the old options frame needs two calls the first time to scroll to an addon panel
    InterfaceOptionsFrame_OpenToCategory(optionsPanel)
    InterfaceOptionsFrame_OpenToCategory(optionsPanel)
  end
end

local function setupMinimap()
  local ldb = LibStub and LibStub("LibDataBroker-1.1", true)
  local icon = LibStub and LibStub("LibDBIcon-1.0", true)
  if not (ldb and icon) then return end
  local obj = ldb:NewDataObject(ADDON, {
    type = "launcher",
    text = "Craft Cooldowns",
    icon = "Interface\\Icons\\INV_Misc_PocketWatch_01",
    OnClick = function(_, button)
      if button == "RightButton" then openOptions() else toggleWindow() end
    end,
    OnTooltipShow = tooltip,
  })
  icon:Register(ADDON, obj, db.minimap)
end

-- ---------------------------------------------------------------------------------------------
-- Slash command

SLASH_CRAFTCOOLDOWNS1 = "/ccd"
SlashCmdList.CRAFTCOOLDOWNS = function(msg)
  if not db then return end
  local cmd, arg = (msg or ""):match("^%s*(%S*)%s*(.-)%s*$")
  cmd = cmd:lower()
  local toggles = { sound = "sound", alert = "raid warning text", minimap = "minimap button" }
  if cmd == "" then
    toggleWindow()
  elseif toggles[cmd] then
    setSetting(cmd, not getSetting(cmd))
    print_(toggles[cmd] .. " " .. (getSetting(cmd) and "on" or "off"))
  elseif cmd == "options" then
    openOptions()
  elseif cmd == "forget" and arg ~= "" then
    local removed, lower = 0, arg:lower()
    for id, c in pairs(db.chars) do
      if (c.name:lower() == lower or id:lower() == lower) and forgetChar(id) then removed = removed + 1 end
    end
    print_(removed > 0 and ("forgot " .. arg) or ("no other character named " .. arg))
  else
    print_("/ccd - show the window")
    print_("/ccd options - open the settings")
    print_("/ccd minimap - show or hide the minimap button")
    print_("/ccd sound - turn the reminder sound on or off")
    print_("/ccd alert - turn the raid warning text on or off")
    print_("/ccd forget <name> - remove a character")
  end
end

-- ---------------------------------------------------------------------------------------------
-- Events

local events = CreateFrame("Frame")
local handlers = {}   -- events listened to out of combat only

local scanSpellsSoon = coalesce(scanSpells, 2)
local scanItemsSoon = coalesce(scanItems, 1)
local scanTradeSkillSoon = coalesce(scanTradeSkill, 0.2)
local scanProfessionsSoon = coalesce(scanProfessions, 1)

local tradeOpen = false

handlers.SKILL_LINES_CHANGED = scanProfessionsSoon
handlers.TRADE_SKILL_SHOW = function()
  tradeOpen = true
  scanTradeSkillSoon()
end
handlers.TRADE_SKILL_LIST_UPDATE = function()
  if tradeOpen then scanTradeSkillSoon() end
end
handlers.TRADE_SKILL_CLOSE = function() tradeOpen = false end
handlers.BAG_UPDATE_COOLDOWN = scanItemsSoon
handlers.UNIT_SPELLCAST_SUCCEEDED = function(_, _, _, spellID)  -- event, unit, castGUID, spellID
  if spellID and not issecret(spellID) and SPELLS[spellID] then
    pendingCasts[spellID] = true
    flushCasts()
  end
end

-- Not every client knows every event (TRADE_SKILL_UPDATE is gone on some); registering an unknown
-- one throws, so check first, or fall back to pcall on clients without C_EventUtils.
local function knownEvent(event)
  if C_EventUtils and C_EventUtils.IsEventValid then
    return C_EventUtils.IsEventValid(event)
  end
  return true
end

local function listen(on)
  for event in pairs(handlers) do
    if not knownEvent(event) then
      -- skip it
    elseif not on then
      pcall(events.UnregisterEvent, events, event)
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
      events:RegisterUnitEvent(event, "player")
    else
      pcall(events.RegisterEvent, events, event)
    end
  end
end

-- Old (version 1) keys were names; keep the cooldowns that still map to a tracked spell or item.
local function migrate()
  if (db.version or 1) >= DB_VERSION then return end
  local map = { Transmute = "s17187", Mooncloth = "s18560", ["Salt Shaker"] = "i15846" }
  local names = { s17187 = "Transmute: Arcanite", s18560 = "Mooncloth", i15846 = "Salt Shaker" }
  for _, c in pairs(db.chars) do
    local cds = {}
    for old, cd in pairs(c.cds or {}) do
      local key = map[old]
      if key then
        cd.name = names[key]
        cds[key] = cd
      end
    end
    c.cds, c.spells, c.id = cds, nil, nil
  end
  db.version = DB_VERSION
end

events:SetScript("OnEvent", function(self, event, ...)
  if event == "PLAYER_REGEN_DISABLED" then
    inCombat = true
    listen(false)
    if readyTimer then
      readyTimer:Cancel()
      readyTimer = nil
    end
  elseif event == "PLAYER_REGEN_ENABLED" then
    inCombat = false
    listen(true)
    -- catch up on anything used in combat (a cast or the Salt Shaker), then announce what became ready
    flushCasts()
    scanSpellsSoon()
    scanItemsSoon()
    checkReady()
  elseif event == "PLAYER_LOGIN" then
    CraftCooldownsDB = CraftCooldownsDB or {}
    db = CraftCooldownsDB
    db.chars = db.chars or {}
    migrate()
    db.version = DB_VERSION
    db.minimap = db.minimap or {}
    if db.sound == nil then db.sound = true end
    if db.alert == nil then db.alert = true end

    local name, realm = UnitName("player"), GetRealmName()
    local id = realm .. "|" .. name
    db.chars[id] = db.chars[id] or {}
    char = db.chars[id]
    char.name, char.realm = name, realm
    char.class = select(2, UnitClass("player"))
    char.cds = char.cds or {}
    char.profs = char.profs or {}

    setupMinimap()
    setupOptions()
    scanProfessions()
    inCombat = InCombatLockdown() and true or false
    if not inCombat then listen(true) end
    self:RegisterEvent("PLAYER_REGEN_DISABLED")
    self:RegisterEvent("PLAYER_REGEN_ENABLED")

    -- give the server a moment to send cooldowns, then read them and announce what became ready offline
    After(5, function()
      scanProfessions()
      scanSpells()
      scanItems()
      checkReady()
    end)
    After(30, scanSpells)  -- once more, in case the server was slow; ten table lookups
  else
    handlers[event](event, ...)
  end
end)
events:RegisterEvent("PLAYER_LOGIN")
