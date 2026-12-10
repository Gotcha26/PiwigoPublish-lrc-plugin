--[[
    Tests for UpdateChecker version logic (issue #6).
    Run from the repository root:
        luajit tests/lua/test_update_checker.lua
    Lightroom globals are stubbed; only pure functions, getUpdateState and getUpdateStatusLabel are exercised.
]]

-- Lightroom / plugin globals stubs
import = function() return {} end
log = { info = function() end, warn = function() end }
utils = { serialiseForLog = tostring }
prefs = {}
-- LOC stub: English default text after "=", with ^1..^9 replaced by the arguments
LOC = function(s, ...)
    local args = { ... }
    local text = s:match("^%$%$%$/[^=]*=(.*)$") or s
    return (text:gsub("%^(%d)", function(n) return tostring(args[tonumber(n)]) end))
end
versionInfo = { major = 3, minor = 0, revision = 0 }
pluginVersion = "3.0.0"

local UC = dofile("piwigoPublish.lrplugin/UpdateChecker.lua")

local failures, total = 0, 0
local function check(name, got, expected)
    total = total + 1
    if got ~= expected then
        failures = failures + 1
        print(string.format("FAIL %s: expected %s, got %s", name, tostring(expected), tostring(got)))
    end
end

-- parseVersion (unchanged behaviour)
local n, f = UC.parseVersion("v3.0.0")
check("parseVersion semver num", n, 3000000)
check("parseVersion semver fmt", f, "semver")
n, f = UC.parseVersion("20260920.36")
check("parseVersion date num", n, 20260920036)
check("parseVersion date fmt", f, "date")

-- isNewer
local function newer(remote, current)
    if type(UC.isNewer) ~= "function" then return "isNewer missing" end
    return UC.isNewer(remote, current)
end
check("semver remote beats date install", newer("v3.0.0", "20260920.36"), true)
check("date remote never beats semver install", newer("20260121.1", "3.0.0"), false)
check("v3 beats upstream 2.0.2", newer("v3.0.0", "2.0.2"), true)
check("patch bump", newer("v3.0.1", "3.0.0"), true)
check("same version", newer("v3.0.0", "3.0.0"), false)
check("older remote", newer("v2.9.9", "3.0.0"), false)
check("minor beats large patch", newer("v3.1.0", "3.0.12"), true)
check("empty remote", newer("", "3.0.0"), false)
check("garbage remote", newer("garbage", "3.0.0"), false)

-- isDevBuild
local function dev(info)
    if type(UC.isDevBuild) ~= "function" then return "isDevBuild missing" end
    return UC.isDevBuild(info)
end
check("0.0.0 is dev", dev({ major = 0, minor = 0, revision = 0 }), true)
check("3.0.0 is not dev", dev({ major = 3, minor = 0, revision = 0 }), false)
check("0.0.1 is not dev", dev({ major = 0, minor = 0, revision = 1 }), false)

-- getUpdateState (stable codes, tested by the Plug-in Manager colour) + getUpdateStatusLabel
versionInfo = { major = 0, minor = 0, revision = 0 }
pluginVersion = "0.0.0"
prefs.latestVersion = "v3.0.1"
check("state dev build", UC.getUpdateState(), "dev")
check("label dev build", UC.getUpdateStatusLabel("dev"), "Development build\nUpdate check disabled")

versionInfo = { major = 3, minor = 0, revision = 0 }
pluginVersion = "3.0.0"
prefs.latestVersion = "v3.0.1"
check("state update available", UC.getUpdateState(), "available")
check("label update available", UC.getUpdateStatusLabel("available"), "Update available: v3.0.1")
prefs.latestVersion = "20260121.1"
check("state old date tag is up to date", UC.getUpdateState(), "uptodate")
check("label up to date", UC.getUpdateStatusLabel("uptodate"), "Up to date")
prefs.latestVersion = nil
check("state not checked", UC.getUpdateState(), "unchecked")
check("label not checked", UC.getUpdateStatusLabel("unchecked"), "Not checked yet")

print(string.format("%d/%d passed, %d failure(s)", total - failures, total, failures))
if failures > 0 then os.exit(1) end
