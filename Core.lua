-- SwearJar: a guild leaderboard of "grey" kills in world PvP.
--
-- Every character keeps a ledger of its own grey kills: a sorted list of server timestamps, one entry per
-- kill, so two kills in the same second are simply the same timestamp twice. Only a character's own client
-- ever adds entries to its ledger; everybody else mirrors it over the guild addon channel (Sync.lua).
--
-- This file: saved data, the ledger maths (merge, hash, wire encoding) and the announcements.
--   Kills.lua  notices the kills           Sync.lua  keeps the guild's copies identical
--   UI.lua     leaderboard window, minimap button, settings, slash command

local ADDON, ns = ...
local issecret = issecretvalue or function() return false end
ns.issecret = issecret

ns.ICON = "Interface\\Icons\\INV_Misc_Coin_03"
ns.COIN = "Interface\\MoneyFrame\\UI-SilverIcon" -- the round silver coin of money displays
ns.JAR = 1387609 -- file id of the glass jar item icon ("Jar of Snow"); its file name has a space in it

ns.DEFAULTS = {
  announce = true,      -- announce it when a guildmate kills a grey
  announceSelf = true,  -- ... and when I do
  banner = true,        -- announce with the banner across the screen
  chat = true,          -- announce with a line in chat
  message = "silver",   -- which of MESSAGES to use, or "custom"
  custom = "<name> should be ashamed.",
  sound = true,         -- coin sound with the announcement
  minimap = true,       -- minimap button
  minimapAngle = 215,
}

-- Announcement texts; <name> becomes the killer's name.
ns.MESSAGES = {
  { key = "silver", text = "<name> put a silver in the swear jar." },
  { key = "child",  text = "<name> killed a child." },
  { key = "size",   text = "<name> should pick on someone their own size." },
}

function ns.Say(msg) print("|cffc0c0c0SwearJar|r: " .. msg) end
function ns.Debug(msg)
  if ns.settings and ns.settings.debug then print("|cff808080SwearJar debug|r: " .. tostring(msg)) end
end

------------------------------------------------------------------------------------------------
-- Numbers on the wire: base 36
------------------------------------------------------------------------------------------------
local DIGITS = "0123456789abcdefghijklmnopqrstuvwxyz"

local function Enc(n)
  n = math.floor(n)
  if n <= 0 then return "0" end
  local s = ""
  while n > 0 do
    local d = n % 36
    s = DIGITS:sub(d + 1, d + 1) .. s
    n = (n - d) / 36
  end
  return s
end

local VALUE = {}
for i = 1, #DIGITS do VALUE[DIGITS:byte(i)] = i - 1 end

-- Not tonumber(s, 36): that goes through a C long, which is 32 bits on Windows and too tight for the hashes.
local function Dec(s)
  if type(s) ~= "string" or #s == 0 or #s > 8 then return nil end
  local n = 0
  for i = 1, #s do
    local v = VALUE[s:byte(i)]
    if not v then return nil end
    n = n * 36 + v
  end
  return n
end

ns.Enc, ns.Dec = Enc, Dec

-- "a;b;;c" -> { "a", "b", "", "c" }
function ns.Split(s, sep)
  local out = {}
  for field in (s .. sep):gmatch("(.-)" .. sep) do out[#out + 1] = field end
  return out
end

------------------------------------------------------------------------------------------------
-- Ledger maths
------------------------------------------------------------------------------------------------
local MOD = 4294967291 -- largest prime below 2^32; h * 31 + x stays far inside a double's exact range

-- Order-sensitive hash of a (sorted) ledger. Two ledgers with the same length and hash are taken to be equal.
function ns.HashLog(log)
  local h = 0
  for i = 1, #log do h = (h * 31 + log[i]) % MOD end
  return h
end

local function HashStr(s)
  local h = 0
  for i = 1, #s do h = (h * 31 + s:byte(i)) % MOD end
  return h
end

-- Merge two sorted ledgers. A timestamp ends up in the result as many times as in whichever ledger has it
-- more often, so merging is safe to repeat and safe to do in any order: copies can only grow towards the
-- owner's full ledger, never double-count.
function ns.Union(a, b)
  local out, i, j, na, nb = {}, 1, 1, #a, #b
  while i <= na or j <= nb do
    local x, y = a[i], b[j]
    if y == nil or (x ~= nil and x < y) then
      out[#out + 1] = x
      i = i + 1
    elseif x == nil or y < x then
      out[#out + 1] = y
      j = j + 1
    else
      local ca, cb = 0, 0
      while a[i] == x do ca = ca + 1; i = i + 1 end
      while b[j] == x do cb = cb + 1; j = j + 1 end
      for _ = 1, math.max(ca, cb) do out[#out + 1] = x end
    end
  end
  return out
end

-- The ledger from timestamp `since` on, as runs: { { timestamp, how many kills that second }, ... }
function ns.Runs(log, since)
  local runs, n = {}, 0
  for i = 1, #log do
    local ts = log[i]
    if ts >= since then
      local last = runs[n]
      if last and last[1] == ts then
        last[2] = last[2] + 1
      else
        n = n + 1
        runs[n] = { ts, 1 }
      end
    end
  end
  return runs
end

-- Pack runs[first..] into at most `room` bytes: the first timestamp in full, then the gap to each next one,
-- "*n" after a timestamp with n kills. Returns the text and the index of the first run that did not fit.
-- A run is never split, so every packed piece can be merged on its own.
function ns.EncodeRuns(runs, first, room)
  local parts, len, prev, i = {}, 0, nil, first
  while i <= #runs do
    local run = runs[i]
    local tok = Enc(prev and (run[1] - prev) or run[1])
    if run[2] > 1 then tok = tok .. "*" .. Enc(run[2]) end
    local add = #tok + (prev and 1 or 0)
    if prev and len + add > room then break end
    parts[#parts + 1] = tok
    len = len + add
    prev = run[1]
    i = i + 1
  end
  return table.concat(parts, ","), i
end

local MIN_TS = 1600000000

-- Back to a sorted ledger, or nil if the text is not what EncodeRuns writes (or holds nonsense dates).
function ns.DecodeRuns(text)
  local out, prev = {}, nil
  if text == "" then return out end
  local latest = (GetServerTime and GetServerTime() or time()) + 3600
  for _, tok in ipairs(ns.Split(text, ",")) do
    local a, c = tok:match("^([0-9a-z]+)%*([0-9a-z]+)$")
    if not a then a = tok:match("^[0-9a-z]+$") end
    local v = a and Dec(a)
    local count = c and Dec(c) or 1
    if not v or not count or count < 1 or count > 500 then return nil end
    if prev and v < 1 then return nil end
    local ts = prev and (prev + v) or v
    if ts < MIN_TS or ts > latest then return nil end
    for _ = 1, count do out[#out + 1] = ts end
    prev = ts
  end
  return out
end

------------------------------------------------------------------------------------------------
-- Saved data
------------------------------------------------------------------------------------------------
-- SwearJarDB = {
--   settings = { ... },
--   own    = { [key] = row },                 -- every character of this account; key = GUID without "Player-"
--   guilds = { [guild] = { rows = { [key] = row } } },  -- what we mirror for everybody else, per guild
-- }
-- row = { g = generation, log = { timestamps }, name =, class =, h = hash of log (cache) }
-- A row's state is (g, #log, h). The generation only goes up when its owner wipes their record.

ns.rows = {} -- [key] = row: everybody on the current guild's board, own characters included

function ns.KeyOf(guid)
  if type(guid) ~= "string" or issecret(guid) then return nil end
  return guid:match("^Player%-([%w%-]+)$")
end

function ns.ValidKey(key)
  return type(key) == "string" and #key >= 3 and #key <= 24 and not key:find("[^%w%-]")
end

local function CleanRow(row)
  if type(row.g) ~= "number" then row.g = 0 end
  local log = {}
  if type(row.log) == "table" then
    for _, ts in ipairs(row.log) do
      if type(ts) == "number" then log[#log + 1] = math.floor(ts) end
    end
    table.sort(log)
  end
  row.log = log
  row.h = ns.HashLog(log)
  return row
end

local function Fold(into, from)
  if from.g > into.g then
    into.g, into.log = from.g, from.log
  elseif from.g == into.g then
    into.log = ns.Union(into.log, from.log)
  end
  into.h = ns.HashLog(into.log)
end

function ns.InitDB()
  SwearJarDB = SwearJarDB or {}
  local db = SwearJarDB
  db.settings = db.settings or {}
  for k, v in pairs(ns.DEFAULTS) do
    if db.settings[k] == nil then db.settings[k] = v end
  end
  db.own = db.own or {}
  db.guilds = db.guilds or {}
  ns.db, ns.settings = db, db.settings
end

-- (Re)build ns.rows for the guild this character is in now.
function ns.BuildRows()
  local db, me = ns.db, ns.me
  local rows = {}
  local mine = db.own[me]
  if not mine then
    mine = { g = 0, log = {} }
    db.own[me] = mine
  end
  mine.name, mine.class, mine.guild = ns.myName, ns.myClass, ns.guild
  for _, row in pairs(db.own) do CleanRow(row) end

  if ns.guild then
    local guild = db.guilds[ns.guild]
    if not guild then
      guild = { rows = {} }
      db.guilds[ns.guild] = guild
    end
    for key, row in pairs(guild.rows) do
      CleanRow(row)
      if db.own[key] then -- one of my own characters: keep a single record of it
        Fold(db.own[key], row)
        guild.rows[key] = nil
      else
        rows[key] = row
      end
    end
    for key, row in pairs(db.own) do
      if row.guild == ns.guild then rows[key] = row end
    end
  end
  rows[me] = mine
  ns.rows = rows
  ns.digest = nil
end

local MAX_ROWS = 3000

-- The row for a key; with `create`, makes an empty one for a guildmate we had not heard of.
function ns.GetRow(key, create)
  local row = ns.rows[key]
  if row or not create or not ns.guild or not ns.ValidKey(key) then return row end
  local guild = ns.db.guilds[ns.guild]
  local count = 0
  for _ in pairs(ns.rows) do count = count + 1 end
  if count >= MAX_ROWS then return nil end
  row = ns.db.own[key]
  if not row then
    row = { g = 0, log = {}, h = 0 }
    guild.rows[key] = row
  end
  ns.rows[key] = row
  ns.digest = nil
  return row
end

-- Call after changing a row's ledger or generation.
function ns.Touch(key, row)
  row.h = ns.HashLog(row.log)
  ns.digest = nil
  if ns.Sync then ns.Sync.RowChanged(key) end
  if ns.RefreshUI then ns.RefreshUI() end
end

-- One number for the whole board: equal on two clients exactly when every row's state is.
function ns.Digest()
  if ns.digest then return ns.digest, ns.rowCount end
  local keys = {}
  for key in pairs(ns.rows) do keys[#keys + 1] = key end
  table.sort(keys)
  local d = 7
  for _, key in ipairs(keys) do
    local row = ns.rows[key]
    d = (d * 31 + HashStr(key)) % MOD
    d = (d * 31 + row.g) % MOD
    d = (d * 31 + #row.log) % MOD
    d = (d * 31 + row.h) % MOD
  end
  ns.digest, ns.rowCount = d, #keys
  return d, #keys
end

------------------------------------------------------------------------------------------------
-- Names
------------------------------------------------------------------------------------------------
-- Names travel with kill and history messages. A row we only know from someone else's index has none yet;
-- the guild roster (which carries GUIDs) fills those in.

local function CleanName(s, max)
  if type(s) ~= "string" or issecret(s) then return nil end
  s = s:gsub("[;:|%c]", ""):sub(1, max)
  if s == "" then return nil end
  return s
end
ns.CleanName = CleanName

function ns.SetName(key, name, class)
  local row = ns.rows[key]
  if not row or key == ns.me then return end
  name, class = CleanName(name, 48), CleanName(class, 20)
  if name and row.name ~= name then
    row.name = name
    if ns.RefreshUI then ns.RefreshUI() end
  end
  if class then row.class = class end
end

local rosterAt = -1000
function ns.NamesFromRoster()
  if not ns.guild or not GetNumGuildMembers or GetTime() - rosterAt < 20 then return end
  local missing = false
  for _, row in pairs(ns.rows) do
    if not row.name then missing = true break end
  end
  if not missing then return end
  rosterAt = GetTime()
  local ok, n = pcall(GetNumGuildMembers)
  if not ok or issecret(n) or type(n) ~= "number" then return end
  for i = 1, math.min(n, 2000) do
    local name, _, _, _, _, _, _, _, _, _, class, _, _, _, _, _, guid = GetGuildRosterInfo(i)
    local key = ns.KeyOf(guid)
    local row = key and ns.rows[key]
    if row and not row.name and type(name) == "string" and not issecret(name) then
      if Ambiguate then name = Ambiguate(name, "none") end
      row.name = CleanName(name, 48)
      if not row.class and type(class) == "string" and not issecret(class) then row.class = class end
    end
  end
end

function ns.NameOf(key)
  local row = ns.rows[key]
  return row and row.name or ("Unknown " .. key:sub(-4))
end

function ns.ColoredName(key)
  local row = ns.rows[key]
  local name = ns.NameOf(key)
  local color = row and row.class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[row.class]
  if color then return ("|cff%02x%02x%02x%s|r"):format(color.r * 255, color.g * 255, color.b * 255, name) end
  return name
end

------------------------------------------------------------------------------------------------
-- Announcements
------------------------------------------------------------------------------------------------
-- An announcement text as it may travel and be shown: no escape codes (colours, pictures, links, line
-- breaks), no control characters, at most 200 bytes. nil if nothing is left.
function ns.CleanText(s)
  if type(s) ~= "string" or issecret(s) then return nil end
  s = s:gsub("[|%c]", "")
  if #s > 200 then
    s = s:sub(1, 200):gsub("[\192-\255][\128-\191]*$", "") -- no character cut in half at the end
  end
  s = s:match("^%s*(.-)%s*$")
  if s == "" then return nil end
  return s
end

-- The wording this player has chosen for their own kills. It travels with each kill (Sync), so that
-- everybody sees the killer's wording, not their own.
function ns.MessageText()
  local s = ns.settings
  local text
  if s.message == "custom" then
    text = ns.CleanText(s.custom)
  else
    for _, m in ipairs(ns.MESSAGES) do
      if m.key == s.message then text = m.text end
    end
  end
  return text or ns.MESSAGES[1].text
end

-- Print the announcement for `count` grey kills by `key`. `force` ignores the on/off settings (test command).
-- `theirs` is the wording the killer sent along; without one (a guildmate on an older version) it is the
-- standard wording.
function ns.Announce(key, count, force, theirs)
  local s = ns.settings
  if not force then
    if key == ns.me then
      if not s.announceSelf then return end
    elseif not s.announce then
      return
    end
  end
  local name = ns.ColoredName(key)
  local wording = key == ns.me and ns.MessageText() or ns.CleanText(theirs) or ns.MESSAGES[1].text
  local text, found = wording:gsub("<[Nn]ame>", function() return name end)
  if found == 0 then text = name .. ": " .. text end
  if count and count > 1 then text = text .. " (x" .. count .. ")" end
  -- Banner, chat line or both. If neither is on, or the banner cannot be shown, the chat line it is.
  local shown = s.banner and ns.ShowBanner and ns.ShowBanner(key, text)
  if s.chat or not shown then
    local frame = DEFAULT_CHAT_FRAME
    if frame and frame.AddMessage then
      frame:AddMessage("|T" .. ns.COIN .. ":0|t " .. text, 0.85, 0.85, 0.9)
    else
      print(text)
    end
  end
  if s.sound and PlaySound then
    pcall(PlaySound, SOUNDKIT and SOUNDKIT.LOOT_WINDOW_COIN_SOUND or 120)
  end
end

------------------------------------------------------------------------------------------------
-- My own kills
------------------------------------------------------------------------------------------------
-- Add `count` grey kills at server time `ts` to this character's ledger and tell the guild.
function ns.RecordKill(ts, count)
  local row = ns.rows[ns.me]
  if not row then return end
  local log = row.log
  for _ = 1, count do
    local i = #log
    while i > 0 and log[i] > ts do i = i - 1 end
    table.insert(log, i + 1, ts)
  end
  ns.Touch(ns.me, row)
  ns.Announce(ns.me, count)
  if ns.Sync then ns.Sync.OwnKill(ts, count) end
end

-- Wipe this character's record for everybody: start a new generation with an empty ledger.
function ns.ResetMine()
  local row = ns.rows[ns.me]
  if not row then return end
  row.g = row.g + 1
  row.log = {}
  ns.Touch(ns.me, row)
  if ns.Sync then ns.Sync.OwnReset() end
end

------------------------------------------------------------------------------------------------
-- Startup
------------------------------------------------------------------------------------------------
local function ReadIdentity()
  ns.me = ns.KeyOf(UnitGUID("player"))
  -- WoW Forever characters have a surname: UnitName's second return for the player.
  local first, last = UnitName("player")
  local name = (type(first) == "string" and not issecret(first)) and first or "Unknown"
  if type(last) == "string" and not issecret(last) and last ~= "" then
    local consts = Constants and Constants.CharacterNameSeparatorConsts
    name = name .. (consts and consts.CHARACTERNAME_SURNAME_SEPARATOR or " ") .. last
  end
  ns.myName = CleanName(name, 48) or "Unknown"
  local _, class = UnitClass("player")
  ns.myClass = (type(class) == "string" and not issecret(class)) and class or nil
end

local function CurrentGuild()
  if not IsInGuild or not IsInGuild() then return nil, true end
  local name, _, _, realm = GetGuildInfo("player")
  if type(name) ~= "string" or issecret(name) or name == "" then return nil, false end -- not loaded yet
  if type(realm) == "string" and not issecret(realm) and realm ~= "" then name = name .. "-" .. realm end
  return name, true
end

local function CheckGuild()
  if not ns.me then return end
  local guild, known = CurrentGuild()
  if not known then return end
  if guild ~= ns.guild or not ns.started then
    ns.guild = guild
    ns.started = true
    ns.BuildRows()
    if ns.Sync then ns.Sync.Reset() end
    if ns.RefreshUI then ns.RefreshUI() end
  end
end

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:SetScript("OnEvent", function(self, event, arg1)
  if event == "ADDON_LOADED" then
    if arg1 ~= ADDON then return end
    ns.InitDB()
    self:UnregisterEvent("ADDON_LOADED")
  elseif event == "PLAYER_LOGIN" then
    ReadIdentity()
    if not ns.me then return end -- no readable GUID: nothing can work
    ns.BuildRows() -- guild not known yet: just my own row for now
    self:RegisterEvent("PLAYER_GUILD_UPDATE")
    self:RegisterEvent("GUILD_ROSTER_UPDATE")
    self:RegisterEvent("PLAYER_ENTERING_WORLD")
    local roster = C_GuildInfo and C_GuildInfo.GuildRoster or GuildRoster
    if roster and IsInGuild and IsInGuild() then pcall(roster) end
    if ns.Kills then ns.Kills.Enable() end
    if ns.InitUI then ns.InitUI() end
    CheckGuild()
  elseif event == "PLAYER_ENTERING_WORLD" then
    CheckGuild()
    if ns.Sync then ns.Sync.EnteredWorld() end
  else
    CheckGuild()
    if event == "GUILD_ROSTER_UPDATE" and ns.RefreshUI then ns.RefreshUI() end
  end
end)
