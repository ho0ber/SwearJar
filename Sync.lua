-- Keeping every guild member's copy of the board identical, over the guild addon channel.
--
-- A row's state is (generation, number of kills, hash of its ledger). Everything is broadcast to the guild,
-- so one answer serves everybody who was missing the same thing.
--
--   D  digest     one hash of my whole board. Sent after login and every few minutes, unless somebody else
--                 just sent the same one. Equal digest = nothing to do.
--   I  index      "key:generation:count:hash" per row. Sent when a digest shows somebody differs. Rows that
--                 have been on the channel since are left out, so the first index is the only full one.
--   R  request    "send me this row from timestamp T on", addressed to whoever showed the best state
--                 (or to anyone, on a retry).
--   E  entries    a piece of a ledger. Each piece can be merged on its own; merging never double-counts.
--   K  kill       my own grey kill(s), sent as they happen. Also what triggers the announcement.
--   M  message    the wording I chose for my announcements, sent just ahead of each K. A message of its
--                 own, not a field of K, so that versions from before it existed (which drop kinds they
--                 do not know) still read K as they always did. A kill that arrives without one (the two
--                 swapped places, or the killer runs such a version) waits a moment before it is announced.
--
-- Nothing here is urgent except K: sends go through one queue at about a message a second, replies wait a
-- random moment so that one client answers instead of thirty, and all work is done in small pieces from a
-- quarter-second tick.

local ADDON, ns = ...
local issecret = ns.issecret
local Enc, Dec, Split = ns.Enc, ns.Dec, ns.Split

local S = {}
ns.Sync = S

local PREFIX = "SwearJar1"
local MAX_LEN = 250                     -- addon messages carry 255 bytes
local BURST, REFILL = 5, 1.2            -- up to 5 messages at once, then one every 1.2 s
local RESERVE = 3                       -- of those 5, kept back from history for kills and bookkeeping
local DIGEST_MIN, DIGEST_MAX = 300, 480 -- seconds between digests

S.sent, S.received = 0, 0

local function Rand(a, b) return a + math.random() * (b - a) end

-- 1: first is ahead, -1: first is behind, 0: same, 2: same size but different contents
local function Cmp(g1, n1, h1, g2, n2, h2)
  if g1 ~= g2 then return g1 > g2 and 1 or -1 end
  if n1 ~= n2 then return n1 > n2 and 1 or -1 end
  if h1 == h2 then return 0 end
  return 2
end

local function Clear()
  S.queue = { {}, {}, {} } -- 1: my kills, 2: digests / indexes / requests, 3: history
  S.tokens, S.lastPump, S.holdUntil, S.headFails = BURST, GetTime(), 0, 0
  S.best = {}   -- [key] = { g, n, h, src, t }: the best state anyone else has shown for the row
  S.aired = {}  -- [key] = when my current state of the row was last on the channel (from me or a peer)
  S.want = {}   -- [key] = { tries, at, full, waitOn }: rows I am behind on
  S.serve = {}  -- [key] = { since, at, open }: ledgers I am about to send
  S.tell = {}   -- [key] = true: rows where I hold more than somebody showed
  S.tellAll, S.tellSince, S.indexAt, S.indexLast = false, 0, nil, nil
  S.wantAt = nil -- when the next batch of requests goes out
  S.flow = {}    -- [peer] = when a piece of history last came from them
  S.killBuf, S.killNew, S.killAt = {}, 0, nil
  S.names = {}  -- [key] = { name, class } heard before the row existed
  S.say = {}    -- [key] = the announcement wording that player last sent
  S.sayAt = {}  -- [key] = when it came, until a kill has used it
  S.pend = {}   -- [key] = { count, at }: announcements waiting a moment for their wording
  S.peers, S.peerCount = {}, 0 -- [key] = when last heard from
  S.digestAt, S.lastMatch = nil, nil
  S.asked = nil -- when I last sent a digest that nobody has answered yet
  S.myRealm = ns.me and ns.me:match("^(.*)%-[^%-]+$") or nil
end

-- Keys are "realm-id". Inside a message the realm is left off when it is the sender's own.
local function Short(key)
  local realm, id = key:match("^(.*)%-([^%-]+)$")
  if realm and realm == S.myRealm then return id end
  return key
end

local function Expand(key, from)
  if key:find("-", 1, true) then return key end
  local realm = from:match("^(.*)%-[^%-]+$")
  return realm and (realm .. "-" .. key) or key
end

------------------------------------------------------------------------------------------------
-- Sending
------------------------------------------------------------------------------------------------
-- Extra seconds of random delay before answering something that every client could answer: the more
-- clients there are, the wider the window, so that the first answer is seen before the second is sent.
local function Spread() return math.min(S.peerCount, 40) * 0.25 end

local function Push(prio, text)
  local q = S.queue[prio]
  q[#q + 1] = text
end

local function CanSend()
  if not ns.guild then return false end
  local lock = C_ChatInfo.InChatMessagingLockdown
  if lock then
    local ok, locked = pcall(lock)
    if not ok or issecret(locked) or locked then return false end
  end
  return true
end

local function Pump(now)
  S.tokens = math.min(BURST, S.tokens + (now - S.lastPump) / REFILL)
  S.lastPump = now
  if now < S.holdUntil or not CanSend() then return end
  local sent = 0
  while S.tokens >= 1 and sent < 2 do
    -- History never uses up the burst: it goes out at the refill rate, one piece at a time, and a kill
    -- that happens meanwhile can still be sent at once.
    local q = (#S.queue[1] > 0 and S.queue[1]) or (#S.queue[2] > 0 and S.queue[2])
      or (#S.queue[3] > 0 and sent == 0 and S.tokens >= RESERVE + 1 and S.queue[3])
    if not q then return end
    local ok, result = pcall(C_ChatInfo.SendAddonMessage, PREFIX, q[1], "GUILD")
    -- Modern clients answer with a SendAddonMessageResult (0 = sent), older ones with true.
    if ok and not issecret(result) and (result == nil or result == true or result == 0) then
      table.remove(q, 1)
      S.tokens, S.headFails = S.tokens - 1, 0
      S.sent = S.sent + 1
      sent = sent + 1
    else
      -- Throttled or refused: back off, and give up on a message that keeps failing.
      S.headFails = S.headFails + 1
      if S.headFails >= 5 then
        table.remove(q, 1)
        S.headFails = 0
      end
      S.holdUntil = now + 3
      return
    end
  end
end

------------------------------------------------------------------------------------------------
-- Digest and index
------------------------------------------------------------------------------------------------
local function SendDigest(now)
  local digest, count = ns.Digest()
  Push(2, ("D;%s;%s;%s;%s;%s"):format(ns.me, Enc(digest), Enc(count), ns.myName, ns.myClass or ""))
  S.digestAt = now + Rand(DIGEST_MIN, DIGEST_MAX)
  S.asked = now
end

local function ScheduleIndex(now, a, b)
  if S.indexAt then return end
  S.indexAt, S.indexLast = now + Rand(a, b + Spread()), now + Rand(30, 45)
end

local function SendIndex(now)
  local keys = {}
  for key in pairs(ns.rows) do
    local send = S.tell[key]
    if not send and S.tellAll and not S.want[key] then
      -- Already on the channel since the mismatch showed up: whoever differs has seen it.
      local aired = S.aired[key]
      send = not (aired and aired >= S.tellSince)
    end
    if send then keys[#keys + 1] = key end
  end
  S.tell, S.tellAll, S.indexAt, S.indexLast = {}, false, nil, nil
  if #keys == 0 then return end
  table.sort(keys)
  local head = ("I;%s;%s"):format(ns.me, Enc((ns.Digest())))
  local text = head
  for _, key in ipairs(keys) do
    local row = ns.rows[key]
    local item = (";%s:%s:%s:%s"):format(Short(key), Enc(row.g), Enc(#row.log), Enc(row.h))
    if #text + #item > MAX_LEN then
      Push(2, text)
      text = head
    end
    text = text .. item
    S.aired[key] = now
  end
  Push(2, text)
end

-- Somebody's whole-board hash. Equal: we agree, and my own digest can wait. Different: every client lists
-- its rows, except those somebody else has listed in the meantime.
--
-- Only a digest message (D) starts that for everybody. The digest carried by an index starts it just for
-- the client whose own digest is being answered: it has to mention what the answers left out. Otherwise
-- every index sent while boards are still catching up would start another round of indexes.
local function SawDigest(digest, now, isAnswer)
  if digest == (ns.Digest()) then
    S.lastMatch, S.asked = now, nil
    if S.digestAt then S.digestAt = now + Rand(DIGEST_MIN, DIGEST_MAX) end
    return
  end
  S.lastMatch = nil
  if isAnswer then
    if not S.asked or now - S.asked > 120 then return end
    S.asked = nil
  end
  if not S.tellAll then S.tellAll, S.tellSince = true, now end
  ScheduleIndex(now, 2, 8)
end

------------------------------------------------------------------------------------------------
-- Comparing states
------------------------------------------------------------------------------------------------
-- `from` says its state for `key` is (g, n, h).
local function Claim(from, key, g, n, h, now)
  local row = ns.rows[key]
  if not row then
    row = ns.GetRow(key, true)
    if not row then return end
    local known = S.names[key]
    if known then ns.SetName(key, known[1], known[2]) end
  end
  local b = S.best[key]
  if not b or Cmp(g, n, h, b.g, b.n, b.h) ~= -1 then
    b = b or {}
    S.best[key] = b
    b.g, b.n, b.h, b.src, b.t = g, n, h, from, now
  end
  local c = Cmp(row.g, #row.log, row.h, g, n, h)
  if c ~= 0 and g > row.g then
    -- The owner wiped their record and started over: drop the old generation.
    row.g, row.log = g, {}
    ns.Touch(key, row)
    c = Cmp(row.g, 0, 0, g, n, h)
  end
  if c == 0 then
    S.aired[key] = now
    S.tell[key], S.want[key] = nil, nil
  elseif c == 1 then
    S.tell[key] = true
    ScheduleIndex(now, 2, 6)
  else
    if not S.want[key] then
      -- Rows found missing around the same time are asked for together, in one message. Not at once:
      -- others who just logged in are missing things too, and one answer may serve several of us.
      if not S.wantAt or S.wantAt < now then S.wantAt = now + Rand(1, 8 + Spread()) end
      S.want[key] = { tries = 0, at = S.wantAt }
    end
    S.tell[key] = nil
  end
end

-- Merge a piece of ledger into a row, then see where that leaves me against the best state shown.
local function Absorb(key, row, list, now)
  if #list > 0 then
    local merged = ns.Union(row.log, list)
    if #merged ~= #row.log then
      row.log = merged
      ns.Touch(key, row)
    end
  end
  local b = S.best[key]
  local c = b and Cmp(row.g, #row.log, row.h, b.g, b.n, b.h) or 1
  local w = S.want[key]
  if c == 0 then
    S.want[key] = nil
    S.aired[key] = now
  elseif c == 1 then
    -- I ended up with more than anybody showed (we each had kills the other lacked): say so.
    S.want[key] = nil
    S.tell[key] = true
    ScheduleIndex(now, 2, 6)
  elseif w then
    if c == 2 and not w.full then
      w.full, w.at = true, now + Rand(1, 3) -- same size, different kills: only the whole ledger settles it
    else
      w.at = math.max(w.at, now + 6)        -- more pieces are probably on their way
    end
  end
end

------------------------------------------------------------------------------------------------
-- Requests and answers
------------------------------------------------------------------------------------------------
-- From which timestamp I would ask: my last one when I seem to be merely behind, else everything.
local function WantSince(row, w, b)
  if w.tries == 0 and not w.full and row.g == b.g and #row.log > 0 and #row.log < b.n then
    return row.log[#row.log]
  end
  return 0
end

local function SendRequests(now)
  local lists
  for key, w in pairs(S.want) do
    if w.at <= now then
      local row, b = ns.rows[key], S.best[key]
      local c = row and b and Cmp(row.g, #row.log, row.h, b.g, b.n, b.h)
      local busy = w.waitOn and S.flow[w.waitOn]
      if not c or c == 0 or c == 1 or w.tries >= 4 then
        S.want[key] = nil
      elseif busy and now - busy < 10 then
        w.at = now + Rand(8, 12) -- whoever was asked is still sending history: this row's turn will come
      else
        local to = w.tries == 0 and b.src or "*"
        local item = (";%s:%s:%s"):format(Short(key), Enc(b.g), Enc(WantSince(row, w, b)))
        lists = lists or {}
        lists[to] = lists[to] or {}
        table.insert(lists[to], item)
        w.tries = w.tries + 1
        w.at = now + Rand(20, 30)
        w.waitOn = to ~= "*" and to or nil
      end
    end
  end
  if not lists then return end
  for to, items in pairs(lists) do
    local head = ("R;%s;%s"):format(ns.me, to)
    local text = head
    for _, item in ipairs(items) do
      if #text + #item > MAX_LEN then
        Push(2, text)
        text = head
      end
      text = text .. item
    end
    Push(2, text)
  end
end

local function Serve(key, sv)
  local row = ns.rows[key]
  if not row or #S.queue[3] > 300 then return end
  local runs = ns.Runs(row.log, sv.since)
  local head = ("E;%s;%s;%s;%s;%s;"):format(ns.me, Short(key), Enc(row.g), Enc(#row.log), Enc(row.h))
  local i, first = 1, true
  repeat
    local prefix = head .. (first and ((row.name or "") .. ";" .. (row.class or "")) or ";") .. ";"
    local payload
    payload, i = ns.EncodeRuns(runs, i, MAX_LEN - #prefix)
    Push(3, prefix .. payload)
    first = false
  until i > #runs
end

local function FlushKills()
  local row = ns.rows[ns.me]
  local stamps, new = S.killBuf, S.killNew
  S.killBuf, S.killNew, S.killAt = {}, 0, nil
  local first
  for ts in pairs(stamps) do
    if not first or ts < first then first = ts end
  end
  if not row or not first then return end
  local runs = {}
  for _, run in ipairs(ns.Runs(row.log, first)) do
    if stamps[run[1]] then runs[#runs + 1] = run end
  end
  -- My wording first, so that it is there when the kill arrives.
  if new > 0 then Push(1, "M;" .. ns.me .. ";" .. ns.MessageText()) end
  local head = ("K;%s;%s;%s;%s;"):format(ns.me, Enc(row.g), Enc(#row.log), Enc(row.h))
  local i, firstPiece = 1, true
  repeat
    local prefix = head .. Enc(firstPiece and new or 0) .. ";" .. ns.myName .. ";" .. (ns.myClass or "") .. ";"
    local payload
    payload, i = ns.EncodeRuns(runs, i, MAX_LEN - #prefix)
    Push(1, prefix .. payload)
    firstPiece = false
  until i > #runs
  S.aired[ns.me] = GetTime()
end

------------------------------------------------------------------------------------------------
-- Receiving
------------------------------------------------------------------------------------------------
local HANDLERS = {}
local SAY_FRESH, SAY_WAIT = 5, 0.8 -- how long a wording waits for its kill, and a kill for its wording

function HANDLERS.D(from, rest, now)
  local f = Split(rest, ";")
  local digest = Dec(f[1])
  if not digest then return end
  S.names[from] = { f[3], f[4] }
  ns.SetName(from, f[3], f[4])
  SawDigest(digest, now, false)
end

function HANDLERS.I(from, rest, now)
  local f = Split(rest, ";")
  local digest = Dec(f[1])
  if not digest then return end
  for i = 2, #f do
    local key, g, n, h = f[i]:match("^([%w%-]+):(%w+):(%w+):(%w+)$")
    g, n, h = Dec(g), Dec(n), Dec(h)
    if key and g and n and h then Claim(from, Expand(key, from), g, n, h, now) end
  end
  SawDigest(digest, now, true)
  -- More of this index may follow, and it may say what I was about to: let it finish before sending mine.
  -- (A random wait, or everybody who was waiting would send at the same moment.)
  if S.indexAt and S.indexAt < now + 2 then
    S.indexAt = math.min(now + Rand(2, 4 + Spread()), math.max(S.indexAt, S.indexLast))
  end
end

function HANDLERS.R(from, rest, now)
  local f = Split(rest, ";")
  local to = f[1]
  local forMe = to == ns.me
  local anyone = to == "*"
  for i = 2, #f do
    local key, g, since = f[i]:match("^([%w%-]+):(%w+):(%w+)$")
    g, since = Dec(g), Dec(since)
    if key and g and since then
      key = Expand(key, from)
      local row = ns.rows[key]
      -- Somebody is asking for what I was about to ask for. The answer is broadcast: wait for it.
      local w, b = S.want[key], S.best[key]
      if w and row and b and g == b.g and since <= WantSince(row, w, b) then
        w.at = math.max(w.at, now + Rand(10, 14))
        if w.tries == 0 and to ~= "*" then w.waitOn = to end
      end
      if (forMe or anyone) and row and #row.log > 0 and row.g >= g then
        local start = row.g > g and 0 or since
        -- Asked by name, or it is my own record: answer at once. Otherwise leave room for somebody else.
        local delay = (forMe or key == ns.me) and Rand(0.3, 0.8) or Rand(1.5, 5 + Spread())
        local sv = S.serve[key]
        if sv then
          sv.since = math.min(sv.since, start)
          sv.at = math.min(sv.at, now + delay)
          sv.open = sv.open and not forMe
        else
          S.serve[key] = { since = start, at = now + delay, open = not forMe }
        end
      end
    end
  end
end

function HANDLERS.E(from, rest, now)
  local key, g, n, h, name, class, payload =
    rest:match("^([%w%-]+);(%w+);(%w+);(%w+);([^;]*);([^;]*);(.*)$")
  g, n, h = Dec(g), Dec(n), Dec(h)
  if not key or not g or not n or not h then return end
  key = Expand(key, from)
  S.flow[from] = now
  local row = ns.GetRow(key, true)
  if not row then return end
  if name ~= "" then ns.SetName(key, name, class) end
  local c = Cmp(row.g, #row.log, row.h, g, n, h)
  -- Somebody with at least what I have is already answering the request I was going to answer.
  local sv = S.serve[key]
  if sv and sv.open and c ~= 1 then S.serve[key] = nil end
  Claim(from, key, g, n, h, now)
  if c == 0 or c == 1 or row.g ~= g then return end -- nothing in there that I lack
  local list = ns.DecodeRuns(payload)
  if list then Absorb(key, row, list, now) end
end

function HANDLERS.K(from, rest, now)
  local g, n, h, new, name, class, payload =
    rest:match("^(%w+);(%w+);(%w+);(%w+);([^;]*);([^;]*);(.*)$")
  g, n, h, new = Dec(g), Dec(n), Dec(h), Dec(new)
  if not g or not n or not h or not new then return end
  local row = ns.GetRow(from, true)
  if not row then return end
  if name ~= "" then ns.SetName(from, name, class) end
  local c = Cmp(row.g, #row.log, row.h, g, n, h)
  Claim(from, from, g, n, h, now)
  if c ~= 0 and c ~= 1 and row.g == g then
    local list = ns.DecodeRuns(payload)
    if list then Absorb(from, row, list, now) end
  end
  if new > 0 then
    new = math.min(new, 99)
    local at = S.sayAt[from]
    if at and now - at <= SAY_FRESH then
      S.sayAt[from] = nil
      ns.Announce(from, new, false, S.say[from])
    else
      local p = S.pend[from]
      if p then
        p.count = math.min(p.count + new, 99)
      else
        S.pend[from] = { count = new, at = now + SAY_WAIT }
      end
    end
  end
end

function HANDLERS.M(from, rest, now)
  S.say[from] = ns.CleanText(rest)
  local p = S.pend[from]
  if p then
    S.pend[from] = nil
    ns.Announce(from, p.count, false, S.say[from])
  else
    S.sayAt[from] = now
  end
end

function S.OnMessage(prefix, text, channel)
  if issecret(prefix) or issecret(text) or issecret(channel) then return end
  if prefix ~= PREFIX or channel ~= "GUILD" or type(text) ~= "string" or not ns.guild then return end
  local kind, from, rest = text:match("^(%u);([%w%-]+);(.*)$")
  if not kind or from == ns.me or not ns.ValidKey(from) then return end
  local handler = HANDLERS[kind]
  if not handler then return end
  local now = GetTime()
  S.received = S.received + 1
  if not S.peers[from] then S.peerCount = S.peerCount + 1 end
  S.peers[from] = now
  handler(from, rest, now)
end

------------------------------------------------------------------------------------------------
-- Hooks for the rest of the addon
------------------------------------------------------------------------------------------------
function S.RowChanged(key)
  if S.aired then S.aired[key] = nil end
end

function S.OwnKill(ts, count)
  if not ns.guild then return end
  S.killBuf[ts] = true
  S.killNew = S.killNew + count
  S.killAt = S.killAt or (GetTime() + 0.5)
end

function S.OwnReset()
  if not ns.guild then return end
  S.tell[ns.me] = true
  ScheduleIndex(GetTime(), 0.5, 1.5)
end

-- A loading screen drops addon messages: check sooner than the regular digest would.
function S.EnteredWorld()
  if S.digestAt then S.digestAt = math.min(S.digestAt, GetTime() + Rand(15, 30)) end
end

-- Ask the guild to compare now (the "sync" slash command).
function S.Poke()
  if ns.guild then S.digestAt = GetTime() end
end

-- Called at login and whenever the character's guild changes.
function S.Reset()
  Clear()
  if not ns.guild then return end
  if not S.registered then
    S.registered = true
    pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX)
  end
  -- Not straight away: logging in is busy enough, and half the guild may be logging in with us.
  S.digestAt = GetTime() + Rand(10, 25)
end

function S.Tick(now)
  if not ns.guild or not S.queue then return end
  if S.killAt and now >= S.killAt then FlushKills() end
  for key, p in pairs(S.pend) do
    if p.at <= now then
      -- No wording came: the one they used last, or the standard one.
      S.pend[key] = nil
      ns.Announce(key, p.count, false, S.say[key])
    end
  end
  if S.digestAt and now >= S.digestAt then
    if next(S.want) then
      S.digestAt = now + 60 -- still catching up: my digest would only say what everybody knows
    else
      SendDigest(now)
    end
  end
  if S.indexAt and now >= S.indexAt then SendIndex(now) end
  if next(S.want) then SendRequests(now) end
  for key, sv in pairs(S.serve) do
    if sv.at <= now then
      S.serve[key] = nil
      Serve(key, sv)
    end
  end
  Pump(now)
end

-- One line for the leaderboard's footer.
function S.Status()
  if not ns.guild then return "Not in a guild: only your own kills are kept." end
  local behind = 0
  for _ in pairs(S.want) do behind = behind + 1 end
  local peers, now = 0, GetTime()
  for _, t in pairs(S.peers) do
    if now - t < 900 then peers = peers + 1 end
  end
  local who = peers == 1 and "1 guildmate heard" or (peers .. " guildmates heard")
  if behind > 0 then return ("Catching up on %d player%s  ·  %s"):format(behind, behind == 1 and "" or "s", who) end
  -- Agreement is silent: a digest of mine that nobody answered means everybody has the same board.
  if S.lastMatch or (S.asked and now - S.asked > 20 + Spread()) then return "In sync with the guild  ·  " .. who end
  if peers == 0 then return "Nobody else with SwearJar heard yet" end
  return "Comparing with the guild  ·  " .. who
end

Clear()

local frame = CreateFrame("Frame")
frame:RegisterEvent("CHAT_MSG_ADDON")
frame:SetScript("OnEvent", function(_, _, ...) S.OnMessage(...) end)
local elapsedSum = 0
frame:SetScript("OnUpdate", function(_, elapsed)
  elapsedSum = elapsedSum + elapsed
  if elapsedSum < 0.25 then return end
  elapsedSum = 0
  S.Tick(GetTime())
end)
