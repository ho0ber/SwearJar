-- Noticing grey kills.
--
-- The combat log is closed to addons on WoW Forever, but the PARTY_KILL event still fires with the killer's
-- and the victim's GUIDs. It carries no level, so the levels of enemy players are remembered as they pass
-- through the target, mouseover, focus and nameplates, and looked up when one of them dies.
--
-- A victim whose level was never seen (an AoE kill with nameplates off) is decided by honor instead: a grey
-- kill is the one that awards none. That fallback only switches on once this character has seen an honor
-- message at all, so a client where those never arrive cannot turn every unknown kill into a grey one.
--
-- Only killing blows by this character (or its pet) outside instances count.

local ADDON, ns = ...
local issecret = ns.issecret

local K = {}
ns.Kills = K

local SKULL = 999      -- level shown as ?? : far above us, never grey
local HONOR_WAIT = 4   -- seconds an unknown-level kill waits for its honor message

local levels, levelCount = {}, 0 -- [guid] = level
local trivial = {}               -- [guid] = true when the client itself calls the unit trivial (grey)
local burst, burstQueued = {}, false
local pending = {}               -- unknown-level kills waiting for the honor check: { ts, t, guid }
local honorAt, fairAt = {}, {}   -- GetTime() of recent honor messages / of my kills known not to be grey

local function Plain(v)
  if issecret(v) then return nil end
  return v
end

-- Remember what this unit token shows, if it is a player with a readable level.
local function NoteUnit(unit)
  if not Plain(UnitExists(unit)) or not Plain(UnitIsPlayer(unit)) then return end
  local guid, level = Plain(UnitGUID(unit)), Plain(UnitLevel(unit))
  if type(guid) ~= "string" or type(level) ~= "number" or level == 0 then return end
  if not levels[guid] then
    if levelCount >= 1000 then
      levels, trivial, levelCount = {}, {}, 0
    end
    levelCount = levelCount + 1
  end
  levels[guid] = level < 0 and SKULL or level
  if UnitIsTrivial then
    trivial[guid] = Plain(UnitIsTrivial(unit)) == true or nil
  end
end

local function Note(unit)
  if type(unit) == "string" and not issecret(unit) then pcall(NoteUnit, unit) end
end

-- The highest level that is grey to this character, or nil when its own level can't be read.
function K.GreyLevel()
  local level = Plain(UnitLevel("player"))
  if type(level) ~= "number" or level < 1 then return nil end
  if GetQuestGreenRange then
    -- What the client itself uses to colour levels: grey starts one below the green range.
    local ok, range = pcall(GetQuestGreenRange, "player")
    if ok and type(range) == "number" and not issecret(range) and range >= 3 and range <= 25 then
      return level - range - 1
    end
  end
  -- Classic rule, as used for honor and experience.
  if level <= 5 then return 0 end
  if level <= 39 then return level - 5 - math.floor(level / 10) end
  return level - 1 - math.floor(level / 5)
end

local function SameUnit(unit, guid)
  local ok, same = pcall(function() return Plain(UnitGUID(unit)) == guid end)
  return ok and same
end

local SCAN = { "target", "mouseover", "focus", "targettarget", "pettarget" }

-- A unit token that is this player right now, if there is one (a fresh corpse still has its nameplate).
local function FindUnit(guid)
  for _, unit in ipairs(SCAN) do
    if SameUnit(unit, guid) then return unit end
  end
  if not (C_NamePlate and C_NamePlate.GetNamePlates) then return end
  local ok, plates = pcall(C_NamePlate.GetNamePlates)
  if not ok or issecret(plates) or type(plates) ~= "table" then return end
  for _, plate in pairs(plates) do
    local unit = type(plate) == "table" and (plate.namePlateUnitToken or plate.unitToken)
    if type(unit) == "string" and not issecret(unit) and SameUnit(unit, guid) then return unit end
  end
end

-- true / false, or nil when the victim's level is unknown.
local function IsGrey(guid)
  local unit = FindUnit(guid)
  if unit then Note(unit) end
  if trivial[guid] then return true end
  local level, grey = levels[guid], K.GreyLevel()
  if not level or not grey then return nil end
  return level <= grey
end

-- Kills from one burst of AoE arrive as separate events in the same instant: record them together.
local function Flush()
  burstQueued = false
  local list = burst
  burst = {}
  for ts, count in pairs(list) do ns.RecordKill(ts, count) end
end

local function Count(ts)
  burst[ts] = (burst[ts] or 0) + 1
  if not burstQueued then
    burstQueued = true
    C_Timer.After(0.3, Flush)
  end
end

-- Take the entries of `list` (GetTime stamps) that fall in [from, to] out of it; returns how many.
local function Take(list, from, to)
  local n, keep = 0, {}
  for _, t in ipairs(list) do
    if t >= from and t <= to then n = n + 1 elseif t > to then keep[#keep + 1] = t end
  end
  return n, keep
end

local function ResolvePending()
  local now = GetTime()
  local due, wait = {}, {}
  for _, p in ipairs(pending) do
    if now - p.t >= HONOR_WAIT - 0.1 then due[#due + 1] = p else wait[#wait + 1] = p end
  end
  pending = wait
  if #due == 0 then return end
  -- Honor messages around these kills that my known fair kills don't already explain.
  local from, to = due[1].t - 1.5, due[#due].t + HONOR_WAIT
  local honor, fair
  honor, honorAt = Take(honorAt, from, to)
  fair, fairAt = Take(fairAt, from, to)
  local spare = math.max(0, honor - fair)
  local me = ns.db.own[ns.me]
  for _, p in ipairs(due) do
    local grey = IsGrey(p.guid) -- the level may have turned up since (corpse moused over)
    if grey == nil then
      if not (me and me.honorSeen) then
        ns.Debug("kill of a player of unknown level, and no honor message seen yet: not counted")
        grey = false
      elseif spare > 0 then
        spare = spare - 1
        grey = false
      else
        ns.Debug("kill of a player of unknown level gave no honor: counted as grey")
        grey = true
      end
    end
    if grey then Count(p.ts) end
  end
end

local function IsMine(guid)
  local me, pet = Plain(UnitGUID("player")), Plain(UnitGUID("pet"))
  return guid == me or (pet ~= nil and guid == pet)
end

local function OnPartyKill(attacker, victim)
  if issecret(attacker) or issecret(victim) then
    ns.Debug("kill event with hidden GUIDs skipped")
    return
  end
  if type(attacker) ~= "string" or type(victim) ~= "string" or not victim:find("^Player%-") then return end
  if not IsMine(attacker) then return end
  local inside, kind = IsInInstance()
  if Plain(inside) then
    ns.Debug("player kill inside an instance (" .. tostring(Plain(kind)) .. ") ignored")
    return
  end
  local grey = IsGrey(victim)
  ns.Debug(("player kill: level %s, grey at %s and below -> %s"):format(tostring(levels[victim]),
    tostring(K.GreyLevel()), tostring(grey)))
  if grey then
    Count(GetServerTime())
  elseif grey == false then
    fairAt[#fairAt + 1] = GetTime()
  else
    pending[#pending + 1] = { ts = GetServerTime(), t = GetTime(), guid = victim }
    C_Timer.After(HONOR_WAIT, ResolvePending)
  end
end

local function OnHonor()
  local me = ns.db.own[ns.me]
  if me then me.honorSeen = true end
  local now = GetTime()
  if #honorAt > 60 then honorAt = {} end
  honorAt[#honorAt + 1] = now
end

function K.Enable()
  local frame = CreateFrame("Frame")
  K.frame = frame
  for _, event in ipairs({ "PARTY_KILL", "CHAT_MSG_COMBAT_HONOR_GAIN", "PLAYER_TARGET_CHANGED",
      "UPDATE_MOUSEOVER_UNIT", "PLAYER_FOCUS_CHANGED", "NAME_PLATE_UNIT_ADDED" }) do
    pcall(frame.RegisterEvent, frame, event) -- an event this client doesn't have must not stop the rest
  end
  K.available = frame:IsEventRegistered("PARTY_KILL")
  frame:SetScript("OnEvent", function(_, event, a, b)
    if event == "PARTY_KILL" then
      OnPartyKill(a, b)
    elseif event == "CHAT_MSG_COMBAT_HONOR_GAIN" then
      OnHonor()
    elseif event == "PLAYER_TARGET_CHANGED" then
      Note("target")
    elseif event == "UPDATE_MOUSEOVER_UNIT" then
      Note("mouseover")
    elseif event == "PLAYER_FOCUS_CHANGED" then
      Note("focus")
    else
      Note(a)
    end
  end)
end

-- For /swearjar status
function K.Describe()
  local grey, level = K.GreyLevel(), Plain(UnitLevel("player"))
  local me = ns.db.own[ns.me]
  return ("kill event %s; at level %s players of level %s and below are grey; %d enemy levels remembered; "
    .. "honor fallback %s"):format(K.available and "available" or "NOT available", tostring(level),
    tostring(grey), levelCount, (me and me.honorSeen) and "on" or "off (no honor message seen yet)")
end
