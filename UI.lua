-- The leaderboard window, and the ways to open it: minimap button, addon compartment entry, key binding,
-- settings panel button, /swearjar. Nothing here runs unless the window is open, apart from the button.

local ADDON, ns = ...

local WIDTH, HEIGHT, PAD, ROW_H = 470, 400, 14, 22
local GREY, GOLD = "|cff9d9d9d", "|cffffd100"
local DAY = 86400

-- Columns: right edge offsets from the row's right side, so the name takes what is left.
local COLS = {
  { key = "total", label = "Total", width = 52, tip = "Grey kills, all time" },
  { key = "week",  label = "7 days", width = 56, tip = "Grey kills in the last 7 days" },
  { key = "day",   label = "24 h", width = 48, tip = "Grey kills in the last 24 hours" },
  { key = "last",  label = "Last kill", width = 84, tip = "Time since the most recent grey kill" },
}
local RANK_W = 30

local frame, scrollBox, emptyText
local sortKey = "total"
local refreshQueued = false

------------------------------------------------------------------------------------------------
-- Numbers for the board
------------------------------------------------------------------------------------------------
-- How many entries of a sorted ledger are at or after `from`.
local function CountSince(log, from)
  local lo, hi = 1, #log + 1
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if log[mid] >= from then hi = mid else lo = mid + 1 end
  end
  return #log - lo + 1
end

local function Ago(ts, now)
  local d = now - ts
  if d < 90 then return "just now" end
  if d < 3600 then return math.floor(d / 60) .. " min ago" end
  if d < 2 * DAY then return math.floor(d / 3600) .. " h ago" end
  return math.floor(d / DAY) .. " days ago"
end

-- One silver per kill.
local function Coins(kills)
  local fn = (C_CurrencyInfo and C_CurrencyInfo.GetCoinTextureString) or GetCoinTextureString
  if fn then
    local ok, text = pcall(fn, kills * 100)
    if ok and type(text) == "string" then return text end
  end
  return kills .. " silver"
end

local function BuildList()
  ns.NamesFromRoster()
  local now = GetServerTime()
  local list, jar = {}, 0
  for key, row in pairs(ns.rows) do
    local log = row.log
    local n = #log
    jar = jar + n
    list[#list + 1] = {
      key = key, row = row, name = ns.NameOf(key),
      total = n, week = CountSince(log, now - 7 * DAY), day = CountSince(log, now - DAY),
      last = log[n] or 0, me = key == ns.me,
    }
  end
  table.sort(list, function(a, b)
    if a[sortKey] ~= b[sortKey] then return a[sortKey] > b[sortKey] end
    if a.total ~= b.total then return a.total > b.total end
    if a.last ~= b.last then return a.last > b.last end
    return a.name < b.name
  end)
  -- Equal scores share a rank.
  for i, item in ipairs(list) do
    local prev = list[i - 1]
    item.rank = (prev and prev[sortKey] == item[sortKey]) and prev.rank or i
    item.now = now
  end
  return list, jar
end

------------------------------------------------------------------------------------------------
-- Rows
------------------------------------------------------------------------------------------------
local function RowOnEnter(self)
  local d = self.data
  if not d then return end
  GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
  GameTooltip:AddLine(ns.ColoredName(d.key))
  if d.total == 0 then
    GameTooltip:AddLine("An innocent. So far.", 0.8, 0.8, 0.8)
  else
    GameTooltip:AddDoubleLine("In the jar", Coins(d.total), 0.8, 0.8, 0.8, 1, 1, 1)
    GameTooltip:AddDoubleLine("First grey kill", date("%d %b %Y", d.row.log[1]), 0.8, 0.8, 0.8, 1, 1, 1)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Most recent", 1, 0.82, 0)
    local log = d.row.log
    local i, shown = #log, 0
    while i >= 1 and shown < 6 do
      local ts, count = log[i], 0
      while i >= 1 and log[i] == ts do count = count + 1; i = i - 1 end
      GameTooltip:AddDoubleLine(date("%a %d %b, %H:%M", ts), count > 1 and ("x" .. count) or " ",
        0.8, 0.8, 0.8, 1, 0.5, 0.5)
      shown = shown + 1
    end
  end
  if d.row.g > 0 then
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine(("Wiped their own record %d time%s."):format(d.row.g, d.row.g == 1 and "" or "s"),
      1, 0.4, 0.4)
  end
  GameTooltip:Show()
end

local function MakeCell(row, font, justify)
  local fs = row:CreateFontString(nil, "OVERLAY", font)
  fs:SetJustifyH(justify)
  fs:SetWordWrap(false)
  return fs
end

local function InitRow(row, d)
  if not row.name then
    row.stripe = row:CreateTexture(nil, "BACKGROUND")
    row.stripe:SetAllPoints()
    row.hover = row:CreateTexture(nil, "HIGHLIGHT")
    row.hover:SetAllPoints()
    row.hover:SetColorTexture(1, 1, 1, 0.08)
    row.rank = MakeCell(row, "GameFontDisable", "RIGHT")
    row.rank:SetPoint("LEFT", 0, 0)
    row.rank:SetWidth(RANK_W - 8)
    row.cells = {}
    local x = 0
    for i = #COLS, 1, -1 do
      local col = COLS[i]
      local fs = MakeCell(row, "GameFontHighlight", "RIGHT")
      fs:SetPoint("RIGHT", -x - 6, 0)
      fs:SetWidth(col.width - 6)
      row.cells[col.key] = fs
      x = x + col.width
    end
    row.name = MakeCell(row, "GameFontHighlight", "LEFT")
    row.name:SetPoint("LEFT", RANK_W, 0)
    row.name:SetPoint("RIGHT", -x - 6, 0)
    row:SetScript("OnEnter", RowOnEnter)
    row:SetScript("OnLeave", GameTooltip_Hide)
  end
  row.data = d
  if d.me then
    row.stripe:SetColorTexture(1, 0.82, 0, 0.13)
  else
    row.stripe:SetColorTexture(1, 1, 1, d.index % 2 == 0 and 0.03 or 0)
  end
  row.rank:SetText(d.total > 0 and d.rank or "-")
  row.name:SetText(ns.ColoredName(d.key))
  for _, col in ipairs(COLS) do
    local fs, v = row.cells[col.key], d[col.key]
    if col.key == "last" then
      fs:SetText(v > 0 and Ago(v, d.now) or (GREY .. "never|r"))
    else
      fs:SetText(v > 0 and v or (GREY .. "0|r"))
    end
    fs:SetFontObject((col.key == sortKey) and "GameFontNormal" or "GameFontHighlight")
  end
end

------------------------------------------------------------------------------------------------
-- The window
------------------------------------------------------------------------------------------------
local function Refresh()
  refreshQueued = false
  if not frame or not frame:IsShown() then return end
  local list, jar = BuildList()
  for i, item in ipairs(list) do item.index = i end
  local guild = ns.guild and ns.guild:gsub("%-[^%-]*$", "") or "No guild"
  frame.sub:SetText(("%s%s|r   %s"):format(GOLD, guild, jar > 0 and (Coins(jar) .. " in the jar") or
    (GREY .. "The jar is empty.|r")))
  frame.status:SetText(ns.Sync.Status())
  for _, h in ipairs(frame.headers) do
    h.text:SetFontObject(h.key == sortKey and "GameFontNormalSmall" or "GameFontDisableSmall")
  end
  emptyText:SetShown(jar == 0 and #list <= 1)
  scrollBox:SetDataProvider(CreateDataProvider(list), ScrollBoxConstants.RetainScrollPosition)
end

-- Called from everywhere data changes; draws at most a few times a second, and only while open.
function ns.RefreshUI()
  if refreshQueued or not frame or not frame:IsShown() then return end
  refreshQueued = true
  C_Timer.After(0.25, Refresh)
end

local function SavePosition()
  local point, _, relPoint, x, y = frame:GetPoint(1)
  ns.settings.pos = { point, relPoint, x, y }
end

local function MakeHeader(parent, col, x)
  local b = CreateFrame("Button", nil, parent)
  b:SetSize(col.width, 18)
  b:SetPoint("TOPRIGHT", parent, "TOPRIGHT", -x, 0)
  b.key = col.key
  b.text = b:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  b.text:SetPoint("RIGHT", -6, 0)
  b.text:SetText(col.label)
  b:SetScript("OnClick", function()
    sortKey = col.key
    PlaySound(SOUNDKIT and SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON or 856)
    Refresh()
  end)
  b:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:AddLine(col.tip, 1, 1, 1)
    GameTooltip:AddLine("Click to sort by this column.", 0.8, 0.8, 0.8)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", GameTooltip_Hide)
  return b
end

local function Build()
  frame = CreateFrame("Frame", "SwearJarFrame", UIParent, "BackdropTemplate")
  frame:Hide()
  frame:SetSize(WIDTH, HEIGHT)
  frame:SetFrameStrata("DIALOG")
  frame:SetToplevel(true)
  frame:SetClampedToScreen(true)
  frame:SetMovable(true)
  frame:EnableMouse(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", frame.StartMoving)
  frame:SetScript("OnDragStop", function(self) self:StopMovingOrSizing(); SavePosition() end)
  frame:SetBackdrop({
    bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 16,
    insets = { left = 4, right = 4, top = 4, bottom = 4 },
  })
  frame:SetBackdropBorderColor(0.75, 0.75, 0.8)
  local pos = ns.settings.pos
  if type(pos) == "table" and pos[1] then
    frame:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4])
  else
    frame:SetPoint("CENTER", 0, 60)
  end
  tinsert(UISpecialFrames, "SwearJarFrame") -- Escape closes it

  local icon = frame:CreateTexture(nil, "ARTWORK")
  icon:SetTexture(ns.ICON)
  icon:SetSize(30, 30)
  icon:SetPoint("TOPLEFT", PAD, -12)
  icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", icon, "TOPRIGHT", 8, -1)
  title:SetText("Swear Jar")
  frame.sub = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  frame.sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -3)
  frame.sub:SetJustifyH("LEFT")

  local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", 0, 0)

  -- Column headers, laid out like the rows below them.
  local head = CreateFrame("Frame", nil, frame)
  head:SetPoint("TOPLEFT", PAD, -54)
  head:SetPoint("TOPRIGHT", -PAD - 18, -54)
  head:SetHeight(18)
  local nameHead = head:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  nameHead:SetPoint("LEFT", RANK_W, 0)
  nameHead:SetText("Name")
  frame.headers = {}
  local x = 0
  for i = #COLS, 1, -1 do
    frame.headers[#frame.headers + 1] = MakeHeader(head, COLS[i], x)
    x = x + COLS[i].width
  end
  local line = frame:CreateTexture(nil, "ARTWORK")
  line:SetColorTexture(1, 1, 1, 0.15)
  line:SetHeight(1)
  line:SetPoint("TOPLEFT", head, "BOTTOMLEFT", 0, -1)
  line:SetPoint("TOPRIGHT", head, "BOTTOMRIGHT", 0, -1)

  scrollBox = CreateFrame("Frame", nil, frame, "WowScrollBoxList")
  scrollBox:SetPoint("TOPLEFT", head, "BOTTOMLEFT", 0, -4)
  scrollBox:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -PAD - 18, 38)
  local scrollBar = CreateFrame("EventFrame", nil, frame, "MinimalScrollBar")
  scrollBar:SetPoint("TOPLEFT", scrollBox, "TOPRIGHT", 6, 0)
  scrollBar:SetPoint("BOTTOMLEFT", scrollBox, "BOTTOMRIGHT", 6, 0)
  local view = CreateScrollBoxListLinearView()
  view:SetElementExtent(ROW_H)
  view:SetElementInitializer("Frame", InitRow)
  ScrollUtil.InitScrollBoxListWithScrollBar(scrollBox, scrollBar, view)
  ScrollUtil.AddManagedScrollBarVisibilityBehavior(scrollBox, scrollBar)

  emptyText = frame:CreateFontString(nil, "OVERLAY", "GameFontDisable")
  emptyText:SetPoint("CENTER", scrollBox, "CENTER", 0, 0)
  emptyText:SetText("Nobody has paid in yet.\nKill a grey player in the open world to start the jar.")
  emptyText:Hide()

  frame.status = frame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  frame.status:SetPoint("BOTTOMLEFT", PAD, 15)
  frame.status:SetJustifyH("LEFT")

  local options = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
  options:SetSize(84, 22)
  options:SetPoint("BOTTOMRIGHT", -PAD, 10)
  options:SetText("Options")
  options:SetScript("OnClick", function() ns.OpenOptions() end)
  frame.status:SetPoint("RIGHT", options, "LEFT", -8, 0)

  -- "x min ago" and the sync line go stale: redraw now and then while open.
  local ticker
  frame:SetScript("OnShow", function()
    Refresh()
    ticker = C_Timer.NewTicker(10, Refresh)
  end)
  frame:SetScript("OnHide", function()
    if ticker then ticker:Cancel(); ticker = nil end
    GameTooltip_Hide()
  end)
end

function ns.Toggle()
  if not ns.settings then return end
  if not frame then Build() end
  frame:SetShown(not frame:IsShown())
end

-- Globals for Bindings.xml and the TOC's AddonCompartmentFunc.
function SwearJar_Toggle() ns.Toggle() end
function SwearJar_OnAddonCompartmentClick() ns.Toggle() end
BINDING_HEADER_SWEARJAR = "SwearJar"
BINDING_NAME_SWEARJAR_TOGGLE = "Open or close the leaderboard"

------------------------------------------------------------------------------------------------
-- Minimap button
------------------------------------------------------------------------------------------------
local button

local function PlaceButton()
  local angle = math.rad(ns.settings.minimapAngle or 215)
  local r = (Minimap:GetWidth() / 2) + 5
  button:ClearAllPoints()
  button:SetPoint("CENTER", Minimap, "CENTER", math.cos(angle) * r, math.sin(angle) * r)
end

local function DragButton()
  local mx, my = Minimap:GetCenter()
  local scale = Minimap:GetEffectiveScale()
  local cx, cy = GetCursorPosition()
  ns.settings.minimapAngle = math.deg(math.atan2(cy / scale - my, cx / scale - mx))
  PlaceButton()
end

local function CreateButton()
  button = CreateFrame("Button", "SwearJarMinimapButton", Minimap)
  button:SetSize(31, 31)
  button:SetFrameStrata("MEDIUM")
  button:SetFrameLevel(8)
  button:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  button:RegisterForDrag("LeftButton")
  button:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
  -- The ring is drawn a little smaller on clients that have the addon compartment (same rule as LibDBIcon).
  local modern = AddonCompartmentFrame ~= nil
  local bg = button:CreateTexture(nil, "BACKGROUND")
  bg:SetTexture("Interface\\Minimap\\UI-Minimap-Background")
  bg:SetSize(modern and 24 or 20, modern and 24 or 20)
  bg:SetPoint("CENTER", 0, 1)
  -- The jar is a square item icon, so it is cut to a circle that fills the ring's opening; left square,
  -- its corners would poke out from under the ring.
  local icon = button:CreateTexture(nil, "ARTWORK")
  icon:SetTexture(ns.JAR)
  -- The jar fills its picture from top to bottom, so the whole picture is shown, a little smaller than
  -- the 20 pixel opening: any larger and the circle cuts off the lid and the base.
  icon:SetPoint("CENTER", 0, 1)
  if button.CreateMaskTexture then
    icon:SetSize(18, 18)
    local mask = button:CreateMaskTexture()
    mask:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask", "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
    mask:SetSize(20, 20)
    mask:SetPoint("CENTER", 0, 1)
    icon:AddMaskTexture(mask)
  else
    icon:SetSize(14, 14)
  end
  local border = button:CreateTexture(nil, "OVERLAY")
  border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
  border:SetSize(modern and 50 or 53, modern and 50 or 53)
  border:SetPoint("TOPLEFT")
  button:SetScript("OnClick", function(_, mouse)
    if mouse == "RightButton" then ns.OpenOptions() else ns.Toggle() end
  end)
  button:SetScript("OnDragStart", function(self) self:SetScript("OnUpdate", DragButton) end)
  button:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
  button:SetScript("OnEnter", function(self)
    local mine = ns.rows[ns.me]
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:AddLine("SwearJar")
    GameTooltip:AddLine(("You have put in %s."):format(Coins(mine and #mine.log or 0)), 1, 1, 1)
    GameTooltip:AddLine("Click: leaderboard", 0.8, 0.8, 0.8)
    GameTooltip:AddLine("Right-click: options", 0.8, 0.8, 0.8)
    GameTooltip:AddLine("Drag: move this button", 0.8, 0.8, 0.8)
    GameTooltip:Show()
  end)
  button:SetScript("OnLeave", GameTooltip_Hide)
  PlaceButton()
end

local function UpdateButton()
  if ns.settings.minimap then
    if not button then CreateButton() end
    button:Show()
  elseif button then
    button:Hide()
  end
end

------------------------------------------------------------------------------------------------
-- Announcement banner
------------------------------------------------------------------------------------------------
-- The look of the death notices of hardcore realms (the Deathlog addon): a dark band between two thin red
-- lines, a crest on the upper line holding the killer's class icon, the text in between. It is put
-- together from the game's own boss banner artwork; the numbers below are pixels in that 512 x 512 file.
local BANNER_ART = "Interface\\LevelUp\\BossBanner"
local ART = {
  shadow = { 0, 430, 0, 220 },     -- the shadows above and below the band, with the two red lines
  band   = { 58, 384, 232, 292 },  -- the band itself, fading out to the left and right
  crest  = { 124, 300, 292, 366 }, -- the winged crest
  ring   = { 440, 494, 0, 64 },    -- a spiked ring with a black centre, to hold the icon
  foot   = { 442, 508, 160, 188 }, -- the small ornament on the lower line
}
local BANNER_W, BANNER_H = 720, 230
local LINE_TOP, LINE_BOTTOM = 92, 154 -- where the red lines end up, measured down from the top
local RING_Y = 73                     -- the middle of the crest's ring, likewise
local FADE_IN, HOLD, HOLD_BUSY, FADE_OUT = 0.3, 5, 2, 1.2

local banner
local bannerQueue = {}

local function Piece(name, layer, sub, w, h)
  local tex = banner:CreateTexture(nil, layer, nil, sub)
  local a = ART[name]
  tex:SetTexture(BANNER_ART)
  tex:SetTexCoord(a[1] / 512, a[2] / 512, a[3] / 512, a[4] / 512)
  tex:SetSize(w or (a[2] - a[1]), h or (a[4] - a[3]))
  return tex
end

local function PlaceBanner()
  local pos = ns.settings.bannerPos
  banner:ClearAllPoints()
  if type(pos) == "table" and pos[1] then
    banner:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4])
  else
    banner:SetPoint("TOP", UIParent, "TOP", 0, -40)
  end
end

local LockBanner

-- The banner takes the mouse only while it is being placed. Its mouse scripts exist only then as well:
-- the client turns mouse input on for any frame that is given one, whatever EnableMouse said before.
local function BannerMouse(on)
  if on then
    banner:RegisterForDrag("LeftButton")
    banner:SetScript("OnDragStart", function(self) self:StartMoving() end)
    banner:SetScript("OnDragStop", function(self)
      self:StopMovingOrSizing()
      local point, _, relPoint, x, y = self:GetPoint(1)
      ns.settings.bannerPos = { point, relPoint, x, y }
    end)
    banner:SetScript("OnMouseUp", function(_, mouse)
      if mouse == "RightButton" then LockBanner() end
    end)
  else
    banner:StopMovingOrSizing()
    banner:RegisterForDrag()
    banner:SetScript("OnDragStart", nil)
    banner:SetScript("OnDragStop", nil)
    banner:SetScript("OnMouseUp", nil)
  end
  banner:EnableMouse(on)
  if banner.SetMouseClickEnabled then banner:SetMouseClickEnabled(on) end
  if banner.SetMouseMotionEnabled then banner:SetMouseMotionEnabled(on) end
end

function LockBanner()
  banner.unlocked = nil
  BannerMouse(false)
  banner.hint:Hide()
  banner:Hide()
end

local function BannerOnUpdate(self, elapsed)
  if self.unlocked then return end
  local t = self.t + elapsed
  self.t = t
  local hold = #bannerQueue > 0 and HOLD_BUSY or HOLD
  if t < FADE_IN then
    self:SetAlpha(t / FADE_IN)
  elseif t < FADE_IN + hold then
    self:SetAlpha(1)
  elseif t < FADE_IN + hold + FADE_OUT then
    self:SetAlpha(1 - (t - FADE_IN - hold) / FADE_OUT)
  else
    local nextUp = table.remove(bannerQueue, 1)
    if nextUp then
      self:Play(nextUp[1], nextUp[2])
    else
      self:Hide()
    end
  end
end

local function CreateBanner()
  banner = CreateFrame("Frame", "SwearJarBanner", UIParent)
  banner:SetSize(BANNER_W, BANNER_H)
  banner:SetFrameStrata("HIGH")
  banner:SetClampedToScreen(true)
  banner:SetMovable(true)
  banner:Hide()
  PlaceBanner()

  local band = Piece("band", "BACKGROUND", 0, BANNER_W, LINE_BOTTOM - LINE_TOP + 6)
  band:SetPoint("TOP", 0, -(LINE_TOP - 3))
  local shadow = Piece("shadow", "BACKGROUND", 1, BANNER_W, BANNER_H)
  shadow:SetAllPoints()
  local crest = Piece("crest", "ARTWORK", 1)
  crest:SetPoint("TOP", 0, -(LINE_TOP - 62)) -- the wings rest on the upper line
  local ring = Piece("ring", "ARTWORK", 2)
  ring:SetPoint("TOP", 1, -(RING_Y - 40))
  banner.icon = banner:CreateTexture(nil, "ARTWORK", nil, 3)
  banner.icon:SetSize(34, 34)
  banner.icon:SetPoint("CENTER", banner, "TOP", 3, -RING_Y)
  local foot = Piece("foot", "ARTWORK", 1)
  foot:SetPoint("TOP", 0, -(LINE_BOTTOM - 8))

  banner.text = banner:CreateFontString(nil, "OVERLAY")
  -- The serif face those notices use; the standard large font if this client does not have it.
  banner.text:SetFont("Fonts\\NIM_____.ttf", 21, "")
  if not banner.text:GetFont() then banner.text:SetFontObject(GameFontNormalHuge) end
  banner.text:SetTextColor(1, 0.97, 0.9)
  banner.text:SetShadowColor(0, 0, 0, 1)
  banner.text:SetShadowOffset(1, -1)
  banner.text:SetWidth(BANNER_W - 150)
  banner.text:SetJustifyH("CENTER")
  banner.text:SetSpacing(3)
  banner.text:SetPoint("CENTER", banner, "TOP", 0, -(LINE_TOP + LINE_BOTTOM) / 2)

  banner.hint = banner:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  banner.hint:SetPoint("TOP", banner, "TOP", 0, -(LINE_BOTTOM + 24))
  banner.hint:SetText("Drag to move  -  right-click when done  -  /swearjar banner reset puts it back")
  banner.hint:Hide()

  function banner:Play(key, text)
    local row = ns.rows[key]
    local coords = row and row.class and CLASS_ICON_TCOORDS and CLASS_ICON_TCOORDS[row.class]
    if coords then
      self.icon:SetTexture("Interface\\TargetingFrame\\UI-Classes-Circles")
      self.icon:SetTexCoord(coords[1], coords[2], coords[3], coords[4])
    else
      self.icon:SetTexture(ns.COIN)
      self.icon:SetTexCoord(0, 1, 0, 1)
    end
    local total = row and #row.log or 0
    if total > 0 then
      text = text .. "\n|cffb8b8c8" .. total .. " in the jar.|r"
    end
    self.text:SetText(text)
    self.t = 0
    self:SetAlpha(self.unlocked and 1 or 0)
    self:Show()
  end

  banner:SetScript("OnUpdate", BannerOnUpdate)
  BannerMouse(false) -- never in the way of clicks, except while it is being placed
end

-- Show the banner for an announcement by `key`. Returns true when it will be shown.
function ns.ShowBanner(key, text)
  if not banner then
    local ok = pcall(CreateBanner)
    if not ok or not banner then return false end
  end
  if banner.unlocked then return false end
  if banner:IsShown() then
    -- One at a time; a busy moment shortens each. More than a handful waiting is old news.
    if #bannerQueue < 4 then bannerQueue[#bannerQueue + 1] = { key, text } end
    return true
  end
  banner:Play(key, text)
  return true
end

-- Leave the banner on screen so that it can be dragged somewhere else.
function ns.MoveBanner(reset)
  if not banner then
    local ok = pcall(CreateBanner)
    if not ok or not banner then return end
  end
  if reset then
    ns.settings.bannerPos = nil
    PlaceBanner()
  end
  for i = #bannerQueue, 1, -1 do bannerQueue[i] = nil end
  banner.unlocked = true
  BannerMouse(true)
  banner.hint:Show()
  local name = ns.ColoredName(ns.me)
  local text, found = ns.MessageText():gsub("<[Nn]ame>", function() return name end)
  if found == 0 then text = name .. ": " .. text end
  banner:Play(ns.me, text)
end

------------------------------------------------------------------------------------------------
-- Settings panel (Esc > Options > AddOns > SwearJar)
------------------------------------------------------------------------------------------------
local categoryID

local function SetCustom(text)
  text = strtrim(text or "")
  if text == "" then return end
  ns.settings.custom = text
  ns.settings.message = "custom"
  ns.Say("announcement set. For your kills, the guild will see:")
  ns.Announce(ns.me, 1, true)
end

StaticPopupDialogs["SWEARJAR_CUSTOM"] = {
  text = "What guild members with SwearJar see when you kill a grey.\nWrite <name> where your name goes.",
  button1 = ACCEPT,
  button2 = CANCEL,
  hasEditBox = true,
  editBoxWidth = 320,
  maxLetters = 120,
  OnShow = function(self)
    local box = self.EditBox or self.editBox
    box:SetText(ns.settings.custom or "")
    box:HighlightText()
    box:SetFocus()
  end,
  OnAccept = function(self) SetCustom((self.EditBox or self.editBox):GetText()) end,
  EditBoxOnEnterPressed = function(self)
    SetCustom(self:GetText())
    self:GetParent():Hide()
  end,
  EditBoxOnEscapePressed = function(self) self:GetParent():Hide() end,
  timeout = 0,
  whileDead = true,
  hideOnEscape = true,
  preferredIndex = 3,
}

local function RegisterSettings()
  if not (Settings and Settings.RegisterVerticalLayoutCategory) then return end
  local category, layout = Settings.RegisterVerticalLayoutCategory("SwearJar")
  local db = ns.settings

  local function Add(key, name, onChange)
    local setting = Settings.RegisterAddOnSetting(category, "SwearJar_" .. key, key, db,
      type(ns.DEFAULTS[key]), name, ns.DEFAULTS[key])
    if onChange then setting:SetValueChangedCallback(onChange) end
    return setting
  end
  local function AddButton(name, label, onClick, tooltip)
    if not (CreateSettingsButtonInitializer and layout and layout.AddInitializer) then return end
    pcall(function()
      layout:AddInitializer(CreateSettingsButtonInitializer(name, label, onClick, tooltip, true))
    end)
  end

  AddButton("Leaderboard", "Open", function() ns.Toggle() end,
    "Open the leaderboard. Also on the minimap button, in the addon list by the minimap, and bindable "
      .. "under Key Bindings > SwearJar.")
  Settings.CreateCheckbox(category, Add("announce", "Announce guildmates' grey kills"),
    "Show it on my screen when a guildmate with SwearJar kills a grey player, in the wording they chose.")
  Settings.CreateCheckbox(category, Add("announceSelf", "Announce my own grey kills"),
    "Show it on my screen as well when I kill a grey player myself. Guildmates see it either way.")
  Settings.CreateCheckbox(category, Add("banner", "Banner"),
    "Announce with a banner across the screen, like the death notices of hardcore realms.")
  AddButton("Banner position", "Move", function() ns.MoveBanner() end,
    "Put the banner on screen to drag it somewhere else. Right-click it when done.")
  Settings.CreateCheckbox(category, Add("chat", "Chat line"),
    "Announce with a line in chat. With both this and the banner off, a chat line is still printed.")
  Settings.CreateDropdown(category, Add("message", "My announcement", function(_, value)
    if value == "custom" then StaticPopup_Show("SWEARJAR_CUSTOM") end
  end), function()
    local c = Settings.CreateControlTextContainer()
    for _, m in ipairs(ns.MESSAGES) do c:Add(m.key, m.text) end
    c:Add("custom", "Custom: " .. tostring(db.custom))
    return c:GetData()
  end, "What guild members with SwearJar see when you kill a grey player. <name> stands for your name. "
    .. "Pick Custom to write your own. Their kills show in the wording they chose.")
  AddButton("Custom announcement", "Edit", function() StaticPopup_Show("SWEARJAR_CUSTOM") end,
    "Write your own announcement for your kills. Use <name> for your name.")
  Settings.CreateCheckbox(category, Add("sound", "Coin sound"),
    "Play a coin sound with each announcement.")
  Settings.CreateCheckbox(category, Add("minimap", "Minimap button", UpdateButton),
    "Show the SwearJar button on the minimap.")

  Settings.RegisterAddOnCategory(category)
  categoryID = category.GetID and category:GetID() or category.ID
end

function ns.OpenOptions()
  if categoryID and Settings and Settings.OpenToCategory then
    local ok = pcall(Settings.OpenToCategory, categoryID)
    if ok then return end
  end
  ns.Say("the options are under Esc > Options > AddOns > SwearJar.")
end

------------------------------------------------------------------------------------------------
-- Slash command: an alternative way in, and the debugging tools
------------------------------------------------------------------------------------------------
StaticPopupDialogs["SWEARJAR_RESET"] = {
  text = "Wipe this character's grey kills for the whole guild?\n\nEveryone's board will show you starting "
    .. "over, and that you wiped your record.",
  button1 = YES,
  button2 = NO,
  OnAccept = function() ns.ResetMine(); ns.Say("your record is wiped.") end,
  timeout = 0,
  whileDead = true,
  hideOnEscape = true,
  preferredIndex = 3,
}

local function Status()
  local S = ns.Sync
  local digest, rows = ns.Digest()
  local kills = 0
  for _, row in pairs(ns.rows) do kills = kills + #row.log end
  ns.Say(("guild %s; %d players, %d kills on the board; board hash %s"):format(tostring(ns.guild), rows, kills,
    ns.Enc(digest)))
  print("  " .. S.Status())
  local want, serve = 0, 0
  for _ in pairs(S.want) do want = want + 1 end
  for _ in pairs(S.serve) do serve = serve + 1 end
  print(("  messages sent %d, received %d; queued %d; behind on %d rows; answering %d requests"):format(S.sent,
    S.received, #S.queue[1] + #S.queue[2] + #S.queue[3], want, serve))
  if S.digestAt then print(("  next board hash broadcast in %.0f s"):format(math.max(0, S.digestAt - GetTime()))) end
  print("  " .. ns.Kills.Describe())
end

local function Slash(msg)
  local cmd, rest = (msg or ""):match("^%s*(%S*)%s*(.-)%s*$")
  cmd = cmd:lower()
  if cmd == "" then
    ns.Toggle()
  elseif cmd == "options" or cmd == "config" then
    ns.OpenOptions()
  elseif cmd == "status" then
    Status()
  elseif cmd == "sync" then
    ns.Sync.Poke()
    ns.Say(ns.guild and "comparing boards with the guild." or "you are not in a guild.")
  elseif cmd == "test" then
    ns.Announce(ns.me, 1, true)
  elseif cmd == "banner" then
    ns.MoveBanner(rest:lower() == "reset")
  elseif cmd == "message" then
    if rest == "" then StaticPopup_Show("SWEARJAR_CUSTOM") else SetCustom(rest) end
  elseif cmd == "minimap" then
    ns.settings.minimap = not ns.settings.minimap
    UpdateButton()
  elseif cmd == "debug" then
    ns.settings.debug = not ns.settings.debug
    ns.Say("debug messages " .. (ns.settings.debug and "on." or "off."))
  elseif cmd == "fakekill" then
    -- For testing sync without hunting lowbies. Only with debug on, and it is a real entry in your record.
    if not ns.settings.debug then
      ns.Say("turn on /swearjar debug first. A fake kill goes on your record like a real one.")
    else
      ns.RecordKill(GetServerTime(), math.max(1, math.min(5, tonumber(rest) or 1)))
    end
  elseif cmd == "reset" then
    StaticPopup_Show("SWEARJAR_RESET")
  else
    ns.Say("commands:")
    print("  /swearjar - open or close the leaderboard")
    print("  /swearjar options - open the settings")
    print("  /swearjar message <text> - the announcement the guild sees for your kills (<name> = you)")
    print("  /swearjar test - show the announcement")
    print("  /swearjar banner [reset] - move the announcement banner, or put it back")
    print("  /swearjar minimap - show or hide the minimap button")
    print("  /swearjar status | sync | debug - what the sync is doing, compare now, verbose messages")
    print("  /swearjar reset - wipe this character's record for the whole guild")
  end
end

function ns.InitUI()
  RegisterSettings()
  UpdateButton()
  SLASH_SWEARJAR1 = "/swearjar"
  SLASH_SWEARJAR2 = "/sj"
  SlashCmdList.SWEARJAR = Slash
end
