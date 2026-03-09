---@diagnostic disable: lowercase-global
name = "Grounded Item Janitor"
description =
"Server-only. Grounded Item Janitor tracks dropped items (logs, rocks, twigs, spoiled food, etc.) and removes them after a configurable number of days. Frequently \"awake\" items can delay cleanup by up to 20 extra days, and each cleanup announces a compact summary to players."
author = "gene9831"
version = "1.3.0"

icon_atlas = "modicon.xml"
icon = "modicon.tex"

api_version = 10

dst_compatible = true
all_clients_require_mod = false
client_only_mod = false

local function IsChinese()
    return locale == "zh"
        or locale == "zhr"
        or locale == "zht"
        or locale == "ch"
        or locale == "chs"
end

local function L(en, zh)
    return IsChinese() and zh or en
end

configuration_options = {
    {
        name = "basic_settings_header",
        label = L("Basic settings", "基础设置"),
        options = {
            { description = "", data = false },
        },
        header = true,
    },
    {
        name = "language",
        label = L("Language", "语言"),
        options = {
            { description = "English", data = "en" },
            { description = "中文", data = "zh" },
        },
        default = "en",
    },
    {
        name = "days_before_cleanup",
        label = L("Item lifetime", "地面物品保留天数"),
        hover = "Days ground items remain before cleanup. Awakes can add up to 20 extra days.",
        options = {
            { description = L("20 days", "20天"), data = 20 },
            { description = L("35 days (default)", "35天 (默认)"), data = 35 },
            { description = L("50 days", "50天"), data = 50 },
            { description = L("70 days", "70天"), data = 70 },
        },
        default = 35,
    },
    {
        name = "start_cleanup_after_day",
        label = L("Cleanup start day", "开始清理的世界天数"),
        hover = "World day when cleanup starts. Before this, nothing is removed.",
        options = {
            { description = L("Day 70", "第70天"), data = 70 },
            { description = L("Day 140 (default)", "第140天 (默认)"), data = 140 },
            { description = L("Day 210", "第210天"), data = 210 },
        },
        default = 140,
    },
    {
        name = "keep_last",
        label = L("Groups to keep", "清理时仍然保留的组数"),
        hover = "Per prefab, keep this many newest groups when cleaning. 0 = remove all.",
        options = {
            { description = "0", data = 0 },
            { description = "1", data = 1 },
            { description = L("2 (default)", "2 (默认)"), data = 2 },
            { description = "3", data = 3 },
            { description = "4", data = 4 },
            { description = "5", data = 5 },
        },
        default = 2,
    },
    {
        name = "cleanup_interval_days",
        label = L("Cleanup interval", "清理执行间隔天数"),
        hover = "Run cleanup every N days. 1 = every day, 2 = every 2 days, etc.",
        options = {
            { description = L("1 day (default)", "1天 (默认)"), data = 1 },
            { description = L("2 days", "2天"), data = 2 },
            { description = L("3 days", "3天"), data = 3 },
            { description = L("4 days", "4天"), data = 4 },
            { description = L("5 days", "5天"), data = 5 },
        },
        default = 1,
    },
    {
        name = "advanced_settings_header",
        label = L("Advanced settings", "高级设置"),
        options = {
            { description = "", data = false },
        },
        header = true,
    },
    {
        name = "custom_watched_prefabs",
        label = L("Custom watched prefabs", "自定义监听物品"),
        hover =
            L(
                "Need Configs Extended! Use commas to separate multiple entries, for example: \"log,twigs=false,rocks=4\". \"prefab\" is the same as \"prefab=true\" and means tracking is enabled; \"prefab=false\" disables tracking; \"prefab=N\" means keep N groups when cleaning.",
                "需要配置扩展! 使用逗号分隔多个条目, 例如：\"log,twigs=false,rocks=4\". \"prefab\"相当于\"prefab=true\", 表示启用监听; \"prefab=false\"表示禁用监听; \"prefab=N\"表示清理时保留 N 组."),
        options = {
            { description = L("Need Configs Extended!", "需要配置扩展!"), data = "" },
        },
        default = "",
        is_text_config = true,
    },
    {
        name = "enable_cleanup_announce",
        label = L("Cleanup announce", "清理通告"),
        hover = L("Enable or disable the cleanup announce message.", "开启或关闭清理通告消息。"),
        options = {
            { description = L("Enabled", "开启"), data = true },
            { description = L("Disabled", "关闭"), data = false },
        },
        default = true,
    },
    {
        name = "custom_surface_announce_prefix",
        label = L("Surface announce prefix", "地表通告前缀"),
        hover = L(
            "Need Configs Extended! Leave empty to use the default surface announce prefix.",
            "需要配置扩展! 留空则使用默认的地表通告前缀。"
        ),
        options = {
            { description = L("Need Configs Extended!", "需要配置扩展!"), data = "" },
        },
        default = "",
        is_text_config = true,
    },
    {
        name = "custom_cave_announce_prefix",
        label = L("Cave announce prefix", "洞穴通告前缀"),
        hover = L(
            "Need Configs Extended! Leave empty to use the default cave announce prefix.",
            "需要配置扩展! 留空则使用默认的洞穴通告前缀。"
        ),
        options = {
            { description = L("Need Configs Extended!", "需要配置扩展!"), data = "" },
        },
        default = "",
        is_text_config = true,
    },
    {
        name = "debug_settings_header",
        label = L("Debug settings", "调试设置"),
        options = {
            { description = "", data = false },
        },
        header = true,
    },
    {
        name = "enable_debug_log",
        label = L("Debug logs", "调试日志"),
        hover = "Enable extra debug logs in the server console.",
        options = {
            { description = "Disabled", data = false },
            { description = "Enabled",  data = true },
        },
        default = false,
    },
}
