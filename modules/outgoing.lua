--[[ xCT+ TBC Anniversary Classic
     MIT License

     Outgoing damage, healing and misses on WoW: Forever.

     The client gives addons no combat log. UNIT_COMBAT(unit, event, flag,
     amount, school) fires once per unit token that points at the unit hit or
     healed (target, nameplateN, partyN, ...); event, flag and school are
     plain, the amount is secret but the engine formats it. It does not say who
     hit. COMBAT_LOG_MESSAGE, the line of Blizzard's combat log window, would
     say it through its colour, but it belongs to the secure UI and does not
     reach addons on the release client.

     So a hit counts as the player's when one of their own actions explains it
     on the frame it lands: their swing (PLAYER_SWING, whose result the client
     may show only with the strike, up to 2 s later) or instant spell
     (UNIT_SPELLCAST_SUCCEEDED), paired with the hit next to the event, their
     projectile (the hit arriving when its speed and the distance its last bolt
     at that unit flew say), the further hits of an area or chain spell, a tick
     on the beat of their DoT or HoT, their channel, a proc riding on their
     swing (seals once per weapon hit and the copies Unsealed Wrath stores,
     Reckoning's stored extra attacks), their drain healing them, their
     damage shield answering a blow, their pet's ability, their
     pet's swings, their totem's strikes and pulses on their beat, and the
     heals their damage brings their group (Vampiric Embrace). The spell for the icon comes from
     the same match and the spell table in forever_spells.lua.
     Should combat log lines reach addons after all, they are paired with the
     hits instead (the order is learnt and kept in the saved variables).

     Amounts stay secret and the game gives addons no way to add them up, so
     what xCT+ 4.7.0 (the TBC Anniversary release) merges is shown hit by hit,
     in the merger's format.
]]

local _, addon = ...
if not addon.useEventSources then return end

local x = addon.engine
local issecretvalue, issecrettable = addon.issecretvalue, addon.issecrettable

-- Re-enables the outgoing options (modules/options.lua, NoOutgoing).
addon.outgoingSources = true

local GetTime, sformat, tonumber, type, pairs, ipairs, setmetatable, wipe, print, tremove =
  GetTime, string.format, tonumber, type, pairs, ipairs, setmetatable, wipe, print, table.remove
local band, floor, abs = bit.band, math.floor, math.abs

-- forever_spells.lua flags
local DIRECT_DMG, PERIODIC_DMG, DIRECT_HEAL, PERIODIC_HEAL = 1, 2, 4, 8
local LINGER, PERIODIC_ANY, WEAPON_SCHOOL, LINGER_HEAL = 16, 32, 64, 128
local ANY_PERIODIC_DMG = PERIODIC_DMG + PERIODIC_ANY
local AREA = 256 -- hits several units at once or in a chain
local SEAL = 512  -- a paladin seal: only one is up at a time
local CAST_STRIKE = 1024 -- a seal whose strike is a spell with a cast event of its own (Seal of Command)
local PROC = 2048 -- that strike: a spell that only ever comes as a proc
local GROUP_HEAL = 4096 -- a debuff whose damage heals the caster's group (Vampiric Embrace)
local TWIST = 0.2 -- a swing of the moment a new seal replaces the last may still carry the last
local SWING_WAIT = 2.4 -- a swing's result comes this long after its swing event at most (shown with the strike)
local RECKONING = { 20177, 20179, 20180, 20181, 20182 } -- talent ranks: extra attacks from blocks and crits

local SPELL_ATTACK, SPELL_AUTOSHOT = 6603, 75
local SWING_RANGED = Enum and Enum.PlayerSwingType and Enum.PlayerSwingType.Ranged or 2

local MINE = COMBATLOG_FILTER_MINE or 17681
local MY_PET = COMBATLOG_FILTER_MY_PET or 12561
local ORDER_NEWEST = Enum and Enum.CombatLogMessageOrder and Enum.CombatLogMessageOrder.Newest or 0


-- What xCT+ 4.7.0 merges: the first rank of each spell in its config/merge_class.lua
-- (every rank is matched by name), and its aliases
local TBC_MERGES = {}
for id in ([[10 120 122 136 139 172 348 421 589 596 689 703 740 772 774 779 845 980 1064 1079
  1449 1464 1510 1680 1822 1943 1949 1978 2120 2643 2812 2818 2944 3674 5308 5374 5570 5740
  5857 6343 6363 6544 6572 7268 7384 8050 8187 8349 8680 8921 8936 9007 10444 11113 11366
  12162 12294 12654 13376 13797 13812 14914 15237 15290 15407 16914 18265 20153 20267 20424
  20911 20925 22482 22703 22842 23455 23881 24131 26545 26573 27243 27285 30108 30283 31661
  31935 33763 34861 34914 42208 42223 42231 42463 44457 44461 45297 46968 47666 47750 47897
  47960 48438 48721 49020 49143 49184 49821 50288 50401 50454 50536 50590 50622 51490 51723
  51945 52042 52212 53301 53385 54786 55050 55078 55095 57841 58879 61295 61391 62078 64844
  73920 76663 76858 77478 77489 77758 79136 81297 82327 85222 85421 85455 88148 88263 88686
  89653 89753 92315 94009 96103 96172 101423 413764 413843]]):gmatch("%d+") do
  TBC_MERGES[tonumber(id)] = true
end
local TBC_ALIASES = { [66198] = 49020, [66196] = 49143, [27576] = 5374, [57842] = 57841, [85384] = 96103, [44949] = 1680 }

-- UNIT_COMBAT vocabulary, as in sources.lua
local WOUND_HIT = { [""] = true, CRITICAL = true, CRUSHING = true, GLANCING = true, BLOCK_REDUCED = true }
local WOUND_CRIT = { CRITICAL = true, CRUSHING = true }
local WOUND_FULL = { ABSORB = "ABSORB", BLOCK = "BLOCK", RESIST = "RESIST" }
local MISS_EVENTS = {
  MISS = true, DODGE = true, PARRY = true, EVADE = true, IMMUNE = true,
  DEFLECT = true, ABSORB = true, REFLECT = true, BLOCK = true, RESIST = true,
}

local function Active() return x.db ~= nil and x.eventSourcesEnabled end

-- What arrived this session, for /xctout; kept in the saved variables
local diag = { units = {}, lines = 0, sources = {}, frames = 0, withLines = 0, withHits = 0, both = 0,
  claimed = 0, swings = 0, colors = {}, others = 0, secretPayload = 0, filterOff = 0, votes = 0, flags = {},
  own = 0, petSwings = 0, swingHits = 0, swingLost = 0, sealLate = 0, extra = 0, swingLate = 0,
  echoStrikes = 0, procMisses = 0 }

-- Whether the player knows a spell or talent (passive talents are not in the spellbook)
local function Knows(id)
  local ok, yes
  if IsPlayerSpell then
    ok, yes = pcall(IsPlayerSpell, id)
    if ok and not issecretvalue(yes) and yes == true then return true end
  end
  local known = C_SpellBook and C_SpellBook.IsSpellKnown
  if known then
    ok, yes = pcall(known, id)
    if ok and not issecretvalue(yes) and yes == true then return true end
  end
  return false
end

-- =====================================================
-- Spell table (forever_spells.lua), read on demand
-- =====================================================
local spellInfo, enchantInfo = {}, {}

local function SpellData(id)
  local d = spellInfo[id]
  if d == nil then
    d = false
    local data = addon.foreverSpellData
    if type(data) == "string" and type(id) == "number" then
      local school, flags, duration, period, speed = data:match("|" .. id .. ":(%d+):(%d+):(%d+):(%d+):(%d+)|")
      if school then
        d = {
          school = tonumber(school), flags = tonumber(flags),
          duration = tonumber(duration), period = tonumber(period) / 1000, speed = tonumber(speed),
        }
      end
    end
    spellInfo[id] = d
  end
  return d or nil
end

local function EnchantData(id)
  local d = enchantInfo[id]
  if d == nil then
    d = false
    local data = addon.foreverEnchantData
    if type(data) == "string" and type(id) == "number" then
      local spell, school, flags = data:match("|" .. id .. ":(%d+):(%d+):(%d+)|")
      if spell then
        d = { spell = tonumber(spell), school = tonumber(school), flags = tonumber(flags) }
      end
    end
    enchantInfo[id] = d
  end
  return d or nil
end

-- =====================================================
-- What the player has going: casts, DoTs/HoTs, procs
-- =====================================================
local casts = {}        -- own casts, oldest first: { id, t, d, hits, first, app }
local applications = {} -- [spellID] = { d = data, { t = tick anchor, expires, onHit } ... }
local lingers = {}      -- [spellID] = { d = data, expires } (seals, shields, imbues)
-- Paladin seals: the one up, striking or not ({ id, d, expires }), the strikes a swing
-- brings until untilT (left: [seal id] = { n, e, d, t, echo }), and the copies Unsealed
-- Wrath stored (stored: [echo aura] = { n, t, id, d }; aura and rule from forever_spells.lua)
local seals = { up = nil, untilT = 0, left = {}, stored = {}, aura = nil, rule = nil }
local weaponProcs = {}  -- { spell, school, flags } per temporary weapon enchant
local channel           -- { id, d, ends }
local petCast           -- the pet's last cast: { id, t, used }
local lastTotem         -- the player's last totem: { id, t }

local function SchoolMatch(d, school)
  if school == 0 or band(d.flags, WEAPON_SCHOOL) ~= 0 then return true end
  return band(d.school, school) ~= 0
end

local function AddApplication(id, d, now, onHit)
  local list = applications[id]
  if not list then
    list = { d = d }
    applications[id] = list
  end
  for i = #list, 1, -1 do
    if list[i].expires < now then tremove(list, i) end
  end
  if #list >= 8 then tremove(list, 1) end
  local app = { t = now, expires = now + d.duration + 1.5, onHit = onHit }
  list[#list + 1] = app
  return app
end

-- Which unit a spell went at: its GUID where readable, else the current target (counted
-- through target changes)
local targetSerial = 0
local function TargetKey()
  local ok, guid = pcall(UnitGUID, "target")
  if ok and not issecretvalue(guid) and type(guid) == "string" then return guid end
  return "target#" .. targetSerial
end

-- Auto-repeat ranged attacks: their PLAYER_SWING may come at the shot or at the hit
local AUTO_RANGED = { [75] = true, [5019] = true, [2480] = true, [2764] = true, [7918] = true, [7919] = true }
local inFlight = {}           -- projectiles on their way: { cast, pred, lo, hi, best, bestErr, tie }
local flightMemory = {}       -- [target key] = { dist, t }: how far the last bolt flew
local priorDists = {}         -- recent distances, for a first bolt at a new target
local RangedMode              -- forward: "same" (PLAYER_SWING at the hit), "release", nil
local ownMode = true          -- no combat log lines: the player's own actions decide

local function PriorDist()
  local n = #priorDists
  if n == 0 then return 25 end
  local sorted = {}
  for i = 1, n do sorted[i] = priorDists[i] end
  table.sort(sorted)
  return sorted[floor((n + 1) / 2)]
end

local function NewFlight(cast)
  local mem = flightMemory[cast.key]
  local tight = mem and cast.t - mem.t < 30
  local dist = tight and mem.dist or PriorDist()
  local pred = cast.t + dist / cast.speed
  local f = { cast = cast, pred = pred }
  if tight then
    f.lo, f.hi = pred - 0.25, pred + 0.25
  else
    f.lo, f.hi = cast.t + 0.05, cast.t + 46 / cast.speed
  end
  inFlight[#inFlight + 1] = f
  cast.flight = f
end

-- Light's Vigil: the paladin's next Holy Shock on the friend it is on also heals that
-- friend's party, with a spell of its own per rank
local vigil = { [1310911] = 1310912, [1311590] = 1311591, [1311595] = 1311596,
  shock = { [20473] = true, [20929] = true, [20930] = true } }

local function OnOwnCast(id, now)
  if id == SPELL_ATTACK then return end
  if vigil[id] then vigil.heal, vigil.expires = vigil[id], now + 31 end
  local name = C_Spell.GetSpellName(id)
  if not issecretvalue(name) and type(name) == "string" and name:find("Totem", 1, true) then
    lastTotem = { id = id, t = now }
  end
  local d = SpellData(id)
  local cast = { id = id, t = now, d = d, hits = 0, first = 0, key = TargetKey() }
  casts[#casts + 1] = cast
  if #casts > 24 then tremove(casts, 1) end
  if not d then return end
  if ownMode and d.speed and d.speed > 0 and band(d.flags, DIRECT_DMG) ~= 0 and band(d.flags, AREA) == 0
      and not (AUTO_RANGED[id] and RangedMode and RangedMode() == "same") then
    cast.speed = d.speed
    NewFlight(cast)
  end

  local flags = d.flags
  if band(flags, SEAL) ~= 0 then
    for lid, l in pairs(lingers) do
      if lid ~= id and band(l.d.flags, SEAL) ~= 0 and l.expires > now + TWIST then l.expires = now + TWIST end
    end
    seals.up = { id = id, d = d, expires = now + (d.duration > 0 and d.duration + 1 or 3600) }
  end
  if band(flags, GROUP_HEAL) ~= 0 then
    lingers[id] = { d = d, id = id, expires = now + d.duration + 1, key = cast.key, groupHeal = true }
  end
  if band(flags, LINGER + LINGER_HEAL) ~= 0 then
    -- Seals and shields last their duration, weapon imbues and poisons until replaced
    lingers[id] = { d = d, expires = now + (d.duration > 0 and d.duration + 1 or 3600), t = now }
  elseif d.duration > 0 and band(flags, PERIODIC_DMG + PERIODIC_HEAL + PERIODIC_ANY) ~= 0 then
    -- A spell that also hits directly (Fireball, Moonfire, Regrowth) starts ticking
    -- from its impact, which Consume() records.
    cast.app = AddApplication(id, d, now, band(flags, DIRECT_DMG + DIRECT_HEAL) ~= 0)
  end
end

local function Consume(cast, now)
  cast.hits = cast.hits + 1
  if cast.hits == 1 then
    cast.first = now
    local app = cast.app
    if app and app.onHit then
      app.t, app.expires, app.onHit = now, now + cast.d.duration + 1.5, false
    end
  end
  return cast.id
end

-- The cast a direct hit most likely came from: one that left this instant (instant
-- spells land at once) before one still in flight (oldest first, projectiles land in
-- order), and a cast that already hit only within 0.6 s of that hit (AoE, chains).
local function PendingCast(school, now, mask, window, skipFlight)
  local fresh, oldest, multi
  for i = #casts, 1, -1 do
    local cast = casts[i]
    local age = now - cast.t
    if age > window then break end
    local d = cast.d
    if d and band(d.flags, mask) ~= 0 and SchoolMatch(d, school) and not (skipFlight and cast.flight) then
      if cast.hits == 0 then
        if age < 0.25 and not fresh then fresh = cast end
        oldest = cast
      elseif not multi and now - cast.first <= 0.6 then
        multi = cast
      end
    end
  end
  return fresh or oldest or multi
end

-- A periodic effect whose tick falls on this moment. The anchor is the cast; the
-- first tick that matches moves it onto the server's own beat, which then has to be
-- met more closely.
local function MatchTick(school, now, mask)
  local best, bestErr, bestApp, bestK
  for id, list in pairs(applications) do
    local d = list.d
    local period = d.period
    if period > 0 and band(d.flags, mask) ~= 0 and SchoolMatch(d, school) then
      for i = 1, #list do
        local app = list[i]
        if not app.onHit and now <= app.expires then
          local elapsed = now - app.t
          local k = floor(elapsed / period + 0.5)
          if k >= 1 then
            local err = abs(elapsed - k * period)
            if err < (app.synced and 0.09 or 0.2) and (not bestErr or err < bestErr) then
              best, bestErr, bestApp, bestK = id, err, app, k
            end
          end
        end
      end
    end
  end
  if bestApp then
    bestApp.t = now - bestK * applications[best].d.period
    bestApp.synced = true
  end
  return best
end

-- The most recently applied periodic effect of the school, off its beat
local function AnyPeriodic(school, now, mask)
  local best, bestT
  for id, list in pairs(applications) do
    local d = list.d
    if band(d.flags, mask) ~= 0 and SchoolMatch(d, school) then
      for i = 1, #list do
        local app = list[i]
        if not app.onHit and now <= app.expires and (not bestT or app.t > bestT) then
          best, bestT = id, app.t
        end
      end
    end
  end
  return best
end

-- A lasting proc source: seal, shield, imbue, poison. Returns id, isPeriodic.
-- struck: a blow on you without a swing of yours, which a seal never answers.
local function Linger(school, now, heal, swingFrame, struck)
  local direct, periodic, seal
  for id, l in pairs(lingers) do
    if now > l.expires then
      lingers[id] = nil
    else
      local flags = l.d.flags
      local fits
      if heal then
        fits = band(flags, LINGER_HEAL) ~= 0
      else
        fits = band(flags, LINGER) ~= 0 and band(flags, LINGER_HEAL) == 0
      end
      if fits and SchoolMatch(l.d, school) and not (l.passive and now - l.last < l.icd) then
        if band(flags, SEAL) ~= 0 then
          if not struck then seal = id end
        elseif band(flags, PERIODIC_DMG) ~= 0 then
          periodic = periodic or id
        else
          direct = direct or id
        end
      end
    end
  end
  direct = seal or direct
  if not heal then
    for i = 1, #weaponProcs do
      local w = weaponProcs[i]
      if school == 0 or band(w.school, school) ~= 0 then
        if band(w.flags, PERIODIC_DMG) ~= 0 then
          periodic = periodic or w.spell
        else
          direct = direct or w.spell
        end
      end
    end
  end
  -- An on-hit proc lands with a swing; a poison ticks on its own
  if swingFrame then
    if direct then return direct, false end
    return periodic, periodic ~= nil
  end
  if periodic then return periodic, true end
  return direct, false
end

-- The lasting proc source of the school that hits periodically (poisons) or directly
local function LingerOf(school, now, heal, periodic, struck)
  local id, isPeriodic = Linger(school, now, heal, not periodic, struck)
  if id and isPeriodic == periodic then return id end
end

local function CastThisFrame(now)
  for i = #casts, 1, -1 do
    local cast = casts[i]
    if cast.t ~= now then return nil end
    if cast.hits == 0 and cast.id ~= SPELL_AUTOSHOT and not cast.flight then return cast end
  end
end

-- An item, racial or other cast the table does not know, as a last resort for the icon
local function UnknownCast(now, window)
  for i = #casts, 1, -1 do
    local cast = casts[i]
    if now - cast.t > window then break end
    if not cast.d and cast.hits == 0 then return cast end
  end
end

-- Returns spellID (or nil), isPeriodic. periodic is what the combat log line says:
-- true (a tick), false (a direct hit) or nil (the line does not tell).
local function PickDamage(school, now, ctx, periodic)
  if periodic then
    local tick = MatchTick(school, now, ANY_PERIODIC_DMG)
    if tick then return tick, true end
    if channel and now <= channel.ends and channel.d and SchoolMatch(channel.d, school)
        and band(channel.d.flags, ANY_PERIODIC_DMG) ~= 0 then
      return channel.id, true
    end
    return LingerOf(school, now, false, true) or AnyPeriodic(school, now, ANY_PERIODIC_DMG), true
  end
  local cast = PendingCast(school, now, DIRECT_DMG, 3)
  if cast and now - cast.t < 0.25 then return Consume(cast, now), false end
  -- A swing of this very frame (PLAYER_SWING) before a bleed's tick
  if school == 1 and ctx.melee > 0 then
    ctx.melee = ctx.melee - 1
    return SPELL_ATTACK, false
  end
  if periodic == nil then
    local tick = MatchTick(school, now, ANY_PERIODIC_DMG)
    if tick then return tick, true end
  elseif ctx.struck and not ctx.swingFrame then
    -- Struck without swinging: a damage shield answers (Thorns, Retribution Aura)
    local shield = LingerOf(school, now, false, false, true)
    if shield then return shield, false end
  end
  if cast then return Consume(cast, now), false end
  if channel and now <= channel.ends and channel.d and SchoolMatch(channel.d, school)
      and band(channel.d.flags, DIRECT_DMG + ANY_PERIODIC_DMG) ~= 0 then
    return channel.id, false
  end
  if school == 1 then
    if ctx.ranged > 0 then
      ctx.ranged = ctx.ranged - 1
      return SPELL_AUTOSHOT, false
    end
    if ctx.melee > 0 then
      ctx.melee = ctx.melee - 1
      return SPELL_ATTACK, false
    end
  end
  if periodic == false then
    local linger = LingerOf(school, now, false, false)
    if linger then return linger, false end
  else
    local linger, lingerPeriodic = Linger(school, now, false, ctx.swingFrame, ctx.struck and not ctx.swingFrame)
    local anyPeriodic = AnyPeriodic(school, now, ANY_PERIODIC_DMG)
    if linger and (ctx.swingFrame or not anyPeriodic) then return linger, lingerPeriodic end
    if anyPeriodic then return anyPeriodic, true end
    if linger then return linger, lingerPeriodic end
  end
  if school == 1 then return SPELL_ATTACK, false end
  local unknown = UnknownCast(now, 1)
  if unknown then return Consume(unknown, now), false end
  return nil, false
end

local function PickHeal(school, now, periodic)
  if school == 1 then school = 0 end
  if periodic then
    local tick = MatchTick(school, now, PERIODIC_HEAL)
    if tick then return tick, true end
    if channel and now <= channel.ends and channel.d and band(channel.d.flags, PERIODIC_HEAL) ~= 0 then
      return channel.id, true
    end
    return AnyPeriodic(school, now, PERIODIC_HEAL), true
  end
  local cast = PendingCast(school, now, DIRECT_HEAL, 2)
  if cast and now - cast.t < 0.25 then return Consume(cast, now), false end
  if periodic == nil then
    local tick = MatchTick(school, now, PERIODIC_HEAL)
    if tick then return tick, true end
  end
  if cast then return Consume(cast, now), false end
  if channel and now <= channel.ends and channel.d and band(channel.d.flags, DIRECT_HEAL + PERIODIC_HEAL) ~= 0 then
    return channel.id, periodic == nil and band(channel.d.flags, DIRECT_HEAL) == 0
  end
  local linger = Linger(school, now, true, false)
  if linger then return linger, false end
  if periodic == nil then
    local anyPeriodic = AnyPeriodic(school, now, PERIODIC_HEAL)
    if anyPeriodic then return anyPeriodic, true end
  end
  local unknown = UnknownCast(now, 1)
  if unknown then return Consume(unknown, now), false end
  return nil, false
end

local function TotemSpell(slot, now)
  if GetTotemInfo then
    local ok, _, _, _, _, _, _, spellID = pcall(GetTotemInfo, slot)
    if ok and not issecretvalue(spellID) and type(spellID) == "number" and spellID > 0 then return spellID end
  end
  if lastTotem and now - lastTotem.t < 300 then return lastTotem.id end
end

-- Returns spellID (or nil), isSwing
local function PickMinion(source, school, now, periodic, heal)
  if source == "pet" then
    local c = petCast
    if c and not c.used and not periodic and now - c.t <= (school == 1 and 0.3 or 1.5) then
      c.used = true
      return c.id, false
    end
    if periodic or heal then return c and c.id or nil, false end
    return nil, school == 1
  end
  if school == 1 and not heal and not periodic then return nil, true end
  -- Totems: fire for damage, water for heals
  return TotemSpell(heal and (WATER_TOTEM_SLOT or 3) or (FIRE_TOTEM_SLOT or 1), now), false
end

-- Seals, auras and shields already up at login or reload (their cast came before)
local function ScanLingers(now)
  if not (C_UnitAuras and C_UnitAuras.GetAuraDataByIndex) then return end
  if C_Secrets and C_Secrets.ShouldAurasBeSecret and C_Secrets.ShouldAurasBeSecret() then return end
  for i = 1, 40 do
    local ok, data = pcall(C_UnitAuras.GetAuraDataByIndex, "player", i, "HELPFUL")
    if not ok or type(data) ~= "table" or issecrettable(data) then break end
    local id, expires = data.spellId, data.expirationTime
    if not issecretvalue(id) and type(id) == "number" then
      local d = SpellData(id)
      if d and band(d.flags, LINGER + LINGER_HEAL + SEAL) ~= 0 then
        if issecretvalue(expires) or type(expires) ~= "number" or expires <= 0 then expires = now + 3600 end
        if band(d.flags, LINGER + LINGER_HEAL) ~= 0 then lingers[id] = { d = d, expires = expires + 1 } end
        if band(d.flags, SEAL) ~= 0 then seals.up = { id = id, d = d, expires = expires + 1 } end
      end
    end
  end
end

-- Racial passives that strike on their own (Touch of the Grave) count once known; dropped
-- only when the spellbook changes (right after a loading screen it may not answer yet)
local function ScanPassives(prune)
  local list = addon.foreverPassiveProcs
  if type(list) ~= "string" then return end
  for id, icd in list:gmatch("(%d+):?(%d*)") do
    id = tonumber(id)
    local d = SpellData(id)
    if d and Knows(id) then
      lingers[id] = lingers[id] or { d = d, expires = math.huge, t = 0, passive = true, icd = tonumber(icd) or 0, last = -math.huge }
    elseif prune then
      lingers[id] = nil
    end
  end
end

-- A passive drain of the player's of the school (it heals them in the same moment), off its
-- cooldown; the strike starts it
local function PassiveProc(school, now)
  for id, l in pairs(lingers) do
    if l.passive and now <= l.expires and now - l.last >= l.icd and SchoolMatch(l.d, school) then
      l.last = now
      return id
    end
  end
end

local function ScanWeaponEnchants()
  wipe(weaponProcs)
  if not (C_PaperDollInfo and C_PaperDollInfo.GetTemporaryEnchantmentInfo) then return end
  for _, slot in ipairs({ INVSLOT_MAINHAND or 16, INVSLOT_OFFHAND or 17, INVSLOT_RANGED or 18 }) do
    local info = C_PaperDollInfo.GetTemporaryEnchantmentInfo(slot)
    local id = type(info) == "table" and not issecrettable(info) and info.enchantID or nil
    if not issecretvalue(id) and type(id) == "number" then
      local data = EnchantData(id)
      if data then weaponProcs[#weaponProcs + 1] = data end
    end
  end
end

-- =====================================================
-- Output, following CombatEventHandlers in xCT+ 4.7.0 minus the amount filters,
-- which need arithmetic on the secret amount
-- =====================================================
local function IsSpellFiltered(id)
  local filter = x.db.profile.spellFilter
  if id == nil then return filter.whitelistSpells end
  local listed = filter.listSpells[tostring(id)]
  if filter.whitelistSpells then return not listed end
  return listed
end

local function TrackSpell(id)
  if type(id) == "number" and id ~= SPELL_ATTACK and x.db.profile.spellFilter.trackSpells then
    x.spellCache.spells[id] = true
  end
end

local function Icon(id, message, frameName)
  local settings = x.db.profile.frames[frameName]
  return x:GetSpellTextureFormatted(id, message,
    settings.iconsEnabled and settings.iconsSize or -1,
    settings.spacerIconsEnabled, settings.fontJustify)
end

local function PetIcon()
  local ok, texture = pcall(x.GetPetTexture)
  if ok and type(texture) == "string" then return texture end
  return PET_ATTACK_TEXTURE
end

-- The id 4.7.0 merges a spell under: the first rank's, found by the name
local mergeByName
local function MergeID(id)
  if type(id) ~= "number" then return id end
  if not mergeByName then
    mergeByName = {}
    for mid in pairs(TBC_MERGES) do
      local name = C_Spell.GetSpellName(mid)
      if not issecretvalue(name) and name and (not mergeByName[name] or mid < mergeByName[name]) then
        mergeByName[name] = mid
      end
    end
  end
  local name = C_Spell.GetSpellName(id)
  if not issecretvalue(name) and name then return mergeByName[name] or id end
  return id
end

local function IsMerged(id)
  local spells = x.db.profile.spells
  if not spells.enableMerger or type(id) ~= "number" then return false end
  id = TBC_ALIASES[id] or id
  local db = spells.merge[id]
  if type(db) == "table" and db.enabled ~= nil then return db.enabled and true or false end
  return TBC_MERGES[id] == true
end

-- 4.7.0's spam merger adds a spell's hits up over a few seconds and prints the sum
-- without critical marks. The game gives addons no way to add secret amounts, so each
-- hit it would have merged is printed on its own, as a merge of one.
local function MergedLine(frameName, id, amount, color)
  local settings = x.db.profile.frames[frameName]
  local message = x:AbbreviateSecret(amount, frameName)
  if frameName == "critical" then
    message = sformat("%s%s%s", settings.critPrefix, message, settings.critPostfix)
  end
  message = x:GetSpellTextureFormatted(id, message,
    settings.iconsEnabled and settings.iconsSize or -1,
    settings.spacerIconsEnabled, settings.fontJustify, "ffffff", true, 1)
  x:AddMessage(frameName, message, color)
end

-- The merge branch of 4.7.0's damage and healing handlers. True: no line of its own.
local function Merge(outputFrame, id, amount, color)
  local spells = x.db.profile.spells
  if outputFrame ~= "critical" then
    MergedLine(outputFrame, id, amount, color)
    return true
  end
  if spells.mergeCriticalsByThemselves then
    MergedLine("critical", id, amount, color)
    return true
  elseif spells.mergeCriticalsWithOutgoing then
    MergedLine("outgoing", id, amount, color)
  elseif spells.mergeHideMergedCriticals then
    MergedLine("outgoing", id, amount, color)
    return true
  end
  return false
end

local stats = { lines = 0, heals = 0, misses = 0, minions = 0 }

-- source: nil for the player's own hit, "pet", or "guardian" (totems and other
-- guardians, which 4.7.0 calls vehicles)
local function DamageLine(amount, flag, school, id, isDoT, source)
  local frames, spells = x.db.profile.frames, x.db.profile.spells
  local outgoing, critFrame = frames.outgoing, frames.critical
  local isSwing, isAutoShot = id == SPELL_ATTACK, id == SPELL_AUTOSHOT
  local auto = isSwing or isAutoShot
  local critical = WOUND_CRIT[flag] or false
  if not isSwing then TrackSpell(id) end
  if not outgoing.enableOutDmg then return end
  if source == "pet" and not outgoing.enablePetDmg then return end
  if isDoT and not outgoing.enableDotDmg then return end
  if isSwing and not source then
    -- Same two checks, in the same order, as DamageOutgoing
    if critical and not outgoing.enableAutoAttack_Outgoing then return end
    if not critical and not critFrame.enableAutoAttack_Critical then return end
  end
  if IsSpellFiltered(id) then return end

  if source == "pet" then
    if isSwing and not outgoing.enablePetAutoAttack_Outgoing then return end
    stats.minions = stats.minions + 1
    if spells.mergePet then
      MergedLine("outgoing", PetIcon(), amount, spells.mergePetColor)
      return
    end
    if not critFrame.petCrits then critical = false end
    if isSwing then id = 0 end
  elseif source == "guardian" then
    if not outgoing.enableVehicleDmg then return end
    if isSwing and not outgoing.enablePetAutoAttack_Outgoing then return end
    stats.minions = stats.minions + 1
    if not critFrame.petCrits then critical = false end
    if isSwing then id = 0 end
  else
    stats.lines = stats.lines + 1
  end

  local outputFrame = "outgoing"
  if critical then
    if not auto or critFrame.enableAutoAttack_Critical then outputFrame = "critical" end
    x.PlaySoundAlert("criticalHit")
  end

  local colorType
  if auto then colorType = critical and "meleeCrit" or "melee" end
  local color = x.GetSpellSchoolColor(school, colorType)

  if not auto then id = MergeID(id) end
  if (auto and spells.mergeSwings) or (not auto and IsMerged(id)) then
    if Merge(outputFrame, id, amount, color) then return end
  end

  local message
  if critical and (not auto or critFrame.enableAutoAttack_Critical) then
    if not auto or critFrame.prefixAutoAttack_Critical then
      message = sformat("%s%s%s", critFrame.critPrefix, x:AbbreviateSecret(amount, "critical"), critFrame.critPostfix)
    else
      message = x:AbbreviateSecret(amount, "critical")
    end
  else
    message = x:AbbreviateSecret(amount, "outgoing")
  end

  x:AddMessage(outputFrame, Icon(id, message, outputFrame), color)
end

local function HealLine(amount, flag, id, isHoT)
  local frames = x.db.profile.frames
  local outgoing, critFrame = frames.outgoing, frames.critical
  TrackSpell(id)
  if not outgoing.enableOutHeal then return end
  if isHoT and not outgoing.enableHots then return end
  if IsSpellFiltered(id) then return end

  local critical = flag == "CRITICAL"
  local outputFrame, outputColor = "outgoing", "healingOut"
  if critical then outputFrame, outputColor = "critical", "healingOutCritical" end
  if isHoT then outputColor = "healingOutPeriodic" end
  stats.heals = stats.heals + 1

  id = MergeID(id)
  if IsMerged(id) and Merge(outputFrame, id, amount, outputColor) then return end

  local message
  if critical then
    message = sformat("%s%s%s", critFrame.critPrefix, x:AbbreviateSecret(amount, "critical"), critFrame.critPostfix)
  else
    message = x:AbbreviateSecret(amount, outputFrame)
  end

  x:AddMessage(outputFrame, Icon(id, message, outputFrame), outputColor)
end

local missArgs = setmetatable({}, { __index = {
  IsSourceMyPet = function(a) return a.isPet == true end,
  IsSourceMyVehicle = function() return false end,
  GetSourceController = function() return "PLAYER" end,
  GetDestinationController = function() return "NPC" end,
} })

local function MissLine(missType, prefix, id, isPet)
  if _G["COMBAT_TEXT_" .. missType] == nil then return end
  if isPet and not x.db.profile.frames.outgoing.enablePetDmg then return end
  wipe(missArgs)
  missArgs.missType = missType
  missArgs.prefix = prefix
  missArgs.suffix = "_MISSED"
  missArgs.spellId = id
  missArgs.isPet = isPet
  x.CombatEventHandlers.OutgoingMiss(missArgs)
  stats.misses = stats.misses + 1
end

-- =====================================================
-- The player's combat log filter and its colours
-- =====================================================
-- Addons cannot hand Blizzard's combat log settings of their own: the processor refuses
-- them (ADDON_ACTION_FORBIDDEN) and stops writing lines. So xCT+ reads the player's: which
-- sources and events the current filter passes and the colour each source's lines get.
-- With line colouring by source (Blizzard's default), the player's lines, the pet's (when
-- "Pet" has a colour of its own) and everyone else's can be told apart, so even a filter
-- that shows everything works.
local DAMAGE_HEAL_EVENTS = {
  SWING_DAMAGE = true, RANGE_DAMAGE = true, SPELL_DAMAGE = true, SPELL_PERIODIC_DAMAGE = true,
  SPELL_HEAL = true, SPELL_PERIODIC_HEAL = true, DAMAGE_SPLIT = true, DAMAGE_SHIELD = true,
  SPELL_BUILDING_DAMAGE = true,
}
local QUIET_EVENTS = { -- carry no UNIT_COMBAT and never sit between a line and its hit
  PARTY_KILL = true, UNIT_DIED = true, UNIT_DESTROYED = true, UNIT_DISSIPATES = true,
  SPELL_INSTAKILL = true, ENVIRONMENTAL_DAMAGE = true,
}
local MISS_LOG_EVENTS = {
  SWING_MISSED = true, RANGE_MISSED = true, SPELL_MISSED = true, SPELL_PERIODIC_MISSED = true,
  DAMAGE_SHIELD_MISSED = true,
}
local GREY = { r = 0.7, g = 0.7, b = 0.7 } -- Blizzard's colour for "Me" and "Pet"

local function AnyTrue(t, except, except2)
  if type(t) ~= "table" then return false end
  for k, v in pairs(t) do
    if v and k ~= except and k ~= except2 then return true end
  end
  return false
end

local function ColorOf(c)
  if type(c) == "table" and type(c.r) == "number" and type(c.g) == "number" and type(c.b) == "number" then return c end
end

local function SameColor(a, b)
  return abs(a.r - b.r) < 0.02 and abs(a.g - b.g) < 0.02 and abs(a.b - b.b) < 0.02
end

local function Lit(c)
  return { r = math.min(c.r * 1.5, 1), g = math.min(c.g * 1.5, 1), b = math.min(c.b * 1.5, 1) }
end

-- ok: the player's own lines can be picked out. misses: their misses have lines too.
-- noisy: other events of theirs (casts, auras) have lines, with no UNIT_COMBAT. others:
-- other units' lines pass and are told apart by colour. pet: the pet's lines have a colour
-- of their own; petMixed: they pass with the player's colour.
local function ReadFilter(settings)
  local f = { ok = false, misses = false, noisy = false, others = false, pet = false, petMixed = false }
  local filters = type(settings) == "table" and settings.filters
  local first = type(filters) == "table" and filters[1]
  if type(first) ~= "table" or type(first.sourceFlags) ~= "table" or not first.sourceFlags[MINE] then return f end
  local petPasses = first.sourceFlags[MY_PET] == true
  local others = AnyTrue(first.sourceFlags, MINE, MY_PET) or AnyTrue(first.destFlags)
  for i = 2, #filters do
    local sub = filters[i]
    if type(sub) == "table" then
      if AnyTrue(sub.sourceFlags, MINE, MY_PET) or AnyTrue(sub.destFlags) then others = true end
      if type(sub.sourceFlags) == "table" and sub.sourceFlags[MY_PET] then petPasses = true end
    end
  end
  if type(first.eventList) == "table" then
    for event, on in pairs(first.eventList) do
      if on == true then
        if MISS_LOG_EVENTS[event] then
          f.misses = true
        elseif not DAMAGE_HEAL_EVENTS[event] and not QUIET_EVENTS[event] then
          f.noisy = true
        end
      end
    end
  end

  local s = type(settings.settings) == "table" and settings.settings or {}
  local colors = type(settings.colors) == "table" and settings.colors or {}
  local units = type(colors.unitColoring) == "table" and colors.unitColoring or {}
  local bySource = s.lineColoring and (s.lineColorPriority or 1) == 1
  local mine = ColorOf(units[MINE]) or GREY
  local petColor = ColorOf(units[MY_PET]) or GREY
  f.mine, f.mineLit = mine, Lit(mine)
  f.lit = s.lineHighlighting and type(colors.highlightedEvents) == "table"
  -- A lit line of the player's: a killing blow, unless damage events are lit too
  f.litQuiet = true
  if f.lit then
    for event, on in pairs(colors.highlightedEvents) do
      if on and not QUIET_EVENTS[event] then f.litQuiet = false end
    end
  end

  if petPasses then
    if bySource and not SameColor(petColor, mine) then
      f.pet, f.petColor, f.petLit = true, petColor, Lit(petColor)
    else
      f.petMixed = true
    end
  end
  if others then
    if not bySource then return f end
    for mask, color in pairs(units) do
      local c = ColorOf(color)
      if c and mask ~= MINE and mask ~= MY_PET and (SameColor(c, mine) or SameColor(Lit(c), mine)) then return f end
    end
    f.others = true
  end
  f.ok = true
  return f
end

local filter = { settings = false, checked = -10, state = ReadFilter(nil) }

local function CurrentFilter(now)
  local settings = Blizzard_CombatLog_CurrentSettings
  if settings ~= filter.settings or now - filter.checked >= 5 then
    filter.settings, filter.checked = settings, now
    filter.state = ReadFilter(settings)
  end
  return filter.state
end

local function FilterState(now)
  local f = CurrentFilter(now)
  return f.ok, f.misses, f.noisy
end

local function Near(c, r, g, b)
  return abs(r - c.r) < 0.01 and abs(g - c.g) < 0.01 and abs(b - c.b) < 0.01
end

-- Whose line it is ("me", "pet", "guardian", or "other" for one to ignore), and whether it
-- is a killing blow's line
local function DecodeLine(r, g, b)
  if issecretvalue(r) or issecretvalue(g) or issecretvalue(b)
      or type(r) ~= "number" or type(g) ~= "number" or type(b) ~= "number" then
    return "me", nil, false
  end
  local f = CurrentFilter(GetTime())
  if not f.mine then return "me", nil, false end
  if Near(f.mine, r, g, b) then return "me", nil, false end
  if f.pet and Near(f.petColor, r, g, b) then
    return UnitExists("pet") and "pet" or "guardian", nil, false
  end
  if f.lit and Near(f.mineLit, r, g, b) and not SameColor(f.mineLit, f.mine) then
    if f.litQuiet then return "me", nil, true end
    return "me", nil, false
  end
  if f.pet and f.lit and Near(f.petLit, r, g, b) and not SameColor(f.petLit, f.petColor) then
    return "other", nil, false
  end
  if f.others then return "other", nil, false end
  return "me", nil, false
end

-- =====================================================
-- Which side of its hit a line sits on, learnt per kind of hit
-- =====================================================
local CLASSES = { "WOUND", "SWING", "HEAL" }
local calibration

local function Calibration()
  if calibration then return calibration end
  local db = x.db and x.db.global
  if not db then return nil end
  if type(db.foreverOutgoing) ~= "table" then db.foreverOutgoing = {} end
  calibration = db.foreverOutgoing
  for _, class in ipairs(CLASSES) do
    local v = calibration[class]
    if type(v) ~= "table" then
      calibration[class] = { c = 0, u = 0, b = 0 }
    end
  end
  return calibration
end

local function Vote(class, side)
  local cal = Calibration()
  if not cal then return end
  local v = cal[class]
  v[side] = v[side] + 1
  if v.c + v.u + v.b > 200 then
    v.c, v.u, v.b = floor(v.c / 2), floor(v.u / 2), floor(v.b / 2)
  end
end

local function Decide(v)
  local total = v.c + v.u + v.b
  if total < 6 then return nil end
  if v.c >= total * 0.85 then return "C" end
  if v.u >= total * 0.85 then return "U" end
  if v.b >= total * 0.5 then return "B" end
  return nil
end

-- "C": the line comes first, "U": the hit comes first, "B": lines and hits are
-- batched apart, nil: not known yet. A kind with too few frames of its own borrows
-- the answer of the others when they agree.
local function OrderFor(class)
  local cal = Calibration()
  if not cal then return nil end
  local own = Decide(cal[class])
  if own then return own end
  local agreed
  for _, other in ipairs(CLASSES) do
    local d = Decide(cal[other])
    if d then
      if agreed and agreed ~= d then return nil end
      agreed = d
    end
  end
  return agreed
end

-- =====================================================
-- Collecting one frame's events
-- =====================================================
local TOKENS = { "player", "pet", "target", "focus", "pettarget" }
for i = 1, 5 do TOKENS[#TOKENS + 1] = "boss" .. i end
for i = 1, 4 do TOKENS[#TOKENS + 1] = "party" .. i end
for i = 1, 40 do TOKENS[#TOKENS + 1] = "raid" .. i end
for i = 1, 40 do TOKENS[#TOKENS + 1] = "nameplate" .. i end

local FRIENDLY, PLATE = { player = true, pet = true }, {}
for i = 1, 4 do FRIENDLY["party" .. i] = true end
for i = 1, 40 do FRIENDLY["raid" .. i] = true end
for i = 1, 40 do PLATE["nameplate" .. i] = true end

local bucket, bucketSize, bucketTime = {}, 0, -1
local items, itemCount = {}, 0
local clmSeen = 0
local Resolve, FinalizeFlights -- forward
local ticker = CreateFrame("Frame")
ticker:Hide()

local function Entry(now)
  if now ~= bucketTime then
    if bucketSize > 0 then Resolve() end
    bucketTime = now
  end
  bucketSize = bucketSize + 1
  local e = bucket[bucketSize]
  if not e then
    e = {}
    bucket[bucketSize] = e
  end
  ticker:Show()
  return e
end

local function Flush(now)
  if bucketSize > 0 and now ~= bucketTime then Resolve() end
end

ticker:SetScript("OnUpdate", function(self)
  local now = GetTime()
  Flush(now)
  if #inFlight > 0 then FinalizeFlights(now) end
  if bucketSize == 0 and #inFlight == 0 then self:Hide() end
end)

-- false: certainly another unit; true/nil: the same or unknown
local function SameUnit(a, b)
  if a == b then return true end
  if PLATE[a] and PLATE[b] then return false end
  local ok, same = pcall(UnitIsUnit, a, b)
  if not ok or issecretvalue(same) or same == nil then return nil end
  return same
end

local function OnUnitCombat(unit, event, flag, amount, school)
  if not Active() then return end
  local kind = not issecretvalue(unit) and type(unit) == "string" and (unit:match("^%a+") or unit) or "secret"
  diag.units[kind] = (diag.units[kind] or 0) + 1
  if issecretvalue(event) or issecretvalue(flag) or issecretvalue(school) or issecretvalue(unit) then
    diag.secretPayload = diag.secretPayload + 1
    return
  end
  if event ~= "WOUND" and event ~= "HEAL" and not MISS_EVENTS[event] then return end
  local fkey = event .. ":" .. (flag or "nil")
  diag.flags[fkey] = (diag.flags[fkey] or 0) + 1
  local e = Entry(GetTime())
  e.kind, e.unit, e.event, e.flag, e.school, e.amount = "U", unit, event, flag or "", tonumber(school) or 0, amount
  -- What a token points at is sure only now: once a killing blow lands, the unit's
  -- tokens go elsewhere before the frame is resolved
  local prev = bucketSize > 1 and bucket[bucketSize - 1] or nil
  e.same = nil
  if prev and prev.kind == "U" and prev.event == e.event and prev.flag == e.flag and prev.school == e.school then
    e.same = SameUnit(prev.unit, unit)
  end
  local ok, canAttack = pcall(UnitCanAttack, "player", unit)
  e.canAttack = nil
  if ok and not issecretvalue(canAttack) and type(canAttack) == "boolean" then e.canAttack = canAttack end
end

local function OnCombatLogMessage(_, r, g, b, order)
  if not Active() then return end
  if issecretvalue(order) or order ~= ORDER_NEWEST then return end
  local source, periodic, kill = DecodeLine(r, g, b)
  if source == "other" then
    diag.others = diag.others + 1
    return
  end
  diag.lines = diag.lines + 1
  local key = (kill and "kill" or source) .. (periodic and "+tick" or "")
  diag.sources[key] = (diag.sources[key] or 0) + 1
  if not issecretvalue(r) and type(r) == "number" and type(g) == "number" and type(b) == "number" then
    diag.colors[(diag.lines - 1) % 6 + 1] = sformat("%.3f/%.3f/%.3f", r, g, b)
  end
  local e = Entry(GetTime())
  e.kind, e.source, e.periodic, e.kill, e.amount = "C", source, periodic, kill, nil
  if not kill then clmSeen = clmSeen + 1 end
end

local function OnPlayerSwing(_, swingType)
  if not Active() then return end
  diag.swings = diag.swings + 1
  local e = Entry(GetTime())
  e.kind, e.swingType, e.amount = "S", (not issecretvalue(swingType)) and swingType or 0, nil
end

-- =====================================================
-- Resolving a frame
-- =====================================================
local function NewItem(kind)
  itemCount = itemCount + 1
  local it = items[itemCount]
  if not it then
    it = { units = {} }
    items[itemCount] = it
  end
  it.kind = kind
  it.claimed = false
  it.nunits = 0
  it.kill = false
  it.amount = nil
  it.line, it.source, it.periodic, it.swing, it.ranged, it.cast, it.pick = nil, nil, nil, nil, nil, nil, nil
  it.canAttack, it.late = nil, nil
  return it
end

local function HasUnit(it, unit)
  local units = it.units
  for i = 1, it.nunits do
    if units[i] == unit then return true end
  end
  return false
end

-- Whether the copy e is of another hit than group g: a token g already has (a second
-- hit), a second nameplate, or a unit that was another one than the copy before it when
-- the copies came. Where units cannot be compared (instances) only the tokens tell.
local function Distinct(g, e)
  if e.same == false then return true end
  local unit, units = e.unit, g.units
  for i = 1, g.nunits do
    local u = units[i]
    if u == unit or (PLATE[u] and PLATE[unit]) then return true end
  end
  return false
end

-- true: friendly, false: hostile, nil: unknown (as the unit was when it was hit)
local function Friendliness(it)
  local units = it.units
  for i = 1, it.nunits do
    if FRIENDLY[units[i]] then return true end
  end
  if it.canAttack == nil then return nil end
  return not it.canAttack
end

local function Classify(it, meleeSwings, missesLogged)
  local friendly = Friendliness(it)
  it.friendly = friendly
  it.isTarget = HasUnit(it, "target")
  it.isPetTarget = HasUnit(it, "pettarget")
  if it.event == "HEAL" then
    it.heal, it.hit, it.miss = true, false, false
    it.claimable = friendly ~= false
    it.class = "HEAL"
  else
    it.heal = false
    it.hit = it.event == "WOUND" and WOUND_HIT[it.flag] or false
    it.miss = not it.hit
    it.claimable = friendly ~= true and (it.hit or missesLogged)
    it.class = (it.school == 1 and meleeSwings > 0) and "SWING" or "WOUND"
  end
end

-- The group next to item i in direction step, past swings and kill lines; nil if a
-- line of the player's lies in between.
local function Neighbor(i, step)
  local j = i + step
  while j >= 1 and j <= itemCount do
    local it = items[j]
    if it.kind == "G" then return it end
    if it.kind == "C" and not it.kill then return nil end
    j = j + step
  end
  return nil
end

local ctx = { melee = 0, ranged = 0, swingFrame = false, struck = false, castFrame = false, selfHeal = false }
-- Reckoning's extra attacks come without a swing event of their own
local extra = { blows = 0 }
-- Swing events whose result has not come yet
local pendingSwings = {}
-- What the trace notes for this frame
local notes = {}

-- Each seal up when a weapon hit lands strikes once for it, in its frame or a moment later
-- (n), and so does each copy of another seal Unsealed Wrath stored (e)
local SealHits, SealStrike, SealSpent
do
  local function EchoRule()
    if seals.rule == nil then
      seals.rule, seals.aura = false, {}
      local list, rule = addon.foreverSealEchoes, addon.foreverSealEchoRule
      if type(list) == "string" and type(rule) == "string" then
        for sid, aura in list:gmatch("(%d+):(%d+)") do seals.aura[tonumber(sid)] = tonumber(aura) end
        local talent, stacks, secs = rule:match("^(%d+):(%d+):(%d+)$")
        if talent then seals.rule = { talent = tonumber(talent), stacks = tonumber(stacks), secs = tonumber(secs) } end
      end
    end
    return seals.rule or nil
  end

  -- Unsealed Wrath: each melee attack stores a copy of the seal it carries; one with another
  -- seal lets every stored copy strike once more (a copy of a seal that strikes by chance,
  -- such as Seal of Command, may not), which uses them all up
  local function Echoes(now, left, hits)
    local rule = EchoRule()
    diag.echo = rule ~= nil and Knows(rule.talent)
    local cur = seals.up and now <= seals.up.expires and seals.up or nil
    if not (diag.echo and cur) then return end
    local stored, mine = seals.stored, seals.aura[cur.id]
    for aura, e in pairs(stored) do
      if now - e.t > rule.secs then
        stored[aura] = nil
      elseif aura ~= mine and e.n > 0 and band(e.d.flags, LINGER) ~= 0 then
        local slot = left[e.id]
        if not slot then
          slot = { n = 0, e = 0, d = e.d, t = e.t }
          left[e.id] = slot
        end
        slot.e, slot.echo = slot.e + e.n, aura
      end
    end
    if mine then
      local e = stored[mine]
      if not e then
        e = { n = 0 }
        stored[mine] = e
      end
      e.n, e.t, e.id, e.d = math.min(rule.stacks, e.n + hits), now, cur.id, cur.d
    end
  end

  -- A strike of the seal, or of a stored copy (the attack used them all up)
  local function Take(s, copyOnly)
    if s.n > 0 and not copyOnly then
      s.n = s.n - 1
      return
    end
    s.e = s.e - 1
    diag.echoStrikes = diag.echoStrikes + 1
    local e = s.echo and seals.stored[s.echo]
    if e then e.n = 0 end
  end

  function SealHits(now, hits)
    local left = seals.left
    wipe(left)
    for lid, l in pairs(lingers) do
      local f = l.d.flags
      if band(f, SEAL) ~= 0 and band(f, LINGER) ~= 0 and now <= l.expires then
        left[lid] = { n = hits, e = 0, d = l.d, t = l.t or 0 }
      end
    end
    if hits > 0 then Echoes(now, left, hits) end
    seals.untilT = now + 0.5
    for lid, s in pairs(left) do
      notes[#notes + 1] = "B" .. lid .. "x" .. s.n .. (s.e > 0 and ("+" .. s.e) or "")
    end
  end

  -- The newest seal first. A seal whose strike comes with a cast event of its own (Seal of
  -- Command) takes a hit without one last, and only for a stored copy.
  function SealStrike(school, now)
    if now > seals.untilT then return nil end
    local best, bestPlain, bestT
    for lid, s in pairs(seals.left) do
      local plain = band(s.d.flags, CAST_STRIKE) == 0
      if (plain and s.n + s.e or s.e) > 0 and SchoolMatch(s.d, school)
          and (not best or (plain and not bestPlain) or (plain == bestPlain and s.t > bestT)) then
        best, bestPlain, bestT = lid, plain, s.t
      end
    end
    if best then
      Take(seals.left[best], not bestPlain)
      return best
    end
  end

  -- A seal's proc that came with its own cast event (Seal of Command) uses up that seal's
  -- strike, or a stored copy's
  function SealSpent(id)
    local name = C_Spell.GetSpellName(id)
    if issecretvalue(name) or type(name) ~= "string" then return end
    for lid, s in pairs(seals.left) do
      local other = C_Spell.GetSpellName(lid)
      if s.n + s.e > 0 and not issecretvalue(other) and other == name then
        Take(s)
        return
      end
    end
  end
end

-- How long after its swing event a swing's result comes (the client shows it with the
-- strike of the swing), learnt per character in 0.05 s steps from swings with one result
-- in sight
local DelayHist
do
  local charKey
  function DelayHist(create)
    local cal = Calibration()
    if not cal then return nil end
    local all = cal.SWINGDELAY
    if type(all) ~= "table" or type(all.n) == "number" then
      if not create then return nil end
      all = {}
      cal.SWINGDELAY = all
    end
    if not charKey then
      local ok, guid = pcall(UnitGUID, "player")
      charKey = ok and not issecretvalue(guid) and type(guid) == "string" and guid or "player"
    end
    local h = all[charKey]
    if type(h) ~= "table" then
      if not create then return nil end
      h = { n = 0 }
      all[charKey] = h
    end
    return h
  end
end

local function DelayVote(d)
  local h = DelayHist(true)
  if not h then return end
  local bin = floor(d / 0.05)
  h[bin] = (h[bin] or 0) + 1
  h.n = (h.n or 0) + 1
  if h.n > 300 then
    for k, v in pairs(h) do h[k] = floor(v / 2) end
  end
end

local function DelayFits(d)
  local h = DelayHist(false)
  if not h or (h.n or 0) < 12 then return true end
  local bin = floor(d / 0.05)
  return (h[bin - 1] or 0) + (h[bin] or 0) + (h[bin + 1] or 0) >= 2
end

-- Whether this character's swing results come only with the strike, well after the swing
-- event (as learnt): then another melee's hit next to the swing event is not theirs
local function LateResults()
  local h = DelayHist(false)
  if not h or (h.n or 0) < 12 then return false end
  local late = 0
  for bin, c in pairs(h) do
    if type(bin) == "number" and bin >= 4 then late = late + c end
  end
  return late >= h.n * 0.75
end

local function HasReckoning()
  for _, id in ipairs(RECKONING) do
    if Knows(id) then return true end
  end
  return false
end

local function MissTypeOf(it)
  return MISS_EVENTS[it.event] and it.event or WOUND_FULL[it.flag] or "MISS"
end

local function MyMiss(it, periodic, now)
  local missType = MissTypeOf(it)
  if periodic then
    local tick = MatchTick(it.school, now, ANY_PERIODIC_DMG) or AnyPeriodic(it.school, now, ANY_PERIODIC_DMG)
    MissLine(missType, "SPELL_PERIODIC", tick)
  elseif it.school == 1 and ctx.melee > 0 then
    ctx.melee = ctx.melee - 1
    MissLine(missType, "SWING", SPELL_ATTACK)
  elseif it.school == 1 and ctx.ranged > 0 then
    ctx.ranged = ctx.ranged - 1
    MissLine(missType, "RANGE", SPELL_AUTOSHOT)
  else
    local cast = PendingCast(it.school, now, DIRECT_DMG, 3)
    if cast then
      MissLine(missType, "SPELL", Consume(cast, now))
    else
      -- No cast in flight: a resisted tick on the beat of a DoT
      local tick = MatchTick(it.school, now, ANY_PERIODIC_DMG)
      MissLine(missType, tick and "SPELL_PERIODIC" or "SPELL", tick)
    end
  end
end

-- A hit, heal or miss of the pet or a guardian. 4.7.0 shows the pet's only while
-- "Pet Damage" is on, a guardian's always (its damage has a switch of its own).
local function MinionOut(it, source, periodic, now)
  if source == "pet" and not x.db.profile.frames.outgoing.enablePetDmg then return end
  local id, isSwing = PickMinion(source, it.school, now, periodic, it.heal)
  if it.heal then
    HealLine(it.amount, it.flag, id, periodic == true)
  elseif it.hit then
    DamageLine(it.amount, it.flag, it.school, isSwing and SPELL_ATTACK or id, periodic == true, source)
  elseif isSwing then
    MissLine(MissTypeOf(it), "SWING", nil, source == "pet")
  else
    MissLine(MissTypeOf(it), periodic and "SPELL_PERIODIC" or "SPELL", id, source == "pet")
  end
end

-- A miss on the target in the frame of a swing or a cast that found nothing else is the
-- player's (no combat log line tells it)
local function TargetMisses(now)
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "G" and it.miss and not it.claimed and it.friendly ~= true and (it.isTarget or it.cast) then
      local missType = MissTypeOf(it)
      if it.swing then
        it.claimed = true
        MissLine(missType, it.swing == SPELL_AUTOSHOT and "RANGE" or "SWING", it.swing)
      elseif it.cast then
        it.claimed = true
        MissLine(missType, "SPELL", Consume(it.cast, now))
      elseif ctx.melee > 0 then
        it.claimed = true
        ctx.melee = ctx.melee - 1
        MissLine(missType, "SWING", SPELL_ATTACK)
      elseif ctx.ranged > 0 then
        it.claimed = true
        ctx.ranged = ctx.ranged - 1
        MissLine(missType, "RANGE", SPELL_AUTOSHOT)
      else
        local cast = CastThisFrame(now)
        if cast then
          it.claimed = true
          if ctx.swingFrame then diag.procMisses = diag.procMisses + 1 end
          MissLine(missType, "SPELL", Consume(cast, now))
        end
      end
    end
  end
end

-- =====================================================
-- Without combat log lines: the player's own actions explain their hits
-- =====================================================
-- COMBAT_LOG_MESSAGE belongs to the secure UI (CombatLogSecure, Environment "SecureOnly")
-- and does not reach addons on the release client. A hit then counts as the player's when
-- one of their own actions explains it, on the frame it lands: a swing of theirs, a spell
-- of theirs landing, a tick on the beat of their DoT or HoT, their channel, a proc riding
-- on their swing, their damage shield answering a blow, their pet's ability or swing.
--
-- Another player's hit can land in the same frame. A swing (PLAYER_SWING) and an instant
-- spell (UNIT_SPELLCAST_SUCCEEDED) arrive with the server message of their own hit, so the
-- hit next to the event is theirs; on which side it sits is learnt from the frames that
-- leave no doubt (SWINGPOS, CASTPOS in the saved variables). Only an area or chain spell
-- (AREA in forever_spells.lua) may claim more than one hit.

-- Which side of its event a hit sits on: "a" after, "b" before, nil not known yet
local function PosVote(key, after)
  local cal = Calibration()
  if not cal then return end
  local v = cal[key]
  if type(v) ~= "table" then
    v = { a = 0, b = 0 }
    cal[key] = v
  end
  if after then v.a = v.a + 1 else v.b = v.b + 1 end
  if v.a + v.b > 200 then v.a, v.b = floor(v.a / 2), floor(v.b / 2) end
end

local function PosOf(key)
  local cal = Calibration()
  local v = cal and cal[key]
  if type(v) ~= "table" then return nil end
  local total = v.a + v.b
  if total < 6 then return nil end
  if v.a >= total * 0.85 then return "a" end
  if v.b >= total * 0.85 then return "b" end
  return nil
end

-- The candidate next to the event at index i, on its learnt side (either side, the
-- following one first, while not known). Another event of the player's ends the search.
local function CountWhere(test)
  local n, idx = 0, nil
  for j = 1, itemCount do
    if test(items[j]) then
      n = n + 1
      idx = j
    end
  end
  return n, idx
end

-- A further hit of a cast that already hit: area and chain spells only
local function FurtherHit(cast)
  return cast.hits > 0 and cast.d ~= nil and band(cast.d.flags, AREA) ~= 0
end

-- A physical hit or miss on the target that can belong to a swing
local function SwingCandidate(it)
  return it.kind == "G" and not it.swing and not it.cast and it.isTarget and it.school == 1
    and not it.heal and it.friendly ~= true
end

-- A heal on a friend for a healing spell, a hit on a foe for a damaging one; a spell that
-- does either (Holy Shock, Penance) takes the one it brought
local function CastCandidate(cast)
  local d = cast.d
  local heals, hurts = band(d.flags, DIRECT_HEAL) ~= 0, band(d.flags, DIRECT_DMG) ~= 0
  return function(it)
    if it.kind ~= "G" or it.swing or it.cast then return false end
    if it.heal then
      return heals and it.friendly ~= false and SchoolMatch(d, it.school == 1 and 0 or it.school)
    end
    return hurts and it.friendly ~= true and SchoolMatch(d, it.school)
  end
end

-- More than one same-school hit on the target while a spell of the player's is in flight:
-- the projectile could be either, so neither is taken for it
-- The hit next to an event is the event's, unless an event in between could claim it
local function Claims(ev)
  if ev.pick then return nil end
  if ev.kind == "S" then return SwingCandidate end
  local cast = ev.cast
  if ev.kind == "K" and cast and cast.d and not cast.flight and band(cast.d.flags, DIRECT_DMG + DIRECT_HEAL) ~= 0 then
    return CastCandidate(cast)
  end
end

local function Adjacent(i, side, test)
  local function scan(from, to, step)
    local between = {}
    for j = from, to, step do
      local it = items[j]
      if it.kind == "S" or it.kind == "K" then
        between[#between + 1] = Claims(it)
      elseif test(it) then
        for k = 1, #between do
          if between[k](it) then return nil end
        end
        return it, j
      end
    end
  end
  if side == "b" then return scan(i - 1, 1, -1) end
  if side == "a" then return scan(i + 1, itemCount, 1) end
  local it, j = scan(i + 1, itemCount, 1)
  if it then return it, j end
  return scan(i - 1, 1, -1)
end

local function InFlightClash(it, now)
  local n = 0
  for j = 1, itemCount do
    local other = items[j]
    if other.kind == "G" and not other.claimed and not other.swing and not other.cast
        and other.isTarget and other.school == it.school and not other.heal and other.friendly ~= true then
      n = n + 1
    end
  end
  return n > 1
end

-- Returns found, spellID, isPeriodic, source.
local function ExplainDamage(it, now)
  local school, onTarget = it.school, it.isTarget
  if it.swing then return true, it.swing, false end
  if it.cast then
    local id = Consume(it.cast, now)
    if now <= seals.untilT then SealSpent(id) end
    return true, id, false
  end
  local cast = PendingCast(school, now, DIRECT_DMG, 3, true)
  if cast and now - cast.t < 0.25 and PosOf("CASTPOS") == nil and (cast.hits == 0 or FurtherHit(cast)) then
    return true, Consume(cast, now), false
  end
  local tick = MatchTick(school, now, ANY_PERIODIC_DMG)
  if tick then return true, tick, true end
  if cast and FurtherHit(cast) then return true, Consume(cast, now), false end
  -- An area spell with a travel time (Multi-Shot): its first hit on the target
  if cast and onTarget and cast.hits == 0 and now - cast.t >= 0.05 and not InFlightClash(it, now) then
    return true, Consume(cast, now), false
  end
  if channel and now <= channel.ends and channel.d and SchoolMatch(channel.d, school)
      and band(channel.d.flags, DIRECT_DMG + ANY_PERIODIC_DMG) ~= 0 then
    return true, channel.id, band(channel.d.flags, DIRECT_DMG) == 0
  end
  if onTarget then
    local seal = SealStrike(school, now)
    if seal then
      if not ctx.swingFrame then diag.sealLate = diag.sealLate + 1 end
      return true, seal, false
    end
    if ctx.swingFrame or ctx.struck or ctx.castFrame then
      local proc = LingerOf(school, now, false, false, true)
      if proc then
        if lingers[proc] and lingers[proc].passive then lingers[proc].last = now end
        return true, proc, false
      end
    end
    -- A drain of theirs that went off by itself (Touch of the Grave): it heals them at once
    if ctx.selfHeal then
      local drain = PassiveProc(school, now)
      if drain then return true, drain, false end
    end
  end
  local c = petCast
  if c and not c.used and (it.isPetTarget or onTarget) and now - c.t <= (school == 1 and 0.3 or 1.5) then
    c.used = true
    return true, c.id, false, "pet"
  end
  return false
end

local function ExplainHeal(it, now)
  local school = it.school == 1 and 0 or it.school
  if it.cast then
    if channel and it.cast.id == channel.id then channel.healUnit = it.units[1] end
    return true, Consume(it.cast, now), false
  end
  local cast = PendingCast(school, now, DIRECT_HEAL, 2)
  if cast and now - cast.t < 0.25 and PosOf("CASTPOS") == nil and (cast.hits == 0 or FurtherHit(cast)) then
    return true, Consume(cast, now), false
  end
  local tick = MatchTick(school, now, PERIODIC_HEAL)
  if tick then return true, tick, true end
  if cast and FurtherHit(cast) then return true, Consume(cast, now), false end
  if channel and now <= channel.ends and channel.d and band(channel.d.flags, DIRECT_HEAL + PERIODIC_HEAL) ~= 0 then
    -- a channel on one friend (Penance) heals only that one
    local one = band(channel.d.flags, AREA) == 0
    if not (one and channel.healUnit and not HasUnit(it, channel.healUnit)) then
      if one then channel.healUnit = channel.healUnit or it.units[1] end
      return true, channel.id, band(channel.d.flags, DIRECT_HEAL) == 0
    end
  end
  -- Seal of Light heals the paladin on a melee hit
  if ctx.swingFrame and HasUnit(it, "player") then
    local seal = Linger(school, now, true, true)
    if seal then return true, seal, false end
  end
  return false
end

-- The pet's own swings: no event marks them, but a pet swings on a steady beat (its attack
-- speed). Alone, an unexplained physical hit on the pet's target is the pet's and sets the
-- beat; in a group two such hits one swing apart do. Then only hits on the beat count.
local petMelee = { next = nil, last = nil, seen = {} }

local function PetPeriod()
  local ok, speed = pcall(UnitAttackSpeed, "pet")
  if ok and not issecretvalue(speed) and type(speed) == "number" and speed > 0.5 then return speed end
  return 2.0
end

local function PetMelee(now)
  local ok, exists = pcall(UnitExists, "pet")
  if not ok or issecretvalue(exists) or not exists then
    petMelee.next = nil
    return
  end
  local period = PetPeriod()
  local nextT = petMelee.next
  if nextT then
    while nextT < now - 0.12 do nextT = nextT + period end
    if petMelee.last and now - petMelee.last > 3 * period then nextT = nil end
    petMelee.next = nextT
  end
  local best, bestErr
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "G" and not it.claimed and not it.heal and it.school == 1 and it.isPetTarget
        and it.friendly ~= true then
      local err = nextT and abs(now - nextT) or 0
      if not best or err < bestErr then best, bestErr = it, err end
    end
  end
  if not best then return end
  if nextT then
    if bestErr > 0.12 then return end
  else
    local seen, beat = petMelee.seen, false
    for k = 1, #seen do
      if abs(now - seen[k] - period) < 0.12 then beat = true end
    end
    seen[#seen + 1] = now
    if #seen > 8 then tremove(seen, 1) end
    local grouped = false
    local okG, inGroup = pcall(IsInGroup)
    if okG and not issecretvalue(inGroup) then grouped = inGroup end
    if grouped and not beat then return end
  end
  best.claimed = true
  petMelee.next, petMelee.last = now + period, now
  diag.petSwings = diag.petSwings + 1
  if best.hit then
    DamageLine(best.amount, best.flag, 1, SPELL_ATTACK, false, "pet")
  else
    MissLine(MissTypeOf(best), "SWING", nil, true)
  end
end

local function InGroup()
  local ok, grouped = pcall(IsInGroup)
  return ok and not issecretvalue(grouped) and grouped == true
end

-- Which unit a hit landed on, in the terms of TargetKey
local function UnitKey(it)
  local units = it.units
  for i = 1, it.nunits do
    local ok, guid = pcall(UnitGUID, units[i])
    if ok and not issecretvalue(guid) and type(guid) == "string" then return guid end
  end
  if it.isTarget then return "target#" .. targetSerial end
end

local function Remember(key, dist, t)
  if dist < 0 or dist > 50 then return end
  flightMemory[key] = { dist = dist, t = t }
  priorDists[#priorDists + 1] = dist
  if #priorDists > 15 then tremove(priorDists, 1) end
end

-- A projectile takes the hit of its school on its unit closest to when it should arrive:
-- the distance its last bolt at that unit flew, over its speed. Two such hits in one
-- frame cannot be told apart and neither is taken.
local function FlightCandidates(now)
  for k = 1, #inFlight do
    local f = inFlight[k]
    local cast = f.cast
    if now >= f.lo and now <= f.hi then
      for i = 1, itemCount do
        local it = items[i]
        if it.kind == "G" and not it.claimed and not it.heal and it.friendly ~= true
            and SchoolMatch(cast.d, it.school) and UnitKey(it) == cast.key then
          local err = abs(now - f.pred)
          if not f.best or err < f.bestErr - 0.001 then
            f.best = { t = now, amount = it.amount, flag = it.flag, school = it.school, hit = it.hit,
              missType = MissTypeOf(it) }
            f.bestErr, f.tie = err, false
            it.claimed = true
          elseif abs(err - f.bestErr) <= 0.001 then
            f.tie = true
            it.claimed = true
          end
        end
      end
    end
  end
end

-- A projectile is decided once no later hit could be closer to its arrival
FinalizeFlights = function(now)
  for k = #inFlight, 1, -1 do
    local f = inFlight[k]
    if now > f.hi or (f.best and now - f.pred >= f.bestErr) then
      tremove(inFlight, k)
      local b, cast = f.best, f.cast
      cast.flight = nil
      if b and not f.tie then
        Consume(cast, b.t)
        if b.hit then
          DamageLine(b.amount, b.flag, b.school, cast.id, false)
        else
          MissLine(b.missType, "SPELL", cast.id)
        end
        Remember(cast.key, (b.t - cast.t) * cast.speed, b.t)
      end
    end
  end
end

-- Whether a ranged PLAYER_SWING comes with its hit ("same") or when the shot leaves
-- ("release"): learnt from the frames it comes in
RangedMode = function()
  local cal = Calibration()
  local v = cal and cal.RANGEDHIT
  if type(v) ~= "table" then return nil end
  local total = v.same + v.none
  if total < 6 then return nil end
  if v.same >= total * 0.8 then return "same" end
  if v.none >= total * 0.5 then return "release" end
  return nil
end

local function RangedVote(same)
  local cal = Calibration()
  if not cal then return end
  local v = cal.RANGEDHIT
  if type(v) ~= "table" then
    v = { same = 0, none = 0 }
    cal.RANGEDHIT = v
  end
  if same then v.same = v.same + 1 else v.none = v.none + 1 end
  if v.same + v.none > 200 then v.same, v.none = floor(v.same / 2), floor(v.none / 2) end
end

-- Totems. A fire totem's strikes: alone, every unexplained fire hit while one stands; in a
-- group only those on its beat. A totem that pulses (Magma) does so on the period
-- forever_spells.lua has for it; Searing Totem's bolts keep a beat of their own, found from
-- four strikes evenly apart. A healing totem's pulse (Healing Stream) heals the group at
-- once, on its beat from when it went up.
local TotemStrikes
do
  local totemBeat = { next = nil, period = nil, last = nil, seen = {} }
  local pulses        -- [summoning spell] = { spell, period, heal }
  local healBeat = {} -- [totem slot] = { start, anchor }

  local function Pulse(id)
    if not pulses then
      pulses = {}
      local list = addon.foreverTotemPulses
      if type(list) == "string" then
        for sid, spell, ms, kind in list:gmatch("(%d+):(%d+):(%d+):(%d+)") do
          pulses[tonumber(sid)] = { spell = tonumber(spell), period = tonumber(ms) / 1000, heal = kind == "2" }
        end
      end
    end
    return pulses[id]
  end

  local function HasStrikeAt(t)
    local seen = totemBeat.seen
    for k = 1, #seen do
      if abs(seen[k] - t) <= 0.12 then return true end
    end
    return false
  end

  -- The heals of a healing totem's pulse: on its beat from when it went up, then from its
  -- last pulse (closer)
  local function TotemHeals(now)
    for slot = 1, 4 do
      local ok, have, _, start, _, _, _, id = pcall(GetTotemInfo, slot)
      local pulse = ok and not issecretvalue(have) and have and not issecretvalue(id) and type(id) == "number"
        and Pulse(id)
      if not (pulse and pulse.heal and not issecretvalue(start) and type(start) == "number" and start > 0) then
        healBeat[slot] = nil
      else
        local beat = healBeat[slot]
        if not beat or beat.start ~= start then
          beat = { start = start }
          healBeat[slot] = beat
        end
        local from, slack = beat.anchor or start, beat.anchor and 0.1 or 0.25
        local k = floor((now - from) / pulse.period + 0.5)
        if k >= 1 and abs(now - from - k * pulse.period) <= slack then
          local any = false
          for i = 1, itemCount do
            local it = items[i]
            if it.kind == "G" and it.heal and it.claimable and not it.claimed and it.friendly == true then
              it.claimed, any = true, true
              diag.claimed = diag.claimed + 1
              HealLine(it.amount, it.flag, pulse.spell, true)
            end
          end
          if any then
            beat.anchor = now
            notes[#notes + 1] = "T" .. pulse.spell
          end
        end
      end
    end
  end

  function TotemStrikes(now)
    TotemHeals(now)
    local id = TotemSpell(FIRE_TOTEM_SLOT or 1, now)
    if not id then
      totemBeat.next, totemBeat.period = nil, nil
      wipe(totemBeat.seen)
      return
    end
    local found = false
    for i = 1, itemCount do
      local it = items[i]
      if it.kind == "G" and it.claimable and it.hit and not it.claimed and it.school == 4 then found = true end
    end
    if not found then return end

    local onBeat = false
    if totemBeat.next then
      while totemBeat.next < now - 0.15 do totemBeat.next = totemBeat.next + totemBeat.period end
      if now - (totemBeat.last or now) > 3 * totemBeat.period then
        totemBeat.next, totemBeat.period = nil, nil
      elseif abs(now - totemBeat.next) <= 0.15 then
        onBeat = true
      end
    end
    if not totemBeat.next then
      local pulse = Pulse(id)
      local known = pulse and not pulse.heal and pulse.period
      if known then
        if HasStrikeAt(now - known) then totemBeat.period, onBeat = known, true end
      else
        local seen = totemBeat.seen
        for k = 1, #seen do
          local period = now - seen[k]
          if period >= 1.5 and period <= 3 and HasStrikeAt(now - 2 * period) and HasStrikeAt(now - 3 * period) then
            totemBeat.period, onBeat = period, true
          end
        end
      end
      local seen = totemBeat.seen
      seen[#seen + 1] = now
      if #seen > 12 then tremove(seen, 1) end
    end
    if not onBeat and InGroup() then return end
    if onBeat then totemBeat.next, totemBeat.last = now + totemBeat.period, now end
    for i = 1, itemCount do
      local it = items[i]
      if it.kind == "G" and it.claimable and it.hit and not it.claimed and it.school == 4 then
        it.claimed = true
        DamageLine(it.amount, it.flag, it.school, id, false, "guardian")
      end
    end
  end
end

-- A debuff of the player's whose damage heals their group (Vampiric Embrace): when their hit
-- of its school on that unit lands, the heals on friends of that moment are its own
-- The heals left in the frame of a Holy Shock that healed, while a Vigil is up, are the Vigil's
function vigil.Heals(now)
  if not vigil.expires or now > vigil.expires then return end
  local shock, healed = false, false
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "K" and it.cast and vigil.shock[it.cast.id] then shock = true end
    if it.kind == "G" and it.heal and it.claimed then healed = true end
  end
  if not (shock and healed) then return end
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "G" and it.heal and it.claimable and not it.claimed then
      it.claimed = true
      vigil.expires = nil
      diag.claimed = diag.claimed + 1
      HealLine(it.amount, it.flag, vigil.heal, false)
    end
  end
end

local function GroupHeals(now)
  for _, l in pairs(lingers) do
    if l.groupHeal and now <= l.expires then
      local hit = false
      for i = 1, itemCount do
        local it = items[i]
        if it.kind == "G" and it.claimed and it.hit and not it.heal and SchoolMatch(l.d, it.school)
            and UnitKey(it) == l.key then
          hit = true
        end
      end
      for i = 1, itemCount do
        local it = items[i]
        if hit and it.kind == "G" and it.heal and it.claimable and not it.claimed and it.friendly == true then
          it.claimed = true
          diag.claimed = diag.claimed + 1
          HealLine(it.amount, it.flag, l.id, false)
        end
      end
    end
  end
end

-- The last frames of the player's own actions and of hits on the target left unclaimed, for
-- /reload and a look at the saved variables: S swing, K<id> cast, then t/p/f/o (target, you,
-- friendly, other) event:flag:school, * when claimed, ~<s> a swing's result that long after
-- its swing, B<seal>x<strikes>+<stored copies> the seal strikes a swing brings. No amounts.
local function Trace(now)
  local worth = #notes > 0
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "S" or it.kind == "K" or (it.kind == "G" and it.heal and it.claimed)
        or (it.kind == "G" and it.isTarget and not it.heal and (not it.claimed or it.late)) then
      worth = true
    end
  end
  local cal = worth and Calibration()
  if not cal then return end
  local parts = { sformat("%.3f", now) }
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "S" then
      parts[#parts + 1] = it.ranged and "SR" or "S"
    elseif it.kind == "K" then
      parts[#parts + 1] = "K" .. tostring(it.cast and it.cast.id)
    elseif it.kind == "G" then
      local where = it.isTarget and "t" or (HasUnit(it, "player") and "p") or (it.friendly and "f") or "o"
      parts[#parts + 1] = (it.claimed and "*" or "") .. where .. ":" .. it.event .. ":" .. it.flag .. ":" .. it.school
        .. (it.late and sformat("~%.2f", it.late) or "")
    end
  end
  for i = 1, #notes do parts[#parts + 1] = notes[i] end
  local ring = type(cal.trace) == "table" and cal.trace or {}
  cal.trace = ring
  ring[#ring + 1] = table.concat(parts, " ")
  while #ring > 120 do tremove(ring, 1) end
end

local function OwnActions(now, melee, ranged)
  wipe(notes)
  local struck, selfHeal = false, false
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "G" then
      Classify(it, melee, false)
      it.swing, it.cast = nil, nil
      if HasUnit(it, "player") then
        if it.event == "HEAL" then
          -- a drain heals as a physical heal
          if it.school == 1 then selfHeal = true end
        else
          struck = true
          if it.flag == "CRITICAL" or it.flag == "BLOCK_REDUCED" or it.event == "BLOCK" or it.flag == "BLOCK" then
            extra.blows = extra.blows + 1
          end
        end
      end
    end
  end

  -- Whether this frame shows the swing landed: a proc's cast event (a spell the player does
  -- not know, such as Seal of Command's strike) or a hit of their seal, imbue or drain on the
  -- target. A swing that landed did not also miss: a miss next to it is a proc's.
  local function OnHitProc(school)
    for _, l in pairs(lingers) do
      if now <= l.expires and band(l.d.flags, LINGER) ~= 0
          and ((l.passive and now - l.last >= l.icd) or band(l.d.flags, SEAL) ~= 0) and SchoolMatch(l.d, school) then
        return true
      end
    end
    for i = 1, #weaponProcs do
      if band(weaponProcs[i].school, school) ~= 0 then return true end
    end
    return false
  end
  local function LandedCandidate(it)
    return SwingCandidate(it) and it.hit
  end
  local landed = false
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "K" then
      local cast = it.cast
      if cast and cast.d and band(cast.d.flags, DIRECT_DMG) ~= 0
          and (band(cast.d.flags, PROC) ~= 0 or not Knows(cast.id)) then
        landed = true
      end
    elseif it.kind == "G" and it.isTarget and it.hit and it.school ~= 1 and it.friendly ~= true
        and OnHitProc(it.school) then
      landed = true
    end
  end
  local swingTest = landed and LandedCandidate or SwingCandidate
  -- In a group, a character whose results come with the strike takes none next to its swing
  -- event: that one is another melee's
  local grouped = InGroup()
  local noInFrame = grouped and LateResults()

  -- Each swing and instant spell of the player's takes the hit next to it
  local swingSide, castSide = PosOf("SWINGPOS"), PosOf("CASTPOS")
  local function PairSwing(i)
    if noInFrame then return nil end
    local n, idx = CountWhere(swingTest)
    local pick = Adjacent(i, swingSide, swingTest)
    -- Now and then the hit comes on the other side of its swing
    if not pick and swingSide and n == 1 then pick = Adjacent(i, nil, swingTest) end
    if n == 1 and pick then PosVote("SWINGPOS", idx > i) end
    return pick
  end
  for i = 1, itemCount do
    local ev = items[i]
    if ev.kind == "S" then
      local pick
      if ev.ranged then
        local n = CountWhere(SwingCandidate)
        RangedVote(n > 0)
        local mode = RangedMode()
        if mode == "same" or (mode == nil and n == 1) then pick = Adjacent(i, swingSide, SwingCandidate) end
      else
        pick = PairSwing(i)
      end
      if pick then
        ev.pick = pick
        pick.swing = ev.ranged and SPELL_AUTOSHOT or SPELL_ATTACK
        if ev.ranged then ranged = ranged - 1 else melee = melee - 1 end
      end
    elseif ev.kind == "K" and ev.cast and ev.cast.d and not ev.cast.flight
        and band(ev.cast.d.flags, DIRECT_DMG + DIRECT_HEAL) ~= 0 then
      local test = CastCandidate(ev.cast)
      local n, idx = CountWhere(test)
      local pick = Adjacent(i, castSide, test)
      if n == 1 and pick then PosVote("CASTPOS", idx > i) end
      if pick then
        ev.pick = pick
        pick.cast = ev.cast
      end
    end
  end
  -- Swings in a row before their hits: once the nearer ones have theirs, the rest pair too
  local swings, waiting, missed, castHere, seen = 0, 0, 0, false, false
  for i = 1, itemCount do
    local ev = items[i]
    if ev.kind == "K" then castHere = true end
    if ev.kind == "S" and not ev.ranged then
      swings = swings + 1
      if not ev.pick then
        ev.pick = PairSwing(i)
        if ev.pick then
          ev.pick.swing = SPELL_ATTACK
          melee = melee - 1
        end
      end
      if ev.pick then
        diag.swingHits = diag.swingHits + 1
        if not ev.pick.hit then missed = missed + 1 end
      else
        waiting = waiting + 1
      end
    end
  end
  if waiting > 0 then seen = CountWhere(SwingCandidate) == 1 end

  -- The seal strikes and other procs of a swing come with its swing event, its weapon hit
  -- or miss only when the client shows the strike: 0.5 to 2 s later. Earlier swings take
  -- this frame's weapon results; in a group only at a delay their results are seen at.
  local p = 1
  while p <= #pendingSwings do
    local w = pendingSwings[p]
    local d = now - w.t
    if d > SWING_WAIT then
      tremove(pendingSwings, p)
      diag.swingLost = diag.swingLost + 1
      -- none came later: the one next to its swing event was its result after all
      if w.seen then DelayVote(0) end
    else
      local pick, n = nil, 0
      for j = 1, itemCount do
        if SwingCandidate(items[j]) then
          n = n + 1
          pick = pick or items[j]
        end
      end
      if pick and (not grouped or DelayFits(d)) then
        if n == 1 and #pendingSwings == 1 then DelayVote(d) end
        tremove(pendingSwings, p)
        pick.swing, pick.late = SPELL_ATTACK, d
        diag.swingHits, diag.swingLate = diag.swingHits + 1, diag.swingLate + 1
      else
        p = p + 1
      end
    end
  end

  -- Reckoning stores an extra attack for a block or a crit you take (up to 4) and lets them
  -- go with your next swing: as many more weapon results to wait for, and seal strikes
  local extras, later = 0, 0
  if swings > 0 then
    diag.reckoning = HasReckoning()
    extras = diag.reckoning and math.min(4, extra.blows) or 0
    extra.blows = 0
    diag.extra = diag.extra + extras
    later = extras
    for i = 1, itemCount do
      local it = items[i]
      if later > 0 and not noInFrame and swingTest(it) then
        it.swing = SPELL_ATTACK
        later = later - 1
        if not it.hit then missed = missed + 1 end
      end
    end
    -- A swing seen to miss strikes with no seal
    SealHits(now, swings + extras - missed)
  end
  for _ = 1, waiting + later do pendingSwings[#pendingSwings + 1] = { t = now, seen = seen } end
  melee = melee - waiting

  ctx.melee, ctx.ranged, ctx.struck, ctx.castFrame, ctx.selfHeal = melee, ranged, struck, castHere, selfHeal
  ctx.swingFrame = swings > 0 or ranged > 0
  for i = 1, itemCount do
    if items[i].swing == SPELL_ATTACK then ctx.swingFrame = true end
  end
  -- Hits that came with their event first, so an area spell's other hits find it consumed
  for pass = 1, 2 do
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "G" and it.claimable and not it.claimed
        and (pass == 2 or it.swing or it.cast) then
      if it.heal then
        local found, id, isHoT = ExplainHeal(it, now)
        if found then
          it.claimed = true
          diag.claimed = diag.claimed + 1
          HealLine(it.amount, it.flag, id, isHoT)
        end
      elseif it.hit then
        local found, id, isDoT, source = ExplainDamage(it, now)
        if found then
          it.claimed = true
          diag.claimed = diag.claimed + 1
          DamageLine(it.amount, it.flag, it.school, id, isDoT, source)
        end
      end
    end
  end
  end
  -- The moment of a strike of the player's on their target (sources.lua: kills on maps
  -- that hide who killed)
  if swings > 0 then addon.ownStrikeAt = now end
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "G" and it.claimed and it.hit and not it.heal and it.isTarget then addon.ownStrikeAt = now end
  end
  vigil.Heals(now)
  GroupHeals(now)
  FlightCandidates(now)
  TargetMisses(now)
  PetMelee(now)
  TotemStrikes(now)
  FinalizeFlights(now)
  Trace(now)
end

-- Lines it takes before the combat log counts as reaching this addon
local LINES_NEEDED = 20

function Resolve()
  local n, now = bucketSize, bucketTime
  bucketSize = 0
  itemCount = 0

  local ok, missesLogged, noisy = FilterState(now)
  local melee, ranged, lines, kills = 0, 0, 0, 0
  local last

  -- 1. Group the UNIT_COMBAT copies of each hit
  for i = 1, n do
    local e = bucket[i]
    local kind = e.kind
    if kind == "U" then
      local g = last
      if not (g and g.kind == "G" and g.event == e.event and g.flag == e.flag and g.school == e.school
          and not Distinct(g, e)) then
        g = NewItem("G")
        g.event, g.flag, g.school, g.amount = e.event, e.flag, e.school, e.amount
      end
      g.nunits = g.nunits + 1
      g.units[g.nunits] = e.unit
      if g.canAttack == nil then g.canAttack = e.canAttack end
      last = g
    elseif kind == "C" then
      last = NewItem("C")
      last.kill, last.source, last.periodic = e.kill, e.source, e.periodic
      if e.kill then kills = kills + 1 else lines = lines + 1 end
    elseif kind == "S" then
      last = NewItem("S")
      last.ranged = e.swingType == SWING_RANGED
      if last.ranged then ranged = ranged + 1 else melee = melee + 1 end
    elseif kind == "K" then
      last = NewItem("K")
      last.cast = e.cast
    end
    e.amount = nil
  end

  diag.frames = diag.frames + 1
  ownMode = not (ok and clmSeen >= LINES_NEEDED and clmSeen * 2 >= diag.swings)
  if ownMode then
    if not ok then diag.filterOff = diag.filterOff + 1 end
    diag.own = diag.own + 1
    OwnActions(now, melee, ranged)
    for i = 1, itemCount do items[i].amount = nil end
    return
  end

  -- 2. What each group is, and learn the order from the frames that show it
  local groups, claimable, claimableAll, firstClass, sameClass = 0, 0, 0, nil, true
  local firstC, firstG, secondC, secondG
  local struck = false
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "G" then
      Classify(it, melee, missesLogged)
      if it.event ~= "HEAL" and HasUnit(it, "player") then struck = true end
      groups = groups + 1
      if it.claimable then claimableAll = claimableAll + 1 end
      if it.claimable and (it.hit or it.heal) then
        claimable = claimable + 1
        if not firstClass then firstClass = it.class elseif firstClass ~= it.class then sameClass = false end
        if not firstG then firstG = i elseif not secondG then secondG = i end
      end
    elseif it.kind == "C" and not it.kill then
      if not firstC then firstC = i elseif not secondC then secondC = i end
    end
  end

  -- Hits that cannot be the player's (damage they take, heals on enemies) do not spoil a
  -- frame for learning; a miss that could be theirs does, it may own the line.
  if kills == 0 and claimableAll == claimable and sameClass then
    if lines == 1 and claimable == 1 then
      diag.votes = diag.votes + 1
      Vote(firstClass, firstC < firstG and "c" or "u")
    elseif not noisy and lines == 2 and claimable == 2 then
      if firstC < firstG and firstG < secondC and secondC < secondG then
        Vote(firstClass, "c")
      elseif firstG < firstC and firstC < secondG and secondG < secondC then
        Vote(firstClass, "u")
      elseif secondC < firstG or secondG < firstC then
        Vote(firstClass, "b")
      end
    end
  end
  if lines > 0 then diag.withLines = diag.withLines + 1 end
  if claimable > 0 then diag.withHits = diag.withHits + 1 end
  if lines > 0 and claimable > 0 then diag.both = diag.both + 1 end

  -- 3. Pair each line with its hit
  if lines > 0 then
    local adjacent = true
    for i = 1, itemCount do
      local it = items[i]
      if it.kind == "G" and it.claimable then
        local order = OrderFor(it.class)
        if order ~= "C" and order ~= "U" then adjacent = false break end
      end
    end

    if adjacent then
      for i = 1, itemCount do
        local it = items[i]
        if it.kind == "C" and not it.kill then
          local prev, nxt = Neighbor(i, -1), Neighbor(i, 1)
          local usePrev = prev and not prev.claimed and prev.claimable and OrderFor(prev.class) == "U"
          local useNext = nxt and not nxt.claimed and nxt.claimable and OrderFor(nxt.class) == "C"
          if usePrev and not useNext then
            prev.claimed, prev.line = true, it
          elseif useNext and not usePrev then
            nxt.claimed, nxt.line = true, it
          end
        end
      end
    elseif not noisy then
      -- Order not known (or batched): show the frame only when every hit in it has a
      -- line of the player's, which makes them all the player's. The lines go to the
      -- hits in the order both came.
      local candidates = 0
      for i = 1, itemCount do
        local it = items[i]
        if it.kind == "G" and it.claimable then candidates = candidates + 1 end
      end
      if candidates > 0 and lines >= candidates then
        local li = 1
        for i = 1, itemCount do
          local it = items[i]
          if it.kind == "G" and it.claimable then
            it.claimed = true
            while li <= itemCount and not (items[li].kind == "C" and not items[li].kill) do li = li + 1 end
            if li <= itemCount then
              it.line = items[li]
              li = li + 1
            end
          end
        end
      end
    end
  end

  -- 4. Show the hits, in the order they happened
  ctx.melee, ctx.ranged, ctx.swingFrame, ctx.struck = melee, ranged, melee > 0, struck
  for i = 1, itemCount do
    local it = items[i]
    if it.kind == "G" and it.claimed then
      diag.claimed = diag.claimed + 1
      local line = it.line
      local source, periodic = line and line.source or "me", line and line.periodic
      if source == "pet" or source == "guardian" then
        MinionOut(it, source, periodic, now)
      elseif it.heal then
        local id, isHoT = PickHeal(it.school, now, periodic)
        HealLine(it.amount, it.flag, id, isHoT)
      elseif it.hit then
        local id, isDoT = PickDamage(it.school, now, ctx, periodic)
        DamageLine(it.amount, it.flag, it.school, id, isDoT)
      else
        MyMiss(it, periodic, now)
      end
    end
  end

  -- 5. Misses without a line of their own
  TargetMisses(now)

  for i = 1, itemCount do items[i].amount = nil end
end

-- =====================================================
-- Wiring
-- =====================================================
local driver = CreateFrame("Frame")
local unitFrames = {}

local function OnEvent(_, event, ...)
  if event == "UNIT_COMBAT" then
    OnUnitCombat(...)
  elseif event == "COMBAT_LOG_MESSAGE" then
    OnCombatLogMessage(...)
  elseif event == "PLAYER_SWING" then
    OnPlayerSwing(...)
  elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
    local unit, _, spellID = ...
    local now = GetTime()
    Flush(now)
    if issecretvalue(spellID) or type(spellID) ~= "number" then return end
    if unit == "pet" then
      petCast = petCast or {}
      petCast.id, petCast.t, petCast.used = spellID, now, false
      return
    end
    OnOwnCast(spellID, now)
    -- The cast in this frame's events, next to the hit it brings (instant spells)
    local cast = casts[#casts]
    if cast and cast.flight then ticker:Show() end
    if Active() and cast and cast.id == spellID and cast.t == now then
      local e = Entry(now)
      e.kind, e.cast, e.amount = "K", cast, nil
    end
    local d = SpellData(spellID)
    if d and band(d.flags, LINGER) ~= 0 and d.duration == 0 then
      C_Timer.After(0.5, ScanWeaponEnchants)
    end
  elseif event == "UNIT_SPELLCAST_CHANNEL_START" then
    local _, _, spellID = ...
    if not issecretvalue(spellID) and type(spellID) == "number" then
      channel = { id = spellID, d = SpellData(spellID), ends = math.huge }
    end
  elseif event == "UNIT_SPELLCAST_CHANNEL_STOP" then
    if channel then channel.ends = GetTime() + 0.5 end
  elseif event == "UNIT_INVENTORY_CHANGED" then
    ScanWeaponEnchants()
  elseif event == "PLAYER_TARGET_CHANGED" then
    targetSerial = targetSerial + 1
  elseif event == "PLAYER_ENTERING_WORLD" then
    local cal = Calibration()
    if cal then cal.diag = diag end
    wipe(casts)
    wipe(applications)
    wipe(lingers)
    wipe(seals.stored)
    channel, petCast, lastTotem, seals.up = nil, nil, nil, nil
    wipe(inFlight)
    wipe(pendingSwings)
    petMelee.next, petMelee.last = nil, nil
    wipe(petMelee.seen)
    ScanWeaponEnchants()
    ScanLingers(GetTime())
    ScanPassives()
    C_Timer.After(3, function() ScanPassives() end)
    if cal then
      local ok, _, class = pcall(UnitClass, "player")
      local ring = type(cal.trace) == "table" and cal.trace or {}
      cal.trace = ring
      ring[#ring + 1] = sformat("== %.3f %s", GetTime(), ok and type(class) == "string" and class or "?")
    end
  elseif event == "SPELLS_CHANGED" then
    ScanPassives(true)
  elseif event == "PLAYER_REGEN_DISABLED" then
    ScanPassives()
  end
end

driver:SetScript("OnEvent", OnEvent)

for i = 1, #TOKENS, 2 do
  local f = CreateFrame("Frame")
  f.unit1, f.unit2 = TOKENS[i], TOKENS[i + 1]
  f:SetScript("OnEvent", OnEvent)
  unitFrames[#unitFrames + 1] = f
end

local function IsEventValid(event)
  if C_EventUtils and C_EventUtils.IsEventValid then return C_EventUtils.IsEventValid(event) end
  return true
end

local function Register()
  driver:UnregisterAllEvents()
  if IsEventValid("COMBAT_LOG_MESSAGE") then driver:RegisterEvent("COMBAT_LOG_MESSAGE") end
  if IsEventValid("PLAYER_SWING") then driver:RegisterEvent("PLAYER_SWING") end
  driver:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player", "pet")
  driver:RegisterUnitEvent("UNIT_SPELLCAST_CHANNEL_START", "player")
  driver:RegisterUnitEvent("UNIT_SPELLCAST_CHANNEL_STOP", "player")
  driver:RegisterUnitEvent("UNIT_INVENTORY_CHANGED", "player")
  driver:RegisterEvent("PLAYER_ENTERING_WORLD")
  driver:RegisterEvent("SPELLS_CHANGED")
  driver:RegisterEvent("PLAYER_REGEN_DISABLED")
  driver:RegisterEvent("PLAYER_TARGET_CHANGED")
  for _, f in ipairs(unitFrames) do
    f:UnregisterAllEvents()
    if f.unit2 then
      pcall(f.RegisterUnitEvent, f, "UNIT_COMBAT", f.unit1, f.unit2)
    else
      pcall(f.RegisterUnitEvent, f, "UNIT_COMBAT", f.unit1)
    end
  end
  ScanWeaponEnchants()
end

local function Unregister()
  driver:UnregisterAllEvents()
  for _, f in ipairs(unitFrames) do f:UnregisterAllEvents() end
  bucketSize = 0
end

-- Follow the combat text switch (x:UpdateCombatTextEvents in combattext.lua)
do
  local update = x.UpdateCombatTextEvents
  function x:UpdateCombatTextEvents(enable)
    update(self, enable)
    if enable then Register() else Unregister() end
  end
end

-- /xctout: what the matcher knows; /xctout reset forgets the learnt order. Only with
-- the merger's debug option ("Show Spell IDs") on.
SLASH_XCTOUTGOING1 = "/xctout"
SlashCmdList.XCTOUTGOING = function(msg)
  local prefix = "|cff11a34axCT+|r outgoing:"
  if not x.db.profile.spells.enableMergerDebug then
    print(prefix, "turn on Show Spell IDs (Spell Merger) to use this")
    return
  end
  local cmd = type(msg) == "string" and msg:lower() or ""
  if cmd:match("reset") then
    local cal = Calibration()
    if cal then
      for _, class in ipairs(CLASSES) do cal[class] = { c = 0, u = 0, b = 0 } end
      cal.SWINGPOS, cal.CASTPOS = nil, nil
    end
    print(prefix, "learnt order cleared")
    return
  end
  local f = CurrentFilter(GetTime())
  print(prefix, "combat log filter", f.ok and "|cff00ff00ok|r" or "|cffff0000your actions cannot be picked out|r",
    f.misses and "(misses)" or "", f.others and "(others told apart by colour)" or "",
    f.pet and "(pet by colour)" or (f.petMixed and "(pet has your colour)" or ""),
    f.noisy and "(extra events)" or "")
  local cal = Calibration()
  for _, class in ipairs(CLASSES) do
    local v = cal and cal[class]
    if v then
      print(prefix, class, "line first", v.c, "hit first", v.u, "batched", v.b, "->", OrderFor(class) or "learning")
    end
  end
  for _, key in ipairs({ "SWINGPOS", "CASTPOS" }) do
    local v = cal and cal[key]
    if type(v) == "table" then
      print(prefix, key, "hit after", v.a, "hit before", v.b, "->", PosOf(key) or "learning")
    end
  end
  print(prefix, "lines received", clmSeen, "shown", stats.lines, "heals", stats.heals, "misses", stats.misses,
    "pet/totem", stats.minions, "pet swings", diag.petSwings)
  local units, sources = {}, {}
  for k, v in pairs(diag.units) do units[#units + 1] = k .. "=" .. v end
  for k, v in pairs(diag.sources) do sources[#sources + 1] = k .. "=" .. v end
  print(prefix, "hit events:", table.concat(units, " "), "secret:", diag.secretPayload, "swings:", diag.swings)
  print(prefix, "lines:", diag.lines, table.concat(sources, " "), "colours:", table.concat(diag.colors, " "))
  print(prefix, "frames:", diag.frames, "with lines", diag.withLines, "with hits", diag.withHits, "both", diag.both,
    "claimed", diag.claimed, "own-action frames", diag.own, "others ignored", diag.others, "votes", diag.votes)
  print(prefix, "swings with their hit", diag.swingHits, "of them later", diag.swingLate, "without", diag.swingLost,
    "extra attacks", diag.extra,
    "(Reckoning " .. (diag.reckoning and "known" or "not known") .. ")", "seal strikes after the swing", diag.sealLate)
  print(prefix, "stored seal copies struck", diag.echoStrikes,
    "(Unsealed Wrath " .. (diag.echo and "known" or "not known") .. ")", "proc misses next to a swing", diag.procMisses)
end
