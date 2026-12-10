--[[
    Tests for the "Server plugin" status line of the connection dialog (issue #29).
    Run from the repository root:
        luajit tests/lua/test_server_plugin_status.lua
    Lightroom globals are stubbed; the dialog's property table is emulated, including the one
    behaviour that matters here: bound controls are only told about writes made through the
    observable table, and only when the value changes.
]]

-- Lightroom / plugin globals stubs
import = function() return {} end
log = { info = function() end, warn = function() end }
-- LOC stub: English default text after "=", with ^1..^9 replaced by the arguments
LOC = function(s, ...)
    local args = { ... }
    local text = s:match("^%$%$%$/[^=]*=(.*)$") or s
    return (text:gsub("%^(%d)", function(n) return tostring(args[tonumber(n)]) end))
end
utils = dofile("piwigoPublish.lrplugin/utils.lua")

local PiwigoAPI = dofile("piwigoPublish.lrplugin/PiwigoAPI.lua")

local failures, total = 0, 0
local function check(name, got, expected)
    total = total + 1
    if got ~= expected then
        failures = failures + 1
        print(string.format("FAIL %s: expected %s, got %s", name, tostring(expected), tostring(got)))
    end
end

-- observable property table: values live in "< contents >", `shown` is what a bound control displays
local function observableTable(values)
    local contents, shown = {}, {}
    for k, v in pairs(values) do
        contents[k] = v
        shown[k] = v
    end
    local proxy = setmetatable({ ["< contents >"] = contents }, {
        __index = contents,
        __newindex = function(_, k, v)
            if contents[k] ~= v then
                contents[k] = v
                shown[k] = v
            end
        end,
    })
    return proxy, shown
end

local UNKNOWN = "Server plugin: unknown"

-- reused shared session: pwConnect is not called, only refreshServerPluginStatus writes the status
local pt, shown = observableTable({
    Connected = true,
    ServerPluginStatus = UNKNOWN,
    piwigoPublishServerPluginAvailable = false,
    companionServerPluginActive = true,
})
PiwigoAPI.refreshServerPluginStatus(pt)
check("reused session, status shown", shown.ServerPluginStatus, "Server plugin: Lightroom Companion detected")

-- same path when the connection has been lost
pt, shown = observableTable({ Connected = false, ServerPluginStatus = UNKNOWN })
PiwigoAPI.refreshServerPluginStatus(pt)
check("not connected, status shown", shown.ServerPluginStatus, "Server plugin: unavailable (not connected)")

-- plain wrapper (publish settings without observers): both levels must carry the values
local wrapper = { ["< contents >"] = {
    Connected = true,
    piwigoPublishServerPluginAvailable = true,
} }
PiwigoAPI.refreshServerPluginStatus(wrapper)
local expected = "Server plugin: piwigoPublish-lrc-plugin detected"
check("wrapper, outer table", wrapper.ServerPluginStatus, expected)
check("wrapper, contents", wrapper["< contents >"].ServerPluginStatus, expected)
check("wrapper, outer availability", wrapper.ServerPluginAvailable, true)
check("wrapper, contents availability", wrapper["< contents >"].ServerPluginAvailable, true)

print(string.format("%d checks, %d failure(s)", total, failures))
os.exit(failures == 0 and 0 or 1)
