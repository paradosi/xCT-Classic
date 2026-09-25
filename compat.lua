--[[ xCT+ TBC Anniversary Classic
     Author: paradosi-Dreamscythe
     MIT License

     COMPATIBILITY SHIMS. Loaded FIRST, before libs/ -- see include.xml.

     Fills in APIs that Classic Era and TBC Anniversary lack but the addon (or
     a vendored library) expects. Every shim is guarded so a client that
     provides the real thing keeps it.

     THE RULE THIS FILE EXISTS TO ENFORCE, AND ONCE BROKE:
     because this loads before libs/, anything defined here WINS against a
     library that installs itself only into an empty slot. Until 4.7.4 this
     file installed byte-based string.utf8* stubs, which made libs/UTF8 skip
     its real multi-byte implementations entirely -- silently corrupting every
     non-ASCII locale. Before adding a shim, check no vendored library already
     provides it. When in doubt, shim nothing.
]]

-- No C_Spell / C_Item / C_AddOns / C_CurrencyInfo / Enum.PowerType shims:
-- TBC Anniversary and Classic Era have all of them natively (checked against
-- each client's API index, 2026-11-05), so the wrappers that used to be here
-- never ran. A GetSpecializationInfo stub was removed too: nothing here used
-- it, and a global by that name on Classic misleads other addons that test
-- for it to detect Retail.

local _, addon = ...

-- =====================================================
-- Client capability flags
-- =====================================================
-- WoW: Forever (interface 16001) runs the mainline 12.x engine on vanilla data: unit
-- health, power, auras in combat and every COMBAT_TEXT_UPDATE payload are secret
-- values, and the combat log is closed to addons. Classic Era and TBC Anniversary have
-- neither restriction. Everything downstream branches on addon.useEventSources rather
-- than on the interface number, so a client that gains or loses a capability is
-- handled by the capability, not by its version. See doc/forever-support.md, section 6.
local hasSecrets = (C_Secrets and C_Secrets.HasSecretRestrictions and C_Secrets.HasSecretRestrictions()) or false
local hasCombatLog = CombatLogGetCurrentEventInfo ~= nil
    or (C_CombatLog ~= nil and C_CombatLog.GetCurrentEventInfo ~= nil)
addon.hasSecrets = hasSecrets
addon.useEventSources = hasSecrets or not hasCombatLog

-- Secret-value predicates: the real globals on Forever, constant false elsewhere, so
-- every guard in the modules reads the same on all three clients.
addon.issecretvalue = issecretvalue or function() return false end
addon.issecrettable = issecrettable or function() return false end

-- Mainline dropped the SetDesaturation global (classic keeps it in UIParent.lua); the
-- vendored AceGUI-3.0 r41 CheckBox widget still calls it for every disabled checkbox.
-- No vendored library defines it, so a shim here cannot shadow one.
if not SetDesaturation then
    function SetDesaturation(texture, desaturation)
        texture:SetDesaturated(desaturation)
    end
end


-- Spell school bitmasks. Some Classic clients do not expose these, and
-- config/profile.lua needs them at load time to key its per-school colours.
-- Values from FrameXML/CombatFeedback.lua. Filled in only where missing, so a
-- client that does define them keeps its own.
SCHOOL_MASK_NONE     = SCHOOL_MASK_NONE     or 0x00
SCHOOL_MASK_PHYSICAL = SCHOOL_MASK_PHYSICAL or 0x01
SCHOOL_MASK_HOLY     = SCHOOL_MASK_HOLY     or 0x02
SCHOOL_MASK_FIRE     = SCHOOL_MASK_FIRE     or 0x04
SCHOOL_MASK_NATURE   = SCHOOL_MASK_NATURE   or 0x08
SCHOOL_MASK_FROST    = SCHOOL_MASK_FROST    or 0x10
SCHOOL_MASK_SHADOW   = SCHOOL_MASK_SHADOW   or 0x20
SCHOOL_MASK_ARCANE   = SCHOOL_MASK_ARCANE   or 0x40

-- NOTE: Do not shim string.utf8* here. libs/UTF8 provides real, multi-byte-aware
-- implementations and installs them only when the slot is empty ("if not
-- string.utf8len"). Because this file loads BEFORE libs/, any stub written here
-- permanently wins and silently disables that library -- which corrupts the
-- non-ASCII locales (zhCN is shipped) that the utf8.sub/upper calls in
-- modules/combattext.lua depend on.
