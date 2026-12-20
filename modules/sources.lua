--[[ xCT+ TBC Anniversary Classic
     Author: paradosi-Dreamscythe
     MIT License

     Event sources for clients without an addon-readable combat log
     (WoW: Forever, the mainline 12.x engine on vanilla data).

     Loaded on every client, active only when compat.lua set
     addon.useEventSources. It never replaces modules/combattext.lua: it
     builds the same `args` tables the combat log parser used to build and
     hands them to the handlers in x.CombatEventHandlers, and it swaps the
     few x.combat_events entries whose COMBAT_TEXT_UPDATE payload is a
     secret value on this engine.

     Sources, and what they feed:
       UNIT_COMBAT("player")          incoming damage, misses, heals, power
                                      (flags are plain; the amount is secret
                                      on the release client, engine-formatted)
       COMBAT_TEXT_UPDATE             in-combat buff/debuff and proc lines with
                                      the icon of their (secret) name; the
                                      healer, heals over time and the power of
                                      the same moment's heals and energizes
       UNIT_AURA("player")            out-of-combat buff/debuff lines with
                                      names, icons and the name filters
       LowHealthFrame / CombatText    the low health (35% and 20%) and low
                                      mana (20%) edges, as plain signals
       PARTY_KILL                     killing blows; where the GUIDs are secret,
                                      a strike of the player's on their target
                                      that died in that moment (outgoing.lua)
       UNIT_SPELLCAST_INTERRUPTED     interrupts of any hostile unit, in the
                                      frame of the player's or pet's interrupt
       UNIT_ABSORB_AMOUNT_CHANGED     the player's shields, on the unit whose
                                      absorbs change right after one
       SKILL_LINES_CHANGED            skill ups while chat is locked down
       CHAT_MSG_COMBAT_*              reputation and honor, parsed from chat

     Rules that keep this file free of secret-value errors:
       1. A value from UNIT_COMBAT, a chat event, the player's own casts or an
          out-of-combat UNIT_AURA payload is plain and may go anywhere.
       2. A value from C_CombatText.GetCurrentEventInfo or a target's cast is
          secret: string.format it and pass it to x:AddMessage, nothing else.
       3. Anything keyed on a GUID or a name is guarded with issecretvalue.
       4. UNIT_AURA payloads are read only while ShouldAurasBeSecret() is
          false; the instance-id map is rebuilt whenever that changes.
]]

local _, addon = ...
if not addon.useEventSources then return end

local x = addon.engine
local issecretvalue, issecrettable = addon.issecretvalue, addon.issecrettable

local sformat, tostring, tonumber, type, ipairs, wipe, setmetatable, GetTime =
  string.format, tostring, tonumber, type, ipairs, wipe, setmetatable, GetTime
local band, abs = bit.band, math.abs

local format_gain = "+%s"
local format_fade = "-%s"

-- Settings accessors. Same profile keys as the "Fast Boolean Lookups" block in
-- modules/combattext.lua; duplicated here rather than exported so that block stays
-- the single place to audit for dead settings.
local function ShowBuffs() return x.db.profile.frames.general.showBuffs end
local function ShowDebuffs() return x.db.profile.frames.general.showDebuffs end
local function ShowInterrupts() return x.db.profile.frames.general.showInterrupts end
local function ShowPartyKill() return x.db.profile.frames.general.showPartyKills end
local function ShowLowResources() return x.db.profile.frames.general.showLowManaHealth end
local function ShowReactives() return x.db.profile.frames.procs.enabledFrame end
local function ShowPetDamage() return x.db.profile.frames.outgoing.enablePetDmg end
local function ShowHonor() return x.db.profile.frames.damage.showHonorGains end
local function ShowFaction() return x.db.profile.frames.general.showRepChanges end
local function ShowSkillUps() return x.db.profile.frames.general.showSkillUps end
local function ShowOutAbsorbs() return x.db.profile.frames.outgoing.enableOutAbsorbs end
local function ShowDispells() return x.db.profile.frames.general.showDispells end

local function Active() return x.db ~= nil and x.eventSourcesEnabled end

local function AurasReadable()
  return not (C_Secrets and C_Secrets.ShouldAurasBeSecret and C_Secrets.ShouldAurasBeSecret())
end

-- =====================================================
-- The args table the handlers expect
-- =====================================================
-- The combat log parser gave every event a table with source/destination fields and
-- a few flag-derived methods. Here most of those fields are unknown, so the methods
-- answer from explicit fields with conservative defaults: incoming damage from an
-- NPC controller, incoming healing from a player, nothing from a pet or vehicle.
local argsMT = { __index = {
  GetSourceController = function(a) return a.sourceController or "NPC" end,
  GetDestinationController = function(a) return a.destinationController or "PLAYER" end,
  IsSourceMyPet = function(a) return a.sourceIsMyPet or false end,
  IsDestinationMyPet = function() return false end,
  IsSourceMyVehicle = function() return false end,
  IsDestinationMyVehicle = function() return false end,
} }
local args = setmetatable({}, argsMT)
local function NewArgs()
  wipe(args)
  return args
end

-- =====================================================
-- Own casts (interrupts, shields)
-- =====================================================
-- What a spell of the player's or their pet's does, from the flags forever_spells.lua has
-- for it (outgoing.lua reads the same table): an interrupt, or a shield xCT+ shows.
local INTERRUPT, DISPEL, ABSORB = 8192, 16384, 32768
local spellFlags = {}

local function SpellFlags(id)
  if type(id) ~= "number" or issecretvalue(id) then return 0 end
  local f = spellFlags[id]
  if f == nil then
    local data = addon.foreverSpellData
    f = type(data) == "string" and tonumber(data:match("|" .. id .. ":%d+:(%d+):")) or 0
    spellFlags[id] = f
  end
  return f
end

-- When the player last cast anything, an interrupt (theirs or their pet's), and a shield
local own = { cast = 0, interrupt = 0, shield = nil, dispel = nil }

local InterruptAfter, DispelCast, DispelText -- below, with the interrupts and dispels

local OnOtherCast -- below, with the incoming hits

local function OnOwnCastSucceeded(unit, castGUID, spellID)
  if unit ~= "player" and unit ~= "pet" then
    OnOtherCast(unit, castGUID, spellID)
    return
  end
  local now = GetTime()
  if unit == "player" then own.cast = now end
  local f = SpellFlags(spellID)
  if band(f, INTERRUPT) ~= 0 then
    own.interrupt = now
    InterruptAfter(now)
  end
  if unit == "player" and band(f, ABSORB) ~= 0 then own.shield = { t = now, id = spellID } end
  if unit == "player" and band(f, DISPEL) ~= 0 then DispelCast(now, spellID) end
end

-- =====================================================
-- UNIT_COMBAT: incoming damage, misses, heals, power
-- =====================================================
-- Vocabulary from Blizzard's CombatFeedback_OnCombatEvent:
-- WOUND with amount > 0 is a hit (flags "", CRITICAL, CRUSHING, GLANCING, BLOCK_REDUCED);
-- WOUND with amount 0 is a full absorb/block/resist by flag, else a miss; the named
-- avoidance events carry no amount.
local WOUND_FULL = { ABSORB = "ABSORB", BLOCK = "BLOCK", RESIST = "RESIST" }
local MISS_EVENTS = {
  MISS = true, DODGE = true, PARRY = true, EVADE = true, IMMUNE = true,
  DEFLECT = true, ABSORB = true, REFLECT = true, BLOCK = true, RESIST = true,
}

local function IncomingMiss(missType)
  local a = NewArgs()
  a.missType = missType
  a.suffix = "_MISSED"
  x.CombatEventHandlers.IncomingMiss(a)
end

-- The amount is secret on the release client: the patch notes for 70707 announced it
-- and the 70755 API docs mark it `SecretValue` (UnitDocumentation.lua, UNIT_COMBAT).
-- These lines take it as given: the flag
-- decides hit or miss, the engine formats the number, and everything that has to read
-- it (the minimum-amount filters, the heal merger, overheal and absorb adjustments) is
-- skipped. There is no spell id here, so the spell filters have nothing to match either.
local WOUND_CRIT = { CRITICAL = true, CRUSHING = true }
-- The flags a WOUND with an amount > 0 carried in the probe logs; any other flag came
-- with amount 0 (full ABSORB/BLOCK/RESIST, else a miss).
local WOUND_HIT = { [""] = true, CRITICAL = true, CRUSHING = true, GLANCING = true, BLOCK_REDUCED = true }

-- =====================================================
-- The spell of an incoming hit
-- =====================================================
-- UNIT_COMBAT names no spell. A hostile unit's cast at the player (its target is the
-- player, or that cannot be told) a moment before a spell hit on them is that hit's, when
-- it is the only such cast in that time; nothing is guessed when two could be. Spell id
-- and caster name may be secret: the line formats them, nothing reads them.
local enemyCasts = {} -- { t, id, caster, unit, used }
local CAST_WINDOW = 2.0

local function Has(v) return issecretvalue(v) or v ~= nil end

function OnOtherCast(unit, _, spellID)
  if not Active() or issecretvalue(unit) or type(unit) ~= "string" then return end
  local ok, hostile = pcall(UnitCanAttack, "player", unit)
  if not ok or issecretvalue(hostile) or not hostile then return end
  local okT, atMe = pcall(UnitIsUnit, unit .. "target", "player")
  if okT and not issecretvalue(atMe) and atMe == false then return end
  if not issecretvalue(spellID) and type(spellID) == "number" and C_Spell.IsSpellHarmful then
    local okH, harmful = pcall(C_Spell.IsSpellHarmful, spellID)
    if okH and not issecretvalue(harmful) and harmful == false then return end
  end
  local now = GetTime()
  for i = #enemyCasts, 1, -1 do
    local c = enemyCasts[i]
    if now - c.t > CAST_WINDOW then
      table.remove(enemyCasts, i)
    elseif c.t == now then
      -- the same cast seen through another token of its unit
      local okS, same = pcall(UnitIsUnit, c.unit, unit)
      if okS and not issecretvalue(same) and same then return end
    end
  end
  enemyCasts[#enemyCasts + 1] = { t = now, id = spellID, caster = UnitName(unit), unit = unit }
end

local function CastOfHit()
  local now, found = GetTime(), nil
  for i = 1, #enemyCasts do
    local c = enemyCasts[i]
    if not c.used and now - c.t <= CAST_WINDOW then
      if found then return nil end
      found = c
    end
  end
  if found then found.used = true end
  return found
end

-- Caster and spell as the frame's name settings for an NPC's hit want them (no truth
-- tests on the possibly secret strings)
local function HitNames(names, cast)
  local t = names and names.NPC
  if not t or not cast or (t.nameType or 0) == 0 then return "" end
  local ok, spell = pcall(C_Spell.GetSpellName, cast.id)
  local hasCaster, hasSpell = Has(cast.caster), ok and Has(spell)
  local c, sp
  if hasCaster then
    c = sformat("|c%s%s|r", t.enableCustomNameColor and x.hexNameColor(t.customNameColor) or "ffFFFFFF", cast.caster)
  end
  if hasSpell then sp = sformat("|cffFFFFFF%s|r", spell) end
  local text
  if t.nameType == 1 then
    text = hasCaster and c
  elseif t.nameType == 2 then
    text = hasSpell and sp
  elseif hasCaster and hasSpell then
    if t.nameType == 3 then text = sformat("%s - %s", c, sp) else text = sformat("%s - %s", sp, c) end
  elseif hasSpell then
    text = sp
  elseif hasCaster then
    text = c
  end
  if not (hasCaster or hasSpell) or (t.nameType == 1 and not hasCaster) or (t.nameType == 2 and not hasSpell) then
    return ""
  end
  return sformat("%s%s%s", names.namePrefix or "", text, names.namePostfix or "")
end

local function SecretWound(flag, amount, school)
  local settings = x.db.profile.frames.damage
  local critical = WOUND_CRIT[flag]
  local message
  if critical then
    x.PlaySoundAlert("incomingCrit")
    message = sformat("%s-%s%s", settings.critPrefix, x:AbbreviateSecret(amount, "damage"), settings.critPostfix)
  else
    message = sformat("-%s", x:AbbreviateSecret(amount, "damage"))
  end
  if flag == "BLOCK_REDUCED" and settings.showDamageReduction then
    message = sformat("%s |c%s(%s)|r", message,
      x.hexNameColor(x.LookupColorByName("missTypeBlockPartial")), BLOCK)
  end
  local colorOverride
  if school == 1 then
    colorOverride = critical and "damageTakenCritical" or "damageTaken"
  else
    colorOverride = critical and "spellDamageTakenCritical" or "spellDamageTaken"
  end
  -- A physical hit is a swing nearly always: its icon, as on TBC. A spell hit takes the
  -- enemy cast it most likely came from.
  local icon
  if school == 1 then
    icon = settings.iconsEnabledAutoAttack and 6603 or nil
  else
    local cast = CastOfHit()
    if cast then
      icon = cast.id
      message = sformat("%s%s", message, HitNames(settings.names, cast))
    end
  end
  message = x:GetSpellTextureFormatted(icon, message,
    settings.iconsEnabled and settings.iconsSize or -1,
    settings.spacerIconsEnabled, settings.fontJustify)
  x:AddMessage("damage", message, x.GetSpellSchoolColor(school, colorOverride))
end

-- The healer's name as the frame's name settings for a player's heal want it. The name may
-- be secret: it is formatted, never read.
local function HealerName(name, names)
  local t = names and names.PLAYER
  if name == nil or not t or t.nameType == 0 or t.nameType == 2 then return "" end
  if not issecretvalue(name) then
    if name == "" then return "" end
    if t.removeRealmName then name = name:match("^([^%-]+)") or name end
  end
  local color = (t.enableNameColor and t.enableCustomNameColor) and x.hexNameColor(t.customNameColor) or "ffFFFFFF"
  return sformat("%s|c%s%s|r%s", names.namePrefix or "", color, name, names.namePostfix or "")
end

local function SecretHeal(flag, amount, healer, periodic)
  local settings = x.db.profile.frames.healing
  local message = sformat(format_gain, x:AbbreviateSecret(amount, "healing"))
  if healer ~= nil then message = sformat("%s%s", message, HealerName(healer, settings.names)) end
  message = x:GetSpellTextureFormatted(nil, message,
    settings.iconsEnabled and settings.iconsSize or -1,
    settings.spacerIconsEnabled, settings.fontJustify)
  local color = periodic and "healingTakenPeriodic" or (flag == "CRITICAL" and "healingTakenCritical") or "healingTaken"
  x:AddMessage("healing", message, color)
end

local function SecretEnergize(amount, token, periodic)
  local settings = x.db.profile.frames.power
  if not settings.showEnergyGains then return end
  if periodic and not settings.showPeriodicEnergyGains then return end
  local powerType = UnitPowerType(x.player.unit)
  if issecretvalue(powerType) or powerType == nil then return end
  -- The combat text names the power; UNIT_COMBAT leaves the primary one as the guess
  local energyType = (type(token) == "string" and not issecretvalue(token) and token ~= "") and token
    or x.POWER_LOOKUP[powerType]
  -- Same default as IsResourceDisabled in combattext.lua: a resource without a setting
  -- stays hidden.
  if not energyType or settings["disableResource_" .. energyType] ~= false then return end
  local color = x.LookupColorByName("color_" .. energyType) or { 1, 1, 1 }
  x:AddMessage("power", sformat("+%s %s", x:AbbreviateSecret(amount, "power"),
    settings.showEnergyType and _G[energyType] or ""), color)
end

-- =====================================================
-- A frame's heals and energizes
-- =====================================================
-- Blizzard's combat text (COMBAT_TEXT_UPDATE) names the healer, tells a heal over time
-- apart and names the power an energize filled; UNIT_COMBAT has the amount alone. Both
-- come in the same moment, so the heals and energizes of a moment wait for it to pass:
-- where the combat text came, its lines are the moment's, the rest UNIT_COMBAT's.
local moment = { t = -1, heals = {}, texts = {}, gains = {}, powers = {}, shields = {} }
-- A shield xCT+ shows (Power Word: Shield, Ice Barrier) that went on the player: { t, id }
local shieldOnMe
local flusher = CreateFrame("Frame")
flusher:Hide()

local function FlushMoment()
  local heals, texts, gains, powers = moment.heals, moment.texts, moment.gains, moment.powers
  for i = 1, #texts do
    local h = texts[i]
    SecretHeal(h.crit and "CRITICAL" or "", h.amount, h.healer, h.periodic)
  end
  for i = #texts + 1, #heals do SecretHeal(heals[i].flag, heals[i].amount) end
  for i = 1, #powers do SecretEnergize(powers[i].amount, powers[i].token, powers[i].periodic) end
  for i = #powers + 1, #gains do SecretEnergize(gains[i].amount) end
  -- An absorb added to the player is a shield line only for a shield xCT+ shows, known to
  -- have gone on them in that moment (other absorbs, such as Seal of Fury's, are left out)
  local mark = shieldOnMe
  if mark and abs(mark.t - moment.t) <= 0.3 then
    local settings = x.db.profile.frames.healing
    for _, sh in ipairs(moment.shields) do
      local message = sformat(format_gain, x:AbbreviateSecret(sh.amount, "healing"))
      message = x:GetSpellTextureFormatted(mark.id, message, settings.iconsEnabled and settings.iconsSize or -1,
        settings.spacerIconsEnabled, settings.fontJustify)
      if Has(sh.caster) then message = sformat("%s%s", message, HealerName(sh.caster, settings.names)) end
      x:AddMessage("healing", message, "shieldTaken")
    end
    shieldOnMe = nil
  end
  wipe(moment.shields)
  wipe(heals)
  wipe(texts)
  wipe(gains)
  wipe(powers)
  moment.t = -1
end

local function Queue(list, entry)
  local now = GetTime()
  if moment.t >= 0 and now - moment.t > 0.05 then FlushMoment() end
  if moment.t < 0 then moment.t = now end
  list[#list + 1] = entry
  flusher:Show()
end

flusher:SetScript("OnUpdate", function(self)
  if moment.t < 0 then
    self:Hide()
  elseif GetTime() - moment.t > 0.05 then
    FlushMoment()
    self:Hide()
  end
end)

local function TextHeal(crit, periodic)
  return function(healer, amount)
    if not Active() or amount == nil then return end
    Queue(moment.texts, { healer = healer, amount = amount, crit = crit, periodic = periodic })
  end
end

local function TextEnergize(periodic)
  return function(amount, token)
    if not Active() or amount == nil then return end
    Queue(moment.powers, { amount = amount, token = token, periodic = periodic })
  end
end

x.combat_events.HEAL = TextHeal(false, false)
x.combat_events.HEAL_CRIT = TextHeal(true, false)
x.combat_events.PERIODIC_HEAL = TextHeal(false, true)
x.combat_events.PERIODIC_HEAL_CRIT = TextHeal(true, true)
x.combat_events.HEAL_ABSORB = TextHeal(false, false)
x.combat_events.HEAL_CRIT_ABSORB = TextHeal(true, false)
x.combat_events.PERIODIC_HEAL_ABSORB = TextHeal(false, true)
x.combat_events.ABSORB_ADDED = function(caster, amount)
  if not Active() or amount == nil then return end
  Queue(moment.shields, { caster = caster, amount = amount })
end
x.combat_events.ENERGIZE = TextEnergize(false)
x.combat_events.PERIODIC_ENERGIZE = TextEnergize(true)

local function OnUnitCombat(unit, event, flag, amount, school)
  if not Active() then return end
  -- Event, flag and school are plain on every build so far; the guard turns a future
  -- change into a silent drop instead of an error in the middle of a fight.
  if issecretvalue(event) or issecretvalue(flag) or issecretvalue(school) then return end
  school = tonumber(school) or 1

  if issecretvalue(amount) then
    if event == "WOUND" then
      -- Hit or miss by flag alone
      if WOUND_HIT[flag] then
        SecretWound(flag, amount, school)
      else
        IncomingMiss(WOUND_FULL[flag] or "MISS")
      end
    elseif event == "HEAL" then
      Queue(moment.heals, { flag = flag, amount = amount })
    elseif event == "ENERGIZE" then
      Queue(moment.gains, { amount = amount })
    elseif MISS_EVENTS[event] then
      IncomingMiss(event)
    end
    return
  end

  amount = tonumber(amount) or 0

  if event == "WOUND" then
    if amount > 0 then
      local a = NewArgs()
      a.amount = amount
      a.critical = (flag == "CRITICAL" or flag == "CRUSHING") or nil
      a.spellSchool = school
      a.school = school
      -- No spell attribution here: physical hits are treated as swings for the
      -- auto-attack icon toggle, everything else as a spell.
      a.prefix = school == 1 and "SWING" or "SPELL"
      a.suffix = "_DAMAGE"
      if flag == "BLOCK_REDUCED" then a.reducedBy = "blocked" end
      x.CombatEventHandlers.DamageIncoming(a)
    else
      IncomingMiss(WOUND_FULL[flag] or "MISS")
    end
  elseif event == "HEAL" then
    if amount <= 0 then return end
    local a = NewArgs()
    a.amount = amount
    a.critical = flag == "CRITICAL" or nil
    a.overhealing = 0
    a.absorbed = 0
    a.prefix = "SPELL"
    a.suffix = "_HEAL"
    -- No healer and no spell: the event carries neither. Attributing the heal to the
    -- player's own cast by timing (a SUCCEEDED within 0.3 s, a self-targeted SENT within
    -- 5 s) was dropped on 2026-10-02: it put a Frost Shock icon on a heal that landed just after one and
    -- claimed other healers' heals as the player's own.
    -- The line is the amount alone; "show only my heals" has nothing to test here.
    a.sourceController = "PLAYER"
    x.CombatEventHandlers.HealingIncoming(a)
  elseif event == "ENERGIZE" then
    if amount <= 0 then return end
    -- The event carries no power type; the player's primary power is the only guess.
    local powerType = UnitPowerType(x.player.unit)
    if issecretvalue(powerType) or powerType == nil then return end
    local a = NewArgs()
    a.amount = amount
    a.powerType = powerType
    a.prefix = "SPELL"
    a.suffix = "_ENERGIZE"
    x.CombatEventHandlers.SpellEnergize(a)
  elseif MISS_EVENTS[event] then
    IncomingMiss(event)
  end
end

-- =====================================================
-- COMBAT_TEXT_UPDATE: the secret-payload subtypes
-- =====================================================
-- The subtype is plain, the payload is a secret string on this engine. These
-- replacements print the name as-is with the frame's icon spacer and skip everything
-- that would have to read it (spellCache, name filters, stack counts).
-- The icon of a spell by its (secret) name, as a texture the message frame takes
local function SpellIcon(spellName)
  local ok, icon = pcall(C_Spell.GetSpellTexture, spellName)
  if ok and (issecretvalue(icon) or icon) then return icon end
  return nil
end

-- A line with the icon of a spell known by its name, laid out as GetSpellTextureFormatted
-- lays out one known by its id
local function WithIcon(message, spellName, settings)
  local size = settings.iconsEnabled and settings.iconsSize or -1
  local icon
  if size > 0 then icon = SpellIcon(spellName) end
  if Has(icon) then
    if settings.fontJustify == "LEFT" then
      return sformat("|T%s:%d:%d:0:0:64:64:5:59:5:59|t %s", icon, size, size, message)
    end
    return sformat("%s |T%s:%d:%d:0:0:64:64:5:59:5:59|t", message, icon, size, size)
  end
  return x:GetSpellTextureFormatted(nil, message, size, settings.spacerIconsEnabled, settings.fontJustify)
end

local function SecretAuraLine(spellName, isBuff, isGaining)
  if not Active() or (not issecretvalue(spellName) and spellName == nil) then return end
  -- Out of combat the UNIT_AURA path prints the same line with a name, an icon and
  -- the filters; this one is for the time the aura payload is secret.
  if AurasReadable() then return end
  if isBuff then
    if not ShowBuffs() then return end
  else
    if not ShowDebuffs() then return end
  end
  local message = sformat(isGaining and format_gain or format_fade, spellName)
  message = WithIcon(message, spellName, x.db.profile.frames.general)
  local color
  if isGaining then
    color = isBuff and "buffsGained" or "debuffsGained"
  else
    color = isBuff and "buffsFaded" or "debuffsFaded"
  end
  x:AddMessage("general", message, color)
end

local function SecretProcLine(spellName, colorName)
  if not Active() or (not issecretvalue(spellName) and spellName == nil) or not ShowReactives() then return end
  x:AddMessage("procs", WithIcon(spellName, spellName, x.db.profile.frames.procs), colorName)
end

x.combat_events.SPELL_AURA_START = function(spellName) SecretAuraLine(spellName, true, true) end
x.combat_events.SPELL_AURA_END = function(spellName)
  SecretAuraLine(spellName, true, false)
  DispelText(spellName, false)
end
x.combat_events.SPELL_AURA_START_HARMFUL = function(spellName) SecretAuraLine(spellName, false, true) end
x.combat_events.SPELL_AURA_END_HARMFUL = function(spellName)
  SecretAuraLine(spellName, false, false)
  DispelText(spellName, true)
end
x.combat_events.SPELL_ACTIVE = function(spellName) SecretProcLine(spellName, "spellProc") end
x.combat_events.SPELL_CAST = function(spellName) SecretProcLine(spellName, "spellReactive") end
-- Reputation and honor come from the chat messages below, with plain numbers.
x.combat_events.FACTION = addon.noop
x.combat_events.HONOR_GAINED = addon.noop

-- =====================================================
-- UNIT_AURA: out-of-combat buff and debuff lines
-- =====================================================
-- The payload is a plain table while auras are not secret (out of combat), so the
-- original AuraIncoming handler runs unchanged, filters and icons included. A removal
-- only carries the aura instance id, hence the id -> name map, refilled from a scan
-- whenever auras become readable again (an aura gained in combat would otherwise fade
-- nameless).
local auraNames = {}

local function RememberAura(data)
  if data and data.auraInstanceID and not issecrettable(data) then
    auraNames[data.auraInstanceID] = { name = data.name, spellId = data.spellId, isHarmful = data.isHarmful }
  end
end

local function RescanAuras()
  wipe(auraNames)
  if not C_UnitAuras or not AurasReadable() then return end
  for _, filter in ipairs({ "HELPFUL", "HARMFUL" }) do
    for i = 1, 255 do
      local data = C_UnitAuras.GetAuraDataByIndex("player", i, filter)
      if not data then break end
      RememberAura(data)
    end
  end
end

local function AuraLine(name, spellId, isHarmful, suffix)
  if issecretvalue(name) or name == nil then return end
  local a = NewArgs()
  a.spellName = name
  a.spellId = spellId
  a.auraType = isHarmful and "DEBUFF" or "BUFF"
  a.suffix = suffix
  x.CombatEventHandlers.AuraIncoming(a)
end

-- =====================================================
-- Dispels
-- =====================================================
-- In the moment of the player's dispel the aura leaves its unit. Its name comes from the
-- auras of the player and their target read before (where auras are readable), else
-- from the combat text when it was on the player; failing both the line names the spell
-- that dispelled.
local DISPELLED = ACTION_SPELL_DISPEL or "Dispel"
if utf8 and utf8.upper and utf8.sub then
  DISPELLED = utf8.upper(utf8.sub(DISPELLED, 1, 1)) .. utf8.sub(DISPELLED, 2)
end
local targetAuras, removals = {}, {}

local function DispelLine(name, spellId, buff)
  if not Active() or not ShowDispells() then return end
  local settings = x.db.profile.frames.general
  local message = sformat("%s: %s", DISPELLED, name)
  if Has(spellId) then
    message = x:GetSpellTextureFormatted(spellId, message, settings.iconsEnabled and settings.iconsSize or -1,
      settings.spacerIconsEnabled, settings.fontJustify)
  else
    message = WithIcon(message, name, settings)
  end
  x:AddMessage("general", message, buff and "dispellBuffs" or "dispellDebuffs")
end

-- An aura that left the player or their target: the player's dispel in that moment took it
local function AuraGone(known)
  local now = GetTime()
  local d = own.dispel
  if d and now - d.t <= 0.4 then
    d.named = true
    DispelLine(known.name, known.spellId, not known.isHarmful)
    return
  end
  removals[#removals + 1] = { t = now, known = known }
  if #removals > 8 then table.remove(removals, 1) end
end

function DispelCast(now, spellID)
  local d = { t = now, id = spellID }
  own.dispel = d
  for i = 1, #removals do
    local r = removals[i]
    if now - r.t <= 0.4 then
      d.named = true
      DispelLine(r.known.name, r.known.spellId, not r.known.isHarmful)
    end
  end
  wipe(removals)
  C_Timer.After(0.4, function()
    if d.named then return end
    local ok, hostile = pcall(UnitCanAttack, "player", "target")
    local name = C_Spell.GetSpellName(spellID)
    if not Has(name) then name = UNKNOWN end
    DispelLine(name, spellID, ok and not issecretvalue(hostile) and hostile == true)
  end)
end

-- A debuff or buff of the player's that faded in combat: the combat text names it
function DispelText(spellName, isHarmful)
  local d = own.dispel
  if not d or GetTime() - d.t > 0.4 or AurasReadable() then return end
  d.named = true
  DispelLine(spellName, nil, not isHarmful)
end

local function RescanTarget()
  wipe(targetAuras)
  if not C_UnitAuras or not AurasReadable() then return end
  for _, filter in ipairs({ "HELPFUL", "HARMFUL" }) do
    for i = 1, 255 do
      local ok, data = pcall(C_UnitAuras.GetAuraDataByIndex, "target", i, filter)
      if not ok or type(data) ~= "table" or issecrettable(data) then break end
      if data.auraInstanceID then
        targetAuras[data.auraInstanceID] = { name = data.name, spellId = data.spellId, isHarmful = data.isHarmful }
      end
    end
  end
end

local function OnTargetAura(info)
  if info == nil or issecrettable(info) or not AurasReadable() then return end
  if info.isFullUpdate then
    RescanTarget()
    return
  end
  if info.addedAuras then
    for _, data in ipairs(info.addedAuras) do
      if data.auraInstanceID and not issecrettable(data) then
        targetAuras[data.auraInstanceID] = { name = data.name, spellId = data.spellId, isHarmful = data.isHarmful }
      end
    end
  end
  if info.removedAuraInstanceIDs then
    for _, id in ipairs(info.removedAuraInstanceIDs) do
      local known = targetAuras[id]
      if known then
        targetAuras[id] = nil
        AuraGone(known)
      end
    end
  end
end

local function OnUnitAura(unit, info)
  if not Active() then return end
  if unit == "target" then
    OnTargetAura(info)
    return
  end
  if unit ~= "player" then return end
  if info == nil or issecrettable(info) or not AurasReadable() then return end
  if info.isFullUpdate then
    RescanAuras()
    return
  end
  if info.addedAuras then
    for _, data in ipairs(info.addedAuras) do
      RememberAura(data)
      AuraLine(data.name, data.spellId, data.isHarmful, "_AURA_APPLIED")
      if not issecrettable(data) and band(SpellFlags(data.spellId), ABSORB) ~= 0 then
        shieldOnMe = { t = GetTime(), id = data.spellId }
      end
    end
  end
  if info.removedAuraInstanceIDs then
    for _, id in ipairs(info.removedAuraInstanceIDs) do
      local known = auraNames[id]
      if known then
        auraNames[id] = nil
        AuraLine(known.name, known.spellId, known.isHarmful, "_AURA_REMOVED")
        AuraGone(known)
      end
    end
  end
end

-- =====================================================
-- Low health and low mana
-- =====================================================
-- Health and power are secret at all times, so the edges come from Blizzard: the
-- LowHealthFrame shows at 35% (its OnShow is a plain hook), and Blizzard's combat text
-- prints the plain HEALTH_LOW / MANA_LOW strings at 20% when enableFloatingCombatText
-- is on (modules/blizzard.lua forwards them). Each signal is an edge already, so no
-- state is kept beyond a one-second dedup between the two health sources. The
-- profile's sound thresholds cannot apply; the sounds follow the same edges.
local lastHealthEdge, lastManaEdge = 0, 0

local function LowHealthEdge()
  if not Active() then return end
  local now = GetTime()
  if now - lastHealthEdge < 1 then return end
  lastHealthEdge = now
  if ShowLowResources() then
    x:AddMessage("general", HEALTH_LOW, "lowResourcesHealth")
  end
  x.PlaySoundAlert("lowHealth")
end

local function LowManaEdge()
  if not Active() then return end
  local now = GetTime()
  if now - lastManaEdge < 1 then return end
  lastManaEdge = now
  if ShowLowResources() then
    x:AddMessage("general", MANA_LOW, "lowResourcesMana")
  end
  x.PlaySoundAlert("lowMana")
end

if LowHealthFrame and LowHealthFrame.HookScript then
  LowHealthFrame:HookScript("OnShow", LowHealthEdge)
end

function x.OnBlizzardCombatTextMessage(message)
  if not Active() or issecretvalue(message) or message == nil then return end
  if message == HEALTH_LOW then
    LowHealthEdge()
  elseif message == MANA_LOW then
    LowManaEdge()
  end
end

-- =====================================================
-- PARTY_KILL: killing blows (open world only)
-- =====================================================
-- Both GUIDs are secret on restricted maps (dungeons, raids), where the line is
-- dropped. The victim's name comes from the current target or from a small GUID -> name
-- cache filled from nameplates and targets, all plain in the open world.
local guidNames, guidNameCount = {}, 0

local function RememberUnit(unit)
  local guid = UnitGUID(unit)
  if issecretvalue(guid) or guid == nil or guidNames[guid] then return end
  local name = UnitName(unit)
  if issecretvalue(name) or name == nil then return end
  if guidNameCount >= 200 then
    wipe(guidNames)
    guidNameCount = 0
  end
  guidNames[guid] = name
  guidNameCount = guidNameCount + 1
end

-- Restricted maps hide both GUIDs. A kill in the moment of a strike of the player's on
-- their target (outgoing.lua marks that moment), which is dead now, is theirs. An AoE
-- that also kills adds sends one PARTY_KILL each: the target dies once.
local killedAt
local function KillOfTarget(t)
  if not Active() or not ShowPartyKill() then return end
  local strike = addon.ownStrikeAt
  if type(strike) ~= "number" or abs(strike - t) > 0.2 or strike == killedAt then return end
  local ok, dead = pcall(UnitIsDead, "target")
  if not ok or issecretvalue(dead) or not dead then return end
  local ok2, hostile = pcall(UnitCanAttack, "player", "target")
  if not ok2 or issecretvalue(hostile) or not hostile then return end
  killedAt = strike
  local name = UnitName("target")
  local a = NewArgs()
  a.event = "PARTY_KILL"
  if issecretvalue(name) or name then a.destName = name else a.destName = UNKNOWN end
  x.CombatEventHandlers.KilledUnit(a)
end

local function OnPartyKill(attacker, victim)
  if not Active() or not ShowPartyKill() then return end
  if issecretvalue(attacker) or issecretvalue(victim) then
    local t = GetTime()
    C_Timer.After(0.15, function() KillOfTarget(t) end)
    return
  end
  if attacker == nil or victim == nil then return end
  local mine = attacker == x.player.guid
  if not mine and ShowPetDamage() then
    local pet = UnitGUID("pet")
    mine = not issecretvalue(pet) and pet ~= nil and pet == attacker
  end
  if not mine then return end

  local name = guidNames[victim]
  if not name then
    local targetGUID = UnitGUID("target")
    if not issecretvalue(targetGUID) and targetGUID ~= nil and targetGUID == victim then
      name = UnitName("target")
      if issecretvalue(name) then name = nil end
    end
  end

  local a = NewArgs()
  a.event = "PARTY_KILL"
  a.destGUID = victim
  a.destName = name or UNKNOWN
  x.CombatEventHandlers.KilledUnit(a)
end

-- =====================================================
-- Interrupts
-- =====================================================
-- A hostile unit's UNIT_SPELLCAST_INTERRUPTED arrives with a secret spell id and a secret
-- interrupter, in the same frame as the SUCCEEDED of the player's or their pet's
-- interrupt, in either order: that is the whole test. Every token of the
-- unit fires (target, focus, nameplate, boss), so a frame gets one line. The spell id
-- still resolves to a (secret) name and icon for the line.
local interrupted = { t = -1, spellID = nil, shown = -1 }

local function InterruptLine(spellID)
  local a = NewArgs()
  a.event = "SPELL_INTERRUPT"
  a.extraSpellId = spellID
  a.extraSpellName = UNKNOWN
  if Has(spellID) then
    local name = C_Spell.GetSpellName(spellID)
    if Has(name) then a.extraSpellName = name end
  end
  x.CombatEventHandlers.InterruptedUnit(a)
end

local function OnUnitInterrupted(unit, _, spellID)
  if not Active() or not ShowInterrupts() then return end
  if issecretvalue(unit) or type(unit) ~= "string" then return end
  local ok, hostile = pcall(UnitCanAttack, "player", unit)
  if not ok or issecretvalue(hostile) or not hostile then return end
  local now = GetTime()
  if interrupted.shown == now then return end
  if own.interrupt == now then
    interrupted.shown = now
    InterruptLine(spellID)
  else
    interrupted.t, interrupted.spellID = now, spellID
  end
end

-- The interrupt's SUCCEEDED after the unit's INTERRUPTED in the same frame
function InterruptAfter(now)
  if interrupted.t == now and interrupted.shown ~= now and Active() and ShowInterrupts() then
    interrupted.shown = now
    InterruptLine(interrupted.spellID)
  end
end

-- =====================================================
-- Reputation and honor from chat
-- =====================================================
-- COMBAT_TEXT_UPDATE FACTION / HONOR_GAINED carry secret amounts; the chat messages
-- carry the same information in plain text. Patterns are built from Blizzard's own
-- format strings so they follow the client's locale; the numeric capture is the
-- amount whichever position the locale puts it in.
local function FormatToPattern(fmt)
  if type(fmt) ~= "string" or fmt == "" then return nil end
  -- Escape the pattern magic characters except '%', so the specifiers survive as
  -- "%s", "%d", "%1%$s" (positional, the '$' got escaped) and "%%.1f" (the '.' did).
  local pat = fmt:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
  pat = pat:gsub("%%%d?%%?%$?s", "(.+)")
  pat = pat:gsub("%%%d?%%?%$?d", "(%%d+)")
  pat = pat:gsub("%%%%%.%df", "([%%d%%.]+)")
  return "^" .. pat .. "$"
end

local factionPatterns, honorPatterns

local function AddPattern(list, fmt, sign)
  local pat = FormatToPattern(fmt)
  if pat then list[#list + 1] = { pat = pat, sign = sign } end
end

local function BuildChatPatterns()
  factionPatterns, honorPatterns = {}, {}
  AddPattern(factionPatterns, FACTION_STANDING_INCREASED, 1)
  AddPattern(factionPatterns, FACTION_STANDING_INCREASED_ACH_BONUS, 1)
  AddPattern(factionPatterns, FACTION_STANDING_DECREASED, -1)
  AddPattern(honorPatterns, COMBATLOG_HONORGAIN, 1)
  AddPattern(honorPatterns, COMBATLOG_HONORGAIN_NO_RANK, 1)
  AddPattern(honorPatterns, COMBATLOG_HONORAWARD, 1)
end

-- Returns amount (number) and the text capture, whichever order the locale used
local function MatchAmount(list, msg)
  for _, entry in ipairs(list) do
    local c1, c2, c3 = msg:match(entry.pat)
    if c1 then
      local amount, text
      for _, capture in ipairs({ c1, c2, c3 }) do
        local n = tonumber((tostring(capture):gsub(",", "")))
        if n and not amount then
          amount = n
        elseif not n and not text then
          text = capture
        end
      end
      if amount then return entry.sign * amount, text end
    end
  end
end

local function OnFactionChange(msg)
  if not Active() or not ShowFaction() or issecretvalue(msg) or msg == nil then return end
  if not factionPatterns then BuildChatPatterns() end
  local amount, faction = MatchAmount(factionPatterns, msg)
  if amount and faction then
    x.AddFactionMessage(faction, amount)
  end
end

local function OnHonorGain(msg)
  if not Active() or not ShowHonor() or issecretvalue(msg) or msg == nil then return end
  if not honorPatterns then BuildChatPatterns() end
  local amount = MatchAmount(honorPatterns, msg)
  if not amount then
    -- Unknown wording: the last number in the line is the honor amount in every
    -- Blizzard variant so far.
    amount = tonumber(msg:match("(%d+)%D*$"))
  end
  if amount then x.AddHonorMessage(amount) end
end

-- =====================================================
-- Skill ups while the chat is locked down
-- =====================================================
-- CHAT_MSG_SKILL is secret while chat messaging is locked down (restricted maps); the
-- skill ranks are not. A rank that went up then is a skill up, in the chat line's format.
local skillRanks = {}

local function ScanSkills()
  if not (C_SkillInfo and C_SkillInfo.GetNumSkillLines and C_SkillInfo.GetSkillLineInfo) then return end
  local locked = C_ChatInfo and C_ChatInfo.InChatMessagingLockdown and C_ChatInfo.InChatMessagingLockdown()
  local report = not issecretvalue(locked) and locked == true and Active() and ShowSkillUps()
  local n = C_SkillInfo.GetNumSkillLines()
  if issecretvalue(n) or type(n) ~= "number" then return end
  for i = 1, n do
    local info = C_SkillInfo.GetSkillLineInfo(i)
    if type(info) == "table" and not issecrettable(info) and not info.isHeader then
      local id, rank = info.skillID, info.rank
      if type(id) == "number" and type(rank) == "number" then
        local old = skillRanks[id]
        if report and old and rank > old then
          x:AddMessage("general", sformat("+ %s (%s)", info.name, rank), "skillUp")
        end
        skillRanks[id] = rank
      end
    end
  end
end

-- =====================================================
-- Outgoing shields (Power Word: Shield, Ice Barrier)
-- =====================================================
-- Right after the player's shield, the unit whose absorbs change is the one it went on.
-- Its absorb total is secret, the engine formats it.
local function OnAbsorbChanged(unit)
  local shield = own.shield
  if not shield or not Active() or GetTime() - shield.t > 0.5 then return end
  if issecretvalue(unit) or type(unit) ~= "string" then return end
  own.shield = nil
  local okP, onMe = pcall(UnitIsUnit, unit, "player")
  if unit == "player" or (okP and not issecretvalue(onMe) and onMe) then
    shieldOnMe = { t = GetTime(), id = shield.id }
  end
  if not ShowOutAbsorbs() then return end
  local filter = x.db.profile.spellFilter
  local listed = filter.listSpells[tostring(shield.id)]
  if (filter.whitelistSpells and not listed) or (not filter.whitelistSpells and listed) then return end
  local ok, amount = pcall(UnitGetTotalAbsorbs, unit)
  if not ok or not (issecretvalue(amount) or type(amount) == "number") then return end
  local settings = x.db.profile.frames.outgoing
  local message = x:GetSpellTextureFormatted(shield.id, x:AbbreviateSecret(amount, "outgoing"),
    settings.iconsEnabled and settings.iconsSize or -1, settings.spacerIconsEnabled, settings.fontJustify)
  x:AddMessage("outgoing", message, "shieldOut")
end

-- =====================================================
-- Wiring
-- =====================================================
x.events.UNIT_COMBAT = OnUnitCombat
x.events.UNIT_AURA = OnUnitAura
x.events.UNIT_SPELLCAST_SUCCEEDED = OnOwnCastSucceeded
x.events.UNIT_SPELLCAST_INTERRUPTED = OnUnitInterrupted
x.events.UNIT_ABSORB_AMOUNT_CHANGED = OnAbsorbChanged
x.events.SKILL_LINES_CHANGED = ScanSkills
x.events.PARTY_KILL = OnPartyKill
x.events.NAME_PLATE_UNIT_ADDED = function(unit) RememberUnit(unit) end
x.events.PLAYER_TARGET_CHANGED = function()
  RememberUnit("target")
  RescanTarget()
end
x.events.CHAT_MSG_COMBAT_FACTION_CHANGE = OnFactionChange
x.events.CHAT_MSG_COMBAT_HONOR_GAIN = OnHonorGain
x.events.ADDON_RESTRICTION_STATE_CHANGED = function() RescanAuras() end

-- Keep the handlers combattext.lua already installed, and add the rescans they imply
do
  local onRegenEnabled = x.events.PLAYER_REGEN_ENABLED
  x.events.PLAYER_REGEN_ENABLED = function(...)
    onRegenEnabled(...)
    RescanAuras()
  end

  local onEnteringWorld = x.events.PLAYER_ENTERING_WORLD
  x.events.PLAYER_ENTERING_WORLD = function(...)
    onEnteringWorld(...)
    wipe(guidNames)
    guidNameCount = 0
    RescanAuras()
    ScanSkills()
  end
end

-- Called by x:UpdateCombatTextEvents on the shared event frame in place of the
-- combat log registration. RegisterUnitEvent matters: UNIT_COMBAT is delivered once
-- per unit token that resolves to the unit (player, targettarget, nameplates), and
-- only the player's own copy is wanted.
function x.RegisterEventSources(f)
  f:RegisterUnitEvent("UNIT_COMBAT", "player")
  f:RegisterUnitEvent("UNIT_AURA", "player", "target")
  f:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
  f:RegisterEvent("UNIT_SPELLCAST_INTERRUPTED")
  f:RegisterEvent("UNIT_ABSORB_AMOUNT_CHANGED")
  f:RegisterEvent("SKILL_LINES_CHANGED")
  f:RegisterEvent("PARTY_KILL")
  f:RegisterEvent("NAME_PLATE_UNIT_ADDED")
  f:RegisterEvent("PLAYER_TARGET_CHANGED")
  f:RegisterEvent("CHAT_MSG_COMBAT_FACTION_CHANGE")
  f:RegisterEvent("CHAT_MSG_COMBAT_HONOR_GAIN")
  f:RegisterEvent("ADDON_RESTRICTION_STATE_CHANGED")
  RescanAuras()
  ScanSkills()
end
