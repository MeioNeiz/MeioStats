-- Levelling: played and real time per level, XP by source, XP/hour, time to level.
--   db.levels[level] = { startPlayed, startReal, played, real, done, partial,
--     xp = { kill, rested, quest, explore, other }, kills, quests, deaths, gold }
--   played: seconds of /played spent in that level (exact even mid-level: TIME_PLAYED_MSG
--   gives the time in this level); real: wall clock from ding to ding (partial: the addon
--   wasn't there at the start, so real time is unknown)
--   gold: copper gained (or lost) in the level, see OnMoney
--   db.sessions[i] = { start, secs, xp, from, to, kills, deaths, gold, idle }, the last
--   MAX_SESSIONS
-- XP sources: every XP change is measured from UnitXP, then explained by the chat lines and
-- quest events around it. A change nothing explains counts as a kill in or just after
-- combat (combat chat can be a secret value), else "other".
local _, K = ...
local L = {}
K.Level = L

L.SOURCES = { "kill", "rested", "quest", "explore", "other" }
local MAX_SESSIONS = 30
local RATE_WINDOW = 900
local BUCKET = 300

local db
local played          -- { total, level, at = K.Clock() } from TIME_PLAYED_MSG
local last            -- { xp, max, level }
local session         -- this session's db.sessions entry
local sessionStart    -- K.Clock()
local gains = {}      -- { t, xp } this session, for the rate now
local pending = {}    -- { src, xp, t } explained but not yet measured
local deltas = {}     -- { xp, level } measured but not yet explained
local lastCombat = -math.huge
L.buckets = {}        -- session XP per BUCKET seconds, for the sparkline
-- AFK time is left out of XP per hour: { from, to } in K.Clock time, the last MAX_AFK spans;
-- the open one has no `to`. session.idle holds the closed total for the session.
local MAX_AFK = 50
local afk = {}

------------------------------------------------------------------------------ played time
-- RequestTimePlayed prints to chat; the chat frames are muted while our request is out
local muted = {}
local function Unmute()
  for _, f in ipairs(muted) do f:RegisterEvent("TIME_PLAYED_MSG") end
  wipe(muted)
end

function L.RequestPlayed()
  if #muted == 0 then
    for i = 1, NUM_CHAT_WINDOWS or 10 do
      local f = _G["ChatFrame" .. i]
      if f and f:IsEventRegistered("TIME_PLAYED_MSG") then
        f:UnregisterEvent("TIME_PLAYED_MSG")
        muted[#muted + 1] = f
      end
    end
    C_Timer.After(10, Unmute)
  end
  RequestTimePlayed()
end

function L.PlayedNow()
  return played and played.total + (K.Clock() - played.at)
end

function L.Current()
  local lvl = UnitLevel("player")
  local rec = db.levels[lvl]
  if not rec then
    rec = { xp = {}, kills = 0, quests = 0, partial = true, firstSeen = K.Now(),
      restedKnown = true }
    db.levels[lvl] = rec
  end
  return rec, lvl
end

K.On("TIME_PLAYED_MSG", function(total, levelTime)
  if #muted > 0 then C_Timer.After(0, Unmute) end
  if not (K.Usable(total) and K.Usable(levelTime)) then return end
  played = { total = total, level = levelTime, at = K.Clock() }
  local rec = L.Current()
  rec.startPlayed = total - levelTime
  if session and not session.played0 then session.played0 = total end
end)

------------------------------------------------------------------------------ XP sources
local NONE = function() end
local P = {}
local function Patterns()
  -- a raid's line ends in its penalty, not the bonus: it only fitted the plain kill line
  P.rested = {}
  for _, fmt in ipairs({ COMBATLOG_XPGAIN_EXHAUSTION1 or false,
    COMBATLOG_XPGAIN_EXHAUSTION1_RAID or false }) do
    P.rested[#P.rested + 1] = K.Matcher(fmt)
  end
  P.kill = K.Matcher(COMBATLOG_XPGAIN_FIRSTPERSON) or NONE
  P.explore = K.Matcher(ERR_ZONE_EXPLORED_XP) or NONE
end

local function Add(rec, src, xp)
  rec.xp[src] = (rec.xp[src] or 0) + xp
  if K.Runs then K.Runs.Add("xp", xp) end
  if session then
    session.xp = (session.xp or 0) + xp
    session.src = session.src or {}
    session.src[src] = (session.src[src] or 0) + xp
  end
end

local function Explain()
  local now = K.Clock()
  local combat = UnitAffectingCombat("player") or now - lastCombat < 5
  for _, d in ipairs(deltas) do
    local rec = db.levels[d.level] or L.Current()
    local left = d.xp
    while left > 0 and pending[1] do
      local p = pending[1]
      local take = math.min(p.xp, left)
      Add(rec, p.src, take)
      p.xp, left = p.xp - take, left - take
      if p.xp <= 0 then table.remove(pending, 1) end
    end
    if left > 0 then
      Add(rec, combat and "kill" or "other", left)
      if combat then
        rec.unsure = (rec.unsure or 0) + left
        if session then session.unsure = (session.unsure or 0) + left end
      end
    end
  end
  wipe(deltas)
  for i = #pending, 1, -1 do
    if now - pending[i].t > 3 then table.remove(pending, i) end
  end
  if K.UI then K.UI.Dirty("level") end
end

local function Explained(src, xp)
  if xp and xp > 0 then pending[#pending + 1] = { src = src, xp = xp, t = K.Clock() } end
end

local scheduled
local function Measure()
  local xp, max, lvl = UnitXP("player"), UnitXPMax("player"), UnitLevel("player")
  if not last then last = { xp = xp, max = max, level = lvl } return end
  local now = K.Clock()
  local function Gain(n, level)
    if n <= 0 then return end
    deltas[#deltas + 1] = { xp = n, level = level }
    gains[#gains + 1] = { t = now, xp = n }
    local b = math.floor((now - sessionStart) / BUCKET) + 1
    L.buckets[b] = (L.buckets[b] or 0) + n
  end
  if lvl > last.level then
    Gain(last.max - last.xp, last.level)
    Gain(xp, lvl)
  else
    Gain(xp - last.xp, lvl)
  end
  last.xp, last.max, last.level = xp, max, lvl
  if #deltas > 0 and not scheduled then
    scheduled = true
    C_Timer.After(0.3, function() scheduled = false Explain() end)
  end
end

local function OnCombatXP(msg)
  if not K.Usable(msg) then return end
  -- rested: name, xp, bonus ("+N"), bonus kind
  local name, total, bonus, kind
  for _, match in ipairs(P.rested) do
    ---@diagnostic disable-next-line: unbalanced-assignments
    name, total, bonus, kind = match(msg)
    if name then break end
  end
  local rested = name and tonumber((bonus or ""):match("%d+") or (kind or ""):match("%d+"))
  ---@diagnostic disable-next-line: unbalanced-assignments
  if not name then name, total = P.kill(msg) end
  total = tonumber(total)
  if not (name and total) then return end
  rested = rested and math.min(rested, total) or 0
  Explained("kill", total - rested)
  Explained("rested", rested)
  local rec = L.Current()
  rec.kills = (rec.kills or 0) + 1
  if session then session.kills = (session.kills or 0) + 1 end
  if K.Runs then K.Runs.Add("kills", 1) end
  if K.Journey then K.Journey.Kill() end
  if K.Loot then K.Loot.KilledByName(name) end
end

local lastExplore
local function OnSystem(msg)
  if not K.Usable(msg) or msg == lastExplore then return end
  ---@diagnostic disable-next-line: unbalanced-assignments
  local _, xp = P.explore(msg)
  if not xp then return end
  lastExplore = msg
  C_Timer.After(1, function() lastExplore = nil end)
  Explained("explore", tonumber(xp))
end

------------------------------------------------------------------------------ rates
function L.SessionSecs() return sessionStart and K.Clock() - sessionStart or 0 end

function L.Session() return session end

local function AfkBetween(a, b)
  local secs = 0
  for _, s in ipairs(afk) do
    local from, to = math.max(a, s.from), math.min(b, s.to or b)
    if to > from then secs = secs + to - from end
  end
  return secs
end

local function SetAfk(on)
  local open, now = afk[#afk], K.Clock()
  if open and not open.to then
    if on then return end
    open.to = now
    if session then session.idle = (session.idle or 0) + now - open.from end
  elseif on then
    afk[#afk + 1] = { from = now }
    while #afk > MAX_AFK do table.remove(afk, 1) end
  end
end

-- seconds AFK this session, and the session time without them
function L.IdleSecs()
  local open = afk[#afk]
  return (session and session.idle or 0) + ((open and not open.to) and K.Clock() - open.from or 0)
end

function L.ActiveSecs() return math.max(0, L.SessionSecs() - L.IdleSecs()) end

-- XP/hour over the last RATE_WINDOW seconds of play (or the session, if shorter), and this
-- session; AFK time counts in neither, so the rate holds while you are away
function L.Rates()
  local now, active = K.Clock(), L.ActiveSecs()
  local recent = 0
  for i = #gains, 1, -1 do
    local t = gains[i].t
    if now - t - AfkBetween(t, now) > RATE_WINDOW then break end
    recent = recent + gains[i].xp
  end
  local span = math.min(RATE_WINDOW, active)
  local total = session and session.xp or 0
  return span >= 60 and recent / span * 3600 or nil,
    active >= 60 and total / active * 3600 or nil
end

-- Is a level's or session's rested bonus all told apart from its kills? restedKnown: recorded
-- since raid kill lines are read; unsure: kill XP whose chat line couldn't be read
function L.RestedKnown(rec, total)
  return rec.restedKnown == true and (rec.unsure or 0) <= total * 0.05
end

-- this session's XP/hour without the rested bonus, nil until some of the XP was rested
function L.BaseRate()
  local active, rested = L.ActiveSecs(), session and session.src and session.src.rested or 0
  if active < 60 or rested <= 0 or not L.RestedKnown(session, session.xp) then return nil end
  return (session.xp - rested) / active * 3600
end

-- seconds of play to the next level, by the rate now (session if quiet lately)
function L.ETA()
  local cap = GetMaxPlayerLevel and GetMaxPlayerLevel() or 60
  if UnitLevel("player") >= cap then return nil end
  local now, sess = L.Rates()
  local rate = (now and now > 0) and now or sess
  if not rate or rate <= 0 then return nil end
  return (UnitXPMax("player") - UnitXP("player")) / rate * 3600
end

-- seconds of play to the next level once the finished quests are handed in: 0 when they
-- level you, nil without a rate or quests ready
function L.ETAWithQuests()
  local Q = K.QuestXP
  if not (Q and Q.On()) then return nil end
  local ready = Q.Totals()
  if ready <= 0 then return nil end
  local left = UnitXPMax("player") - UnitXP("player") - ready
  if left <= 0 then return 0 end
  local eta = L.ETA()
  return eta and eta * left / (UnitXPMax("player") - UnitXP("player"))
end

-- kills to level at this level's average kill XP (rested included)
function L.KillsToLevel()
  local rec = L.Current()
  local xp = (rec.xp.kill or 0) + (rec.xp.rested or 0)
  if (rec.kills or 0) < 3 or xp <= 0 then return nil end
  return math.ceil((UnitXPMax("player") - UnitXP("player")) / (xp / rec.kills))
end

------------------------------------------------------------------------------ gold, deaths
-- Gold: every change of your money except while a mailbox, trade, guild bank or auction
-- house is open (moving gold between characters, or trading, isn't levelling). Kept for 1 s
-- after closing: the last money update can land after the close event.
local money
local trading = {}

local function Trading()
  local now = K.Clock()
  for _, v in pairs(trading) do
    if v == true or now < v then return true end
  end
  return false
end

local function OnMoney()
  local m = GetMoney()
  local d = money and m - money or 0
  money = m
  if d == 0 or Trading() then return end
  local rec = L.Current()
  rec.gold = (rec.gold or 0) + d
  if session then session.gold = (session.gold or 0) + d end
  if K.Runs then K.Runs.Add("gold", d) end
  if K.UI then K.UI.Dirty("level") end
end

for open, close in pairs({ MAIL_SHOW = "MAIL_CLOSED", TRADE_SHOW = "TRADE_CLOSED",
  AUCTION_HOUSE_SHOW = "AUCTION_HOUSE_CLOSED",
  GUILDBANKFRAME_OPENED = "GUILDBANKFRAME_CLOSED" }) do
  K.On(open, function() trading[open] = true end)
  K.On(close, function() trading[open] = K.Clock() + 1 end)
end

-- copper per hour of play this session, after 5 minutes
function L.GoldRate()
  local active = L.ActiveSecs()
  if not session or active < 300 then return nil end
  return (session.gold or 0) / active * 3600
end

------------------------------------------------------------------------------ level-up line
local function Plural(n, word) return n .. " " .. word .. (n == 1 and "" or "s") end

-- "Level 23 in 1h 12m (12m faster than 22): 31 kills, 6 quests". Played time is exact even
-- for a level the addon joined part way (partial); its kills and quests aren't: no counts.
function L.SummaryLine(newLevel)
  local rec = db.levels[newLevel - 1]
  if not rec or (rec.partial and not rec.played) then return nil end
  local text, before = "Level " .. newLevel, newLevel - 1
  if rec.played then
    text = text .. " in " .. K.Duration(rec.played)
    local prev = db.levels[newLevel - 2]
    if prev and prev.played then
      local diff = prev.played - rec.played
      if math.abs(diff) < 60 then
        text = text .. (" (as fast as %d)"):format(before)
      elseif diff > 0 then
        text = text .. (" (|cff80ff80%s faster|r than %d)"):format(K.Duration(diff), before)
      else
        text = text .. (" (%s slower than %d)"):format(K.Duration(-diff), before)
      end
    end
  end
  if rec.partial then return text end
  text = ("%s: %s, %s"):format(text, Plural(rec.kills or 0, "kill"),
    Plural(rec.quests or 0, "quest"))
  if (rec.deaths or 0) > 0 then text = text .. ", " .. Plural(rec.deaths, "death") end
  if (rec.gold or 0) ~= 0 then text = text .. ", " .. K.Coins(rec.gold, true) end
  return text
end

------------------------------------------------------------------------------ events
K.OnLoad(function(d)
  db = d
  db.levels = db.levels or {}
  db.sessions = db.sessions or {}
  Patterns()
end)

K.On("PLAYER_ENTERING_WORLD", function(initial, reload)
  if session then return end
  -- /reload carries on the session (K.Clock keeps running); db.live holds what isn't in it.
  -- Matched by start: saved variables don't keep shared tables shared.
  local live, lastSession = db.live, db.sessions[#db.sessions]
  if reload and live and lastSession and lastSession.start == live.start then
    session = lastSession
    session.to = nil
    sessionStart = K.Clock() - (session.secs or 0)
    gains, L.buckets, afk = live.gains or {}, live.buckets or {}, live.afk or {}
  else
    sessionStart = K.Clock()
    session = { start = K.Now(), secs = 0, xp = 0, from = UnitLevel("player"),
      restedKnown = true }
    table.insert(db.sessions, session)
    while #db.sessions > MAX_SESSIONS do table.remove(db.sessions, 1) end
  end
  db.live = nil
  money = GetMoney()
  SetAfk(UnitIsAFK("player"))
  L.Current()
  Measure()
  -- other addons ask at login too; ours goes after theirs
  C_Timer.After(4, L.RequestPlayed)
end)

K.On("PLAYER_XP_UPDATE", function(unit)
  if unit == nil or unit == "player" then Measure() end
end)

-- MeioDing's level-up card shows our numbers for the level: the chat line would repeat it
function L.DingCardShows()
  local D = _G.MeioDing
  if type(D) ~= "table" or type(D.Option) ~= "function" then return false end
  local ok, on = pcall(D.Option, "auto")
  return ok and on == true
end

K.On("PLAYER_LEVEL_UP", function(newLevel)
  local now = K.Now()
  local old = db.levels[newLevel - 1]
  if old then
    local p = L.PlayedNow()
    if p and old.startPlayed then old.played = p - old.startPlayed end
    if old.startReal then old.real = now - old.startReal end
    old.done, old.dinged = true, now
  end
  -- XP already measured into the new level (event order varies) is kept
  local rec = db.levels[newLevel] or { xp = {}, kills = 0, quests = 0, restedKnown = true }
  rec.startReal, rec.startPlayed, rec.partial, rec.firstSeen = now, L.PlayedNow(), nil, nil
  db.levels[newLevel] = rec
  -- the client's level time is exact; ours is off by the time since the last request
  C_Timer.After(2, L.RequestPlayed)
  -- after Blizzard's own level-up lines
  C_Timer.After(1, function()
    local line = K.Option("dingLine") and not L.DingCardShows() and L.SummaryLine(newLevel)
    if line then K.Print(line) end
  end)
  if K.UI then K.UI.Dirty("level") end
end)

K.On("QUEST_TURNED_IN", function(_, xp)
  if K.Usable(xp) then Explained("quest", xp) end
  local rec = L.Current()
  rec.quests = (rec.quests or 0) + 1
end)

K.On("PLAYER_MONEY", OnMoney)
K.On("PLAYER_DEAD", function()
  local rec = L.Current()
  rec.deaths = (rec.deaths or 0) + 1
  if session then session.deaths = (session.deaths or 0) + 1 end
  if K.Runs then K.Runs.Add("deaths", 1) end
  if K.UI then K.UI.Dirty("level") end
end)
K.On("CHAT_MSG_COMBAT_XP_GAIN", OnCombatXP)
K.On("CHAT_MSG_SYSTEM", OnSystem)
K.On("UI_INFO_MESSAGE", function(_, msg) OnSystem(msg) end)
K.On("PLAYER_REGEN_ENABLED", function() lastCombat = K.Clock() end)
K.On("PLAYER_FLAGS_CHANGED", function(unit)
  if session and (unit == nil or unit == "player") then
    SetAfk(UnitIsAFK("player"))
    if K.UI then K.UI.Dirty("level") end
  end
end)
K.On("PLAYER_LOGOUT", function()
  if session then
    -- closed so session.idle is whole; after a /reload, login reopens it if still AFK
    SetAfk(false)
    session.secs, session.to = L.SessionSecs(), UnitLevel("player")
    local now, recent = K.Clock(), {}
    for _, g in ipairs(gains) do
      if now - g.t - AfkBetween(g.t, now) <= RATE_WINDOW then recent[#recent + 1] = g end
    end
    db.live = { start = session.start, gains = recent, buckets = L.buckets, afk = afk }
  end
end)

-- MeioHub's launcher line, no dependency either way
_G.MeioHubSummaries = _G.MeioHubSummaries or {}
_G.MeioHubSummaries.MeioStats = function()
  if not session then return end
  local now, sess = L.Rates()
  local rate = (now and now > 0) and now or sess
  if not rate or rate <= 0 then return end
  local eta = L.ETA()
  return K.Count(rate) .. " XP per hour" .. (eta and (", level in " .. K.Duration(eta)) or "")
end

L._test = { Explain = Explain, Measure = Measure,
  OnCombatXP = OnCombatXP, OnSystem = OnSystem }
