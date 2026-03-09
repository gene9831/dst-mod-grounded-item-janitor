--[[
    DST Mod: Track world day when items are on the ground (server-side only)
    References:
    - https://github.com/vietnd69/dst-scripts (inventoryitem.lua)
    - https://github.com/vietnd69/dst-api-webdocs

    Uses a custom component (groundeditemtracker) for clean data ownership and persistence.
    Component is defined inline to avoid modimport path issues.
]]

-- Log output (use modprint in full DST environment).
-- Use native DST modprint when available, fall back to a prefixed print for tools.
local function FallbackModPrint(msg)
    print("[Grounded Item Janitor] " .. tostring(msg))
end

local ModPrint = (modprint or FallbackModPrint)
local ToNumber = GLOBAL and GLOBAL.tonumber or tonumber

-- Mod configuration (read once in modmain).
local LANGUAGE = "en"
local DEBUG_LOG = false
local ENABLE_CLEANUP_ANNOUNCE = true
local DAYS_BEFORE_CLEANUP = 35
local START_CLEANUP_AFTER_DAY = 140
local KEEP_LAST = 2             -- keep at most this many newest groups per prefab when cleaning
local CLEANUP_INTERVAL_DAYS = 1 -- run cleanup every N days (1 = every day)
local CUSTOM_WATCHED_PREFABS = ""
local CUSTOM_SURFACE_ANNOUNCE_PREFIX = ""
local CUSTOM_CAVE_ANNOUNCE_PREFIX = ""
local PREFAB_KEEP_LAST = {}

if GetModConfigData then
    -- Language: "en", "zh", etc.
    local lang = GetModConfigData("language")
    if type(lang) == "string" then
        LANGUAGE = lang
    end

    -- Debug logging flag (extra tracker logs).
    local cfg = GetModConfigData("enable_debug_log")
    if type(cfg) == "boolean" then
        DEBUG_LOG = cfg
    end

    -- Ground cleanup tuning.
    local n = GetModConfigData("days_before_cleanup")
    if type(n) == "number" and n > 0 then
        DAYS_BEFORE_CLEANUP = n
    end
    local start = GetModConfigData("start_cleanup_after_day")
    if type(start) == "number" and start >= 0 then
        START_CLEANUP_AFTER_DAY = start
    end

    -- Per-prefab: keep this many newest groups when cleaning; 0 = remove all.
    local keep = GetModConfigData("keep_last")
    if type(keep) == "number" and keep >= 0 then
        KEEP_LAST = keep
    end

    -- Run cleanup every N days (1 = every day, 2 = every 2 days, etc.).
    local interval = GetModConfigData("cleanup_interval_days")
    if type(interval) == "number" and interval >= 1 and interval <= 5 then
        CLEANUP_INTERVAL_DAYS = interval
    end

    -- Custom tracked prefab rules from Configs Extended text input.
    local custom_prefabs = GetModConfigData("custom_watched_prefabs")
    if type(custom_prefabs) == "string" then
        CUSTOM_WATCHED_PREFABS = custom_prefabs
    end

    -- Cleanup announce switch.
    local announce = GetModConfigData("enable_cleanup_announce")
    if type(announce) == "boolean" then
        ENABLE_CLEANUP_ANNOUNCE = announce
    end

    -- Optional custom announce prefixes; empty string keeps the defaults.
    local surface_prefix = GetModConfigData("custom_surface_announce_prefix")
    if type(surface_prefix) == "string" then
        CUSTOM_SURFACE_ANNOUNCE_PREFIX = surface_prefix
    end

    local cave_prefix = GetModConfigData("custom_cave_announce_prefix")
    if type(cave_prefix) == "string" then
        CUSTOM_CAVE_ANNOUNCE_PREFIX = cave_prefix
    end
end

-- Debouncer: invokes callback(key, count) after no calls for delay seconds.
local DEBOUNCE_DELAY = 1

-- Aggregates repeated keys and invokes callback after delay.
local function CreateDebouncer(delay, callback)
    if not callback then
        return function() end
    end
    delay = delay or DEBOUNCE_DELAY
    local pending = {}

    return function(key)
        if not pending[key] then
            pending[key] = { count = 0, task = nil }
        end
        local entry = pending[key]
        entry.count = entry.count + 1

        -- Reset timer on each call so callback runs only after silence for delay seconds
        if entry.task and entry.task.Cancel then
            entry.task:Cancel()
        end

        local world = GLOBAL.TheWorld
        if world then
            entry.task = world:DoTaskInTime(delay, function()
                callback(key, entry.count)
                pending[key] = nil
            end)
        else
            callback(key, entry.count)
            pending[key] = nil
        end
    end
end

local DebouncedPrint = CreateDebouncer(DEBOUNCE_DELAY, function(key, count)
    ModPrint(count == 1 and key or string.format("%s [x%d]", key, count))
end)

-- Ground items tracked by GUID for cleanup after N days (configurable in mod options).
local GROUND_ITEMS_TRACKED = {}       -- [guid] = true
local CLEANUP_DELAY_AFTER_NEW_DAY = 5 -- seconds after day change before running cleanup

local function AddToTrackedSet(inst)
    if inst and inst.GUID then
        GROUND_ITEMS_TRACKED[inst.GUID] = true
    end
end

local function RemoveFromTrackedSet(inst)
    if inst and inst.GUID then
        GROUND_ITEMS_TRACKED[inst.GUID] = nil
    end
end

local function TrimString(value)
    if type(value) ~= "string" then
        return nil
    end
    local trimmed = value:match("^%s*(.-)%s*$")
    if trimmed == "" then
        return nil
    end
    return trimmed
end

local function NormalizePrefabName(value)
    local trimmed = TrimString(value)
    if not trimmed then
        return nil
    end
    return string.lower(trimmed)
end

-- Returns current world day (cycles). Tries world.state first, else worldstate component (DST API varies).
local function GetCurrentWorldDay()
    local world = GLOBAL.TheWorld
    if not world then
        return 0
    end
    if world.state and world.state.cycles ~= nil then
        return world.state.cycles
    end
    if world.components and world.components.worldstate and world.components.worldstate.data then
        return world.components.worldstate.data.cycles or 0
    end
    return 0
end

-- Returns (result_or_nil, should_unregister).
-- result = { ground_drop_day, last_awake_day, stack_size } when item should be removed; nil otherwise.
-- should_unregister = true means drop from tracked set only (no entity to remove).
local function ShouldRemoveGroundItem(inst, current_day)
    if not inst or not inst:IsValid() or not inst.prefab then
        return nil, true
    end
    local tracker = inst.components.groundeditemtracker
    if not tracker or not tracker.ground_drop_day then
        return nil, true
    end
    -- Base cleanup days + extra days from awake_count:
    -- extra_days = (awake_count - 1) * 5, clamped to [0, 20]
    local awake_count = tracker.awake_count or 0
    local extra_days = 0
    if awake_count > 1 then
        extra_days = (awake_count - 1) * 5
        if extra_days > 20 then
            extra_days = 20
        end
    end
    local required_days = DAYS_BEFORE_CLEANUP + extra_days

    if (current_day - tracker.ground_drop_day) < required_days then
        return nil, false
    end
    -- Only remove if entity is "asleep" (far from players); avoid deleting items in active player range
    if not (inst.IsAsleep and inst:IsAsleep()) then
        return nil, false
    end

    local stack_size = 1
    if inst.components and inst.components.stackable and inst.components.stackable.StackSize then
        stack_size = inst.components.stackable:StackSize()
    end

    return {
        ground_drop_day = tracker.ground_drop_day,
        last_awake_day = tracker.last_awake_day,
        stack_size = stack_size,
    }, false
end

-- Get localized display name for prefab (server-side, using STRINGS.NAMES).
local function GetPrefabDisplayNameFromName(prefab)
    if not prefab then
        return "unknown"
    end
    local key = string.upper(prefab)
    local strings = STRINGS or GLOBAL.STRINGS
    if strings and strings.NAMES and strings.NAMES[key] then
        return strings.NAMES[key]
    end
    return prefab
end

local ANNOUNCE_PREFIX_MASTER_EN = "[Grounded Item Janitor][Surface] Cleaned"
local ANNOUNCE_PREFIX_CAVE_EN = "[Grounded Item Janitor][Cave] Cleaned"
local ANNOUNCE_PREFIX_MASTER_ZH = "[地面物品清理助手][地表] 清理了"
local ANNOUNCE_PREFIX_CAVE_ZH = "[地面物品清理助手][洞穴] 清理了"

local ANNOUNCE_SUFFIX_EN = '... and %d more types'
local ANNOUNCE_SUFFIX_ZH = '... 和 %d 种更多物品'

local function IsCaveWorld()
    local world = GLOBAL.TheWorld
    return world and world:HasTag("cave")
end

local function GetAnnouncePrefix()
    local is_cave_world = IsCaveWorld()
    local custom_prefix = CUSTOM_SURFACE_ANNOUNCE_PREFIX
    if is_cave_world then
        custom_prefix = CUSTOM_CAVE_ANNOUNCE_PREFIX
    end
    local trimmed_custom_prefix = TrimString(custom_prefix)
    if trimmed_custom_prefix then
        return trimmed_custom_prefix
    end

    if LANGUAGE == "zh" then
        return is_cave_world and ANNOUNCE_PREFIX_CAVE_ZH or ANNOUNCE_PREFIX_MASTER_ZH
    end
    return is_cave_world and ANNOUNCE_PREFIX_CAVE_EN or ANNOUNCE_PREFIX_MASTER_EN
end

local function GetAnnounceSuffix()
    return LANGUAGE == "zh" and ANNOUNCE_SUFFIX_ZH or ANNOUNCE_SUFFIX_EN
end

local function AnnounceCleanupSummary(summaries)
    if not ENABLE_CLEANUP_ANNOUNCE then
        return
    end

    if not summaries or #summaries == 0 then
        return
    end

    if not GLOBAL.TheNet then
        return
    end

    table.sort(summaries, function(a, b)
        if a.total ~= b.total then
            return a.total > b.total -- larger count first
        end
        return a.prefab < b.prefab   -- tie-breaker: name ascending
    end)

    local MAX_SHOW = 5
    local shown = {}
    for i = 1, math.min(MAX_SHOW, #summaries) do
        local entry = summaries[i]
        local display = GetPrefabDisplayNameFromName(entry.prefab)
        shown[#shown + 1] = string.format("%s x%d", display, entry.total)
    end

    local announce_prefix = GetAnnouncePrefix()
    local msg = string.format("%s %s", announce_prefix, table.concat(shown, ", "))
    if #summaries > MAX_SHOW then
        msg = msg .. " " .. string.format(GetAnnounceSuffix(), #summaries - MAX_SHOW)
    end

    GLOBAL.TheNet:Announce(msg)
end

local function GetKeepLastForPrefab(prefab)
    if prefab and PREFAB_KEEP_LAST and PREFAB_KEEP_LAST[prefab] ~= nil then
        local keep_last = PREFAB_KEEP_LAST[prefab]
        if type(keep_last) == "number" and keep_last >= 0 then
            return keep_last
        end
    end

    if KEEP_LAST < 0 then
        return 0
    end
    return KEEP_LAST
end

-- Prevents running cleanup twice the same day when cycleschanged fires multiple times (e.g. on load)
local last_cleanup_cycle = nil

-- Removes tracked ground items that have been on the ground >= configured days.
local function RunDailyCleanup()
    local world = GLOBAL.TheWorld
    local Ents = GLOBAL.Ents
    if not world or not Ents then
        return
    end

    local current_day = GetCurrentWorldDay()

    -- Run only every CLEANUP_INTERVAL_DAYS (world day is 0-based)
    local interval = CLEANUP_INTERVAL_DAYS
    if interval > 1 and current_day % interval ~= 0 then
        return
    end

    if current_day < START_CLEANUP_AFTER_DAY + DAYS_BEFORE_CLEANUP then
        return
    end
    if last_cleanup_cycle == current_day then
        return
    end
    last_cleanup_cycle = current_day

    -- to_remove[prefab_name] = { total = number, results = { { ground_drop_day, last_awake_day, stack_size, inst }, ... } }
    local to_remove = {}
    for guid, _ in pairs(GROUND_ITEMS_TRACKED) do
        local inst = Ents[guid]
        local result, unregister = ShouldRemoveGroundItem(inst, current_day)
        if unregister then
            -- Invalid or no tracker: just drop from set (no entity to remove)
            RemoveFromTrackedSet(inst)
        elseif result then
            local prefab = inst.prefab
            if not to_remove[prefab] then
                to_remove[prefab] = { total = 0, results = {} }
            end
            table.insert(to_remove[prefab].results, {
                ground_drop_day = result.ground_drop_day,
                last_awake_day = result.last_awake_day,
                stack_size = result.stack_size,
                inst = inst,
            })
            to_remove[prefab].total = to_remove[prefab].total + result.stack_size
        end
    end

    -- Sort each prefab's removal list:
    -- larger last_awake_day later, then larger stack_size later, then larger ground_drop_day later.
    for prefab, group in pairs(to_remove) do
        local results = group.results
        table.sort(results, function(a, b)
            local a_last = a.last_awake_day or -math.huge
            local b_last = b.last_awake_day or -math.huge
            if a_last ~= b_last then
                return a_last < b_last
            end
            local a_stack = a.stack_size
            local b_stack = b.stack_size
            if a_stack ~= b_stack then
                return a_stack < b_stack
            end
            local a_drop = a.ground_drop_day or -math.huge
            local b_drop = b.ground_drop_day or -math.huge
            return a_drop < b_drop
        end)

        -- Remove all but the newest keep_last groups for this prefab.
        local keep_last = GetKeepLastForPrefab(prefab)
        local remove_count = #results - keep_last
        if remove_count < 0 then
            remove_count = 0
        end

        local removed_total = 0
        for i = 1, remove_count do
            local r = results[i]
            r.inst:Remove()
            removed_total = removed_total + r.stack_size
        end
        group.removed_total = removed_total

        if DEBUG_LOG then
            local parts = {}
            for i, r in ipairs(results) do
                parts[#parts + 1] = string.format(
                    "#%d(day=%s,last_awake=%s,size=%d)",
                    i,
                    tostring(r.ground_drop_day or "?"),
                    tostring(r.last_awake_day or "?"),
                    r.stack_size
                )
            end
            ModPrint(string.format(
                "[DEBUG] Cleanup: %s removed=%d total_stacks=%d kept_groups=%d total_groups=%d [%s]",
                prefab,
                group.removed_total,
                group.total,
                #results - remove_count,
                #results,
                table.concat(parts, "; ")
            ))
        end
    end

    local summaries = {}
    for prefab, group in pairs(to_remove) do
        local total = group.removed_total
        if total > 0 then
            ModPrint(string.format("Cleanup: removed %s x%d (day %d)", prefab, total, current_day))
            summaries[#summaries + 1] = { prefab = prefab, total = total }
        end
    end

    -- Announce a compact summary to players (single chat line, truncated if too long).
    AnnounceCleanupSummary(summaries)
end

local function GetGroundedItemTracker(inst)
    if not (inst and inst:IsValid()) then
        return nil
    end
    local self = inst.components.groundeditemtracker
    return self
end

local function ItemIsInGround(inst)
    local invitem = inst.components.inventoryitem
    if not invitem or invitem:IsHeld() then
        return false
    end
    return true
end

-- Component: stores world day when item is on ground; persists via OnSave/OnLoad.
local GroundedItemTracker = Class(function(self, inst)
    self.inst = inst
    self.ground_drop_day = nil -- world day when dropped/spawned on ground; nil if held
    self.awake_count = 0       -- how many times this item has been awake
    self.last_awake_day = nil  -- world day of last awake; used to limit to once per day

    local invitem = inst.components.inventoryitem
    if not invitem then
        return
    end

    inst:ListenForEvent("ondropped", self._on_dropped, inst)
    inst:ListenForEvent("onpickup", self._on_picked_up, inst)
    inst:ListenForEvent("entitywake", self._on_entity_wake, inst)
    -- Next-frame check for items that spawned already on ground (e.g. from chopping)
    inst:DoTaskInTime(0, self._on_spawned, inst)
end)

function GroundedItemTracker._on_spawned(inst)
    local self = GetGroundedItemTracker(inst)
    if not self then
        return
    end
    if not ItemIsInGround(inst) then
        return
    end
    if inst:IsInLimbo() then
        return -- Not in world yet
    end
    self:_record_ground_day("spawned")
end

function GroundedItemTracker._on_dropped(inst)
    local self = GetGroundedItemTracker(inst)
    if not self then
        return
    end
    self:_record_ground_day("dropped")
end

function GroundedItemTracker._on_picked_up(inst, data)
    local self = GetGroundedItemTracker(inst)
    if not self then
        return
    end
    self:_clear_ground_day(data)
end

-- Called when entity wakes (enters simulation). Increment awake_count at most once per day.
function GroundedItemTracker._on_entity_wake(inst)
    local self = GetGroundedItemTracker(inst)
    if not self then
        return
    end
    -- Only count when item is on ground (not held)
    if not ItemIsInGround(inst) then
        return
    end
    local current_day = GetCurrentWorldDay()
    if self.last_awake_day == current_day then
        return -- Already counted this day
    end
    self.awake_count = self.awake_count + 1
    self.last_awake_day = current_day
    if DEBUG_LOG and self.awake_count > 1 then
        local msg = string.format("[DEBUG] Tracker: awake %s at day %d, awake_count=%d",
            inst.prefab or "unknown", current_day, self.awake_count)
        DebouncedPrint(msg)
    end
end

function GroundedItemTracker:_record_ground_day(source)
    -- Keep existing drop day if already set (e.g. same item dropped again)
    local day = self.ground_drop_day or GetCurrentWorldDay()
    self.ground_drop_day = day
    AddToTrackedSet(self.inst)

    if DEBUG_LOG then
        local msg = string.format("[DEBUG] Tracker: [%s] %s on ground at day %d",
            source, self.inst.prefab or "unknown", day)
        DebouncedPrint(msg)
    end
end

function GroundedItemTracker:_clear_ground_day(data)
    local drop_day = self.ground_drop_day
    self.ground_drop_day = nil
    RemoveFromTrackedSet(self.inst)
    if DEBUG_LOG then
        local picker = data and data.owner
        local picker_name = (picker and (picker.name or picker.prefab or "unknown")) or "unknown"
        local msg = string.format("[DEBUG] Tracker: picked up %s by %s (was on ground since day %s)",
            self.inst.prefab or "unknown", picker_name, drop_day ~= nil and tostring(drop_day) or "?")
        DebouncedPrint(msg)
    end
end

function GroundedItemTracker:GetGroundDropDay()
    return self.ground_drop_day
end

function GroundedItemTracker:GetAwakeCount()
    return self.awake_count or 0
end

function GroundedItemTracker:OnSave()
    if self.ground_drop_day ~= nil then
        return {
            ground_drop_day = self.ground_drop_day,
            awake_count = self.awake_count or 0,
            last_awake_day = self.last_awake_day,
        }
    end
end

function GroundedItemTracker:OnLoad(data)
    if data and data.ground_drop_day ~= nil then
        self.ground_drop_day = data.ground_drop_day
        self.awake_count = data.awake_count or 0
        self.last_awake_day = data.last_awake_day
        AddToTrackedSet(self.inst)
    else
        -- No saved data (new entity or migration): clear and stop tracking
        self.ground_drop_day = nil
        RemoveFromTrackedSet(self.inst)
    end
end

function GroundedItemTracker:OnRemoveFromEntity()
    RemoveFromTrackedSet(self.inst)
    self.inst:RemoveEventCallback("ondropped", self._on_dropped)
    self.inst:RemoveEventCallback("onpickup", self._on_picked_up)
    self.inst:RemoveEventCallback("entitywake", self._on_entity_wake)
end

-- Mod sandbox has no normal require(); preload lets AddComponent("groundeditemtracker") resolve
if GLOBAL and GLOBAL.package and GLOBAL.package.preload then
    GLOBAL.package.preload["components/groundeditemtracker"] = function() return GroundedItemTracker end
end

local function AddGroundedItemTracker(inst)
    if not GLOBAL.TheWorld.ismastersim then
        return
    end
    if not inst or not inst:IsValid() then
        return
    end
    local invitem = inst.components.inventoryitem
    if not invitem or not invitem.canbepickedup then
        return
    end
    if inst:HasTag("FX") or inst:HasTag("DECOR") then
        return -- Don't track visual-only or decorative entities
    end
    inst:AddComponent("groundeditemtracker")
end

-- test spoiled_food=0,poop=abc,twigs=-1,flint=4.8,rocks=,=true,=4,unknownxxx123,,silk=1,silk=4

local WATCHED_PREFABS = {
    spoiled_food = true,  -- 腐烂物 Rot
    poop = true,          -- 粪肥 Manure
    guano = true,         -- 鸟粪 Guano
    pinecone = true,      -- 松果 Pine Cone
    acorn = true,         -- 桦栗果 Birchnut
    twigs = true,         -- 树枝 Twigs
    log = true,           -- 木头 Log
    charcoal = true,      -- 木炭 Charcoal
    flint = true,         -- 燧石 Flint
    rocks = true,         -- 石头 Rocks
    nitre = true,         -- 硝石 Nitre
    silk = true,          -- 蜘蛛丝 Silk
    spidergland = true,   -- 蜘蛛腺体 Spider Gland
    stinger = true,       -- 针刺 Stinger
    houndstooth = true,   -- 犬牙 Hound's Tooth
    feather_crow = true,  -- 黑色羽毛 Jet Feather
    feather_robin = true, -- 红色羽毛 Crimson Feather
}

local function ParseCustomPrefabRuleValue(value)
    if not value then
        return false, nil, nil
    end

    local lowered_value = string.lower(value)
    if lowered_value == "true" then
        return true, true, nil
    end
    if lowered_value == "false" then
        return true, false, nil
    end

    local keep_last = ToNumber(value)
    if keep_last ~= nil and keep_last >= 0 then
        -- Group counts are discrete, so clamp custom values to whole numbers.
        return true, true, math.floor(keep_last)
    end

    return false, nil, nil
end

local function ParseCustomPrefabRuleEntry(entry)
    local left, right = entry:match("^(.-)=(.-)$")
    if left ~= nil then
        local prefab_name = NormalizePrefabName(left)
        local value = TrimString(right)
        local rule_is_valid, should_track, keep_last_value = ParseCustomPrefabRuleValue(value)
        if prefab_name and rule_is_valid then
            return {
                prefab_name = prefab_name,
                should_track = should_track,
                keep_last_value = keep_last_value,
            }
        end
        return nil
    end

    local prefab_name = NormalizePrefabName(entry)
    if not prefab_name then
        return nil
    end

    return {
        prefab_name = prefab_name,
        should_track = true,
        keep_last_value = nil,
    }
end

local function ApplyCustomPrefabRules(raw_rules)
    if type(raw_rules) ~= "string" then
        return
    end

    for raw_entry in raw_rules:gmatch("([^,]+)") do
        local entry = TrimString(raw_entry)
        if entry then
            if DEBUG_LOG then
                ModPrint(string.format("[DEBUG] Applying custom prefab rule: %s", entry))
            end

            local rule = ParseCustomPrefabRuleEntry(entry)
            if rule then
                if rule.should_track then
                    WATCHED_PREFABS[rule.prefab_name] = true
                else
                    WATCHED_PREFABS[rule.prefab_name] = nil
                end
                PREFAB_KEEP_LAST[rule.prefab_name] = rule.keep_last_value
            elseif DEBUG_LOG then
                ModPrint(string.format("[DEBUG] Ignored custom prefab rule: %s", entry))
            end
        end
    end
end

-- Listens for day change and schedules RunDailyCleanup after CLEANUP_DELAY_AFTER_NEW_DAY seconds.
local function RegisterWorldDayListener(inst)
    if not inst or not inst.ismastersim then
        return -- Only server runs cleanup
    end
    inst:ListenForEvent("cycleschanged", function()
        inst:DoTaskInTime(CLEANUP_DELAY_AFTER_NEW_DAY, RunDailyCleanup)
    end)
end

local function main()
    ApplyCustomPrefabRules(CUSTOM_WATCHED_PREFABS)

    AddPrefabPostInit("world", RegisterWorldDayListener)

    for prefab_name, _ in pairs(WATCHED_PREFABS) do
        if DEBUG_LOG then
            ModPrint(string.format("[DEBUG] Adding grounded item tracker for prefab: %s", prefab_name))
        end
        AddPrefabPostInit(prefab_name, AddGroundedItemTracker)
    end
end

main()
