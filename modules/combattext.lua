--[[ xCT+ TBC Anniversary Classic
     Author: paradosi-Dreamscythe
     MIT License

     The combat log pipeline: turns events into the text you actually see.

     Events arrive from libs/xCombatParser-1.0 as a parsed `args` table
     (prefix, suffix, spellId, amount, ...). x.CombatLogEvent dispatches on
     args.suffix into CombatEventHandlers, each of which filters, formats and
     hands off to x:AddMessage / x:AddSpamMessage in modules/frames.lua.

     Two things to know before editing a handler:
       - The "Fast Boolean Lookups" block below is where dead settings hide.
         Read the warning above it.
       - SPELL_PERIODIC_* arrives with prefix "SPELL_PERIODIC" and the bare
         suffix, so periodic variants land in the same handler as their
         instant counterparts and must be told apart by args.prefix.

     On WoW: Forever (addon.useEventSources) the combat log never arrives.
     modules/sources.lua builds the same `args` tables from UNIT_COMBAT,
     COMBAT_TEXT_UPDATE, UNIT_AURA and a few plain events and calls the
     handlers in x.CombatEventHandlers directly; it also replaces the
     x.combat_events entries whose payload is secret there. A handler may
     therefore see a nil source/spell (no attribution on that client) or a
     secret value (spell name/id of an interrupted cast): secrets may be
     formatted and printed, never compared, indexed or filtered.
]]

local _, addon = ...

-- Shorten my handle
local x = addon.engine

-- up values
local _G, sformat, mfloor, mabs, smatch, sgsub, string, tinsert, print, tostring, tonumber, select =
  _G, string.format, math.floor, math.abs, string.match, string.gsub, string, table.insert, print, tostring, tonumber, select

--UTF8 Functions
local utf8 = {
  len = string.utf8len,
  sub = string.utf8sub,
  reverse = string.utf8reverse,
  upper = string.utf8upper,
  lower = string.utf8lower
}

local xCP = LibStub and LibStub("xCombatParser-1.0", true)

-- UnitAura, UnitBuff, GetCurrentCombatTextEventInfo and CombatTextSetActiveUnit
-- are only Blizzard_Deprecated fallbacks on every client now, loaded while the
-- loadDeprecationFallbacks CVar is on. Call what they wrap instead.
local GetCurrentCombatTextEventInfo = C_CombatText.GetCurrentEventInfo
local CombatTextSetActiveUnit = C_CombatText.SetActiveUnit
local function UnitAura(unit, index, filter)
  return AuraUtil.UnpackAuraData(C_UnitAuras.GetAuraDataByIndex(unit, index, filter))
end
local function UnitBuff(unit, index, filter)
  return AuraUtil.UnpackAuraData(C_UnitAuras.GetBuffDataByIndex(unit, index, filter))
end
if not xCP then print("Something went wrong when xCT+ tried to load. Please reinstall and inform the author.") end

-- Client capability flags and secret predicates, from compat.lua
local useEventSources, issecretvalue = addon.useEventSources, addon.issecretvalue

local L_AUTOATTACK = C_Spell.GetSpellName(6603)
local L_KILLCOMMAND =  C_Spell.GetSpellName(34026)
local KILLCOMMAND_ID = 34026 -- TBC Kill Command; 83381 is the Cataclysm+ id

local replacedTextures = {
	[136998] = "Interface\\PVPFrame\\PVP-Currency-Alliance",
	[137000] = "Interface\\PVPFrame\\PVP-Currency-Horde",
}

--[=====================================================[
 Holds cached spells, buffs, and debuffs
--]=====================================================]
x.spellCache = {
  buffs = { },
  debuffs = { },
  spells = { },
  procs = { },
  items = { },
  damage = { },
  healing = { },
}

--[=====================================================[
 Power Type Definitions (TBC)
--]=====================================================]
x.POWER_LOOKUP = {
	[Enum.PowerType.Mana] = "MANA",
	[Enum.PowerType.Rage] = "RAGE",
	[Enum.PowerType.Focus] = "FOCUS",
	[Enum.PowerType.Energy] = "ENERGY",
	[Enum.PowerType.ComboPoints] = "COMBO_POINTS",
}

--[=====================================================[
 Sound Alert System
--]=====================================================]
local LSM = LibStub("LibSharedMedia-3.0")
local lastSoundTime = {}
local SOUND_COOLDOWN = 0.5 -- Minimum seconds between same sound

-- Low health/mana warning thresholds. Blizzard_CombatText kept these as
-- COMBAT_TEXT_LOW_*_THRESHOLD globals until TBC 2.5.6 (and Era by 1.15.9) moved
-- them into CombatTextConstants; comparing against the vanished globals
-- errored on every health and power update.
local CTC = CombatTextConstants
local LOW_HEALTH_THRESHOLD = (CTC and CTC.LowHealthThreshold) or COMBAT_TEXT_LOW_HEALTH_THRESHOLD or 0.2
local LOW_MANA_THRESHOLD = (CTC and CTC.LowManaThreshold) or COMBAT_TEXT_LOW_MANA_THRESHOLD or 0.2

local function PlaySoundAlert(soundType)
	local sounds = x.db.profile.sounds
	if not sounds.enabled then return end

	local soundConfig = sounds[soundType]
	if not soundConfig or not soundConfig.enabled then return end
	if not soundConfig.sound or soundConfig.sound == "None" then return end

	-- Throttle sounds to prevent spam
	local now = GetTime()
	if lastSoundTime[soundType] and (now - lastSoundTime[soundType]) < SOUND_COOLDOWN then
		return
	end
	lastSoundTime[soundType] = now

	-- Play the sound via LibSharedMedia
	local soundFile = LSM:Fetch("sound", soundConfig.sound)
	if soundFile then
		PlaySoundFile(soundFile, "Master")
	end
end

--[=====================================================[
 Holds player info; use AddOn:UpdatePlayer()
--]=====================================================]
x.player = {
  unit = "player",
  guid = nil, -- dont get the guid until we load
  class = "unknown",
  name = "unknown",
  spec = -1,
}

--[=====================================================[
 AddOn:UpdatePlayer()
    Updates important information about the player we
  need inorder to correctly show combat text events.
--]=====================================================]
function x:UpdatePlayer()
  -- Set the Player's Current Playing Unit
  if x.player.unit == "custom" then
    --CombatTextSetActiveUnit(x.player.customUnit)
  else
    if UnitHasVehicleUI("player") then
      x.player.unit = "vehicle"
    else
      x.player.unit = "player"
    end
    C_CombatText.SetActiveUnit(x.player.unit)
  end

  -- Set Player's Information
  x.player.name   = UnitName("player")
  x.player.class  = select(2, UnitClass("player"))
  x.player.guid   = UnitGUID("player")

  -- local activeTalentGroup = GetActiveSpecGroup(false, false)
  -- x.player.spec = GetSpecialization(false, false, activeTalentGroup)
end

--[=====================================================[
 AddOn:UpdateCombatTextEvents(
    enable,     [BOOL] - True tp enable the events, false to disable them
  )
    Registers or updates the combat text event frame
--]=====================================================]
function x:UpdateCombatTextEvents(enable)
  local f = nil
  if x.combatEvents then
    x.combatEvents:UnregisterAllEvents()
    f = x.combatEvents
  else
    f = CreateFrame("FRAME")
  end

  x.eventSourcesEnabled = enable and useEventSources or false

  if enable then
    -- Enabled Combat Text
    f:RegisterEvent("COMBAT_TEXT_UPDATE")
    if not useEventSources then
      -- UnitHealth/UnitPower are secret on the event-source client; sources.lua
      -- supplies the low health/mana edges there.
      f:RegisterEvent("UNIT_HEALTH")
      f:RegisterEvent("UNIT_POWER_UPDATE")
    end
    f:RegisterEvent("PLAYER_REGEN_DISABLED")
    f:RegisterEvent("PLAYER_REGEN_ENABLED")
    f:RegisterEvent("UNIT_ENTERED_VEHICLE")
    f:RegisterEvent("UNIT_EXITING_VEHICLE")
    f:RegisterEvent("PLAYER_ENTERING_WORLD")
    f:RegisterEvent("UNIT_PET")

    -- if loot
    f:RegisterEvent("CHAT_MSG_LOOT")
    f:RegisterEvent("CHAT_MSG_CURRENCY")
    f:RegisterEvent("CHAT_MSG_MONEY")

    -- skill ups
    f:RegisterEvent("CHAT_MSG_SKILL")

    x.combatEvents = f
    f:SetScript("OnEvent", x.OnCombatTextEvent)

    if useEventSources then
      -- No combat log for addons: modules/sources.lua registers the replacement
      -- events on this frame. Registering the combat log here would be refused
      -- with ADDON_ACTION_FORBIDDEN.
      x.RegisterEventSources(f)
    else
      xCP:RegisterCombat(x.CombatLogEvent)
    end
  else
    -- Disabled Combat Text
    f:SetScript("OnEvent", nil)
    if not useEventSources then
      xCP:UnregisterCombat(x.CombatLogEvent)
    end
  end
end

--[=====================================================[
 Fast Boolean Lookups

 One tiny accessor per user-facing setting. The convention exists so the
 handlers below read as prose ("if not ShowHots() then return end") rather
 than as profile paths.

 !! THIS BLOCK IS WHERE DEAD SETTINGS HIDE. !!

 An accessor that nothing calls almost always means a setting that is shown
 in the config UI, is written to the profile when the user toggles it, and
 then does absolutely nothing -- the user gets no error and no clue. Five of
 these were dead when 4.7.4 was written. Two shapes to watch for:

   1. Nothing calls the accessor at all (e.g. ShowPeriodicEnergyGains was
      orphaned when periodic energize was folded into SpellEnergize).
   2. A handler calls the WRONG accessor -- one belonging to a different
      frame. HealingOutgoing gated on the incoming Healing frame's toggle,
      and the outgoing miss path gated absorbs on "absorbs you apply".
      This shape is worse, because the setting looks wired up.

 luacheck reports both as "unused function", never as an error, so nothing
 fails. Before deleting an unused accessor, check whether its option still
 exists in modules/options.lua -- if it does, the fix is to call it, not to
 remove it. Run ../check from ~/projects/wowaddons.
--]=====================================================]
local function ShowMissTypes() return x.db.profile.frames.damage.showDodgeParryMiss end
local function ShowResistances() return x.db.profile.frames.damage.showDamageReduction end
local function ShowHonor() return x.db.profile.frames.damage.showHonorGains end
local function ShowSkillUps() return x.db.profile.frames.general.showSkillUps end
local function ShowFaction() return x.db.profile.frames.general.showRepChanges end
local function ShowReactives() return x.db.profile.frames.procs.enabledFrame end
local function ShowLowResources() return x.db.profile.frames.general.showLowManaHealth end
local function ShowCombatState() return x.db.profile.frames.general.showCombatState end
local function ShowOnlyMyHeals() return x.db.profile.frames.healing.showOnlyMyHeals end
local function ShowOnlyMyPetsHeals() return x.db.profile.frames.healing.showOnlyPetHeals end
local function ShowDamage() return x.db.profile.frames["outgoing"].enableOutDmg end
local function ShowHealing() return x.db.profile.frames["outgoing"].enableOutHeal end
local function ShowOutAbsorbs() return x.db.profile.frames["outgoing"].enableOutAbsorbs end
local function ShowPetDamage() return x.db.profile.frames["outgoing"].enablePetDmg end
local function ShowVehicleDamage() return x.db.profile.frames["outgoing"].enableVehicleDmg end
local function ShowKillCommand() return x.db.profile.frames["outgoing"].enableKillCommand end

-- Better auto-attack terminology
local function ShowAutoAttack_Outgoing() return x.db.profile.frames["outgoing"].enableAutoAttack_Outgoing end
local function ShowAutoAttack_Critical() return x.db.profile.frames["critical"].enableAutoAttack_Critical end
local function PrefixAutoAttack_Critical() return x.db.profile.frames["critical"].prefixAutoAttack_Critical end
local function ShowPetAutoAttack_Outgoing() return x.db.profile.frames["outgoing"].enablePetAutoAttack_Outgoing end

local function ShowDots() return x.db.profile.frames["outgoing"].enableDotDmg end
local function ShowHots() return x.db.profile.frames["outgoing"].enableHots end
local function ShowImmunes() return x.db.profile.frames["outgoing"].enableImmunes end -- outgoing immunes
local function ShowMisses() return x.db.profile.frames["outgoing"].enableMisses end -- outgoing misses
local function ShowAbsorbs() return x.db.profile.frames["outgoing"].enableAbsorbs end -- outgoing absorbs
local function ShowPartialMisses() return x.db.profile.frames["outgoing"].enablePartialMisses end
local function ShowPetCrits() return x.db.profile.frames["critical"].petCrits end
local function ShowLootItems() return x.db.profile.frames["loot"].showItems end
local function ShowLootItemTypes() return x.db.profile.frames["loot"].showItemTypes end
local function ShowLootMoney() return x.db.profile.frames["loot"].showMoney end
local function ShowLootCurrency() return x.db.profile.frames["loot"].showCurrency end
local function ShowTotalItems() return x.db.profile.frames["loot"].showItemTotal end
local function ShowLootCrafted() return x.db.profile.frames["loot"].showCrafted end
local function ShowLootQuest() return x.db.profile.frames["loot"].showQuest end
local function ShowLootPurchased() return x.db.profile.frames["loot"].showPurchased end
local function ShowColorBlindMoney() return x.db.profile.frames["loot"].colorBlindMoney end
local function GetLootQuality() return x.db.profile.frames["loot"].filterItemQuality end
local function ShowLootIcons() return x.db.profile.frames["loot"].iconsEnabled end
local function GetLootIconSize() return x.db.profile.frames["loot"].iconsSize end
local function ShowInterrupts() return x.db.profile.frames["general"].showInterrupts end
local function ShowDispells() return x.db.profile.frames["general"].showDispells end
local function ShowPartyKill() return x.db.profile.frames["general"].showPartyKills end
local function ShowBuffs() return x.db.profile.frames["general"].showBuffs end
local function ShowDebuffs() return x.db.profile.frames["general"].showDebuffs end
local function ShowOverHealing() return x.db.profile.frames["healing"].enableOverHeal end
local function IsIncomingOverHealFormatted() return x.db.profile.frames["healing"].enableOverHealFormat end
local function IsIncomingOverHealSubtracted() return x.db.profile.frames["healing"].enableOverHealSubtraction end
local function FormatIncomingOverhealing(amount) return x.db.profile.frames["healing"].overhealingPrefix .. amount .. x.db.profile.frames["healing"].overhealingPostfix end
local function HideAbsorbedHealing() return x.db.profile.frames["healing"].hideAbsorbedHeals end
local function ShowEnergyGains() return x.db.profile.frames["power"].showEnergyGains end
local function ShowPeriodicEnergyGains() return x.db.profile.frames["power"].showPeriodicEnergyGains end
local function ShowEnergyTypes() return x.db.profile.frames["power"].showEnergyType end
local function ShowIncomingAutoAttackIcons() return x.db.profile.frames["damage"].iconsEnabledAutoAttack end

-- These settings are for the overhealing that the player does
local function ShowOutgoingOverHealing() return x.db.profile.frames["outgoing"].enableOverhealing end
local function IsOutgoingOverHealingFormatted() return x.db.profile.frames["outgoing"].enableOverhealingFormat end
local function IsOverhealingSubtracted() return x.db.profile.frames["outgoing"].enableOverhealingSubtraction end
local function FormatOutgoingOverhealing(amount) return x.db.profile.frames["outgoing"].overhealingPrefix .. amount .. x.db.profile.frames["outgoing"].overhealingPostfix end

local function ClearWhenLeavingCombat() return x.db.profile.frameSettings.clearLeavingCombat end

local function MergeIncomingHealing() return x.db.profile.spells.mergeHealing end
local function MergeMeleeSwings() return x.db.profile.spells.mergeSwings end
local function MergeRangedAttacks() return x.db.profile.spells.mergeRanged end
local function MergePetAttacks() return x.db.profile.spells.mergePet end
local function MergeCriticalsWithOutgoing() return x.db.profile.spells.mergeCriticalsWithOutgoing end
local function MergeCriticalsByThemselves() return x.db.profile.spells.mergeCriticalsByThemselves end
local function MergeHideMergedCriticals() return x.db.profile.spells.mergeHideMergedCriticals end
local function MergeDispells() return x.db.profile.spells.mergeDispells end

local function FilterPlayerPower(value) return x.db.profile.spellFilter.filterPowerValue > value end
local function FilterOutgoingDamage(value, critical)
	if critical and x.db.profile.spellFilter.filterOutgoingDamageCritEnabled then
		return x.db.profile.spellFilter.filterOutgoingDamageCritValue > value
	else
		return x.db.profile.spellFilter.filterOutgoingDamageValue > value
	end
end
local function FilterOutgoingHealing(value, critical)
	if critical and x.db.profile.spellFilter.filterOutgoingHealingCritEnabled then
		return x.db.profile.spellFilter.filterOutgoingHealingCritValue > value
	else
		return x.db.profile.spellFilter.filterOutgoingHealingValue > value
	end
end
local function FilterIncomingDamage(value, critical)
	if critical and x.db.profile.spellFilter.filterIncomingDamageCritEnabled then
		return x.db.profile.spellFilter.filterIncomingDamageCritValue > value
	else
		return x.db.profile.spellFilter.filterIncomingDamageValue > value
	end
end
local function FilterIncomingHealing(value, critical)
	if critical and x.db.profile.spellFilter.filterIncomingHealingCritEnabled then
		return x.db.profile.spellFilter.filterIncomingHealingCritValue > value
	else
		return x.db.profile.spellFilter.filterIncomingHealingValue > value
	end
end
local function TrackSpells() return x.db.profile.spellFilter.trackSpells end

local function IsResourceDisabled( resource, amount )
	if resource == "BALANCE" then
		if amount > 0 then
			return x.db.profile.frames["power"].disableResource_BALANCE_positive
		elseif amount < 0 then
			return x.db.profile.frames["power"].disableResource_BALANCE_negative
		end
	end
	if x.db.profile.frames["power"]["disableResource_"..resource] ~= nil then
		return x.db.profile.frames["power"]["disableResource_"..resource]
	end
	return true
end

local function IsSpellFiltered(spellID)
  local spell = x.db.profile.spellFilter.listSpells[tostring(spellID)]
  if x.db.profile.spellFilter.whitelistSpells then
    return not spell
  end
  return spell
end
local function IsBuffFiltered(name)
  local spell = x.db.profile.spellFilter.listBuffs[name]
  if x.db.profile.spellFilter.whitelistBuffs then
    return not spell
  end
  return spell
end
local function IsDebuffFiltered(name)
  local spell = x.db.profile.spellFilter.listDebuffs[name]
  if x.db.profile.spellFilter.whitelistDebuffs then
    return not spell
  end
  return spell
end
local function IsProcFiltered(name)
  local spell = x.db.profile.spellFilter.listProcs[name]
  if x.db.profile.spellFilter.whitelistProcs then
    return not spell
  end
  return spell
end
local function IsItemFiltered(name)
  local spell = x.db.profile.spellFilter.listItems[tostring(name)]
  if x.db.profile.spellFilter.whitelistItems then
    return not spell
  end
  return spell
end

local function IsDamageFiltered(name)
  local spell = x.db.profile.spellFilter.listDamage[tostring(name)]
  if x.db.profile.spellFilter.whitelistDamage then
    return not spell
  end
  return spell
end

local function IsHealingFiltered(name)
  local spell = x.db.profile.spellFilter.listHealing[tostring(name)]
  if x.db.profile.spellFilter.whitelistHealing then
    return not spell
  end
  return spell
end

local function MergeSpells()
	return x.db.profile.spells.enableMerger
end

--[=====================================================[
 String Formatters
--]=====================================================]
-- The colour escape is "|cff<hex>" on classic and a named colour such as "|cnIQ1:" on the
-- mainline engine; it is captured and discarded either way.
local format_getItemString = "([^|]+)|c([^|]+)|H([^|]+)|h%[([^%]]+)%]|h|r[^%d]*(%d*)"
local format_getCraftedItemString
if GetLocale() == "koKR" then
  format_getCraftedItemString = "|cff(%x+)|H([^|]+)|h%[([^%]]+)%]|h|r.+ (.+)"
end

-- TODO: Remove old loot pattern
--local format_loot = "([^|]*)|cff(%x*)|H([^:]*):(%d+):%d+:(%d+):[-?%d+:]+|h%[?([^%]]*)%]|h|r?%s?x?(%d*)%.?"
-- "You create: |cffa335ee|Hitem:124515::::::::100:254:4:3::530:::|h[Talisman of the Master Tracker]|h|r"
--local msg = "|cff1eff00|Hitem:108840:0:0:0:0:0:0:443688319:90:0:0:0|h[Warlords Intro Zone PH Mail Helm]|h|r"
--local format_loot = "([^|]*)|cff(%x*)|H([^:]*):(%d+):[-?%d+:]+|h%[?([^%]]*)%]|h|r?%s?x?(%d*)%.?"

local format_fade               = "-%s"
local format_gain               = "+%s"
local format_resist             = "-%s |c%s(%s %s)|r"
local format_reduced            = "-%s |c%s(%s)|r"
local format_energy             = "+%s %s"
local format_honor              = sgsub(COMBAT_TEXT_HONOR_GAINED, "%%s", "+%%s")
local format_faction_add        = "%s +%s"
local format_faction_sub        = "%s %s"
local format_crit               = "%s%s%s"
local format_dispell            = "%s: %s"
local format_quality            = "ITEM_QUALITY%s_DESC"
local format_remove_realm       = "(.*)-.*"

local format_spell_icon         = " |T%s:%d:%d:0:0:64:64:5:59:5:59|t"
local format_msspell_icon_right = "%s |cff%sx%d|r |T%s:%d:%d:0:0:64:64:5:59:5:59|t"
local format_msspell_icon_left  = " |T%s:%d:%d:0:0:64:64:5:59:5:59|t %s |cff%sx%d|r"
local format_msspell_no_icon    = "%s |cff%sx%d|r"
local format_loot_icon          = "|T%s:%d:%d:0:0:64:64:5:59:5:59|t"
local format_lewtz              = "%s%s: %s [%s]%s%%s"
local format_lewtz_amount       = " |cff798BDDx%s|r"
local format_lewtz_total        = " |cffFFFF00(%s)|r"
local format_lewtz_blind        = "(%s)"
local format_crafted            = (LOOT_ITEM_CREATED_SELF:gsub("%%.*", ""))       -- "You create: "
if GetLocale() == "koKR" then
  format_crafted = (LOOT_ITEM_CREATED_SELF:gsub("%%.+ ", ""))
end
local format_looted             = (LOOT_ITEM_SELF:gsub("%%.*", ""))               -- "You receive loot: "
local format_pushed             = (LOOT_ITEM_PUSHED_SELF:gsub("%%.*", ""))        -- "You receive item: "
local format_strcolor_white     = "ffffff"
local format_currency_single    = (CURRENCY_GAINED:gsub("%%s", "(.+)"))                                 -- "You receive currency: (.+)."
local format_currency_multiple  = (CURRENCY_GAINED_MULTIPLE:gsub("%%s", "(.+)"):gsub("%%d", "(%%d+)"))  -- "You receive currency: (.+) x(%d+)."
local format_currency           = "%s: %s [%s] |cff798BDDx%s|r |cffFFFF00(%s)|r"

--[=====================================================[
 Message Formatters
--]=====================================================]
local xCTFormat = { }

function xCTFormat:SPELL_HEAL( outputFrame, spellID, amount, overhealing, critical, merged, args, settings, outputColor )
  outputColor = outputColor or "healingOut"
  local message

  -- Format Criticals and also abbreviate values
  if critical then
    outputColor = "healingOutCritical"
    message = sformat( format_crit, x.db.profile.frames["critical"].critPrefix,
                                    x:Abbreviate( amount, "critical" ),
                                    x.db.profile.frames["critical"].critPostfix )
  else
    message = x:Abbreviate( amount, outputFrame )
  end

  -- Show and Format Overhealing values
  if overhealing > 0 and IsOutgoingOverHealingFormatted() then
    overhealing = x:Abbreviate( overhealing, outputFrame )
    message = message .. FormatOutgoingOverhealing(overhealing)
  end

  -- Add names
  message = message .. x.formatName(args, settings.names)

  -- Add Icons
  message = x:GetSpellTextureFormatted( spellID,
                                        message,
       x.db.profile.frames[outputFrame].iconsEnabled and x.db.profile.frames[outputFrame].iconsSize or -1,
       x.db.profile.frames[outputFrame].spacerIconsEnabled,
       x.db.profile.frames[outputFrame].fontJustify )

  x:AddMessage(outputFrame, message, outputColor)
end



--[=====================================================[
 Capitalize Locales
--]=====================================================]
local unsupportedLocales = { zhCN = true, koKR = true, zhTW = true }

local XCT_STOLE
local XCT_KILLED
local XCT_DISPELLED

if unsupportedLocales[GetLocale()] then
  XCT_STOLE = ACTION_SPELL_STOLEN
  XCT_KILLED = ACTION_PARTY_KILL
  XCT_DISPELLED = ACTION_SPELL_DISPEL
else
  XCT_STOLE = utf8.upper(utf8.sub(ACTION_SPELL_STOLEN, 1, 1))..utf8.sub(ACTION_SPELL_STOLEN, 2)
  XCT_KILLED = utf8.upper(utf8.sub(ACTION_PARTY_KILL, 1, 1))..utf8.sub(ACTION_PARTY_KILL, 2)
  XCT_DISPELLED = utf8.upper(utf8.sub(ACTION_SPELL_DISPEL, 1, 1))..utf8.sub(ACTION_SPELL_DISPEL, 2)
end

--[=====================================================[
 Flag value for special pets and vehicles
--]=====================================================]

--[=====================================================[
 AddOn:OnCombatTextEvent(
    event,     [string] - Name of the event
    ...,       [multiple] - args from the combat event
  )
    This is the event handler and will act like a
  switchboard the send the events to where they need
  to go.
--]=====================================================]
function x.OnCombatTextEvent(self, event, ...)
  if event == "COMBAT_TEXT_UPDATE" then
    local subevent = ...
    local arg2, arg3, arg4 = C_CombatText.GetCurrentEventInfo()
    if x.combat_events[subevent] then
      x.combat_events[subevent](arg2, arg3, arg4)
    end
  else
    if x.events[event] then
      x.events[event](...)
    end
  end
end

--[=====================================================[
 AddOn:GetSpellTextureFormatted(
    spellID,        [number] - The spell ID you want the icon for
    message,        [string] - The message that will be used (usually the amount)
    iconSize,       [number] - The format size of the icon
    showInvisibleIcon,[bool] - Whether or not to include a blank icon (also req iconSize to be -1 if disabled)
    justify,        [string] - 'LEFT', 'RIGHT' or 'CENTER'
    strColor,       [string] - the color to be used or defaults white
    mergeOverride,    [bool] - If enable, will format like: "Messsage x12" where 12 is entries
    entries         [number] - The number of entries to use
  )
  Returns:
    message,     [string] - the message contains the formatted icon

    Formats an icon quickly for use when outputing to a combat text frame.
--]=====================================================]
function x:GetSpellTextureFormatted( spellID, message, iconSize, showInvisibleIcon, justify, strColor, mergeOverride, entries )
  local icon = x.BLANK_ICON
  local blank = false -- true when the icon is known to be the invisible spacer
  strColor = strColor or format_strcolor_white
  if issecretvalue(spellID) then
    -- A secret spell id (an interrupted cast on Forever) may not be compared or
    -- used as a table key, but C_Spell takes it and returns a (secret) texture
    -- that string.format and the message frame accept.
    local texture = C_Spell.GetSpellTexture(spellID)
    if issecretvalue(texture) or texture ~= nil then icon = texture end
  elseif spellID == nil then
    icon = x.BLANK_ICON -- no spell attribution; keep the spacer (C_Spell rejects nil)
    blank = true
  elseif spellID == 0 then
    icon = PET_ATTACK_TEXTURE
  elseif type(spellID) == 'string' then
    icon = spellID
  else
    local texture = C_Spell.GetSpellTexture( addon.replaceSpellId[spellID] or spellID )
    icon = texture or x.BLANK_ICON
    blank = texture == nil
  end

  if iconSize < 1 then
    icon = x.BLANK_ICON
    blank = true
  else
    -- always show unless we specify enableIcons to be off (overriding iconSize to be -1)
    showInvisibleIcon = true
  end

  -- The spacer lines text up with the icon lines in a LEFT or RIGHT frame. A CENTER
  -- frame centers each line as a whole, so a spacer there lines nothing up and only
  -- pushes the text half its width off center (on Forever every in-combat aura line
  -- has no spell id, so the General frame's buff lines sat left of the plain lines).
  if blank and justify == "CENTER" then
    showInvisibleIcon = false
  end

  if mergeOverride then
    if entries > 1 then
      if not showInvisibleIcon then
        message = sformat( format_msspell_no_icon, message, strColor, entries )
      else
        if justify == "LEFT" then
          message = sformat( format_msspell_icon_left, icon, iconSize, iconSize, message, strColor, entries )
        else
          message = sformat( format_msspell_icon_right, message, strColor, entries, icon, iconSize, iconSize )
        end
      end
    else
      if showInvisibleIcon then
        if justify == "LEFT" then
          message = sformat( "%s %s", sformat( format_spell_icon, icon, iconSize, iconSize ), message )
        else
          message = sformat( "%s%s", message, sformat( format_spell_icon, icon, iconSize, iconSize ) )
        end
      end
    end
  else
    if showInvisibleIcon then
      if justify == "LEFT" then
        message = sformat( "%s %s", sformat( format_spell_icon, icon, iconSize, iconSize ), message )
      else
        message = sformat( "%s%s", message, sformat( format_spell_icon, icon, iconSize, iconSize ) )
      end
    end
  end

  if x.db.profile.spells.enableMergerDebug then
    message = message .. " |cffFFFFFF[|cffFF0000ID:|r|cffFFFF00" .. (spellID or "No ID") .. "|r]|r"
  end

  return message
end


--[=====================================================[
 Looted Item - Latency Update Adpation
--]=====================================================]
local function LootFrame_OnUpdate(self, elapsed)
  -- Iterate backwards so we can remove in-place without index shifting
  for i = #self.items, 1, -1 do
    local item = self.items[i]
    item.t = item.t + elapsed

    -- Time to wait before showing a looted item
    if item.t > 0.5 then
      x:AddMessage("loot", sformat(item.message, sformat(format_lewtz_total, C_Item.GetItemCount(item.id))), {item.r, item.g, item.b})
      tremove(self.items, i)
    end
  end

  if #self.items < 1 then
    self:SetScript("OnUpdate", nil)
    self.isRunning = false
  end
end

--[=====================================================[
 Event handlers - Combat Text Events
--]=====================================================]
x.combat_events = {

  ["SPELL_ACTIVE"] = function(spellName)
	  if not spellName then return end -- trying to fix table index is nil error
      if TrackSpells() then x.spellCache.procs[spellName] = true end
      if IsProcFiltered(spellName) then return end

      local message = spellName
      local iconSize = x.db.profile.frames["procs"].iconsSize

      -- Add Stacks
      local icon, spellStacks = select(2, x.GetUnitAura("player", spellName))
      if spellStacks and tonumber(spellStacks) > 1 then
        message = spellName .. " |cffFFFFFFx" .. spellStacks .. "|r"
      end

      -- Add Icons
      if icon and x.db.profile.frames["procs"].iconsEnabled then
        if x.db.profile.frames["procs"].fontJustify == "LEFT" then
          message = sformat(format_spell_icon, icon, iconSize, iconSize) .. "  " .. message
        else
          message = message .. sformat(format_spell_icon, icon, iconSize, iconSize)
        end
      end

      x:AddMessage("procs", message, "spellProc")
    end,

  ["SPELL_CAST"] = function(spellName) if ShowReactives() then x:AddMessage("procs", spellName, "spellReactive") end end,

  -- SPELL_PERIODIC_ENERGIZE is handled by SpellEnergize, which gates it on
  -- the frames.power.showPeriodicEnergyGains toggle.

  -- TODO: Create a merger for faction and honor xp
	["HONOR_GAINED"] = function() -- UNTESTED
		x.AddHonorMessage((C_CombatText.GetCurrentEventInfo()))
	end,

	["FACTION"] = function() -- TESTED
		x.AddFactionMessage(C_CombatText.GetCurrentEventInfo())
    end,
}

-- Honor and reputation lines, shared by the COMBAT_TEXT_UPDATE handlers above and
-- by the chat-message parsers in modules/sources.lua (the event payload is secret
-- on Forever; the chat messages are not). Amounts must be plain numbers here.
function x.AddHonorMessage(amount)
	local num = mfloor(tonumber(amount) or 0)
	if num > 0 and ShowHonor() then
		x:AddMessage('general', sformat(format_honor, HONOR, x:Abbreviate(num, "general")), 'honorGains')
	end
end

function x.AddFactionMessage(faction, amount)
	local num = mfloor(tonumber(amount) or 0)
	if num > 0 and ShowFaction() then
		x:AddMessage('general', sformat(format_faction_add, faction, x:Abbreviate(num, 'general')), 'reputationGain')
	elseif num < 0 and ShowFaction() then
		x:AddMessage('general', sformat(format_faction_sub, faction, x:Abbreviate(num, 'general')), 'reputationLoss')
	end
end

--[=====================================================[
 Event handlers - General Events
--]=====================================================]
-- Blizzard's own low-resource thresholds: globals on classic, a table on mainline
local LOW_HEALTH_THRESHOLD = COMBAT_TEXT_LOW_HEALTH_THRESHOLD or (CombatTextConstants and CombatTextConstants.LowHealthThreshold) or 0.2
local LOW_MANA_THRESHOLD = COMBAT_TEXT_LOW_MANA_THRESHOLD or (CombatTextConstants and CombatTextConstants.LowManaThreshold) or 0.2

x.events = {
  -- UNIT_HEALTH and UNIT_POWER_UPDATE are registered on the combat-log clients only;
  -- their arithmetic is impossible on secret health/power (sources.lua replaces them).
  ["UNIT_HEALTH"] = function()
      local maxHealth = UnitHealthMax(x.player.unit)
      if maxHealth == 0 then return end
      local healthPct = UnitHealth(x.player.unit) / maxHealth
      local threshold = (x.db.profile.sounds.lowHealth and x.db.profile.sounds.lowHealth.threshold or 35) / 100
      if ShowLowResources() and healthPct <= LOW_HEALTH_THRESHOLD then
        if not x.lowHealth then
          x:AddMessage('general', HEALTH_LOW, 'lowResourcesHealth')
          x.lowHealth = true
        end
      else
        x.lowHealth = false
      end
      -- Sound alert uses custom threshold
      if healthPct <= threshold then
        if not x.lowHealthSound then
          PlaySoundAlert("lowHealth")
          x.lowHealthSound = true
        end
      else
        x.lowHealthSound = false
      end
    end,
  ["UNIT_POWER_UPDATE"] = function(unit, powerType)
      local _, powerToken = UnitPowerType(x.player.unit)
      if powerToken ~= "MANA" then return end

      local maxPower = UnitPowerMax(x.player.unit)
      if maxPower == 0 then return end
      local manaPct = UnitPower(x.player.unit) / maxPower
      local threshold = (x.db.profile.sounds.lowMana and x.db.profile.sounds.lowMana.threshold or 20) / 100

      if ShowLowResources() and manaPct <= LOW_MANA_THRESHOLD then
        if not x.lowMana then
          x:AddMessage('general', MANA_LOW, 'lowResourcesMana')
          x.lowMana = true
        end
      else
        x.lowMana = false
      end
      -- Sound alert uses custom threshold
      if manaPct <= threshold then
        if not x.lowManaSound then
          PlaySoundAlert("lowMana")
          x.lowManaSound = true
        end
      else
        x.lowManaSound = false
      end
    end,
  ["PLAYER_REGEN_ENABLED"] = function()
      x.inCombat = false
      x:CombatStateChanged()
      if ClearWhenLeavingCombat() then
        -- only clear frames with icons
        x:Clear('outgoing')
        x:Clear('critical')
        x:Clear('loot')
        x:Clear('power')
      end
      if ShowCombatState() then
        x:AddMessage('general', sformat(format_fade, LEAVING_COMBAT), 'combatLeaving')
      end
    end,
  ["PLAYER_REGEN_DISABLED"] = function()
      x.inCombat = true
      x:CombatStateChanged()
      if ShowCombatState() then
        x:AddMessage('general', sformat(format_gain, ENTERING_COMBAT), 'combatEntering')
      end
    end,
  ["UNIT_ENTERED_VEHICLE"] = function(unit) if unit == "player" then x:UpdatePlayer() end end,
  ["UNIT_EXITING_VEHICLE"] = function(unit) if unit == "player" then x:UpdatePlayer() end end,
  ["PLAYER_ENTERING_WORLD"] = function()
      x:UpdatePlayer()
      x:Clear()

      -- Lazy Coding (Clear up messy libraries... yuck!)
      collectgarbage()
    end,

  ["UNIT_PET"] = function()
      x:UpdatePlayer()
    end,

  ["ACTIVE_TALENT_GROUP_CHANGED"] = function() x:UpdatePlayer() end,

  ["CHAT_MSG_SKILL"] = function(msg)
      if not ShowSkillUps() then return end
      -- Secret on restricted maps (dungeons, raids, PvP) on Forever; nothing to parse then
      if issecretvalue(msg) then return end
      -- TBC message format: "Your skill in <Name> has increased to <Rank>."
      -- Fall back to a generic number-at-end pattern for other locales.
      local skillName, rank = msg:match("skill in (.+) has increased to (%d+)")
      if not skillName then
        skillName, rank = msg:match("(.+)%s+(%d+)%.")
      end
      if skillName and rank then
        x:AddMessage('general', sformat("+ %s (%s)", skillName, rank), 'skillUp')
      end
    end,

  ["CHAT_MSG_LOOT"] = function(msg)
      if issecretvalue(msg) then return end
      local preMessage, _, itemString, itemName, amount = string.match(msg, format_getItemString)

      if (not preMessage or preMessage == "") and format_getCraftedItemString then
        _, itemString, itemName, preMessage = string.match(msg, format_getCraftedItemString)
      end

      -- Not an item link this addon understands
      if not itemString then return end

      -- Decode item string
      local linkType, linkID = strsplit(':', itemString)

      -- TODO: Clean up this debug scratch stuff
      --"([^|]*)|cff(%x*)|H([^:]*):(%d+):%d+:(%d+):[-?%d+:]+|h%[?([^%]]*)%]|h|r?%s?x?(%d*)%.?"
      -- "|cff0070dd|Hbattlepet:1343:1:3:158:10:12:BattlePet-0-000002C398CB|h[Bonkers]|h|r" - C_PetJournal.GetPetInfoBySpeciesID(1343)
      -- "|cff9d9d9d|Hbattlepet:467:1:0:140:9:9:BattlePet-0-000002C398C4|h[Dung Beetle]|h|r" - C_PetJournal.GetPetInfoBySpeciesID(467)
      -- C_Item.GetItemQualityColor(3)

      -- local format_getItemString = "([^|]+)|cff(%x+)|H([^|]+)|h%[([^%]]+)%]|h|r[^%d]*(%d*)"
      -- "|cffffffff|Hitem:119299::::::::100:252::::::|h[드레노어 기계공학의 비밀]|h|r을 만들었습니다."

      if TrackSpells() then
        x.spellCache.items[linkID] = true
      end

      if IsItemFiltered( linkID ) then return end

      -- Check to see if this is a item
      if linkType == "item" then
        local crafted, looted, pushed = (preMessage == format_crafted), (preMessage == format_looted), (preMessage == format_pushed)

        -- Item Quality, See "GetAuctionItemClasses()" For Type and Subtype, Item Icon Texture Location
        local itemQuality, _, _, itemType, itemSubtype, _, _, itemTexture = select(3, C_Item.GetItemInfo(linkID))

        -- Item White-List Filter
        local listed = x.db.profile.spells.items[itemType] and (x.db.profile.spells.items[itemType][itemSubtype] == true)

        -- Fix the Amount of a item looted
        amount = tonumber(amount) or 1

        -- Only let self looted items go through the "Always Show" filter
        if (listed and looted) or
           (ShowLootItems() and looted and itemQuality >= GetLootQuality()) or
           (itemType == "Quest" and ShowLootQuest() and looted) or
           (crafted and ShowLootCrafted()) or
           (pushed and ShowLootPurchased()) then

          local r, g, b = C_Item.GetItemQualityColor(itemQuality)
          -- "%s%s: %s [%s]%s %%s"
          local message = sformat(format_lewtz,
              ShowLootItemTypes() and itemType or "Item",		-- Item Type
              ShowColorBlindMoney()                     -- Item Quality (Color Blind)
                and sformat(format_lewtz_blind,
                              _G[sformat(format_quality,
                                         itemQuality)]
                           )
                or "",
              ShowLootIcons()                           -- Icon
                and sformat(format_loot_icon,
                            itemTexture,
                            GetLootIconSize(),
                            GetLootIconSize())
                or "",
              itemName,                                 -- Item Name
              sformat(format_lewtz_amount, amount)      -- Amount Looted
            )

          -- Purchased/quest items seem to get to your bags faster than looted items
          if ShowTotalItems() then

            -- This frame was created to make sure I always display the correct number of an item in your bag
            if not x.lootUpdater then
              x.lootUpdater = CreateFrame("FRAME")
              x.lootUpdater.isRunning = false
              x.lootUpdater.items = { }
            end

            -- Enqueue the item to wait 1 second before showing
            tinsert(x.lootUpdater.items, { id=linkID, message=message, t=0, r=r, g=g, b=b, })

            if not x.lootUpdater.isRunning then
              x.lootUpdater:SetScript("OnUpdate", LootFrame_OnUpdate)
              x.lootUpdater.isRunning = true
            end
          else

            -- Add the message
            x:AddMessage("loot", sformat(message, ""), {r, g, b})
          end
        end
      end
    end,
  ["CHAT_MSG_CURRENCY"] = function(msg)
      if issecretvalue(msg) then return end
      if not ShowLootCurrency() then return end
      -- get currency from chat
      local currencyLink, amountGained = msg:match(format_currency_multiple)
      if not currencyLink then
        amountGained, currencyLink = 1, msg:match(format_currency_single)
        if not currencyLink then
          return
        end
      end

      local currencyInfo = C_CurrencyInfo.GetCurrencyInfoFromLink(currencyLink)
      local name, amountOwned, icon = currencyInfo.name, currencyInfo.quantity, currencyInfo.iconFileID
      icon = replacedTextures[icon] or icon -- replace classic honor icons

      -- format curency
      -- "%s: %s [%s] |cff798BDDx%s|r |cffFFFF00(%s)|r"
      local message = sformat(format_currency,
        _G.CURRENCY,
        ShowLootIcons()
          and sformat(format_loot_icon,
            icon,
            GetLootIconSize(),
            GetLootIconSize())
          or "",
        name,
        amountGained,
        amountOwned
      )

      -- Add the message
      x:AddMessage("loot", message, {1, 1, 1})
    end,
  ["CHAT_MSG_MONEY"] = function(msg)
      if issecretvalue(msg) then return end
      if not ShowLootMoney() then return end
      local g, s, c = tonumber(msg:match(GOLD_AMOUNT:gsub("%%d", "(%%d+)"))), tonumber(msg:match(SILVER_AMOUNT:gsub("%%d", "(%%d+)"))), tonumber(msg:match(COPPER_AMOUNT:gsub("%%d", "(%%d+)")))
      local money, o = (g and g * 10000 or 0) + (s and s * 100 or 0) + (c or 0), MONEY .. ": "

      -- TODO: Add a minimum amount of money

      if ShowColorBlindMoney() then
        o = o..(g and g.." G " or "")..(s and s.." S " or "")..(c and c.." C " or "")
      else
        o = o..C_CurrencyInfo.GetCoinTextureString(money).." "
      end

      -- This only works on english clients :\
      if msg:find("share") then o = o.."(split)" end

      x:AddMessage("loot", o, {1, 1, 0}) -- yellow
    end,
}

-- =====================================================
--                  Format Name Things
-- =====================================================

-- Changes a color table into a hex string

local function hexNameColor(t)
	if type(t) == "string" then
		return "ff"..t
	elseif not t then
		return "ffFFFFFF"
	elseif t.colorStr then -- Support Blizzard's raid colors
		return t.colorStr
	end
	return sformat("ff%2X%2X%2X", mfloor(t[1]*255+.5), mfloor(t[2]*255+.5), mfloor(t[3]*255+.5))
end

-- Checks the options you provide and outputs the correctly formated name
local function formatNameHelper(name, enableColor, color, enableCustomColor, customColor)
	if enableColor then
		if enableCustomColor then
			return "|c"..hexNameColor(customColor)..name.."|r"
		end
		return "|c"..hexNameColor(color)..name.."|r"
	end
	return "|cffFFFFFF"..name.."|r"
end

local formatNameTypes
formatNameTypes = {
	function (args, settings, isSource) -- [1] = Source/Destination Name
		local guid, name, color = isSource and args.sourceGUID or args.destGUID, isSource and args.sourceName or args.destName

		-- The event-source client has no attribution for most events (nil name) and a
		-- secret name or GUID on restricted maps: print a secret name as it is, and
		-- skip the realm strip and the class-colour lookup that would need to read it.
		if not name then return "" end
		local plainName, plainGUID = not issecretvalue(name), not issecretvalue(guid) and guid ~= nil

		if settings.removeRealmName and plainName then
			name = smatch(name, format_remove_realm) or name
		end

		if settings.enableNameColor and not settings.enableCustomNameColor then
			if args.prefix == "ENVIRONMENTAL" then
				color = x.spellColors[args.school or args.spellSchool or 1]
			else
				if plainGUID and smatch(guid, "^Player") then
					local _, class = GetPlayerInfoByGUID(guid)
					color = RAID_CLASS_COLORS[class or 0]
				end
			end
		end

		return formatNameHelper(name,
		               settings.enableNameColor,
		                        color,
		               settings.enableCustomNameColor,
		               settings.customNameColor)
	end,

	function (args, settings, isSource) -- [2] = Spell Name
		local color
		if not args.spellName then return "" end -- no spell attribution on the event-source client
			if settings.enableNameColor and not settings.enableCustomNameColor then

			-- NOTE: I don't think we want the spell school of the spell
			--       being cast. We want the spell school of the damage
			--       being done. That said, if you want to change it so
			--       that the spell name matches the type of spell it
			--       is, and not the type of damage it does, change
			--       "args.school" to "args.spellSchool".
			color = x.GetSpellSchoolColor(args.school or args.spellSchool)
		end

		return formatNameHelper(args.spellName,
		                    settings.enableSpellColor,
		                             color,
		                    settings.enableCustomSpellColor,
		                    settings.customSpellColor)
	end,

	function (args, settings, isSource) -- [3] = Source Name - Spell Name
		if args.hideCaster then
			return formatNameTypes[2](args, settings, isSource)
		end

		return formatNameTypes[1](args, settings, isSource) .. " - " .. formatNameTypes[2](args, settings, isSource)
	end,

	function (args, settings, isSource) -- [4] = Spell Name - Source Name
		if args.hideCaster then
			return formatNameTypes[2](args, settings, isSource)
		end

		return formatNameTypes[2](args, settings, isSource) .. " - " .. formatNameTypes[1](args, settings, isSource)
	end
}

-- Check to see if the name needs for be formated, if so, handle all the logistics
function x.formatName(args, settings, isSource)
	-- Event Type helper
	local index = isSource and (args.fake_sourceController or args:GetSourceController())
													or (args.fake_destinationController or args:GetDestinationController())

	local eventType = settings[index]

	-- If we have a valid event type that we can handle
	if eventType and eventType.nameType > 0 then
		local name = formatNameTypes[eventType.nameType](args, eventType, isSource)
		if name == "" then return "" end -- nothing to name (no attribution on the event-source client)
		return settings.namePrefix .. name .. settings.namePostfix
	end
	return "" -- Names not supported
end

-- =====================================================
--           Quick Partial Name Formatter
-- =====================================================

local missTypeColorLookup = {
	['MISS'] = 'missTypeMiss',
	['DODGE'] = 'missTypeDodge',
	['PARRY'] = 'missTypeParry',
	['EVADE'] = 'missTypeEvade',
	['IMMUNE'] = 'missTypeImmune',
	['DEFLECT'] = 'missTypeDeflect',
	['REFLECT'] = 'missTypeReflect',
	-- full absorbs/blocks/resists reach IncomingMiss on the event-source client
	['ABSORB'] = 'missTypeAbsorb',
	['BLOCK'] = 'missTypeBlock',
	['RESIST'] = 'missTypeResist',
}

local PARTIAL_MISS_FORMATTERS = {
	['absorbed'] = " |c%s"..(TEXT_MODE_A_STRING_RESULT_ABSORB:gsub("%%d","%%s")).."|r", -- |c%s(%s Absorbed)|r
	['blocked']  = " |c%s"..( TEXT_MODE_A_STRING_RESULT_BLOCK:gsub("%%d","%%s")).."|r", -- |c%s(%s Blocked)|r
	['resisted'] = " |c%s"..(TEXT_MODE_A_STRING_RESULT_RESIST:gsub("%%d","%%s")).."|r", -- |c%s(%s Resisted)|r
}

local PARTIAL_MISS_COLORS = {
	['absorbed'] = 'missTypeAbsorbPartial',
	['blocked']  = 'missTypeBlockPartial',
	['resisted'] = 'missTypeResistPartial',
}

local FULL_MISS_COLORS = {
	['absorbed'] = 'missTypeAbsorb',
	['blocked']  = 'missTypeBlock',
	['resisted'] = 'missTypeResist',
}

-- Label for a reduction whose amount is unknown (event-source client, see DamageIncoming)
local REDUCED_LABELS = {
	['absorbed'] = ABSORB,
	['blocked']  = BLOCK,
	['resisted'] = RESIST,
}


local function GetPartialMiss(args, settings, outgoingFrame)
	local blocked, absorbed, resisted = args.blocked or 0, args.absorbed or 0, args.resisted or 0
	if blocked > 0 or absorbed > 0 or resisted > 0 then

		-- Show only the highest partial miss
		if settings.showHighestPartialMiss then
			local maxType, color
			if blocked > absorbed then
				if blocked > resisted then maxType = 'blocked' else maxType = 'resisted' end
			else
				if absorbed > resisted then maxType = 'absorbed' else maxType = 'resisted' end
			end

			color = hexNameColor(x.LookupColorByName(args.amount > 0 and PARTIAL_MISS_COLORS[maxType] or FULL_MISS_COLORS[maxType]))
			return true, sformat(PARTIAL_MISS_FORMATTERS[maxType], color, x:Abbreviate(args[maxType], outgoingFrame))
		end

		-- Show All the partial misses that exsist
		local message, color = ""
		if absorbed > 0 then
			color = hexNameColor(x.LookupColorByName(args.amount > 0 and PARTIAL_MISS_COLORS.absorbed or FULL_MISS_COLORS.absorbed))
			message = message .. sformat(PARTIAL_MISS_FORMATTERS.absorbed, color, x:Abbreviate(absorbed, outgoingFrame))
		end

		if blocked > 0 then
			color = hexNameColor(x.LookupColorByName(args.amount > 0 and PARTIAL_MISS_COLORS.blocked or FULL_MISS_COLORS.blocked))
			message = message .. sformat(PARTIAL_MISS_FORMATTERS.blocked, color, x:Abbreviate(blocked, outgoingFrame))
		end

		if resisted > 0 then
			color = hexNameColor(x.LookupColorByName(args.amount > 0 and PARTIAL_MISS_COLORS.resisted or FULL_MISS_COLORS.resisted))
			message = message .. sformat(PARTIAL_MISS_FORMATTERS.resisted, color, x:Abbreviate(resisted, outgoingFrame))
		end

		return true, message
	else
		return false, ""
	end
end



-- =====================================================
--               The New Combat Handlers
-- =====================================================
local CombatEventHandlers = {
	["ShieldOutgoing"] = function (args)
		local buffIndex = x.findBuffIndex(args.destName, args.spellName)
		if not buffIndex then return end
		local settings, value = x.db.profile.frames['outgoing'], select(16, UnitBuff(args.destName, buffIndex))
		if not value or value <= 0 then return end

		-- Keep track of spells that go by
		if TrackSpells() then x.spellCache.spells[args.spellId] = true end

		if not ShowOutAbsorbs() then return end

		-- Filter Ougoing Healing Spell or Amount
		if IsSpellFiltered(args.spellId) or FilterOutgoingHealing(args.amount) then return end

		-- Create the message
		local message = x:Abbreviate(value, 'outgoing')

		message = x:GetSpellTextureFormatted(args.spellId,
			                                   message,
			    x.db.profile.frames['outgoing'].iconsEnabled and x.db.profile.frames['outgoing'].iconsSize or -1,
          x.db.profile.frames['outgoing'].spacerIconsEnabled,
			    x.db.profile.frames['outgoing'].fontJustify)

		-- Add names
		message = message .. x.formatName(args, settings.names, true)

		x:AddMessage('outgoing', message, 'shieldOut')
	end,

	["HealingOutgoing"] = function (args)
		local spellName, spellSchool = args.spellName, args.spellSchool
		local spellID, isHoT, amount, overhealing, merged = args.spellId, args.prefix == "SPELL_PERIODIC", args.amount, args.overhealing

		-- Keep track of spells that go by
		if TrackSpells() then x.spellCache.spells[spellID] = true end

		if not ShowHealing() then return end

		-- Check to see if this is a HoT
		if isHoT and not ShowHots() then return end

		-- Filter Ougoing Healing Spell or Amount
		if IsSpellFiltered(spellID) or FilterOutgoingHealing(amount) then return end

		-- Filter Overhealing
		if ShowOutgoingOverHealing() then
			if IsOverhealingSubtracted() then
				amount = amount - overhealing
			end
		else
			amount = amount - overhealing
			overhealing = 0
			if amount < 1 then return end
		end

		-- Figure out which frame and color to output
		local outputFrame, outputColor, critical = "outgoing", "healingOut", args.critical
		if critical then
			outputFrame = "critical"
			outputColor = "healingOutCritical"
		end

		-- Get the settings for the correct output frame
		local settings = x.db.profile.frames[outputFrame]

		-- HoTs only have one color
		if isHoT then outputColor = "healingOutPeriodic"end

		-- Condensed Critical Merge
		if MergeSpells() then
			merged = true
			if critical then
				if MergeCriticalsByThemselves() then
					x:AddSpamMessage(outputFrame, spellID, amount, outputColor, nil, nil, "spellName", spellName, "spellSchool", spellSchool, "destinationController", args:GetDestinationController())
					return
				elseif MergeCriticalsWithOutgoing() then
					x:AddSpamMessage("outgoing", spellID, amount, outputColor, nil, nil, "spellName", spellName, "spellSchool", spellSchool, "destinationController", args:GetDestinationController())
				elseif MergeHideMergedCriticals() then
					x:AddSpamMessage("outgoing", spellID, amount, outputColor, nil, nil, "spellName", spellName, "spellSchool", spellSchool, "destinationController", args:GetDestinationController())
					return
				end
			else
				x:AddSpamMessage(outputFrame, spellID, amount, outputColor, nil, nil, "spellName", spellName, "spellSchool", spellSchool, "destinationController", args:GetDestinationController())
				return
			end
		end

		if args.event == "SPELL_PERIODIC_HEAL" then
			xCTFormat:SPELL_HEAL(outputFrame, spellID, amount, overhealing, critical, merged, args, settings, "healingOutPeriodic")
		elseif args.event == "SPELL_HEAL" then
			xCTFormat:SPELL_HEAL(outputFrame, spellID, amount, overhealing, critical, merged, args, settings, "healingOut")
		end
	end,

	["DamageOutgoing"] = function (args)
		local message, settings
		local spellName, spellSchool = args.spellName, args.spellSchool
		local critical, spellID, amount = args.critical, args.spellId, args.amount
		local isEnvironmental, isSwing, isAutoShot, isDoT = args.prefix == "ENVIRONMENTAL", args.prefix == "SWING", spellID == 75, args.prefix == "SPELL_PERIODIC"
		local outputFrame, outputColorType = "outgoing"

		-- Keep track of spells that go by (Don't track Swings or Environmental damage)
		if not isEnvironmental and not isSwing and TrackSpells() then x.spellCache.spells[spellID] = true end

		if not ShowDamage() then return end

		-- Check to see if this is a HoT
		if isDoT and not ShowDots() then return end

		if isSwing and not args:IsSourceMyPet() and not args:IsSourceMyVehicle() then
			if critical and not ShowAutoAttack_Outgoing() then return end
			if not critical and not ShowAutoAttack_Critical() then return end
		end

		-- Filter Ougoing Damage Spell or Amount
		if IsSpellFiltered(spellID) or FilterOutgoingDamage(amount) then return end

		-- Check to see if my pet is doing things
		if args:IsSourceMyPet() then
			if isSwing and not ShowPetAutoAttack_Outgoing() then return end
			if MergePetAttacks() then
				local icon = x.GetPetTexture() or ""
				x:AddSpamMessage(outputFrame, icon, amount, x.db.profile.spells.mergePetColor, 6, nil, "auto", spellID == KILLCOMMAND_ID and L_KILLCOMMAND or L_AUTOATTACK, "destinationController", args:GetDestinationController())
				return
			end
			if not ShowPetCrits() then
				critical = nil -- stupid spam fix for hunter pets
			end
			if isSwing then
				spellID = 0 -- this will get fixed later
			end
		end

		if args:IsSourceMyVehicle() then
			if not ShowVehicleDamage() then return end
			if isSwing and not ShowPetAutoAttack_Outgoing() then return end
			if not ShowPetCrits() then
				critical = nil -- stupid spam fix for hunter pets
			end
			if isSwing then
				spellID = 0 -- this will get fixed later
			end
		end

		-- Check for Critical Swings
		if critical then
			if (isSwing or isAutoShot) and ShowAutoAttack_Critical() then
				outputFrame = 'critical'
			elseif not isSwing and not isAutoShot then
				outputFrame = 'critical'
			end
			-- Play critical hit sound
			PlaySoundAlert("criticalHit")
		end

		-- Lookup the color
		if isSwing or isAutoShot then
			outputColorType = critical and 'meleeCrit' or 'melee'
		end

		local outputColor = x.GetSpellSchoolColor(spellSchool, outputColorType)

		if (isSwing and MergeMeleeSwings()) or (isAutoShot and MergeRangedAttacks()) then
			if outputFrame == "critical" then
				if MergeCriticalsByThemselves() then
					x:AddSpamMessage(outputFrame, spellID, amount, outputColor, 6, nil, "auto", L_AUTOATTACK, "destinationController", args:GetDestinationController())
					return
				elseif MergeCriticalsWithOutgoing() then
					x:AddSpamMessage("outgoing", spellID, amount, outputColor, 6, nil, "auto", L_AUTOATTACK, "destinationController", args:GetDestinationController())
				elseif MergeHideMergedCriticals() then
					x:AddSpamMessage("outgoing", spellID, amount, outputColor, 6, nil, "auto", L_AUTOATTACK, "destinationController", args:GetDestinationController())
					return
				end
			else
				x:AddSpamMessage(outputFrame, spellID, amount, outputColor, 6, nil, "auto", L_AUTOATTACK, "destinationController", args:GetDestinationController())
				return
			end
		elseif not isSwing and not isAutoShot and MergeSpells() then
			if critical then
				if MergeCriticalsByThemselves() then
					x:AddSpamMessage(outputFrame, spellID, amount, outputColor, nil, nil, "spellName", spellName, "spellSchool", spellSchool, "destinationController", args:GetDestinationController())
					return
				elseif MergeCriticalsWithOutgoing() then
					x:AddSpamMessage("outgoing", spellID, amount, outputColor, nil, nil, "spellName", spellName, "spellSchool", spellSchool, "destinationController", args:GetDestinationController())
				elseif MergeHideMergedCriticals() then
					x:AddSpamMessage("outgoing", spellID, amount, outputColor, nil, nil, "spellName", spellName, "spellSchool", spellSchool, "destinationController", args:GetDestinationController())
					return
				end
			else
				-- args:GetSourceController() / args:GetDestinationController()
				x:AddSpamMessage(outputFrame, spellID, amount, outputColor, nil, nil, "spellName", spellName, "spellSchool", spellSchool, "destinationController", args:GetDestinationController())
				return
			end
		end

		if critical and (not (isSwing or isAutoShot) or ShowAutoAttack_Critical()) then
			settings = x.db.profile.frames['critical']
			if not (isSwing or isAutoShot) or PrefixAutoAttack_Critical() then
				message = sformat(format_crit, x.db.profile.frames['critical'].critPrefix,
				                               x:Abbreviate(amount,'critical'),
				                               x.db.profile.frames['critical'].critPostfix)
			else
				message = x:Abbreviate(amount, 'critical')
			end
		else
			settings = x.db.profile.frames['outgoing']
			message = x:Abbreviate(amount, 'outgoing')
		end

		-- Add the Partial Miss Types
		if ShowPartialMisses() then
			local hasPartialMiss, formattedMessage = GetPartialMiss(args, settings, critical and 'critical' or 'outgoing')
			if hasPartialMiss then
				message = message .. formattedMessage
			end
		end

		-- Add names
		message = message .. x.formatName(args, settings.names)

		-- Add Icons
		message = x:GetSpellTextureFormatted( spellID,
		                                      message,
		     x.db.profile.frames[outputFrame].iconsEnabled and x.db.profile.frames[outputFrame].iconsSize or -1,
		     x.db.profile.frames[outputFrame].spacerIconsEnabled,
		     x.db.profile.frames[outputFrame].fontJustify )

		x:AddMessage(outputFrame, message, outputColor)
	end,

	["DamageIncoming"] = function (args)
		local message
		local settings = x.db.profile.frames["damage"]

		-- Keep track of spells that go by
		if args.spellId and TrackSpells() then x.spellCache.damage[args.spellId] = true end

		if args.spellId and IsDamageFiltered(args.spellId) then return end

		-- Check for resists
		if ShowResistances() then
			if FilterIncomingDamage(args.amount + (args.resisted or 0) + (args.blocked or 0) + (args.absorbed or 0)) then return end

			local resistedAmount, resistType, color

			-- Check for resists (full and partials)
			if (args.resisted or 0) > 0 then
				resistType, resistedAmount = RESIST, args.amount > 0 and args.resisted
				color = resistedAmount and 'missTypeResist' or 'missTypeResistPartial'
			elseif (args.blocked or 0) > 0 then
				resistType, resistedAmount = BLOCK, args.amount > 0 and args.blocked
				color = resistedAmount and 'missTypeBlock' or 'missTypeBlockPartial'
			elseif (args.absorbed or 0) > 0 then
				resistType, resistedAmount = ABSORB, args.amount > 0 and args.absorbed
				color = resistedAmount and 'missTypeAbsorb' or 'missTypeAbsorbPartial'
			end

			if resistType then
				-- Craft the new message (if is partial)
				if resistedAmount then
					-- format_resist: "-%s |c%s(%s %s)|r"
					color = hexNameColor(x.LookupColorByName(color))
					message = sformat(format_resist, x:Abbreviate(args.amount, 'damage'), color, resistType, x:Abbreviate(resistedAmount, 'damage'))
				else
					-- It was a full resist
					message = resistType	-- TODO: Add an option to still see how much was reisted on a full resist
				end
			elseif args.reducedBy then
				-- Event-source client: the hit was reduced (BLOCK_REDUCED) but the amount taken
				-- off is not in the event, so the suffix names the reduction without a number.
				-- format_reduced: "-%s |c%s(%s)|r"
				color = hexNameColor(x.LookupColorByName(PARTIAL_MISS_COLORS[args.reducedBy] or 'missTypeBlockPartial'))
				message = sformat(format_reduced, x:Abbreviate(args.amount, 'damage'), color, REDUCED_LABELS[args.reducedBy] or args.reducedBy)
			end
		else
			if FilterIncomingDamage(args.amount) then return end
		end

		-- If this is not a resist, then lets format it as normal
		if not message then
			-- Format Criticals and also abbreviate values
			if args.critical then
				-- Play incoming critical sound
				PlaySoundAlert("incomingCrit")
				message = sformat(format_crit, x.db.profile.frames['damage'].critPrefix,
				                               x:Abbreviate(-args.amount, 'damage'),
				                               x.db.profile.frames['damage'].critPostfix)
			else
				message = x:Abbreviate(-args.amount, 'damage')
			end
		end

		local colorOverride
		if args.spellSchool == 1 then
			colorOverride = args.critical and 'damageTakenCritical' or 'damageTaken'
		else
			colorOverride = args.critical and 'spellDamageTakenCritical' or 'spellDamageTaken'
		end

		--[[if MergeSpells() then
			x:AddSpamMessage('damage', args.spellId, args.amount, colorOverride, nil, nil, "spellName", spellName, "spellSchool", spellSchool, "sourceController", args:GetSourceController())
			return
		end]]

		-- Add names
		message = message .. x.formatName(args, settings.names, true)

		-- Add Icons (Hide Auto Attack icons)
		if args.prefix ~= "SWING" or ShowIncomingAutoAttackIcons() then
			message = x:GetSpellTextureFormatted(args.spellId,
			                                     message,
			       x.db.profile.frames['damage'].iconsEnabled and x.db.profile.frames['damage'].iconsSize or -1,
			       x.db.profile.frames['damage'].spacerIconsEnabled,
			       x.db.profile.frames['damage'].fontJustify)
		else
			message = x:GetSpellTextureFormatted(nil,
			                                     message,
			       x.db.profile.frames['damage'].iconsEnabled and x.db.profile.frames['damage'].iconsSize or -1,
			       x.db.profile.frames['damage'].spacerIconsEnabled,
			       x.db.profile.frames['damage'].fontJustify)
		end

		-- Output message
		x:AddMessage('damage', message, x.GetSpellSchoolColor(args.spellSchool, colorOverride))
	end,

	["ShieldIncoming"] = function (args)
		local buffIndex = x.findBuffIndex("player", args.spellName)
		if not buffIndex then return end
		local settings, value = x.db.profile.frames['healing'], select(16, UnitBuff("player", buffIndex))
		if not value or value <= 0 then return end

		if TrackSpells() then x.spellCache.healing[args.spellId] = true end

		if IsHealingFiltered(args.spellId) then return end

		-- Create the message
		local message = sformat(format_gain, x:Abbreviate(value, "healing"))

		message = x:GetSpellTextureFormatted(args.spellId,
			                                   message,
			    x.db.profile.frames['healing'].iconsEnabled and x.db.profile.frames['healing'].iconsSize or -1,
          x.db.profile.frames['healing'].spacerIconsEnabled,
			    x.db.profile.frames['healing'].fontJustify)

		-- Add names
		message = message .. x.formatName(args, settings.names, true)

		x:AddMessage('healing', message, 'shieldTaken')
	end,

	["HealingIncoming"] = function (args)
		local amount, isHoT = args.amount, args.prefix == "SPELL_PERIODIC"
		local color = isHoT and "healingTakenPeriodic" or args.critical and "healingTakenCritical" or "healingTaken"
		local settings = x.db.profile.frames["healing"]

		if args.spellId and TrackSpells() then x.spellCache.healing[args.spellId] = true end

		-- No spell (event-source client): nothing for the spell filter to match, so a
		-- whitelist must not hide every heal.
		if args.spellId and IsHealingFiltered(args.spellId) then return end

		-- Adjust the amount based on overheal settings
		local overhealing = args.overhealing
		if ShowOverHealing() then
			if IsIncomingOverHealSubtracted() then
				amount = amount - overhealing
			end
		else
			amount = amount - overhealing
			overhealing = 0
			if amount < 1 then return end
		end

		-- Don't show healing that gets absorbed by a debuff or mechanic
		if HideAbsorbedHealing() then
			amount = amount - args.absorbed
		end

		-- Filter out small amounts
		if amount <= 0 or FilterIncomingHealing(amount) then return end

		-- The event-source client names no healer, so "show only my heals" has nothing
		-- to test against and is left out there (the option is greyed).
		if ShowOnlyMyHeals() and not args.isPlayer and not useEventSources then
			if ShowOnlyMyPetsHeals() and args:IsSourceMyPet() then
				-- If its the pet, then continue
			else
				return
			end
		end

		-- format_gain = "+%s"
		local message = sformat(format_gain, x:Abbreviate(amount, "healing"))

		-- Append formatted overheal amount
		if overhealing > 0 and IsIncomingOverHealFormatted() then
			message = message .. FormatIncomingOverhealing(x:Abbreviate(overhealing, "healing"))
		end

		if MergeIncomingHealing() then
			-- sourceName travels separately from the merge key: the key falls back to a
			-- placeholder when the event named no healer, and the merger must not print it.
			x:AddSpamMessage("healing", args.sourceName or "Unknown Source Name", amount, "healingTaken", 5, nil, "sourceName", args.sourceName, "sourceGUID", args.sourceGUID, "sourceController", args:GetSourceController())
		else
			-- Add names
			message = message .. x.formatName(args, settings.names, true)

			-- Add the icon
			message = x:GetSpellTextureFormatted(args.spellId,
			                                          message,
			           x.db.profile.frames['healing'].iconsEnabled and x.db.profile.frames['healing'].iconsSize or -1,
			           x.db.profile.frames['healing'].spacerIconsEnabled,
			           x.db.profile.frames['healing'].fontJustify)

			x:AddMessage("healing", message, color)
		end
	end,

	["AuraIncoming"] = function (args)

		-- Some useful information about the event
		local isBuff, isGaining = args.auraType == "BUFF", args.suffix == "_AURA_APPLIED" or args.suffix == "_AURA_APPLIED_DOSE"

		-- Track the aura
		if TrackSpells() then x.spellCache[isBuff and 'buffs' or 'debuffs'][args.spellName]=true end

		if isBuff then
			-- Stop if we're not showing buffs _or_ the spell's name is filtered
			if not ShowBuffs() or IsBuffFiltered(args.spellName) then return end
		else -- Aura is debuff
			-- Stop if we're not showing debuffs _or_ the spell's name is filtered
			if not ShowDebuffs() or IsDebuffFiltered(args.spellName) then return end
		end

		-- Begin constructing the event message and color
		local color, message
		if isGaining then
			message = sformat(format_gain, args.spellName)
			color = isBuff and 'buffsGained' or 'debuffsGained'
		else
			message = sformat(format_fade, args.spellName)
			color = isBuff and 'buffsFaded' or 'debuffsFaded'
		end

		-- Add the icon
		message = x:GetSpellTextureFormatted(args.spellId,
		                                          message,
		           x.db.profile.frames['general'].iconsEnabled and x.db.profile.frames['general'].iconsSize or -1,
		           x.db.profile.frames['general'].spacerIconsEnabled,
		           x.db.profile.frames['general'].fontJustify)

		x:AddMessage('general', message, color)
	end,

	["KilledUnit"] = function (args)
		if not ShowPartyKill() then return end

		-- Play killing blow sound
		PlaySoundAlert("killingBlow")

		local color = 'killingBlow'
		if args.destGUID and not issecretvalue(args.destGUID) then
			local class = select(2, GetPlayerInfoByGUID(args.destGUID))
			if RAID_CLASS_COLORS[class] then
				color = RAID_CLASS_COLORS[class]
			end
		end

		x:AddMessage('general', sformat(format_dispell, XCT_KILLED, args.destName), color)
	end,

	["InterruptedUnit"] = function (args)
		if not ShowInterrupts() then return end

		-- Create and format the message
		local message = sformat(format_dispell, INTERRUPTED, args.extraSpellName)

		-- Add the icon
		message = x:GetSpellTextureFormatted(args.extraSpellId,
		                                          message,
		           x.db.profile.frames['general'].iconsEnabled and x.db.profile.frames['general'].iconsSize or -1,
		           x.db.profile.frames['general'].spacerIconsEnabled,
		           x.db.profile.frames['general'].fontJustify)

		x:AddMessage('general', message, 'interrupts')
	end,

	["OutgoingMiss"] = function (args)
		local message, spellId = _G["COMBAT_TEXT_"..args.missType], args.spellId

		-- If this is a melee swing, it could also be our pets
		if args.prefix == 'SWING' then
			if not ShowAutoAttack_Outgoing() then return end
			if args:IsSourceMyPet() then
				spellId = PET_ATTACK_TEXTURE
			else
				spellId = 6603
			end
		end

		-- Check for filtered immunes
		if args.missType == "ABSORB" and not ShowAbsorbs() then return end
		if args.missType == "IMMUNE" and not ShowImmunes() then return end
		if args.missType ~= "IMMUNE" and not ShowMisses() then return end

		-- Check if spell is filtered
		if IsSpellFiltered(spellId) then return end

		-- Add Icons
		message = x:GetSpellTextureFormatted(spellId,
		                                     message,
		     x.db.profile.frames['outgoing'].iconsEnabled and x.db.profile.frames['outgoing'].iconsSize or -1,
		     x.db.profile.frames['outgoing'].spacerIconsEnabled,
		     x.db.profile.frames['outgoing'].fontJustify)

		x:AddMessage('outgoing', message, 'misstypesOut')
	end,

	["IncomingMiss"] = function (args)
		if not ShowMissTypes() then return end

		-- Check if incoming spell is filtered
		if args.spellId and IsDamageFiltered(args.spellId) then return end

		local message = _G["COMBAT_TEXT_"..args.missType] or _G[args.missType] or args.missType

		-- Add Icons
		message = x:GetSpellTextureFormatted(args.spellId,
		                                          message,
		          x.db.profile.frames['damage'].iconsEnabled and x.db.profile.frames['damage'].iconsSize or -1,
		          x.db.profile.frames['damage'].spacerIconsEnabled,
		          x.db.profile.frames['damage'].fontJustify)

		x:AddMessage('damage', message, missTypeColorLookup[args.missType] or 'misstypesOut')
	end,

	["SpellDispel"] = function (args)
		if not ShowDispells() then return end

		local color = args.auraType == 'BUFF' and 'dispellBuffs' or 'dispellDebuffs'
		local message = sformat(format_dispell, XCT_DISPELLED, args.extraSpellName)

		-- Add Icons
		message = x:GetSpellTextureFormatted(args.extraSpellId,
		                                          message,
		           x.db.profile.frames['general'].iconsEnabled and x.db.profile.frames['general'].iconsSize or -1,
               x.db.profile.frames['general'].spacerIconsEnabled,
		           x.db.profile.frames['general'].fontJustify)

		if MergeDispells() then
			x:AddSpamMessage('general', args.extraSpellName, message, color, 0.5)
		else
			x:AddMessage('general', message, color)
		end
	end,

	["SpellStolen"] = function (args)
		if not ShowDispells() then return end
		local message = sformat(format_dispell, XCT_STOLE, args.extraSpellName)

		-- Add Icons
		message = x:GetSpellTextureFormatted(args.extraSpellId,
		                                          message,
		           x.db.profile.frames['general'].iconsEnabled and x.db.profile.frames['general'].iconsSize or -1,
               x.db.profile.frames['general'].spacerIconsEnabled,
		           x.db.profile.frames['general'].fontJustify)

		x:AddMessage('general', message, 'dispellStolen')
	end,

	["SpellEnergize"] = function (args)
		local amount, energy_type = mfloor(args.amount), x.POWER_LOOKUP[args.powerType]
		if not energy_type then
		    -- print('xct: unknown SpellEnergize power type: ' .. args.powerType)
		    return
		end
		if not ShowEnergyGains() then return end
		-- SPELL_PERIODIC_ENERGIZE reaches this handler as prefix "SPELL_PERIODIC"
		-- with suffix "_ENERGIZE", so the periodic toggle is applied here rather
		-- than in a separate handler.
		if args.prefix == "SPELL_PERIODIC" and not ShowPeriodicEnergyGains() then return end
		if FilterPlayerPower(mabs(tonumber(amount))) then return end
		if IsResourceDisabled( energy_type, amount ) then return end

		local color
		local energy_name = _G[energy_type]
		if energy_type == "BALANCE" then
			if amount > 0 then
				color = x.LookupColorByName("color_BALANCE_positive")
				energy_name = BALANCE_POSITIVE_ENERGY
			elseif amount < 0 then
				color = x.LookupColorByName("color_BALANCE_negative")
				amount = -amount
				energy_name = BALANCE_NEGATIVE_ENERGY
			end
		else
			color = x.LookupColorByName("color_" .. energy_type )
		end

		local message = x:Abbreviate( amount, "power" )

		-- Default Color will be white
		if not color then
			color = {1,1,1}
		end
		x:AddMessage("power", sformat(format_energy, message, ShowEnergyTypes() and energy_name or ""), color)
	end,

	["ExtraAttacks"] = function (args)
		if not ShowReactives() then return end

		local spellName = args.spellName
		if not spellName then return end

		-- Respect the proc filter system
		if TrackSpells() then x.spellCache.procs[spellName] = true end
		if IsProcFiltered(spellName) then return end

		local message = spellName
		local iconSize = x.db.profile.frames["procs"].iconsSize

		-- Add Icons
		local icon = C_Spell.GetSpellTexture(args.spellId)
		if icon and x.db.profile.frames["procs"].iconsEnabled then
			if x.db.profile.frames["procs"].fontJustify == "LEFT" then
				message = sformat(format_spell_icon, icon, iconSize, iconSize) .. "  " .. message
			else
				message = message .. sformat(format_spell_icon, icon, iconSize, iconSize)
			end
		end

		x:AddMessage("procs", message, "spellProc")
	end,
}

-- modules/sources.lua feeds these directly on the event-source client
x.CombatEventHandlers = CombatEventHandlers
x.PlaySoundAlert = PlaySoundAlert
x.hexNameColor = hexNameColor

local BuffsOrDebuffs = {
	["_AURA_APPLIED"] = true,
	["_AURA_REMOVED"] = true,
	["_AURA_APPLIED_DOSE"] = true,
	["_AURA_REMOVED_DOSE"] = true,
	--["_AURA_REFRESH"] = true, -- I dont know how we should support this
}

-- TBC Absorb Spell List
local AbsorbList = {
	-- Mage
	[11426] = true,  -- Ice Barrier

	-- Priest
	[17] = true,     -- Power Word: Shield
}

function x.CombatLogEvent (args)
	if args:IsSourceMyPet() and args.spellId == KILLCOMMAND_ID and ShowKillCommand() then
		args.isPlayer = true
	end

	-- Fallback: xCombatParser's playerGUID can be nil if PLAYER_ENTERING_WORLD
	-- fires before the library is fully initialized. Cross-check against x.player.guid.
	local isPlayer = args.isPlayer or (x.player.guid ~= nil and x.player.guid == args.sourceGUID)
	local atPlayer = args.atPlayer or (x.player.guid ~= nil and x.player.guid == args.destGUID)

	-- Is the source someone we care about?
	if isPlayer or args:IsSourceMyVehicle() or ShowPetDamage() and args:IsSourceMyPet() then
		if args.suffix == "_HEAL" then
			CombatEventHandlers.HealingOutgoing(args)

		elseif args.suffix == "_DAMAGE" then
			CombatEventHandlers.DamageOutgoing(args)

		elseif args.suffix == '_MISSED' then
			CombatEventHandlers.OutgoingMiss(args)

		elseif args.event == 'PARTY_KILL' then
			CombatEventHandlers.KilledUnit(args)

		elseif args.event == 'SPELL_INTERRUPT' then
			CombatEventHandlers.InterruptedUnit(args)

		elseif args.event == 'SPELL_DISPEL' then
			CombatEventHandlers.SpellDispel(args)

		elseif args.event == 'SPELL_STOLEN' then
			CombatEventHandlers.SpellStolen(args)

		elseif (args.suffix == "_AURA_APPLIED" or args.suffix == "_AURA_REFRESH") and AbsorbList[args.spellId] then
			CombatEventHandlers.ShieldOutgoing(args)

		elseif args.suffix == "_EXTRA_ATTACKS" then
			CombatEventHandlers.ExtraAttacks(args)

		end
	end

	-- Is the destination someone we care about?
	if atPlayer or args:IsDestinationMyVehicle() then
		if args.suffix == "_HEAL" then
			CombatEventHandlers.HealingIncoming(args)

		elseif args.suffix == "_DAMAGE" then
			CombatEventHandlers.DamageIncoming(args)

		elseif args.suffix == "_MISSED" then
			CombatEventHandlers.IncomingMiss(args)

		elseif args.event == 'SPELL_DISPEL' then
			if ShowDispells() then
				local message = args.sourceName .. " dispelled:"

				if GetLocale() == "koKR" then message = args.sourceName .. " 무효화:" end
				if GetLocale() == "zhCN" then message = args.sourceName .. " 驱散:" end

				message = x:GetSpellTextureFormatted(args.extraSpellId,
				                                     message,
				      x.db.profile.frames['general'].iconsEnabled and x.db.profile.frames['general'].iconsSize or -1,
				      x.db.profile.frames['general'].spacerIconsEnabled,
				      x.db.profile.frames['general'].fontJustify)

				x:AddMessage('general', message, "dispellDebuffs")
			end

		elseif (args.suffix == "_AURA_APPLIED" or args.suffix == "_AURA_REFRESH") and AbsorbList[args.spellId] then
			CombatEventHandlers.ShieldIncoming(args)
		elseif args.suffix == "_ENERGIZE" then
			CombatEventHandlers.SpellEnergize(args)

		end
	end

	-- Player Auras
	if atPlayer and BuffsOrDebuffs[args.suffix] then
		CombatEventHandlers.AuraIncoming(args)
	end
end

function x.findBuffIndex(unitName, spellName)
	if not UnitBuff then return false end -- no UnitBuff on the mainline engine; the callers are combat-log only
	for i = 1, 40 do

		-- TODO: Keep if we want to change this to find SpellID index
		-- buffName, _, _, _, _, _, _, _, _ , spellId = UnitBuff(unitName, i)

		if UnitBuff(unitName, i) == spellName then
			return i
		end
	end
	return false
end

function x.GetUnitAura(unit, spell, filter)
	if filter and not filter:upper():find("FUL") then
		filter = filter.."|HELPFUL"
	end
	if not UnitAura then
		-- Mainline engine: aura data is a table, readable only while auras are not secret
		-- (out of combat on Forever); a read attempted in combat is an API error, not a secret.
		if not C_UnitAuras or (C_Secrets and C_Secrets.ShouldAurasBeSecret and C_Secrets.ShouldAurasBeSecret()) then return end
		if issecretvalue(spell) then return end
		local data
		if type(spell) == "number" then
			data = unit == "player" and C_UnitAuras.GetPlayerAuraBySpellID(spell) or nil
		else
			data = C_UnitAuras.GetAuraDataBySpellName(unit, spell, filter)
		end
		if not data then return end
		return data.name, data.icon, data.applications, data.dispelName, data.duration, data.expirationTime, data.sourceUnit, data.isStealable, data.nameplateShowPersonal, data.spellId
	end
	for i = 1, 40 do
		local name, _, _, _, _, _, _, _, _, spellId = UnitAura(unit, i, filter)
		if not name then return end
		if spell == spellId or spell == name then
			return UnitAura(unit, i, filter)
		end
	end
end
