-- HekiLight
-- Wraps Blizzard's Rotation Assistant and displays its
-- current suggestion as a movable, skinnable icon overlay.
--
-- Key APIs used (Midnight 12.0+):
--   C_ActionBar.HasAssistedCombatActionButtons()     → bool
--   C_ActionBar.FindAssistedCombatActionButtons()    → slotID[]
--   C_ActionBar.IsAssistedCombatAction(slotID)       → bool
--   C_AssistedCombat.GetNextCastSpell(false)         → spellID  (primary suggestion)
--   C_AssistedCombat.GetRotationSpells()             → {spellID, ...}  (full queue)
--   C_Spell.GetSpellCooldown(spellID)                → cooldown info (pcall-guarded; secret values)

HekiLightST = {}  -- shared-state namespace for Settings.lua (EPIC-11)

local ADDON_NAME = "HekiLight"
local L = HekiLightLocale  -- populated by Locale.lua (loaded before this file)
local DEBUG = false  -- toggle with /hkl debug

local function Log(...)
    if DEBUG then print("|cff88ccffHekiLight [DBG]:|r", ...) end
end

-- Forward declarations needed by DLog (defined here so DLog can close over them;
-- InitDB() re-points sessionLog at HekiLightDB.sessionLog after ADDON_LOADED).
local sessionLog      = {}
local lastLogSuggID   = nil
local lastSlotSpellID   = {}  -- [slotIndex] = last spellID logged for that slot (change-detect)
local lastSkippedAlertID = nil  -- last currentAlertSpellID logged as SKIPPED (change-detect)
local lastOverrideLogID  = {}   -- [baseSpellID] = effectiveID last logged as OVERRIDE for secondary slots
local lastRawSuggID      = nil  -- last spellID logged as RAW_SUGG (change-detect)

-- Session event recorder — logs significant state changes (not every tick) to
-- HekiLightDB.sessionLog so they survive until the next /reload.
-- Read them with /hkl log [N] or by opening the SavedVariables file directly.
local MAX_LOG = 500
local function DLog(tag, msg)
    if #sessionLog >= MAX_LOG then table.remove(sessionLog, 1) end
    sessionLog[#sessionLog + 1] = string.format("T=%.2f [%s] %s", GetTime(), tag, msg or "")
end

-- ── Defaults ────────────────────────────────────────────────────────────────

local DEFAULTS = {
    x              = 0,
    y              = 0,       -- screen center; use /hkl unlock to reposition
    iconSize       = 64,
    iconSpacing    = 8,       -- pixel gap between icon slots
    numSuggestions = 3,       -- number of spell icon slots to display (1–5)
    scale          = 1.0,
    locked         = false,
    showKeybind    = true,
    showOutOfRange = true,
    showProcGlow   = true,    -- pulse border gold when the suggested spell has an active proc glow
    pollRate       = 0.05,   -- how often (seconds) to refresh while in combat
    minimapAngle   = 225,    -- degrees around minimap (0=right, 90=top, 180=left, 270=bottom)
    minimapShow    = true,
    keybindFontSize = 10,   -- pt size for keybind label
    keybindColorR   = 1.0,  -- red channel (0–1)
    keybindColorG   = 1.0,  -- green channel (0–1)
    keybindColorB   = 1.0,  -- blue channel (0–1); use /hkl kbcolor 1 0.82 0 for WoW yellow
    showMode          = "always", -- "always" | "active" (in combat or attackable target)
    hideWhenDead      = true,
    hideWhenVehicle   = true,
    hideWhenCinematic = true,
    keybindOutline    = "OUTLINE",      -- "OUTLINE" | "THICKOUTLINE" | ""
    keybindAnchor     = "BOTTOMRIGHT",  -- "BOTTOMRIGHT" | "BOTTOMLEFT" | "TOPRIGHT" | "TOPLEFT" | "CENTER"
    showProcAlert     = true,           -- show proc-overlay spells not in the main suggestion as an extra icon to the left
    procAlertLocked   = true,           -- true = proc slot follows main display; false = drag independently
    procAlertX        = 0,              -- saved position when free (UIParent CENTER offset X)
    procAlertY        = 0,              -- saved position when free (UIParent CENTER offset Y)
    learnNextSpell    = false,          -- order secondary slots by learned "most likely next" (opt-in)
}

-- Spells auto-added to dbChar.ignoredSpells on first load for the matching
-- class. These are maintenance casts (pet re-summons, revives) that RA may
-- queue when a pet is absent but that clutter the rotation overlay.
-- Applied once via dbChar.classDefaultsApplied flag; user can remove entries.
local CLASS_DEFAULT_IGNORED = {
    WARLOCK = {
        [688]   = true,  -- Summon Imp
        [697]   = true,  -- Summon Voidwalker
        [691]   = true,  -- Summon Felhunter
        [712]   = true,  -- Summon Sayaad
        [30146] = true,  -- Summon Felguard
    },
    HUNTER = {
        [883]   = true,  -- Call Pet 1
        [83242] = true,  -- Call Pet 2
        [83243] = true,  -- Call Pet 3
        [83244] = true,  -- Call Pet 4
        [83245] = true,  -- Call Pet 5
        [982]   = true,  -- Revive Pet
    },
}

-- ── State ────────────────────────────────────────────────────────────────────

local db            -- points at HekiLightDB after ADDON_LOADED
local dbChar        -- points at HekiLightDBChar after ADDON_LOADED (per-character)
local inCombat    = false
local inCinematic = false
local elapsed     = 0
-- Spells with a real cooldown (base CD > 1.5 s) that the player has cast.
-- Used to grey secondary icons while the spell is on its real CD.
-- Populated by UNIT_SPELLCAST_SUCCEEDED; entries cleared by IsSpellOnCooldown
-- once IsSpellAvailable returns true (the secret-number pcall trick ensures
-- this only happens when the spell is truly off cooldown, not just off GCD).
local recentlyCastSpells = {}
local isGlowActive       = false  -- primary-slot proc glow currently shown
local isAlertGlowActive  = false  -- proc-alert slot glow currently shown
local currentSuggestionID = nil  -- spellID currently displayed (used to filter glow events)
local slots    = {}  -- per-slot tables; populated by BuildSlots(); slots[1] is the primary slot
local MAX_SLOTS = 5  -- maximum number of icon slots (always created; extras hidden)
-- Tracks all spells that currently have an active Blizzard proc overlay
-- (populated by SPELL_ACTIVATION_OVERLAY_GLOW_SHOW/HIDE events).
local activeOverlaySpells = {}
local procAlertFrame      -- extra icon shown to the LEFT of display for proc spells not in main suggestion
local currentAlertSpellID = nil  -- spellID currently shown in procAlertFrame (nil = hidden)
local editMode            = false  -- true while Edit Mode is active (slots shown as placeholders)
local EditModeRender      -- forward declaration; assigned after StopPollLoop (avoids ordering issue)
-- Placeholder texture shown in edit mode when a slot has no active suggestion.
local PLACEHOLDER_ICON    = "Interface\\Icons\\INV_Misc_QuestionMark"
-- sessionLog and lastLogSuggID are forward-declared above DLog (before line 30).

-- Pre-allocated suggestion queue — reused every poll to avoid per-frame table allocation.
-- GetSuggestionQueue wipes and repopulates these in-place; callers index queue[1..n].
local queueCache = {}
for i = 1, MAX_SLOTS do queueCache[i] = { spellID = nil, realSlotID = nil, onCooldown = false, overrideSpellID = false, predicted = false } end
local queueCount = 0  -- number of valid entries populated in the last GetSuggestionQueue call

-- Last non-empty result from C_AssistedCombat.GetRotationSpells().
-- Updated by GetSuggestionQueue whenever RA provides rotation data.
-- Used as a fallback by the Ignored Spells dropdown so it is never empty
-- after a reload even when the settings panel is opened before combat.
local cachedRotSpells = {}

-- ── Frames ───────────────────────────────────────────────────────────────────

-- Root container frame: handles positioning, dragging, and show/hide.
-- Individual slot sub-frames are created inside BuildSlots().
local display = CreateFrame("Frame", "HekiLightDisplay", UIParent)

-- ── Helpers ──────────────────────────────────────────────────────────────────

local function InitDB()
    HekiLightDB = HekiLightDB or {}
    db = HekiLightDB
    for k, v in pairs(DEFAULTS) do
        if db[k] == nil then db[k] = v end
    end
    HekiLightDBChar = HekiLightDBChar or {}
    dbChar = HekiLightDBChar
    if dbChar.ignoredSpells == nil then dbChar.ignoredSpells = {} end
    if dbChar.classDefaultsApplied == nil then dbChar.classDefaultsApplied = false end
    if dbChar.keybindOverrides == nil then dbChar.keybindOverrides = {} end
    if dbChar.learn == nil then dbChar.learn = {} end  -- learned next-spell counts per spec:loadout
    -- Preserve previous session's log so it survives the /reload used to flush to disk.
    -- lastSessionLog = what was recorded before this reload; sessionLog = current session.
    HekiLightDB.lastSessionLog = HekiLightDB.sessionLog or {}
    HekiLightDB.sessionLog = {}
    sessionLog = HekiLightDB.sessionLog
end

local function ApplyClassDefaultIgnores(rotSpells)
    if dbChar.classDefaultsApplied then return end
    local _, classID = UnitClass("player")
    local defaults = CLASS_DEFAULT_IGNORED[classID]
    if not defaults then
        dbChar.classDefaultsApplied = true
        return
    end
    for _, sid in ipairs(rotSpells) do
        if defaults[sid] then
            dbChar.ignoredSpells[sid] = true
        end
    end
    dbChar.classDefaultsApplied = true
end

local function ApplyPosition()
    display:ClearAllPoints()
    display:SetPoint("CENTER", UIParent, "CENTER", db.x, db.y)
end

-- slot ID → binding command. Built statically for every main-bar page (including
-- the stance / form / skyriding pages 7–11) and then overridden by the MultiBar
-- frames, so the map is correct no matter which bar is showing when it's built.
local SLOT_BINDINGS  = {}
-- stanceKey → { spellID → last successful keybind string }. One cache per stance
-- (normal, cat, bear, moonkin, skyriding, ...) so a key learned in one form is
-- never shown in another, and survives the transient window right after a
-- shapeshift / dismount when FindSpellActionButtons may not yet return the slot.
local keybindCache         = {}
-- C_Timer.NewTimer handle for the post-shapeshift deferred Refresh(); cancelled
-- if combat starts before it fires (poll loop takes over that path).
local keybindRefreshTimer  = nil
-- spellID → last "key:source" string logged; prevents KEYBIND from flooding the
-- ring buffer at the poll rate (20×/s) when the result doesn't change.
local lastKeybindLog       = {}

-- Main bar layout: 12 buttons per page. Pages 1–6 are the paged main bar,
-- pages 7–10 are the class bonus bars (bonus offset 1–4: druid cat / prowl /
-- bear / moonkin, rogue stealth, ...) and page 11 is the skyriding bar
-- (bonus offset 5). All of them are driven by the ACTIONBUTTON1–12 bindings.
local MAIN_BAR_PAGES = 11
local NUM_MAIN_BUTTONS = 12

-- Called at PLAYER_ENTERING_WORLD, combat start, slot/binding changes and bar swaps.
local function RebuildSlotBindings()
    wipe(SLOT_BINDINGS)

    -- Every main-bar page, stance page and the skyriding page: slot
    -- (page-1)*12+i is pressed with ACTIONBUTTON{i}. This must NOT depend on
    -- ActionButton1.action, which points at the skyriding / form page while
    -- mounted or shapeshifted (that was the "no keybinds after mounting into
    -- combat" bug: page-1 slots were left unmapped).
    for page = 1, MAIN_BAR_PAGES do
        for i = 1, NUM_MAIN_BUTTONS do
            SLOT_BINDINGS[(page - 1) * NUM_MAIN_BUTTONS + i] = "ACTIONBUTTON" .. i
        end
    end

    -- Extra bars: MultiBar* frames have fixed (non-paged) slot IDs and win over
    -- the main-bar pages they overlap (slots 25–72), plus bars 6–8 (145+).
    local multiBarDefs = {
        { frameBase = "MultiBarBottomLeft",  bindBase = "MULTIACTIONBAR1BUTTON" },
        { frameBase = "MultiBarBottomRight", bindBase = "MULTIACTIONBAR2BUTTON" },
        { frameBase = "MultiBarRight",       bindBase = "MULTIACTIONBAR3BUTTON" },
        { frameBase = "MultiBarLeft",        bindBase = "MULTIACTIONBAR4BUTTON" },
        { frameBase = "MultiBar5",           bindBase = "MULTIACTIONBAR5BUTTON" },
        { frameBase = "MultiBar6",           bindBase = "MULTIACTIONBAR6BUTTON" },
        { frameBase = "MultiBar7",           bindBase = "MULTIACTIONBAR7BUTTON" },
    }
    for _, def in ipairs(multiBarDefs) do
        for i = 1, NUM_MAIN_BUTTONS do
            local btn = _G[def.frameBase .. "Button" .. i]
            if btn then
                local slot = btn.action or (btn.GetAction and btn:GetAction())
                if slot and slot > 0 then
                    SLOT_BINDINGS[slot] = def.bindBase .. i
                    Log("SlotMap:", slot, "→", def.bindBase .. i)
                end
            end
        end
    end
end

-- ── Stance awareness ─────────────────────────────────────────────────────────
-- First slot of the main-bar page currently shown on ActionButton1–12
-- (1 normally, 73 cat form, 109 moonkin, 121 skyriding, ...).
local function GetActiveMainBarBase()
    local btn = _G.ActionButton1
    local action = btn and (btn.action or (btn.GetAction and btn:GetAction()))
    if type(action) == "number" and action > 0 then
        return math.floor((action - 1) / NUM_MAIN_BUTTONS) * NUM_MAIN_BUTTONS + 1
    end
    local page = (GetActionBarPage and GetActionBarPage()) or 1
    local bonus = (GetBonusBarOffset and GetBonusBarOffset()) or 0
    if bonus > 0 and page == 1 then page = 6 + bonus end
    return (page - 1) * NUM_MAIN_BUTTONS + 1
end

-- Short identifier for the current bar state, used as the keybind-cache key.
local lastStanceKey
local function GetStanceKey()
    local key
    if HasOverrideActionBar and HasOverrideActionBar() then
        key = "override"
    elseif HasVehicleActionBar and HasVehicleActionBar() then
        key = "vehicle"
    else
        local bonus = (GetBonusBarOffset and GetBonusBarOffset()) or 0
        if bonus == 5 then
            key = "skyriding"
        elseif bonus > 0 then
            key = "bonus" .. bonus .. ":form" .. ((GetShapeshiftForm and GetShapeshiftForm()) or 0)
        else
            key = "page" .. ((GetActionBarPage and GetActionBarPage()) or 1)
        end
    end
    if key ~= lastStanceKey then
        DLog("STANCE", string.format("%s → %s (main bar base slot %d)",
            tostring(lastStanceKey), key, GetActiveMainBarBase()))
        lastStanceKey = key
    end
    return key
end

local function GetStanceCache()
    local key = GetStanceKey()
    local cache = keybindCache[key]
    if not cache then
        cache = {}
        keybindCache[key] = cache
    end
    return cache
end

-- Ranks a non-RA slot for the current stance: 1 = on the main-bar page that is
-- showing right now, 2 = on a MultiBar (always visible), 3 = any other mapped
-- slot (e.g. caster page while in cat form), 4 = unmapped.
local function SlotRank(slot, activeBase)
    local bindCmd = SLOT_BINDINGS[slot]
    if not bindCmd then return 4 end
    if slot >= activeBase and slot < activeBase + NUM_MAIN_BUTTONS then return 1 end
    if bindCmd:find("^MULTIACTIONBAR") then return 2 end
    return 3
end

-- Picks the best regular (non Rotation Assistant) slot for a spell given the
-- current stance. FindSpellActionButtons returns slots in ascending order, so
-- without this a spell on both the caster bar (slot 1) and the cat bar (slot 75)
-- would always resolve to the caster bar's key.
local function PickBestSlot(slotList)
    if not slotList then return nil end
    local activeBase = GetActiveMainBarBase()
    local best, bestRank
    for _, slot in ipairs(slotList) do
        if not C_ActionBar.IsAssistedCombatAction(slot) then
            local rank = SlotRank(slot, activeBase)
            if not bestRank or rank < bestRank then
                best, bestRank = slot, rank
                if rank == 1 then break end
            end
        end
    end
    return best
end

--- Shorten modifier prefixes for display.
local function FormatKey(key)
    return key:gsub("ALT%-",   "A-")
              :gsub("CTRL%-",  "C-")
              :gsub("SHIFT%-", "S-")
              :gsub("NUMPAD",  "N")
end

--- Return a short keybind string for an action slot, e.g. "C-1" or "F".
local function GetSlotKeybind(slotID)
    local bindCmd = SLOT_BINDINGS[slotID]
    local key = bindCmd and GetBindingKey(bindCmd)
    if not key or key == "" then return "" end
    return FormatKey(key)
end

--- Return a short keybind string for a spell, by finding the spell's best
--- action bar slot for the current stance and looking up the binding.
local function GetSpellKeybind(spellID)
    local cache = GetStanceCache()
    local overrideSlot = dbChar.keybindOverrides and dbChar.keybindOverrides[spellID]
    if overrideSlot then
        local key = GetSlotKeybind(overrideSlot)
        if key ~= "" then
            cache[spellID] = key
            local logEntry = key .. ":override:" .. overrideSlot
            if lastKeybindLog[spellID] ~= logEntry then
                lastKeybindLog[spellID] = logEntry
                DLog("KEYBIND", string.format("spellID=%d key=%s source=override slot=%d", spellID, key, overrideSlot))
            end
            return key
        end
        local logEntry = ":override_miss:" .. overrideSlot
        if lastKeybindLog[spellID] ~= logEntry then
            lastKeybindLog[spellID] = logEntry
            DLog("KEYBIND", string.format("spellID=%d source=override_miss slot=%d", spellID, overrideSlot))
        end
    end
    local actionSlots = C_ActionBar.FindSpellActionButtons(spellID)
    if actionSlots then
        -- Try slots best-first for this stance; fall through to the next if a
        -- slot has no key bound.
        local activeBase = GetActiveMainBarBase()
        for rank = 1, 3 do
            for _, slot in ipairs(actionSlots) do
                if not C_ActionBar.IsAssistedCombatAction(slot) and SlotRank(slot, activeBase) == rank then
                    local key = GetSlotKeybind(slot)
                    if key ~= "" then
                        cache[spellID] = key  -- remember for transient-miss recovery
                        Log("GetSpellKeybind:", spellID, "→", key, "(slot", slot, ")")
                        local logEntry = key .. ":slot:" .. slot
                        if lastKeybindLog[spellID] ~= logEntry then
                            lastKeybindLog[spellID] = logEntry
                            DLog("KEYBIND", string.format("spellID=%d key=%s source=slot slot=%d stance=%s",
                                spellID, key, slot, tostring(lastStanceKey)))
                        end
                        return key
                    end
                end
            end
        end
    end
    -- FindSpellActionButtons may transiently return nil or only RA slots at the
    -- start of combat / right after a shapeshift. Return the last known good
    -- value for this stance so the keybind text stays visible.
    local cached = cache[spellID]
    if cached then
        Log("GetSpellKeybind:", spellID, "→", "cache:" .. cached)
        local logEntry = cached .. ":cache"
        if lastKeybindLog[spellID] ~= logEntry then
            lastKeybindLog[spellID] = logEntry
            DLog("KEYBIND", string.format("spellID=%d key=%s source=cache stance=%s", spellID, cached, tostring(lastStanceKey)))
        end
    else
        Log("GetSpellKeybind:", spellID, "→ no keybind found")
        if lastKeybindLog[spellID] ~= ":miss" then
            lastKeybindLog[spellID] = ":miss"
            DLog("KEYBIND", string.format("spellID=%d source=miss stance=%s", spellID, tostring(lastStanceKey)))
        end
    end
    return cached or ""
end

-- ── Visibility Gate ───────────────────────────────────────────────────────────

local function ShouldShow()
    -- Hard stops (always suppress regardless of mode)
    if db.hideWhenDead and UnitIsDeadOrGhost("player") then
        return false, "dead"
    end
    if db.hideWhenVehicle and (UnitInVehicle("player") or UnitHasVehicleUI("player")
            or HasVehicleActionBar() or HasOverrideActionBar()) then
        return false, "vehicle"
    end
    if db.hideWhenCinematic and inCinematic then
        return false, "cinematic"
    end
    -- Show mode
    local mode = db.showMode or "always"
    if mode == "always" then
        return true
    elseif mode == "active" then
        if inCombat then return true end
        if UnitCanAttack("player", "target") then return true end
        return false, "not in combat and no attackable target"
    end
    return true
end

local Refresh  -- forward declaration

-- ── UI Construction ───────────────────────────────────────────────────────────

-- Resize the container and reposition every slot sub-frame.
-- Call whenever iconSize, iconSpacing, or numSuggestions changes.
local function ApplyProcAlertLayout()
    if not procAlertFrame then return end
    local size = db.iconSize
    local gap  = db.iconSpacing
    procAlertFrame:SetSize(size, size)
    procAlertFrame:ClearAllPoints()
    if db.procAlertLocked then
        -- Locked: anchored relative to main display, moves with it
        procAlertFrame:SetPoint("TOPRIGHT", display, "TOPLEFT", -gap, 0)
    else
        -- Free: independent saved position (UIParent CENTER offset)
        procAlertFrame:SetPoint("CENTER", UIParent, "CENTER", db.procAlertX or 0, db.procAlertY or 0)
    end
    -- Only capture mouse when proc slot is free AND the main display is unlocked
    procAlertFrame:EnableMouse(not db.locked and not db.procAlertLocked)
end

local function ApplySlotLayout()
    local n    = db.numSuggestions
    local size = db.iconSize
    local gap  = db.iconSpacing
    display:SetSize(n * size + (n - 1) * gap, size)
    for i = 1, MAX_SLOTS do
        if slots[i] then
            slots[i].frame:SetSize(size, size)
            slots[i].frame:SetPoint("TOPLEFT", display, "TOPLEFT", (i - 1) * (size + gap), 0)
        end
    end
    ApplyProcAlertLayout()
end

local function ApplyKeybindStyle()
    for i = 1, MAX_SLOTS do
        local s = slots[i]
        if s and s.keybindText then
            s.keybindText:SetFont("Fonts\\ARIALN.TTF", db.keybindFontSize, db.keybindOutline or "OUTLINE")
            s.keybindText:SetTextColor(db.keybindColorR, db.keybindColorG, db.keybindColorB, 1)
        end
    end
    if procAlertFrame and procAlertFrame.keybindText then
        procAlertFrame.keybindText:SetFont("Fonts\\ARIALN.TTF", db.keybindFontSize, db.keybindOutline or "OUTLINE")
        procAlertFrame.keybindText:SetTextColor(db.keybindColorR, db.keybindColorG, db.keybindColorB, 1)
    end
end

local function ApplyKeybindAnchor()
    local anchor = db.keybindAnchor or "BOTTOMRIGHT"
    local offsets = {
        BOTTOMRIGHT = { -2,  3 },
        BOTTOMLEFT  = {  2,  3 },
        TOPRIGHT    = { -2, -3 },
        TOPLEFT     = {  2, -3 },
        CENTER      = {  0,  0 },
    }
    local off = offsets[anchor] or offsets["BOTTOMRIGHT"]
    for i = 1, MAX_SLOTS do
        local s = slots[i]
        if s and s.keybindText then
            s.keybindText:ClearAllPoints()
            s.keybindText:SetPoint(anchor, s.frame, anchor, off[1], off[2])
        end
    end
    if procAlertFrame and procAlertFrame.keybindText then
        procAlertFrame.keybindText:ClearAllPoints()
        procAlertFrame.keybindText:SetPoint(anchor, procAlertFrame, anchor, off[1], off[2])
    end
end

local function BuildSlots()
    display:SetScale(db.scale)
    display:SetFrameStrata("HIGH")
    display:SetFrameLevel(10)
    display:SetClampedToScreen(true)
    ApplyPosition()

    -- Edit mode banner — shown above the display row while Edit Mode is active
    display.editBanner = display:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    display.editBanner:SetPoint("BOTTOM", display, "TOP", 0, 6)
    display.editBanner:SetText(L["EDIT_BANNER"])
    display.editBanner:Hide()

    -- Drag support on the container
    display:SetMovable(true)
    display:EnableMouse(not db.locked)
    display:RegisterForDrag("LeftButton")
    display:SetScript("OnDragStart", function(self)
        if not db.locked then self:StartMoving() end
    end)
    display:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local _, _, _, x, y = self:GetPoint()
        db.x = math.floor(x + 0.5)
        db.y = math.floor(y + 0.5)
    end)

    -- Create MAX_SLOTS slot sub-frames upfront; only numSuggestions are shown.
    wipe(slots)
    for i = 1, MAX_SLOTS do
        local slot = {}

        slot.frame = CreateFrame("Frame", nil, display, "BackdropTemplate")
        slot.frame:SetFrameLevel(display:GetFrameLevel() + 1)
        slot.frame:SetBackdrop({
            bgFile   = "Interface\\Buttons\\WHITE8X8",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
            tile     = true,
            tileSize = 16,
            edgeSize = 16,
            insets   = { left = 4, right = 4, top = 4, bottom = 4 },
        })
        slot.frame:SetBackdropColor(0, 0, 0, 0.7)
        slot.frame:SetBackdropBorderColor(0.5, 0.5, 0.5, 0.9)

        -- Spell icon (ARTWORK so the backdrop border in BORDER layer renders above it)
        slot.iconTexture = slot.frame:CreateTexture(nil, "ARTWORK")
        slot.iconTexture:SetAllPoints(slot.frame)
        slot.iconTexture:SetTexCoord(0.08, 0.92, 0.08, 0.92)

        -- Out-of-range feedback is applied as an icon desaturate + red tint in Refresh
        -- (all slots); the proc glow is a shared animated overlay via ShowGlow().

        -- Keybind label — all slots get one; style/anchor applied below via ApplyKeybindStyle()/ApplyKeybindAnchor()
        slot.keybindText = slot.frame:CreateFontString(nil, "OVERLAY")

        -- Edit mode slot number label (centered, shown only while Edit Mode is active)
        slot.editLabel = slot.frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        slot.editLabel:SetPoint("CENTER")
        slot.editLabel:SetText(tostring(i))
        slot.editLabel:SetTextColor(1, 1, 0.3, 0.9)
        slot.editLabel:Hide()

        slot.frame:Hide()
        slots[i] = slot
    end

    ApplySlotLayout()
    ApplyKeybindStyle()
    ApplyKeybindAnchor()

    -- Proc-alert icon: parented to UIParent (NOT display) so it can appear even
    -- when the main display is hidden (e.g. no RA suggestion yet, out of combat).
    -- Positioning is still anchored to display via SetPoint in ApplyProcAlertLayout.
    procAlertFrame = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
    procAlertFrame:SetFrameStrata("HIGH")
    procAlertFrame:SetFrameLevel(display:GetFrameLevel() + 1)
    procAlertFrame:SetBackdrop({
        bgFile   = "Interface\\Buttons\\WHITE8X8",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile     = true,
        tileSize = 16,
        edgeSize = 16,
        insets   = { left = 4, right = 4, top = 4, bottom = 4 },
    })
    procAlertFrame:SetBackdropColor(0, 0, 0, 0.7)
    procAlertFrame:SetBackdropBorderColor(0.5, 0.5, 0.5, 0.9)
    procAlertFrame.iconTexture = procAlertFrame:CreateTexture(nil, "ARTWORK")
    procAlertFrame.iconTexture:SetAllPoints(procAlertFrame)
    procAlertFrame.iconTexture:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    procAlertFrame.keybindText = procAlertFrame:CreateFontString(nil, "OVERLAY")

    -- Edit mode labels for the proc-alert slot
    procAlertFrame.editLabel = procAlertFrame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    procAlertFrame.editLabel:SetPoint("CENTER", procAlertFrame, "CENTER", 0, 8)
    procAlertFrame.editLabel:SetText("|cffffcc00PROC|r")
    procAlertFrame.editLabel:Hide()
    procAlertFrame.lockLabel = procAlertFrame:CreateFontString(nil, "OVERLAY")
    procAlertFrame.lockLabel:SetFont("Fonts\\ARIALN.TTF", 9, "OUTLINE")
    procAlertFrame.lockLabel:SetPoint("CENTER", procAlertFrame, "CENTER", 0, -8)
    procAlertFrame.lockLabel:Hide()

    -- Independent drag support for the proc-alert slot.
    -- Only active when procAlertLocked = false AND the main display is unlocked.
    procAlertFrame:SetMovable(true)
    procAlertFrame:RegisterForDrag("LeftButton")
    procAlertFrame:SetScript("OnDragStart", function(self)
        if not db.locked and not db.procAlertLocked then
            self:StartMoving()
        end
    end)
    procAlertFrame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local _, _, _, x, y = self:GetPoint()
        db.procAlertX = math.floor(x + 0.5)
        db.procAlertY = math.floor(y + 0.5)
    end)

    procAlertFrame:Hide()
    ApplyProcAlertLayout()
    ApplyKeybindStyle()
    ApplyKeybindAnchor()

    display:Hide()
    Log("BuildSlots complete, maxSlots=", MAX_SLOTS, "showing=", db.numSuggestions)
end

-- ── Minimap Button ────────────────────────────────────────────────────────────

local minimapBtn
local settingsCategory
local libDBIconRef  -- set when LibDBIcon registration succeeds; nil means manual button is active

local function UpdateMinimapPos()
    local angle = math.rad(db.minimapAngle or 225)
    local r = (Minimap:GetWidth() / 2) + 5  -- dynamic: sits 5px outside the minimap edge
    minimapBtn:SetPoint("CENTER", Minimap, "CENTER",
        r * math.cos(angle),
        r * math.sin(angle))
end

local function SetMinimapShown(shown)
    db.minimapShow = shown
    if libDBIconRef then
        if shown then libDBIconRef:Show("HekiLight") else libDBIconRef:Hide("HekiLight") end
        if db.minimapDB then db.minimapDB.hide = not shown end
    elseif minimapBtn then
        minimapBtn:SetShown(shown)
    end
end

local function BuildMinimapButton()
    -- Prefer LibDBIcon when available (loaded by Details, LeatrixPlus, etc.).
    -- This makes LeatrixPlus treat us as a first-class button: grouped in the
    -- bag with no "use LibDBIcon" warning tooltip.
    local ldb     = LibStub and LibStub("LibDataBroker-1.1", true)
    local libIcon = LibStub and LibStub("LibDBIcon-1.0", true)
    if ldb and libIcon then
        local ok, dataObj = pcall(function()
            return ldb:NewDataObject("HekiLight", {
                type  = "launcher",
                icon  = "Interface\\AddOns\\HekiLight\\assets\\icon",
                OnClick = function(_, btn)
                    if btn == "LeftButton" and settingsCategory then
                        Settings.OpenToCategory(settingsCategory:GetID())
                    end
                end,
                OnTooltipShow = function(tip)
                    tip:AddLine("|cff88ccffHekiLight|r")
                    tip:AddLine(L["Click to open settings"], 1, 1, 1)
                    tip:AddLine(L["Drag to reposition"], 0.7, 0.7, 0.7)
                end,
            })
        end)
        if ok and dataObj then
            -- db.minimapDB persists LibDBIcon's angle + hide state across sessions.
            -- Seed minimapPos from db.minimapAngle on first use.
            db.minimapDB = db.minimapDB or {minimapPos = db.minimapAngle or 225, hide = false}
            db.minimapDB.hide = not (db.minimapShow ~= false)
            pcall(libIcon.Register, libIcon, "HekiLight", dataObj, db.minimapDB)
            libDBIconRef = libIcon
            return  -- LibDBIcon manages its own frame; no manual button needed
        end
    end

    -- Fallback: manual button (used when no LibDBIcon-embedding addon is loaded).
    minimapBtn = CreateFrame("Button", "HekiLightMinimapButton", Minimap)
    minimapBtn:SetSize(32, 32)
    minimapBtn:SetFrameStrata("MEDIUM")
    minimapBtn:SetFrameLevel(8)

    -- Background disc — same texture/size as LibDBIcon (24 px circular disc)
    local bg = minimapBtn:CreateTexture(nil, "BACKGROUND")
    bg:SetSize(24, 24)
    bg:SetPoint("CENTER")
    bg:SetTexture(136467)  -- Interface\Minimap\UI-Minimap-Background

    local icon = minimapBtn:CreateTexture(nil, "ARTWORK")
    icon:SetSize(18, 18)
    icon:SetPoint("CENTER")
    icon:SetTexture("Interface\\AddOns\\HekiLight\\assets\\icon")
    icon:SetTexCoord(0.05, 0.95, 0.05, 0.95)  -- 5% crop on each side (LibDBIcon standard)

    -- Overlay ring anchored at TOPLEFT — the circular ring masks the icon's square corners
    local border = minimapBtn:CreateTexture(nil, "OVERLAY")
    border:SetSize(50, 50)
    border:SetPoint("TOPLEFT", minimapBtn, "TOPLEFT")
    border:SetTexture(136430)  -- Interface\Minimap\MiniMap-TrackingBorder

    local hl = minimapBtn:CreateTexture(nil, "HIGHLIGHT")
    hl:SetSize(32, 32)
    hl:SetPoint("CENTER")
    hl:SetTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
    hl:SetBlendMode("ADD")

    -- Drag to reposition around minimap edge
    minimapBtn:RegisterForDrag("LeftButton")
    minimapBtn:SetScript("OnDragStart", function(self)
        self:SetScript("OnUpdate", function()
            local mx, my = Minimap:GetCenter()
            local px, py = GetCursorPosition()
            local s = Minimap:GetEffectiveScale()  -- must match Minimap scale, not UIParent
            db.minimapAngle = math.deg(math.atan2((py / s) - my, (px / s) - mx))
            UpdateMinimapPos()
        end)
    end)
    minimapBtn:SetScript("OnDragStop", function(self)
        self:SetScript("OnUpdate", nil)
    end)

    minimapBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:AddLine("|cff88ccffHekiLight|r")
        GameTooltip:AddLine(L["Click to open settings"], 1, 1, 1)
        GameTooltip:AddLine(L["Drag to reposition"], 0.7, 0.7, 0.7)
        GameTooltip:Show()
    end)
    minimapBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)

    minimapBtn:SetScript("OnClick", function()
        if settingsCategory then
            Settings.OpenToCategory(settingsCategory:GetID())
        end
    end)

    UpdateMinimapPos()
    if not db.minimapShow then minimapBtn:Hide() end
end

-- ── Settings Panel ────────────────────────────────────────────────────────────
-- BuildSettingsPanel is defined in Settings.lua (EPIC-11 Story 11.2).
-- It is called from the ADDON_LOADED handler below after HekiLightST is populated.

-- ── Spell Suggestion Detection ───────────────────────────────────────────────

-- Returns true if spellID can be cast right now (off cooldown / has a charge).
-- Uses the secret-number pcall trick on C_Spell.GetSpellCooldown:
--   • duration == 0 (off CD / has a charge) → plain 0 → comparison succeeds → true
--   • duration > 0 (on CD / no charges left) → secret value → comparison throws
--     → pcall catches the error → returns false
local function IsSpellAvailable(spellID)
    local available = false
    pcall(function()
        local cd = C_Spell.GetSpellCooldown(spellID)
        if cd and cd.duration == 0 then
            available = true
        end
    end)
    return available
end

-- Returns true when spellID has been cast and is still on its real cooldown.
-- Only spells with GetSpellBaseCooldown > 1500 ms are ever tracked (filters
-- out GCD-only spells). IsSpellAvailable uses the secret-number pcall trick —
-- it returns true only when duration is plain 0, which means truly off CD
-- (not just off GCD), so no grace period is needed.
local function IsSpellOnCooldown(sid)
    if not recentlyCastSpells[sid] then return false end
    if IsSpellAvailable(sid) then
        recentlyCastSpells[sid] = nil
        return false
    end
    return true
end


local function IsAssistActive()
    return C_ActionBar.HasAssistedCombatActionButtons()
        or GetCVarBool("assistedCombatHighlight")
end

-- Forward declaration: GetRealSlot is defined after GetActiveSuggestion in this
-- section but is needed by the out-of-combat fallback inside GetActiveSuggestion.
local GetRealSlot

-- Returns the suggested spellID from the rotation engine, plus the first
-- regular action bar slot that contains it for range/keybind checks.
--
-- Detection order:
--   1. C_AssistedCombat.GetNextCastSpell(false) — direct engine query; works
--      with either Rotation Assistant button or Assisted Highlight (or both).
--   2. Fallback: derive spellID from the Rotation Assistant slot via GetActionInfo.
--      Keeps the old behaviour for any edge case where GetNextCastSpell is nil.
local function GetActiveSuggestion()
    local spellID

    -- Primary path: ask the rotation engine directly (Midnight 12.0+).
    -- checkForVisibleButton=false means "give me the suggestion even if the
    -- Rotation Assistant button is hidden / not on the bar."
    if C_AssistedCombat.GetNextCastSpell then
        local ok
        ok, spellID = pcall(C_AssistedCombat.GetNextCastSpell, false)
        if not ok then spellID = nil end
        Log("GetNextCastSpell →", tostring(spellID))
        if spellID and spellID ~= lastRawSuggID then
            local si = C_Spell.GetSpellInfo(spellID)
            DLog("RAW_SUGG", string.format("GetNextCastSpell=%d name=%s iconID=%s",
                spellID, si and si.name or "?", tostring(si and si.iconID)))
            lastRawSuggID = spellID
        end
    end

    -- Fallback: Rotation Assistant slot → GetActionInfo → spellID (old path; safety net).
    if not spellID then
        -- Find the Rotation Assistant slot the old way.
        local sbaSlot
        if C_ActionBar.HasAssistedCombatActionButtons() then
            local sbaSlots = C_ActionBar.FindAssistedCombatActionButtons()
            if sbaSlots and #sbaSlots > 0 then
                sbaSlot = sbaSlots[1]
            else
                for slot = 1, 120 do
                    if C_ActionBar.IsAssistedCombatAction(slot) then
                        sbaSlot = slot; break
                    end
                end
            end
        end
        if sbaSlot then
            local ok
            ok, spellID = pcall(function()
                local t, id = GetActionInfo(sbaSlot)
                return (t == "spell") and id or nil
            end)
            if not ok then spellID = nil end
            Log("Fallback Rotation Assistant slot", tostring(sbaSlot), "→ spellID", tostring(spellID))
            if spellID and spellID ~= lastRawSuggID then
                local si = C_Spell.GetSpellInfo(spellID)
                DLog("RAW_SUGG", string.format("Fallback slot=%d spellID=%d name=%s iconID=%s",
                    sbaSlot, spellID, si and si.name or "?", tostring(si and si.iconID)))
                lastRawSuggID = spellID
            end
        end
    end

    if not spellID then
        -- Out-of-combat fallback for secondary-form spells (e.g. Cat Form for Resto Druid).
        -- GetNextCastSpell returns nil for these before combat starts. Find the first usable
        -- rotation spell so suggestions appear on target acquisition without entering combat.
        if not inCombat and UnitCanAttack("player", "target") and C_AssistedCombat.GetRotationSpells then
            local okF, rotF = pcall(C_AssistedCombat.GetRotationSpells)
            if okF and rotF then
                for _, sid in ipairs(rotF) do
                    local rslot = GetRealSlot(sid)
                    if rslot and IsUsableAction(rslot) then
                        spellID = sid
                        break
                    end
                end
            end
        end
        if not spellID then
            Log("No active suggestion found")
            return nil, nil
        end
    end

    -- Find a regular action bar slot for this spell so we can do
    -- range checks and keybind lookups against the player's actual bars.
    -- Prefers the slot on the bar that is showing for the current stance.
    local realSlotID = PickBestSlot(C_ActionBar.FindSpellActionButtons(spellID))

    -- RA returns the base spellID even when a talent replaces it (e.g. Death and Decay → Defile).
    -- GetActionInfo on the real bar slot returns the overriding spell, giving us the correct icon.
    if realSlotID then
        local ok, overrideID = pcall(function()
            local t, id = GetActionInfo(realSlotID)
            return (t == "spell") and id or nil
        end)
        if ok and overrideID and overrideID ~= spellID then
            DLog("OVERRIDE", string.format("spellID %d → %d via slot %d", spellID, overrideID, realSlotID))
            spellID = overrideID
        end
    end

    Log("Active suggestion: spellID=", spellID, "realSlot=", tostring(realSlotID))
    return spellID, realSlotID
end

-- Returns the best regular action bar slot for a spellID in the current stance.
-- Used for range checks and keybind lookups on secondary rotation spells.
GetRealSlot = function(spellID)
    return PickBestSlot(C_ActionBar.FindSpellActionButtons(spellID))
end

-- Returns realSlotID and effectiveSpellID for a secondary rotation spell.
-- GetRotationSpells() returns base IDs; this mirrors the override resolution in
-- GetActiveSuggestion so dedup and icon display are correct for talent replacements
-- (e.g. Defile shows Defile icon and deduplicates against primaryID correctly).
local function resolveSecondary(sid)
    local rslot = GetRealSlot(sid)
    local effectiveID = sid
    if rslot then
        local ok, oid = pcall(function()
            local t, id = GetActionInfo(rslot)
            return (t == "spell") and id or nil
        end)
        if ok and oid and oid ~= sid then
            effectiveID = oid
        end
    end
    return rslot, effectiveID
end

-- ── Learned Next-Spell Prediction ────────────────────────────────────────────
-- The Rotation Assistant only exposes the *current* suggestion; the priority
-- logic behind it is hidden. When db.learnNextSpell is on, HekiLight learns
-- which suggestion the RA shows right after the player casts the current one,
-- and uses those counts to order secondary slots by "most likely next".
--
-- It learns from the RA's suggestions, not from what the player presses, so
-- off-rotation casts never teach it anything: a transition is only recorded
-- when the player casts the spell that was being suggested.
--
-- Storage (per character): dbChar.learn[ctxKey] where ctxKey = "spec:loadout".
--   .t[fromKey] = { n = total, [toSpellID] = count }
--   .hit/.tot           slot-2 accuracy of whatever slot 2 showed
--   .predHit/.predTot   slot-2 accuracy when slot 2 was a learned guess
--   .baseHit/.baseTot   slot-2 accuracy of the plain rotation-list order
-- fromKey has three levels, most specific first (backoff when data is thin):
--   "2:prev:cur:proc"  "1:cur:proc"  "0:cur"
-- proc = 1 when any Blizzard proc overlay is lit.

local LEARN_MIN_SAMPLES = 6     -- a fromKey needs this many samples before it is trusted
local LEARN_DECAY_AT    = 120   -- halve a fromKey's counts once it reaches this many (adapts to changes)
local LEARN_SETTLE      = 0.15  -- seconds after a cast before the RA's next suggestion is read

local learnCtxKey   = nil   -- cached "spec:loadout"; cleared on spec/talent change
local learnPending  = nil   -- { from, prev, proc, t, slot2, slot2Pred, base2 } awaiting the next suggestion
local learnPrevFrom = nil   -- the suggestion cast before the current one (second-order context)
local learnPrevTo   = nil   -- the suggestion that followed learnPrevFrom
local predictScratch = {}   -- reused per poll: chosen predicted spellIDs in order

local function GetLearnCtxKey()
    if learnCtxKey then return learnCtxKey end
    local specID = 0
    pcall(function()
        local getSpec = (C_SpecializationInfo and C_SpecializationInfo.GetSpecialization) or GetSpecialization
        local getInfo = (C_SpecializationInfo and C_SpecializationInfo.GetSpecializationInfo) or GetSpecializationInfo
        local idx = getSpec and getSpec()
        if idx and idx > 0 and getInfo then specID = getInfo(idx) or 0 end
    end)
    local configID = 0
    if C_ClassTalents and C_ClassTalents.GetActiveConfigID then
        local ok, id = pcall(C_ClassTalents.GetActiveConfigID)
        if ok and id then configID = id end
    end
    local key = tostring(specID) .. ":" .. tostring(configID)
    if specID ~= 0 then learnCtxKey = key end  -- don't cache before spec data has loaded
    return key
end

local function GetLearnTable()
    local key = GetLearnCtxKey()
    local t = dbChar.learn[key]
    if not t then
        t = { t = {}, hit = 0, tot = 0, predHit = 0, predTot = 0, baseHit = 0, baseTot = 0 }
        dbChar.learn[key] = t
    end
    return t
end

local function ProcFlag()
    return next(activeOverlaySpells) and 1 or 0
end

local function LearnBump(trans, fromKey, toID)
    local row = trans[fromKey]
    if not row then row = { n = 0 }; trans[fromKey] = row end
    row[toID] = (row[toID] or 0) + 1
    row.n = row.n + 1
    if row.n >= LEARN_DECAY_AT then
        local n = 0
        for k, v in pairs(row) do
            if k ~= "n" then
                v = math.floor(v / 2)
                row[k] = (v > 0) and v or nil
                n = n + (v > 0 and v or 0)
            end
        end
        row.n = n
    end
end

-- Returns the row to predict from for (prev, cur, proc), backing off to less
-- specific context when the specific one has too few samples.
local function LearnRow(trans, prev, cur, proc)
    local row
    if prev then
        row = trans["2:" .. prev .. ":" .. cur .. ":" .. proc]
        if row and row.n >= LEARN_MIN_SAMPLES then return row end
    end
    row = trans["1:" .. cur .. ":" .. proc]
    if row and row.n >= LEARN_MIN_SAMPLES then return row end
    row = trans["0:" .. cur]
    if row and row.n >= LEARN_MIN_SAMPLES then return row end
    return nil
end

-- Called when the player successfully casts a spell. Starts a pending
-- transition if it was the spell being suggested. `slot2` is what slot 2 was
-- showing (effective ID), `slot2Pred` whether that was a learned guess, and
-- `base2` what the plain rotation-list order would have put there.
local function LearnOnCast(castID, slot2, slot2Pred, base2)
    if not db.learnNextSpell or not inCombat then return end
    local cur = currentSuggestionID
    if not cur or castID ~= cur then return end
    learnPending = {
        from  = cur,
        prev  = (learnPrevTo == cur) and learnPrevFrom or nil,
        proc  = ProcFlag(),
        t     = GetTime(),
        slot2 = slot2, slot2Pred = slot2Pred, base2 = base2,
    }
end

-- Called every poll with the RA's current primary suggestion. Resolves a
-- pending transition once the RA has had time to update after the cast.
local function LearnTick(primaryID)
    local p = learnPending
    if not p or not primaryID then return end
    if GetTime() - p.t < LEARN_SETTLE then return end
    learnPending = nil
    local lt = GetLearnTable()
    local trans = lt.t
    if p.prev then LearnBump(trans, "2:" .. p.prev .. ":" .. p.from .. ":" .. p.proc, primaryID) end
    LearnBump(trans, "1:" .. p.from .. ":" .. p.proc, primaryID)
    LearnBump(trans, "0:" .. p.from, primaryID)
    -- Accuracy only counts when the next suggestion is a different spell:
    -- slot 2 never repeats slot 1, so a repeat can't be shown there.
    local scorable = primaryID ~= p.from
    if p.slot2 and scorable then
        lt.tot = lt.tot + 1
        if p.slot2 == primaryID then lt.hit = lt.hit + 1 end
        if p.slot2Pred then
            lt.predTot = lt.predTot + 1
            if p.slot2 == primaryID then lt.predHit = lt.predHit + 1 end
        end
    end
    if p.base2 and scorable then
        lt.baseTot = lt.baseTot + 1
        if p.base2 == primaryID then lt.baseHit = lt.baseHit + 1 end
    end
    learnPrevFrom, learnPrevTo = p.from, primaryID
end

local function LearnResetChain()
    learnPending, learnPrevFrom, learnPrevTo = nil, nil, nil
end

-- Fills predictScratch with up to `want` predicted spellIDs (effective IDs),
-- chaining each guess from the previous one. `allowed(id)` says whether an ID
-- can be shown. Returns the number of predictions.
local function PredictChain(primaryID, want, allowed)
    wipe(predictScratch)
    if not db.learnNextSpell or want <= 0 or not primaryID then return 0 end
    local lt = dbChar.learn[GetLearnCtxKey()]
    if not lt then return 0 end
    local trans = lt.t
    local proc = ProcFlag()
    local prev = (learnPrevTo == primaryID) and learnPrevFrom or nil
    local cur = primaryID
    local count = 0
    while count < want do
        local row = LearnRow(trans, prev, cur, proc)
        if not row then break end
        local best, bestN = nil, 0
        for id, c in pairs(row) do
            if id ~= "n" and c > bestN and allowed(id) then
                local dup = false
                for j = 1, count do if predictScratch[j] == id then dup = true; break end end
                if not dup then best, bestN = id, c end
            end
        end
        if not best then break end
        count = count + 1
        predictScratch[count] = best
        prev, cur = cur, best
    end
    return count
end

-- Returns up to n { spellID, realSlotID } entries representing the current
-- rotation queue.  Slot 1 is always the active Rotation Assistant suggestion (GetNextCastSpell).
-- Slots 2..n come from C_AssistedCombat.GetRotationSpells() (Midnight 12.0+).
--
-- Fill order: learned predictions first (when db.learnNextSpell is on and the
-- spec has enough data), then the remaining off-cooldown spells in rotation-list
-- order, then on-CD spells (shown greyed out).
local candCache = {}   -- reused: every off-cooldown secondary candidate, in rotation-list order
local candCount = 0
local lastBase2 = nil  -- effective ID the plain rotation-list order would put in slot 2 (accuracy stats)

local function PushQueue(sid, rslot, overrideID, onCD, predicted)
    queueCount = queueCount + 1
    local e = queueCache[queueCount]
    e.spellID         = sid
    e.realSlotID      = rslot
    e.overrideSpellID = overrideID
    e.onCooldown      = onCD
    e.predicted       = predicted
end

-- Lookup for PredictChain: is `id` (an effective ID) showable right now?
-- Only off-cooldown candidates qualify; candCache already excludes the primary,
-- so a secondary slot never repeats the spell shown in slot 1.
local function PredictAllowed(id)
    for j = 1, candCount do
        local c = candCache[j]
        if (c.overrideSpellID or c.spellID) == id then return true end
    end
    return false
end

local function GetSuggestionQueue(n)
    -- Wipe entries from the previous call so stale spellIDs are never read.
    for i = 1, queueCount do
        queueCache[i].spellID        = nil
        queueCache[i].realSlotID     = nil
        queueCache[i].onCooldown     = false
        queueCache[i].overrideSpellID = false
        queueCache[i].predicted      = false
    end
    queueCount = 0
    candCount = 0
    lastBase2 = nil

    local primaryID, primarySlot = GetActiveSuggestion()
    queueCount = 1
    queueCache[1].spellID   = primaryID
    queueCache[1].realSlotID = primarySlot

    if n > 1 and C_AssistedCombat.GetRotationSpells then
        local ok, rotSpells = pcall(C_AssistedCombat.GetRotationSpells)
        if ok and rotSpells then
            -- Keep a session-level copy so the Ignored Spells dropdown can
            -- fall back to this if RA hasn't been queried yet when the panel opens.
            if #rotSpells > 0 then
                wipe(cachedRotSpells)
                for i, sid in ipairs(rotSpells) do cachedRotSpells[i] = sid end
                ApplyClassDefaultIgnores(rotSpells)
            end
            -- Pass 1: collect every off-cooldown candidate (high priority).
            for _, sid in ipairs(rotSpells) do
                if not dbChar.ignoredSpells[sid] and IsPlayerSpell(sid) then
                    local rslot, effectiveID = resolveSecondary(sid)
                    -- Dedup against primaryID using the effective (cast) ID, not the base ID.
                    -- GetRotationSpells returns base IDs; primaryID is an override ID.
                    if effectiveID ~= primaryID and not IsSpellOnCooldown(sid) and rslot and IsUsableAction(rslot) then
                        if effectiveID ~= sid and lastOverrideLogID[sid] ~= effectiveID then
                            DLog("OVERRIDE", string.format("secondary spellID %d → %d via slot %d", sid, effectiveID, rslot))
                            lastOverrideLogID[sid] = effectiveID
                        end
                        candCount = candCount + 1
                        local c = candCache[candCount]
                        if not c then c = {}; candCache[candCount] = c end
                        c.spellID         = sid
                        c.realSlotID      = rslot
                        c.overrideSpellID = effectiveID ~= sid and effectiveID or false
                        c.used            = false
                    end
                end
            end
            if candCount > 0 then
                lastBase2 = candCache[1].overrideSpellID or candCache[1].spellID
            end
            -- Learned predictions go first (db.learnNextSpell). The primary is
            -- never repeated: if the RA usually suggests it twice in a row, the
            -- next most likely other spell is shown instead.
            local nPred = PredictChain(primaryID, n - 1, PredictAllowed)
            for k = 1, nPred do
                local id = predictScratch[k]
                for j = 1, candCount do
                    local c = candCache[j]
                    if not c.used and (c.overrideSpellID or c.spellID) == id then
                        c.used = true
                        PushQueue(c.spellID, c.realSlotID, c.overrideSpellID, false, true)
                        break
                    end
                end
            end
            -- Remaining off-cooldown candidates in rotation-list order.
            for j = 1, candCount do
                if queueCount >= n then break end
                local c = candCache[j]
                if not c.used then
                    PushQueue(c.spellID, c.realSlotID, c.overrideSpellID, false, false)
                end
            end
            -- Pass 2: on-cooldown spells fill any remaining slots (low priority, greyed out)
            if queueCount < n then
                for _, sid in ipairs(rotSpells) do
                    if queueCount >= n then break end
                    if not dbChar.ignoredSpells[sid] and IsPlayerSpell(sid) then
                        local rslot, effectiveID = resolveSecondary(sid)
                        if effectiveID ~= primaryID and IsSpellOnCooldown(sid) and rslot and IsUsableAction(rslot) then
                            PushQueue(sid, rslot, effectiveID ~= sid and effectiveID or false, true, false)
                        end
                    end
                end
            end
        end
    end

    return queueCache
end

-- ── Core Update Logic ─────────────────────────────────────────────────────────

-- ── Proc-Glow: Blizzard's native spell-activation alert ──────────────────────
-- Uses the game's own `ActionBarButtonSpellActivationAlert` frame template (the
-- exact gold proc glow the action bars show, with its built-in animIn/animOut),
-- anchored and sized to the host icon so it matches Blizzard and scales with
-- db.iconSize. `ActionButton_ShowOverlayGlow` was removed in Midnight 12.0, but
-- this template is still present. If it ever fails to create, we fall back to a
-- self-drawn additive border so the proc is never left with no indicator.
--
-- Applied to whichever frame should signal a proc: the proc-alert slot when it is
-- enabled, otherwise the primary slot. State is cached on the host frame.

local ALERT_SCALE = 1.6   -- native overlay size relative to the icon (bumped slightly so the glow ring sits outside the keybind corner)
local GLOW_SCALE  = 1.8   -- fallback border size relative to the icon

-- Fallback only: a self-drawn gold border pulsed by a looping AnimationGroup.
local function SizeFallbackGlow(g, frame)
    local w, h = frame:GetWidth() or 32, frame:GetHeight() or 32
    g:ClearAllPoints()
    g:SetPoint("CENTER", frame, "CENTER", 0, 0)
    g:SetSize(w * GLOW_SCALE, h * GLOW_SCALE)
end

local function EnsureFallbackGlow(frame)
    if frame.hklGlow then return frame.hklGlow end
    local g = CreateFrame("Frame", nil, frame)
    g:SetFrameLevel(frame:GetFrameLevel() + 8)
    local tex = g:CreateTexture(nil, "OVERLAY")
    tex:SetAllPoints(g)
    tex:SetTexture("Interface\\Buttons\\UI-ActionButton-Border")
    tex:SetBlendMode("ADD")
    tex:SetVertexColor(1, 0.9, 0.3)
    local ag = g:CreateAnimationGroup()
    ag:SetLooping("REPEAT")
    local a1 = ag:CreateAnimation("Alpha"); a1:SetOrder(1); a1:SetDuration(0.45); a1:SetFromAlpha(1.0); a1:SetToAlpha(0.35)
    local a2 = ag:CreateAnimation("Alpha"); a2:SetOrder(2); a2:SetDuration(0.45); a2:SetFromAlpha(0.35); a2:SetToAlpha(1.0)
    g.anim = ag
    g:Hide()
    frame.hklGlow = g
    frame:HookScript("OnSizeChanged", function(self)
        if self.hklGlow and self.hklGlow:IsShown() then SizeFallbackGlow(self.hklGlow, self) end
    end)
    return g
end

-- Create (once) and position the native proc-glow overlay on `frame`. Prefers the
-- modern flipbook template (`ActionButtonSpellAlertTemplate` — the thick border with
-- wisps continuously travelling around it, driven by a looping FlipBook ProcLoop
-- animation), falling back to the classic activation-alert template. The overlay's
-- `hklKind` records which one so play/stop drive the right animations. Returns the
-- overlay or nil if neither template exists on this build.
local function EnsureNativeAlert(frame)
    if frame.hklAlert then return frame.hklAlert end
    if frame.hklAlertFailed then return nil end

    local overlay, kind
    local ok, o = pcall(CreateFrame, "Frame", nil, frame, "ActionButtonSpellAlertTemplate")
    if ok and o and (o.ProcLoop or o.ProcStartAnim) then
        overlay, kind = o, "flipbook"
    else
        if o then o:Hide(); o:SetParent(nil) end
        local ok2, o2 = pcall(CreateFrame, "Frame", nil, frame, "ActionBarButtonSpellActivationAlert")
        if ok2 and o2 then overlay, kind = o2, "classic" end
    end
    if not overlay then frame.hklAlertFailed = true; return nil end

    overlay.hklKind = kind
    frame.hklAlert  = overlay
    -- The flipbook template's start anim leaves its texture on the last frame; hide it
    -- when it finishes so only the looping wisps remain.
    if kind == "flipbook" and overlay.ProcStartAnim and overlay.ProcStartFlipbook then
        overlay.ProcStartAnim:HookScript("OnFinished", function() overlay.ProcStartFlipbook:Hide() end)
    end
    local function size(self)
        local sz = (self:GetWidth() or 32) * ALERT_SCALE
        overlay:SetSize(sz, sz)
        overlay:ClearAllPoints()
        overlay:SetPoint("CENTER", self, "CENTER", 0, 0)
        -- The flipbook textures are SetAtlas'd to a fixed native size, so the start
        -- flipbook renders as a small square inside the overlay. Pin both to fill the
        -- overlay so the intro scales with the icon like the loop does.
        if overlay.ProcStartFlipbook then overlay.ProcStartFlipbook:SetAllPoints(overlay) end
        if overlay.ProcLoopFlipbook  then overlay.ProcLoopFlipbook:SetAllPoints(overlay) end
    end
    size(frame)
    frame:HookScript("OnSizeChanged", size)  -- track db.iconSize live
    return overlay
end

local function ShowGlow(frame)
    if not frame then return end
    local overlay = EnsureNativeAlert(frame)
    if overlay then
        frame.hklGlowMode = "native"
        overlay:Show()
        if overlay.hklKind == "flipbook" then
            if overlay.ProcLoopFlipbook then overlay.ProcLoopFlipbook:Show() end
            if overlay.ProcStartFlipbook then overlay.ProcStartFlipbook:Show() end
            if overlay.ProcStartAnim then pcall(overlay.ProcStartAnim.Play, overlay.ProcStartAnim) end
            if overlay.ProcLoop      then pcall(overlay.ProcLoop.Play, overlay.ProcLoop) end  -- continuous wisps
        else  -- classic
            if overlay.animOut and overlay.animOut:IsPlaying() then pcall(overlay.animOut.Stop, overlay.animOut) end
            if overlay.animIn and not overlay.animIn:IsPlaying() then pcall(overlay.animIn.Play, overlay.animIn) end
        end
        return
    end
    -- Fallback: self-drawn border.
    frame.hklGlowMode = "fallback"
    local g = EnsureFallbackGlow(frame)
    SizeFallbackGlow(g, frame)
    g:Show()
    if not g.anim:IsPlaying() then g.anim:Play() end
end

local function HideGlow(frame)
    if not frame then return end
    if frame.hklGlowMode == "native" and frame.hklAlert then
        local overlay = frame.hklAlert
        if overlay.hklKind == "flipbook" then
            if overlay.ProcLoop      then pcall(overlay.ProcLoop.Stop, overlay.ProcLoop) end
            if overlay.ProcStartAnim then pcall(overlay.ProcStartAnim.Stop, overlay.ProcStartAnim) end
            overlay:Hide()
        else
            if overlay.animIn and overlay.animIn:IsPlaying() then pcall(overlay.animIn.Stop, overlay.animIn) end
            if overlay.animOut then pcall(overlay.animOut.Play, overlay.animOut) else overlay:Hide() end
        end
        frame.hklGlowMode = nil
        return
    end
    if frame.hklGlow then
        if frame.hklGlow.anim:IsPlaying() then frame.hklGlow.anim:Stop() end
        frame.hklGlow:Hide()
    end
end

-- Primary-slot proc glow (used only when the proc-alert slot is disabled).
local function StopGlowPulse()
    isGlowActive = false
    if slots[1] then HideGlow(slots[1].frame) end
end

local function StartGlowPulse()
    if isGlowActive then return end
    isGlowActive = true
    if slots[1] then ShowGlow(slots[1].frame) end
end

-- Glow on the primary slot only when the dedicated proc-alert slot is NOT enabled
-- (per design: the proc glow lives on the proc slot if enabled, else the primary).
local function UpdateGlowState(spellID)
    if db.showProcGlow and not db.showProcAlert
       and C_SpellActivationOverlay.IsSpellOverlayed(spellID) then
        StartGlowPulse()
    else
        StopGlowPulse()
    end
end

-- Proc-alert slot glow (the extra icon shown for off-rotation procs).
local function StopAlertGlowPulse()
    if not isAlertGlowActive then return end  -- nothing to stop; skip log noise
    DLog("ALERT_GLOW", "stopped")
    isAlertGlowActive = false
    HideGlow(procAlertFrame)
end

local function StartAlertGlowPulse()
    if isAlertGlowActive then return end
    isAlertGlowActive = true
    DLog("ALERT_GLOW", "started")
    ShowGlow(procAlertFrame)
end

-- Shared out-of-range tint: desaturate + red when the spell cannot reach the target
-- (Blizzard's Cooldown Manager look). `extraDesat` keeps the icon desaturated for
-- another reason (a secondary slot on cooldown). Used by both the suggestion slots and
-- the proc-alert slot, so the proc icon also fades to red — even while it is glowing.
local function ApplyRangeTint(iconTexture, realSlot, extraDesat)
    local outOfRange = false
    if db.showOutOfRange and realSlot then
        local ok, inRange = pcall(C_ActionBar.IsActionInRange, realSlot)
        if ok and inRange == false then outOfRange = true end
    end
    iconTexture:SetDesaturated(outOfRange or extraDesat or false)
    if outOfRange then
        iconTexture:SetVertexColor(1.0, 0.30, 0.30)
    else
        iconTexture:SetVertexColor(1, 1, 1)
    end
end

-- Show or hide the proc-alert icon (the extra frame to the LEFT of display).
-- Sets currentAlertSpellID so Refresh()'s slot loop can exclude duplicates.
-- Must be called BEFORE the secondary slot render loop in Refresh().
--
-- Candidate sources (combined):
--   1. activeOverlaySpells — event-tracked; reliable when GLOW_SHOW fired this session.
--   2. cachedRotSpells / GetRotationSpells() — catches procs that were already active
--      before the addon loaded (after a /reload with proc up, GLOW_SHOW never re-fires).
-- For each candidate, C_SpellActivationOverlay.IsSpellOverlayed() is queried directly
-- (same pattern as UpdateGlowState does for the primary slot).
local function UpdateProcAlert(primarySpellID)
    currentAlertSpellID = nil
    if not procAlertFrame or not db.showProcAlert then
        if procAlertFrame then procAlertFrame:Hide() end
        return
    end

    -- Build candidate set from all known sources
    local candidates = {}
    for sid in pairs(activeOverlaySpells) do candidates[sid] = true end
    -- Use the cached rotation list; if not yet populated, ask the engine directly
    local rotList = (#cachedRotSpells > 0) and cachedRotSpells or nil
    if not rotList then
        local ok, live = pcall(C_AssistedCombat.GetRotationSpells)
        rotList = (ok and type(live) == "table") and live or nil
    end
    if rotList then
        for _, sid in ipairs(rotList) do candidates[sid] = true end
    end

    -- Pick the first candidate that is currently overlayed, is not the primary suggestion,
    -- has a keybind (proxy for "on the action bar"), and is not on a real cooldown.
    -- Uses IsSpellOnCooldown (tracks spells with base CD > 1500ms) rather than
    -- IsSpellAvailable so GCD-only proc spells are never incorrectly blocked.
    local alertSpellID
    for spellID in pairs(candidates) do
        if spellID ~= primarySpellID and C_SpellActivationOverlay.IsSpellOverlayed(spellID) then
            if GetSpellKeybind(spellID) ~= "" and not IsSpellOnCooldown(spellID) then
                alertSpellID = spellID
                break
            end
        end
    end

    if alertSpellID then
        local si = C_Spell.GetSpellInfo(alertSpellID)
        if si and si.iconID then
            procAlertFrame.iconTexture:SetTexture(si.iconID)
            -- Fade the proc icon to red when out of range too, independent of its glow.
            ApplyRangeTint(procAlertFrame.iconTexture, GetRealSlot(alertSpellID), false)
            if db.showKeybind and procAlertFrame.keybindText then
                procAlertFrame.keybindText:SetText(GetSpellKeybind(alertSpellID))
                procAlertFrame.keybindText:Show()
            elseif procAlertFrame.keybindText then
                procAlertFrame.keybindText:Hide()
            end
            currentAlertSpellID = alertSpellID
            if not procAlertFrame:IsShown() then
                DLog("ALERT_SHOW", string.format("spellID=%d (%s)", alertSpellID, si.name or "?"))
            end
            procAlertFrame:Show()
            -- The glow border is gated by showProcGlow; the proc-alert icon itself
            -- stays (showProcAlert controls the icon, showProcGlow the glow).
            if db.showProcGlow then StartAlertGlowPulse() else StopAlertGlowPulse() end
            return
        end
    end
    if procAlertFrame:IsShown() then
        DLog("ALERT_HIDE", "no overlayed candidate found")
        lastSkippedAlertID = nil
    end
    if procAlertFrame.keybindText then procAlertFrame.keybindText:Hide() end
    StopAlertGlowPulse()
    procAlertFrame:Hide()
end

-- Per-slot icon tint: out-of-range red fade (checked on the slot's own realSlotID so
-- every slot, not just the primary, reacts) combined with the on-cooldown desaturation
-- for secondary slots.
local function ApplyIconTint(slot, i, entry)
    ApplyRangeTint(slot.iconTexture, entry.realSlotID, i > 1 and entry.onCooldown)
end

-- Learned guesses get a blue border so they read as predictions, not RA output.
local function ApplyPredictBorder(slot, predicted)
    if slot.hklPredicted == predicted then return end
    slot.hklPredicted = predicted
    if predicted then
        slot.frame:SetBackdropBorderColor(0.25, 0.75, 1.0, 1.0)
    else
        slot.frame:SetBackdropBorderColor(0.5, 0.5, 0.5, 0.9)
    end
end

-- What slot 2 is showing right now (effective ID), for accuracy stats.
local shownSlot2, shownSlot2Pred = nil, false

Refresh = function()
    if #slots == 0 then return end  -- BuildSlots not yet called
    if editMode then EditModeRender(); return end  -- edit mode: placeholder rendering, skip normal RA logic

    local showOk, reason = ShouldShow()
    if not showOk then
        -- Hard stop (dead / vehicle / cinematic) — suppress proc alert too
        if currentSuggestionID ~= nil then
            DLog("SUPPRESS", "ShouldShow=false reason=" .. tostring(reason))
        end
        currentSuggestionID = nil
        lastLogSuggID = nil
        lastRawSuggID = nil
        lastSkippedAlertID = nil
        wipe(lastOverrideLogID)
        StopGlowPulse()
        StopAlertGlowPulse()
        currentAlertSpellID = nil
        if procAlertFrame then procAlertFrame:Hide() end
        display:Hide()
        Log("display suppressed — reason:", reason)
        return
    end

    local queue   = GetSuggestionQueue(db.numSuggestions)
    local primary = queue[1]
    shownSlot2, shownSlot2Pred = nil, false
    LearnTick(primary and primary.spellID)

    if not primary or not primary.spellID then
        -- RA has no suggestion yet (pre-combat / RA idle) but a proc may still
        -- be active — update the proc alert independently of the main display.
        Log("No active suggestion — hiding display")
        currentSuggestionID = nil
        StopGlowPulse()
        UpdateProcAlert(nil)
        display:Hide()
        return
    end

    local primaryInfo = C_Spell.GetSpellInfo(primary.spellID)
    if not primaryInfo or not primaryInfo.iconID then
        Log("No spell info for", primary.spellID, "— hiding display")
        currentSuggestionID = nil
        StopGlowPulse()
        UpdateProcAlert(nil)
        display:Hide()
        return
    end

    -- Resolve proc-alert BEFORE the slot loop so currentAlertSpellID is set and
    -- secondary slots can skip any spell already claimed by the proc-alert slot.
    UpdateProcAlert(primary.spellID)

    -- Update each slot's icon texture.
    -- Priority: 1) main suggestion (slot 1), 2) proc-alert slot (left of display),
    -- 3) secondary slots — filled sequentially from the queue, skipping any spell
    --    already claimed by the proc-alert so there are never visual gaps.
    local nextQueueIdx = 2  -- queue read pointer for secondary slots (slots 2+)
    for i = 1, db.numSuggestions do
        local slot  = slots[i]
        local entry
        if i == 1 then
            entry = queue[1]
        else
            -- Advance past any entry already shown in the proc-alert slot
            while nextQueueIdx <= queueCount and
                  queue[nextQueueIdx].spellID == currentAlertSpellID do
                if lastSkippedAlertID ~= currentAlertSpellID then
                    local si2 = C_Spell.GetSpellInfo(queue[nextQueueIdx].spellID)
                    DLog("SLOT", string.format("queue[%d] SKIPPED (alert has it) spellID=%d (%s)",
                        nextQueueIdx, queue[nextQueueIdx].spellID, si2 and si2.name or "?"))
                    lastSkippedAlertID = currentAlertSpellID
                end
                nextQueueIdx = nextQueueIdx + 1
            end
            entry = (nextQueueIdx <= queueCount) and queue[nextQueueIdx] or nil
            nextQueueIdx = nextQueueIdx + 1
        end

        if entry and entry.spellID then
            local iconID = (i == 1) and entry.spellID or (entry.overrideSpellID or entry.spellID)
            local si = (i == 1) and primaryInfo or C_Spell.GetSpellInfo(iconID)
            if si and si.iconID then
                if i > 1 and lastSlotSpellID[i] ~= entry.spellID then
                    DLog("SLOT", string.format("slot=%d spellID=%d (%s)", i, entry.spellID, si.name or "?"))
                    lastSlotSpellID[i] = entry.spellID
                end
                slot.iconTexture:SetTexture(si.iconID)
                ApplyIconTint(slot, i, entry)
                ApplyPredictBorder(slot, i > 1 and entry.predicted or false)
                if i == 2 then shownSlot2, shownSlot2Pred = iconID, entry.predicted or false end
                slot.frame:Show()
                if db.showKeybind and slot.keybindText then
                    -- Two-stage lookup: prefer realSlotID direct binding, fall back to
                    -- GetSpellKeybind (which has keybindCache). The naive `realSlotID and
                    -- GetSlotKeybind(...) or GetSpellKeybind(...)` form silently skips the
                    -- fallback when GetSlotKeybind returns "" because "" is truthy in Lua.
                    local kb = ""
                    if entry.realSlotID then
                        kb = GetSlotKeybind(entry.realSlotID)
                        if kb ~= "" then
                            GetStanceCache()[entry.spellID] = kb  -- keep this stance's cache warm for post-shapeshift transient
                            local logEntry = kb .. ":realslot"
                            if lastKeybindLog[entry.spellID] ~= logEntry then
                                lastKeybindLog[entry.spellID] = logEntry
                                DLog("KEYBIND", string.format("spellID=%d key=%s source=realslot slot=%d", entry.spellID, kb, entry.realSlotID))
                            end
                        end
                    end
                    if kb == "" then
                        kb = GetSpellKeybind(entry.overrideSpellID or entry.spellID)
                    end
                    slot.keybindText:SetText(kb)
                    slot.keybindText:Show()
                elseif slot.keybindText then
                    slot.keybindText:Hide()
                end
            else
                if i > 1 and lastSlotSpellID[i] ~= nil then
                    DLog("SLOT", string.format("slot=%d hidden (no spellinfo)", i))
                    lastSlotSpellID[i] = nil
                end
                slot.iconTexture:SetDesaturated(false)
                slot.iconTexture:SetVertexColor(1, 1, 1)
                slot.frame:Hide()
                if slot.keybindText then slot.keybindText:Hide() end
            end
        else
            if i > 1 and lastSlotSpellID[i] ~= nil then
                DLog("SLOT", string.format("slot=%d hidden (no entry)", i))
                lastSlotSpellID[i] = nil
            end
            slot.iconTexture:SetDesaturated(false)
            slot.iconTexture:SetVertexColor(1, 1, 1)
            slot.frame:Hide()
            if slot.keybindText then slot.keybindText:Hide() end
        end
    end

    -- Hide slots beyond numSuggestions (guards against numSuggestions being reduced)
    for i = db.numSuggestions + 1, MAX_SLOTS do
        if slots[i] then slots[i].frame:Hide() end
    end

    -- Primary-slot decorations (slot 1 only)
    local sid   = primary.spellID
    local rslot = primary.realSlotID
    Log("Showing spellID", sid, "iconID", primaryInfo.iconID, "realSlot", tostring(rslot))

    currentSuggestionID = sid
    if sid ~= lastLogSuggID then
        DLog("SUGGEST", string.format("spellID=%d name=%s iconID=%s",
            sid, primaryInfo.name or "?", tostring(primaryInfo.iconID)))
        lastLogSuggID = sid
    end
    UpdateGlowState(sid)

    -- Out-of-range feedback is applied per-slot in the render loop above
    -- (ApplyIconTint), so the display reaches every suggestion, not just slot 1.

    display:Show()
    Log("display:Show() — numSuggestions:", db.numSuggestions,
        "x:", db.x, "y:", db.y)
end

-- ── Combat Polling ────────────────────────────────────────────────────────────
-- OnUpdate fires at the configured poll rate and calls Refresh() to track
-- the Rotation Assistant suggestion. Only runs when Rotation Assistant is active AND the player is in combat.
local function OnUpdate(_, dt)
    elapsed = elapsed + dt
    if elapsed >= db.pollRate then
        elapsed = 0
        Refresh()
    end
end

-- Start the poll loop only when Rotation Assistant is actually configured and we're in combat.
-- Called from combat-start and from action bar change events so the loop can
-- activate mid-combat if the player adds the Rotation Assistant button during a fight.
local function StartPollLoop()
    elapsed = db.pollRate  -- fire on the very next frame
    display:SetScript("OnUpdate", OnUpdate)
    Log("Poll loop started")
end

local function StopPollLoop()
    display:SetScript("OnUpdate", nil)
    currentSuggestionID = nil
    StopGlowPulse()
    Log("Poll loop stopped")
end

-- Drive the poll purely by display visibility: whenever the display is shown (by any
-- path), keep refreshing so movement-driven state (the out-of-range tint) updates live
-- rather than only when the suggestion changes; when it hides, stop (OnUpdate is free
-- while hidden). This supersedes the old combat-only gating, which left the tint frozen
-- out of combat and whenever Rotation Assistant wasn't flagged "active".
display:SetScript("OnShow", StartPollLoop)
display:SetScript("OnHide", StopPollLoop)
display:Hide()  -- start hidden so the first Refresh that shows it fires OnShow → poll starts

-- ── Edit Mode ─────────────────────────────────────────────────────────────────

-- Renders all slot frames as visible placeholders. Called by Refresh() whenever
-- editMode is true, bypassing the normal RA suggestion pipeline entirely.
EditModeRender = function()
    display:Show()

    for i = 1, db.numSuggestions do
        local s = slots[i]
        if s then
            s.frame:Show()
            -- Use placeholder only if no real spell icon is currently loaded
            if not s.iconTexture:GetTexture() then
                s.iconTexture:SetTexture(PLACEHOLDER_ICON)
            end
            s.iconTexture:SetDesaturated(false)
            s.iconTexture:SetVertexColor(1, 1, 1)
            if s.editLabel   then s.editLabel:Show() end
            if s.keybindText then s.keybindText:Hide() end
        end
    end
    -- Hide slots beyond numSuggestions
    for i = db.numSuggestions + 1, MAX_SLOTS do
        if slots[i] then slots[i].frame:Hide() end
    end

    if procAlertFrame then
        procAlertFrame:Show()
        if not procAlertFrame.iconTexture:GetTexture() then
            procAlertFrame.iconTexture:SetTexture(PLACEHOLDER_ICON)
        end
        -- In edit mode drag is allowed regardless of db.locked; locked state
        -- only controls whether proc moves independently or with the display.
        procAlertFrame:EnableMouse(not db.procAlertLocked)
        if procAlertFrame.editLabel then procAlertFrame.editLabel:Show() end
        if procAlertFrame.lockLabel then
            if db.procAlertLocked then
                procAlertFrame.lockLabel:SetText(L["PROC_LOCK_LABEL"])
            else
                procAlertFrame.lockLabel:SetText(L["PROC_FREE_LABEL"])
            end
            procAlertFrame.lockLabel:Show()
        end
        if procAlertFrame.keybindText then procAlertFrame.keybindText:Hide() end
    end

    if display.editBanner then display.editBanner:Show() end
end

local function EnterEditMode()
    editMode = true
    StopPollLoop()
    display:EnableMouse(true)  -- always draggable in edit mode, regardless of db.locked
    EditModeRender()
    local lockStatus = db.procAlertLocked and L["PROC_LOCKED_STATUS"] or L["PROC_FREE_STATUS"]
    print("|cff88ccffHekiLight:|r " .. L["EDIT_MODE_ON"])
    print("  " .. L["Drag the main row or the proc slot to reposition them."])
    print("  " .. L["Proc slot: "] .. lockStatus .. "  (/hkl procalert lock|unlock)")
    print("  " .. L["/hkl edit to exit and save."])
end

local function ExitEditMode()
    editMode = false
    -- Restore normal drag/mouse state
    display:EnableMouse(not db.locked)
    if procAlertFrame then
        procAlertFrame:EnableMouse(not db.locked and not db.procAlertLocked)
    end
    -- Hide all edit UI elements
    for i = 1, MAX_SLOTS do
        local s = slots[i]
        if s and s.editLabel then s.editLabel:Hide() end
    end
    if procAlertFrame then
        if procAlertFrame.editLabel then procAlertFrame.editLabel:Hide() end
        if procAlertFrame.lockLabel then procAlertFrame.lockLabel:Hide() end
    end
    if display.editBanner then display.editBanner:Hide() end
    -- Resume normal rendering; restart poll loop if we were in combat
    Refresh()
    if inCombat then StartPollLoop() end
    print("|cff88ccffHekiLight:|r " .. L["EDIT_MODE_OFF"])
end

-- ── Event Handling ────────────────────────────────────────────────────────────

local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:RegisterEvent("PLAYER_ENTERING_WORLD")
events:RegisterEvent("PLAYER_REGEN_DISABLED")   -- combat start
events:RegisterEvent("PLAYER_REGEN_ENABLED")    -- combat end
events:RegisterEvent("UPDATE_BINDINGS")
events:RegisterEvent("ACTIONBAR_SLOT_CHANGED")
events:RegisterEvent("ACTIONBAR_UPDATE_STATE")  -- fires when Rotation Assistant changes highlight
events:RegisterEvent("SPELL_ACTIVATION_OVERLAY_GLOW_SHOW")  -- proc glow appears
events:RegisterEvent("SPELL_ACTIVATION_OVERLAY_GLOW_HIDE")  -- proc glow fades
events:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")             -- track real-CD casts for grey filter
events:RegisterEvent("UNIT_FLAGS")
events:RegisterEvent("UNIT_HEALTH")
events:RegisterEvent("UNIT_ENTERED_VEHICLE")
events:RegisterEvent("UNIT_EXITED_VEHICLE")
events:RegisterEvent("CINEMATIC_START")
events:RegisterEvent("CINEMATIC_STOP")
events:RegisterEvent("PLAY_MOVIE")
events:RegisterEvent("STOP_MOVIE")
events:RegisterEvent("PLAYER_TARGET_CHANGED")
-- Bar swaps: skyriding mount/dismount, druid forms, stealth, paging, override bars.
-- These don't fire ACTIONBAR_SLOT_CHANGED, and can happen mid-combat.
events:RegisterEvent("UPDATE_BONUS_ACTIONBAR")
events:RegisterEvent("ACTIONBAR_PAGE_CHANGED")
events:RegisterEvent("UPDATE_OVERRIDE_ACTIONBAR")
events:RegisterEvent("UPDATE_SHAPESHIFT_FORM")
-- Learned next-spell data is keyed by spec + talent loadout.
events:RegisterEvent("PLAYER_SPECIALIZATION_CHANGED")
events:RegisterEvent("TRAIT_CONFIG_UPDATED")

events:SetScript("OnEvent", function(_, event, arg1, arg2, arg3)
    if event == "ADDON_LOADED" and arg1 == ADDON_NAME then
        InitDB()
        BuildSlots()
        BuildMinimapButton()
        -- Populate HekiLightST after InitDB() (db/dbChar) and BuildSlots()
        -- (procAlertFrame) are both complete; before BuildSettingsPanel() reads them.
        -- Apply* functions and Refresh are module-level locals defined after InitDB(),
        -- so they cannot be referenced inside InitDB() by Lua's upvalue scoping rules.
        HekiLightST.db                  = db
        HekiLightST.dbChar               = dbChar
        HekiLightST.display              = display
        HekiLightST.slots                = slots
        HekiLightST.procAlertFrame       = procAlertFrame
        HekiLightST.cachedRotSpells      = cachedRotSpells
        HekiLightST.Refresh              = function() Refresh() end
        HekiLightST.ApplySlotLayout      = ApplySlotLayout
        HekiLightST.ApplyKeybindStyle    = ApplyKeybindStyle
        HekiLightST.ApplyKeybindAnchor   = ApplyKeybindAnchor
        HekiLightST.ApplyProcAlertLayout = ApplyProcAlertLayout
        HekiLightST.ApplyPosition        = ApplyPosition
        HekiLightST.L                   = L
        HekiLightST.DEFAULTS             = DEFAULTS
        HekiLightST.MAX_SLOTS            = MAX_SLOTS
        HekiLightST.isEditMode           = function() return editMode end
        HekiLightST.EditModeRender       = EditModeRender
        HekiLightST.setSettingsCategory  = function(cat) settingsCategory = cat end
        HekiLightST.GetSlotKeybind       = GetSlotKeybind
        HekiLightST.SetMinimapShown      = SetMinimapShown
        HekiLightST.StopGlowPulse        = StopGlowPulse
        BuildSettingsPanel()

    elseif event == "PLAYER_ENTERING_WORLD" then
        RebuildSlotBindings()
        if UnitAffectingCombat("player") then
            inCombat = true
        end
        if IsAssistActive() then StartPollLoop() end
        Refresh()
        -- RA may not have fully initialized yet at this point.
        -- Retry after 1 s to pre-warm cachedRotSpells before the player
        -- opens the Ignored Spells panel for the first time.
        C_Timer.After(1, function()
            if #cachedRotSpells == 0 then
                local ok, spells = pcall(C_AssistedCombat.GetRotationSpells)
                if ok and type(spells) == "table" and #spells > 0 then
                    wipe(cachedRotSpells)
                    for i, sid in ipairs(spells) do cachedRotSpells[i] = sid end
                    ApplyClassDefaultIgnores(spells)
                end
            else
                ApplyClassDefaultIgnores(cachedRotSpells)
            end
        end)

    elseif event == "PLAYER_REGEN_DISABLED" then
        inCombat = true
        if keybindRefreshTimer then keybindRefreshTimer:Cancel(); keybindRefreshTimer = nil end
        RebuildSlotBindings()  -- ensure SLOT_BINDINGS is current before first poll
        -- keybindCache is per stance and kept across fights so a lookup that misses
        -- right after mounting / shapeshifting still has a good key; only the
        -- DLog change-detect is reset. UPDATE_BINDINGS clears the cache.
        wipe(lastKeybindLog)
        -- Poll only when rotation assistance is active (Rotation Assistant button or Assisted Highlight).
        -- ACTIONBAR_SLOT_CHANGED will start the loop if the feature is enabled mid-combat.
        if IsAssistActive() then StartPollLoop() end
        Log("Entered combat")

    elseif event == "PLAYER_REGEN_ENABLED" then
        inCombat = false
        lastRawSuggID = nil
        LearnResetChain()
        wipe(recentlyCastSpells)
        -- Refresh hides the display if it should no longer show (OnHide stops the poll);
        -- if it stays visible, the OnShow-driven poll keeps running so the range tint
        -- continues to track movement out of combat.
        Refresh()
        Log("Left combat")

    elseif event == "ACTIONBAR_UPDATE_STATE" then
        -- State changes (button highlights) don't affect slot assignments; just re-render.
        Refresh()

    elseif event == "UPDATE_BONUS_ACTIONBAR" or event == "ACTIONBAR_PAGE_CHANGED" or
           event == "UPDATE_OVERRIDE_ACTIONBAR" or event == "UPDATE_SHAPESHIFT_FORM" then
        -- The visible main bar swapped (mount/dismount, shapeshift, page). Safe in
        -- combat: only reads button slots and bindings. Defer one frame so
        -- Blizzard's ActionButtons have updated .action before we read it.
        -- UPDATE_SHAPESHIFT_FORM can fire often; only act when the stance changed.
        local before = lastStanceKey
        if event ~= "UPDATE_SHAPESHIFT_FORM" or GetStanceKey() ~= before then
            C_Timer.After(0, function()
                RebuildSlotBindings()
                GetStanceKey()
                Refresh()
            end)
        end

    elseif event == "ACTIONBAR_SLOT_CHANGED" or
           event == "UPDATE_BINDINGS" then
        -- Slot content or keybinding actually changed — rebuild the map then re-render.
        RebuildSlotBindings()
        wipe(lastKeybindLog)  -- reset DLog change-detect
        -- A rebind makes every cached key wrong; slot moves keep the per-stance
        -- cache as a transient-miss fallback (overwritten on the next good lookup).
        if event == "UPDATE_BINDINGS" then wipe(keybindCache) end
        Refresh()
        -- If assist feature was just enabled mid-combat, start polling now.
        if inCombat and IsAssistActive() then StartPollLoop() end
        -- Out of combat, FindSpellActionButtons has a transient nil window immediately
        -- after a slot change (e.g., shapeshifting out of Travel Form). The Refresh()
        -- above likely misses it. Schedule a deferred repopulation after the window closes.
        if not inCombat then
            if keybindRefreshTimer then keybindRefreshTimer:Cancel() end
            keybindRefreshTimer = C_Timer.NewTimer(0.3, function()
                keybindRefreshTimer = nil
                if not inCombat then Refresh() end
            end)
        end

    elseif event == "SPELL_ACTIVATION_OVERLAY_GLOW_SHOW" then
        -- Track all active proc overlays; update proc-alert icon and border pulse
        activeOverlaySpells[arg1] = true
        local si_ev = C_Spell.GetSpellInfo(arg1)
        DLog("PROC_SHOW", string.format("spellID=%d (%s) isPrimary=%s",
            arg1, si_ev and si_ev.name or "?", tostring(arg1 == currentSuggestionID)))
        if arg1 == currentSuggestionID and db.showProcGlow then
            StartGlowPulse()
        end
        if inCombat or db.showMode == "always" then
            UpdateProcAlert(currentSuggestionID)
        end

    elseif event == "SPELL_ACTIVATION_OVERLAY_GLOW_HIDE" then
        -- Proc overlay faded; remove from tracking and refresh proc-alert icon
        activeOverlaySpells[arg1] = nil
        local si_ev2 = C_Spell.GetSpellInfo(arg1)
        DLog("PROC_HIDE", string.format("spellID=%d (%s)", arg1, si_ev2 and si_ev2.name or "?"))
        if arg1 == currentSuggestionID then
            StopGlowPulse()
        end
        if inCombat or db.showMode == "always" then
            UpdateProcAlert(currentSuggestionID)
        end

    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        -- arg1 = unit, arg2 = castGUID, arg3 = spellID
        -- Track spells with a real cooldown (base CD > 1.5 s) so secondary
        -- icons can be greyed while they are on cooldown.
        -- GetSpellBaseCooldown returns base CD in ms as a plain Lua number.
        if arg1 == "player" and arg3 then
            local baseCDms = GetSpellBaseCooldown(arg3) or 0
            if baseCDms > 1500 then
                recentlyCastSpells[arg3] = true
            end
            LearnOnCast(arg3, shownSlot2, shownSlot2Pred, lastBase2)
        end

    elseif event == "PLAYER_SPECIALIZATION_CHANGED" or event == "TRAIT_CONFIG_UPDATED" then
        if event ~= "PLAYER_SPECIALIZATION_CHANGED" or arg1 == "player" then
            learnCtxKey = nil
            LearnResetChain()
        end

    elseif event == "CINEMATIC_START" or event == "PLAY_MOVIE" then
        inCinematic = true; display:Hide()

    elseif event == "CINEMATIC_STOP" or event == "STOP_MOVIE" then
        inCinematic = false; Refresh()

    elseif event == "UNIT_FLAGS" or event == "UNIT_HEALTH" then
        -- These fire every damage/heal tick — only re-render when visibility would change
        -- (dead state, vehicle state). Full Refresh on every tick is a perf hazard.
        if arg1 == "player" then
            local canShow = ShouldShow()
            if canShow ~= display:IsShown() then Refresh() end
        end

    elseif event == "UNIT_ENTERED_VEHICLE" then
        if arg1 == "player" then Refresh() end

    elseif event == "UNIT_EXITED_VEHICLE" then
        if arg1 == "player" then Refresh() end

    elseif event == "PLAYER_TARGET_CHANGED" then
        Refresh()
    end
end)

-- ── Slash Commands ────────────────────────────────────────────────────────────

local SHOW_MODES  = { always = true, active = true }
local KB_OUTLINES = { outline = "OUTLINE", thick = "THICKOUTLINE", none = "" }
local KB_ANCHORS  = {
    bottomright = "BOTTOMRIGHT", bottomleft = "BOTTOMLEFT",
    topright    = "TOPRIGHT",    topleft    = "TOPLEFT",
    center      = "CENTER",
}

local ALWAYS_HIDE_FLAGS = {
    dead      = { key = "hideWhenDead",      label = L["Always hide when dead"] },
    vehicle   = { key = "hideWhenVehicle",   label = L["Always hide in a vehicle"] },
    cinematic = { key = "hideWhenCinematic", label = L["Always hide during cinematics"] },
}

-- Data-driven condition maps for slash commands.
local function PrintHelp()
    print("|cff88ccffHekiLight|r commands:")
    print("  /hkl edit                  toggle Edit Mode (show placeholders, drag to reposition)")
    print("  /hkl lock                  lock display position")
    print("  /hkl unlock                unlock display position")
    print("  /hkl reset                 reset all settings to defaults")
    print("  /hkl scale <0.2–3.0>       set display scale")
    print("  /hkl size  <16–256>        set icon size in pixels")
    print("  /hkl suggestions <1–5>     set number of icon slots (default 3)")
    print("  /hkl spacing <0–32>        set pixel gap between icons")
    print("  /hkl poll  <seconds>       set poll rate (default 0.05)")
    print("  /hkl keybind on|off        toggle keybind text")
    print("  /hkl range on|off          toggle out-of-range tint")
    print("  /hkl procglow on|off       toggle proc glow border pulse")
    print("  /hkl kbsize <8–24>         set keybind text font size")
    print("  /hkl kbcolor <r> <g> <b>   set keybind text color (0–1 each; e.g. 1 0.82 0 = yellow)")
    print("  /hkl kboutline outline|thick|none  set keybind text outline style")
    print("  /hkl kbanchor br|bl|tr|tl|center   set keybind text corner position")
    print("  /hkl show always|active    set show mode (active = in combat or attackable target)")
    print("  /hkl hide dead on|off      toggle hide when dead")
    print("  /hkl hide vehicle on|off   toggle hide in vehicle")
    print("  /hkl hide cinematic on|off toggle hide during cinematics")
    print("  /hkl minimap on|off        toggle minimap button")
    print("  /hkl procalert lock        lock proc slot to main display (moves together)")
    print("  /hkl procalert unlock      free proc slot — drag independently")
    print("  /hkl ignore <spellID>      hide a spell from the secondary list")
    print("  /hkl unignore <spellID>    re-show a spell in the secondary list")
    print("  /hkl ignorelist            list ignored spells")
    print("  /hkl kb slots <spellID>    list bar slots and keybinds for a spell")
    print("  /hkl kb pin <spellID> <slot>  pin which slot drives the keybind label")
    print("  /hkl kb clear <spellID>    remove a keybind slot override")
    print("  /hkl kb list               list all keybind overrides")
    print("  /hkl learn on|off          learn and show the most likely next spells in slots 2+")
    print("  /hkl learn reset           forget learned data for this spec and loadout")
    print("  /hkl stats                 show how often slot 2 guessed the next spell")
    print("  /hkl debug                 toggle debug output")
    print("  /hkl status                print current Rotation Assistant state")
end

SLASH_HEKILIGHT1 = "/hekilight"
SLASH_HEKILIGHT2 = "/hkl"
SlashCmdList["HEKILIGHT"] = function(msg)
    msg = strtrim(msg:lower())

    if msg == "edit" then
        if editMode then ExitEditMode() else EnterEditMode() end

    elseif msg == "lock" then
        db.locked = true
        display:EnableMouse(false)
        print("|cff88ccffHekiLight:|r " .. L["Display locked."])

    elseif msg == "unlock" then
        db.locked = false
        display:EnableMouse(true)
        print("|cff88ccffHekiLight:|r " .. L["Display unlocked — drag to reposition."])

    elseif msg == "reset" then
        wipe(db)
        for k, v in pairs(DEFAULTS) do db[k] = v end
        ApplyPosition()
        display:SetScale(db.scale)
        ApplySlotLayout()
        ApplyKeybindStyle()
        Refresh()
        print("|cff88ccffHekiLight:|r " .. L["All settings reset to defaults."])

    elseif msg:find("^scale%s") then
        local v = tonumber(msg:match("^scale%s+(.+)$"))
        if v and v >= 0.2 and v <= 3.0 then
            db.scale = v
            display:SetScale(v)
            print("|cff88ccffHekiLight:|r " .. string.format(L["SCALE_FMT"], v))
        else
            print("|cff88ccffHekiLight:|r " .. L["Scale must be between 0.2 and 3.0."])
        end

    elseif msg:find("^size%s") then
        local v = tonumber(msg:match("^size%s+(.+)$"))
        if v and v >= 16 and v <= 256 then
            db.iconSize = v
            ApplySlotLayout()
            Refresh()
            print("|cff88ccffHekiLight:|r " .. string.format(L["ICON_SIZE_FMT"], v))
        else
            print("|cff88ccffHekiLight:|r " .. L["Size must be between 16 and 256."])
        end

    elseif msg:find("^suggestions%s") then
        local v = tonumber(msg:match("^suggestions%s+(.+)$"))
        if v and v >= 1 and v <= 5 then
            db.numSuggestions = math.floor(v)
            ApplySlotLayout()
            Refresh()
            print("|cff88ccffHekiLight:|r " .. string.format(L["SUGGESTIONS_FMT"], db.numSuggestions))
        else
            print("|cff88ccffHekiLight:|r " .. L["Suggestions must be between 1 and 5."])
        end

    elseif msg:find("^spacing%s") then
        local v = tonumber(msg:match("^spacing%s+(.+)$"))
        if v and v >= 0 and v <= 32 then
            db.iconSpacing = math.floor(v)
            ApplySlotLayout()
            Refresh()
            print("|cff88ccffHekiLight:|r " .. string.format(L["SPACING_FMT"], db.iconSpacing))
        else
            print("|cff88ccffHekiLight:|r " .. L["Spacing must be between 0 and 32."])
        end

    elseif msg:find("^poll%s") then
        local v = tonumber(msg:match("^poll%s+(.+)$"))
        if v and v >= 0.016 and v <= 1.0 then
            db.pollRate = v
            print("|cff88ccffHekiLight:|r " .. string.format(L["POLL_FMT"], v))
        else
            print("|cff88ccffHekiLight:|r " .. L["Poll rate must be between 0.016 and 1.0."])
        end

    elseif msg == "keybind on" then
        db.showKeybind = true
        Refresh()
        print("|cff88ccffHekiLight:|r " .. L["Keybind text enabled."])

    elseif msg == "keybind off" then
        db.showKeybind = false
        if slots[1] and slots[1].keybindText then slots[1].keybindText:Hide() end
        print("|cff88ccffHekiLight:|r " .. L["Keybind text disabled."])

    elseif msg == "range on" then
        db.showOutOfRange = true
        Refresh()
        print("|cff88ccffHekiLight:|r " .. L["Out-of-range tint enabled."])

    elseif msg == "range off" then
        db.showOutOfRange = false
        Refresh()  -- re-render so the red tint clears from all slots immediately
        print("|cff88ccffHekiLight:|r " .. L["Out-of-range tint disabled."])

    elseif msg == "learn on" then
        db.learnNextSpell = true
        Refresh()
        print("|cff88ccffHekiLight:|r " .. L["Next-spell learning enabled. Slots 2+ use your play once there is enough data."])

    elseif msg == "learn off" then
        db.learnNextSpell = false
        LearnResetChain()
        Refresh()
        print("|cff88ccffHekiLight:|r " .. L["Next-spell learning disabled."])

    elseif msg == "learn reset" then
        dbChar.learn[GetLearnCtxKey()] = nil
        LearnResetChain()
        Refresh()
        print("|cff88ccffHekiLight:|r " .. L["Learned next-spell data cleared for this spec and loadout."])

    elseif msg == "stats" then
        local lt = dbChar.learn[GetLearnCtxKey()]
        local function pct(h, t) return t > 0 and string.format("%d%% (%d/%d)", math.floor(h * 100 / t + 0.5), h, t) or "—" end
        print("|cff88ccffHekiLight|r " .. L["next-spell stats (this spec and loadout):"])
        print("  " .. L["Learning:"] .. " " .. (db.learnNextSpell and L["on"] or L["off"]))
        if not lt then
            print("  " .. L["No data yet. Turn learning on and fight with the Rotation Assistant."])
        else
            local samples = 0
            for k, row in pairs(lt.t) do
                if k:sub(1, 2) == "0:" then samples = samples + row.n end
            end
            print("  " .. L["Recent samples:"] .. " " .. samples)
            print("  " .. L["Slot 2 right:"] .. " " .. pct(lt.hit, lt.tot))
            print("  " .. L["...when it was a learned guess:"] .. " " .. pct(lt.predHit, lt.predTot))
            print("  " .. L["...plain rotation-list order:"] .. " " .. pct(lt.baseHit, lt.baseTot))
        end

    elseif msg == "procglow on" then
        db.showProcGlow = true
        Refresh()
        print("|cff88ccffHekiLight:|r " .. L["Proc glow border enabled."])

    elseif msg == "procglow off" then
        db.showProcGlow = false
        StopGlowPulse()
        Refresh()  -- also clears the proc-alert slot glow via UpdateProcAlert
        print("|cff88ccffHekiLight:|r " .. L["Proc glow border disabled."])

    elseif msg:find("^kbsize%s") then
        local v = tonumber(msg:match("^kbsize%s+(.+)$"))
        if v and v >= 8 and v <= 24 then
            db.keybindFontSize = v
            ApplyKeybindStyle(); Refresh()
            print("|cff88ccffHekiLight:|r " .. string.format(L["KBSIZE_FMT"], v))
        else
            print("|cff88ccffHekiLight:|r " .. L["kbsize must be between 8 and 24."])
        end

    elseif msg:find("^kbcolor%s") then
        local r, g, b = msg:match("^kbcolor%s+([%d%.]+)%s+([%d%.]+)%s+([%d%.]+)$")
        r, g, b = tonumber(r), tonumber(g), tonumber(b)
        if r and g and b then
            db.keybindColorR = math.max(0, math.min(1, r))
            db.keybindColorG = math.max(0, math.min(1, g))
            db.keybindColorB = math.max(0, math.min(1, b))
            ApplyKeybindStyle(); Refresh()
            print("|cff88ccffHekiLight:|r " .. L["Keybind color set."])
        else
            print("|cff88ccffHekiLight:|r " .. L["Usage: /hkl kbcolor <r> <g> <b>  (values 0–1, e.g. 1 0.82 0 for yellow)"])
        end

    elseif msg:find("^kboutline%s") then
        local arg = strtrim(msg:match("^kboutline%s+(.+)$") or "")
        local val = KB_OUTLINES[arg]
        if val ~= nil then
            db.keybindOutline = val
            ApplyKeybindStyle()
            print("|cff88ccffHekiLight:|r " .. string.format(L["KBOUTLINE_FMT"], (arg == "none" and "none" or arg)))
        else
            print("|cff88ccffHekiLight:|r " .. L["Usage: /hkl kboutline outline|thick|none"])
        end

    elseif msg:find("^kbanchor%s") then
        local arg = strtrim(msg:match("^kbanchor%s+(.+)$") or "")
        local val = KB_ANCHORS[arg]
        if val then
            db.keybindAnchor = val
            ApplyKeybindAnchor()
            print("|cff88ccffHekiLight:|r " .. string.format(L["KBANCHOR_FMT"], val))
        else
            print("|cff88ccffHekiLight:|r " .. L["Usage: /hkl kbanchor bottomright|bottomleft|topright|topleft|center"])
        end

    elseif msg:find("^show%s") then
        local arg = strtrim(msg:match("^show%s+(.+)$") or "")
        if SHOW_MODES[arg] then
            db.showMode = arg
            Refresh()
            print("|cff88ccffHekiLight:|r " .. string.format(L["SHOWMODE_FMT"], arg))
        else
            print("|cff88ccffHekiLight:|r " .. L["Usage: /hkl show always|active"])
        end

    elseif msg:find("^hide%s") then
        local flag, toggle = msg:match("^hide%s+(%a+)%s+(on|off)$")
        local entry = flag and ALWAYS_HIDE_FLAGS[flag]
        if entry and toggle then
            db[entry.key] = (toggle == "on")
            Refresh()
            print("|cff88ccffHekiLight:|r " .. entry.label .. " → " .. toggle)
        else
            print("|cff88ccffHekiLight:|r " .. L["Usage: /hkl hide dead|vehicle|cinematic on|off"])
        end

    elseif msg == "minimap on" then
        SetMinimapShown(true)
        print("|cff88ccffHekiLight:|r " .. L["Minimap button shown."])

    elseif msg == "minimap off" then
        SetMinimapShown(false)
        print("|cff88ccffHekiLight:|r " .. L["Minimap button hidden."])

    elseif msg == "procalert lock" then
        db.procAlertLocked = true
        ApplyProcAlertLayout()
        if editMode then EditModeRender() end  -- update lock indicator immediately
        print("|cff88ccffHekiLight:|r " .. L["Proc slot locked to main display."])

    elseif msg == "procalert unlock" then
        -- Snapshot the current on-screen position BEFORE releasing the anchor so
        -- the frame stays exactly where it is visually — no jump to any default.
        if procAlertFrame then
            local sx, sy = procAlertFrame:GetCenter()
            local ux, uy = UIParent:GetCenter()
            db.procAlertX = math.floor((sx - ux) + 0.5)
            db.procAlertY = math.floor((sy - uy) + 0.5)
        end
        db.procAlertLocked = false
        ApplyProcAlertLayout()
        if editMode then EditModeRender() end  -- update lock indicator immediately
        print("|cff88ccffHekiLight:|r " .. L["Proc slot is free — drag it independently."])

    elseif msg:find("^ignore%s") then
        local arg = strtrim(msg:match("^ignore%s+(.+)$") or "")
        local sid = tonumber(arg)
        if sid then
            dbChar.ignoredSpells[sid] = true
            local si = C_Spell.GetSpellInfo(sid)
            local name = si and si.name or tostring(sid)
            print("|cff88ccffHekiLight:|r " .. name .. " [" .. sid .. "]" .. L[" will no longer appear in the secondary list."])
            Refresh()
        else
            print("|cff88ccffHekiLight:|r " .. L["Usage: /hkl ignore <spellID>"])
        end

    elseif msg:find("^unignore%s") then
        local arg = strtrim(msg:match("^unignore%s+(.+)$") or "")
        local sid = tonumber(arg)
        if sid then
            dbChar.ignoredSpells[sid] = nil
            local si = C_Spell.GetSpellInfo(sid)
            local name = si and si.name or tostring(sid)
            print("|cff88ccffHekiLight:|r " .. name .. " [" .. sid .. "]" .. L[" restored to the secondary list."])
            Refresh()
        else
            print("|cff88ccffHekiLight:|r " .. L["Usage: /hkl unignore <spellID>"])
        end

    elseif msg == "ignorelist" then
        local sorted = {}
        for sid in pairs(dbChar.ignoredSpells) do sorted[#sorted + 1] = sid end
        table.sort(sorted)
        if #sorted == 0 then
            print("|cff88ccffHekiLight:|r " .. L["No spells are hidden from the secondary list."])
        else
            print("|cff88ccffHekiLight:|r " .. L["Spells hidden from the secondary list:"])
            for _, sid in ipairs(sorted) do
                local si = C_Spell.GetSpellInfo(sid)
                local name = si and si.name or "(unknown)"
                print("  " .. name .. " [" .. sid .. "]  — /hkl unignore " .. sid .. " " .. L["to restore"])
            end
        end

    elseif msg == "kb" or msg:find("^kb%s") then
        local sub, rest = msg:match("^kb%s+(%S+)%s*(.*)")
        rest = rest and strtrim(rest) or ""

        if sub == "slots" then
            local sid = tonumber(rest)
            if not sid then
                print("|cff88ccffHekiLight:|r Usage: /hkl kb slots <spellID>")
            else
                local ok, slots = pcall(C_ActionBar.FindSpellActionButtons, sid)
                local si = C_Spell.GetSpellInfo(sid)
                local name = si and si.name or tostring(sid)
                if ok and slots and #slots > 0 then
                    print("|cff88ccffHekiLight:|r Keybinds for spellID " .. sid .. " (" .. name .. "):")
                    local found = false
                    for _, slot in ipairs(slots) do
                        if not C_ActionBar.IsAssistedCombatAction(slot) then
                            local key = GetSlotKeybind(slot)
                            print("  Slot " .. slot .. "  → " .. (key ~= "" and key or "(unbound)"))
                            found = true
                        end
                    end
                    if not found then
                        print("|cff88ccffHekiLight:|r No action bar slots found for spellID " .. sid)
                    end
                else
                    print("|cff88ccffHekiLight:|r No action bar slots found for spellID " .. sid)
                end
            end

        elseif sub == "pin" then
            local sidStr, slotStr = rest:match("^(%d+)%s+(%d+)$")
            local sid = tonumber(sidStr)
            local slot = tonumber(slotStr)
            if not sid or not slot or sid <= 0 or slot <= 0 then
                print("|cff88ccffHekiLight:|r Usage: /hkl kb pin <spellID> <slot>")
            else
                dbChar.keybindOverrides[sid] = slot
                local si = C_Spell.GetSpellInfo(sid)
                local name = si and si.name or tostring(sid)
                local key = GetSlotKeybind(slot)
                print("|cff88ccffHekiLight:|r Keybind pinned: " .. name .. " [" .. sid .. "] → Slot " .. slot .. " (" .. (key ~= "" and key or "unbound") .. ")")
            end

        elseif sub == "clear" then
            local sid = tonumber(rest)
            if not sid then
                print("|cff88ccffHekiLight:|r Usage: /hkl kb clear <spellID>")
            else
                dbChar.keybindOverrides[sid] = nil
                local si = C_Spell.GetSpellInfo(sid)
                local name = si and si.name or tostring(sid)
                print("|cff88ccffHekiLight:|r Keybind override cleared for " .. name .. " [" .. sid .. "]")
            end

        elseif sub == "list" then
            local sorted = {}
            for sid in pairs(dbChar.keybindOverrides) do sorted[#sorted + 1] = sid end
            table.sort(sorted)
            if #sorted == 0 then
                print("|cff88ccffHekiLight:|r No keybind overrides set.")
            else
                print("|cff88ccffHekiLight:|r Keybind overrides:")
                for _, sid in ipairs(sorted) do
                    local slot = dbChar.keybindOverrides[sid]
                    local si = C_Spell.GetSpellInfo(sid)
                    local name = si and si.name or tostring(sid)
                    print("  " .. name .. " [" .. sid .. "] → Slot " .. slot)
                end
            end

        else
            print("|cff88ccffHekiLight:|r Usage: /hkl kb slots <spellID> | pin <spellID> <slot> | clear <spellID> | list")
        end

    elseif msg == "debug" then
        DEBUG = not DEBUG
        print("|cff88ccffHekiLight:|r " .. (DEBUG and L["DEBUG_ON_FMT"] or L["DEBUG_OFF_FMT"]))

    elseif msg == "log" or msg:find("^log%s") then
        local n = tonumber(msg:match("^log%s+(%d+)$")) or 30
        -- Prefer current session; fall back to last session if current is empty
        local src = (#sessionLog > 0) and sessionLog or (HekiLightDB.lastSessionLog or {})
        local label = (#sessionLog > 0) and L["current session"] or L["previous session (current is empty)"]
        local total = #src
        n = math.min(n, total)
        if n == 0 then
            print("|cff88ccffHekiLight:|r " .. L["No log data. Play a fight then /reload, or use /hkl log after combat."])
        else
            print("|cff88ccffHekiLight:|r " .. string.format(L["HINT_LOG_FMT"], n, total, label))
            local start = total - n + 1
            for i = start, total do
                print("  " .. src[i])
            end
        end

    elseif msg == "status" then
        local hasRA       = C_ActionBar.HasAssistedCombatActionButtons()
        local hasHighlight = GetCVarBool("assistedCombatHighlight")
        local hasEngine   = C_AssistedCombat.GetNextCastSpell ~= nil

        -- Detection mode summary
        local mode
        if hasRA and hasHighlight then
            mode = "|cff00ff00Rotation Assistant + Assisted Highlight|r"
        elseif hasRA then
            mode = "|cffffff00Rotation Assistant only|r"
        elseif hasHighlight then
            mode = "|cffffff00Assisted Highlight only|r"
        else
            mode = "|cffff4444none — rotation assistance is off|r"
        end

        -- Current suggestion from engine
        local currentSpellID
        if hasEngine then
            pcall(function() currentSpellID = C_AssistedCombat.GetNextCastSpell(false) end)
        end
        local spellDesc = "(none)"
        if currentSpellID then
            local si = C_Spell.GetSpellInfo(currentSpellID)
            spellDesc = si and (si.name .. " [" .. currentSpellID .. "]") or tostring(currentSpellID)
        end

        local canShow, suppressReason = ShouldShow()
        print("|cff88ccffHekiLight status:|r")
        print("  Detection mode:", mode)
        print("  GetNextCastSpell API:", tostring(hasEngine))
        print("  Current suggestion:", spellDesc)
        print("  In combat:", tostring(inCombat))
        print("  Display visible:", tostring(display:IsShown()))
        if canShow then
            print("  Suppression: |cff00ff00none|r — icon allowed to show")
        else
            print("  Suppression: |cffff4444" .. suppressReason .. "|r — icon hidden")
        end

    else
        PrintHelp()
    end
end
