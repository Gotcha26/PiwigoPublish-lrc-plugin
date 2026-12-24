--[[
    Tests for the tolerant decoding of Piwigo replies and the once-per-server notice (issue #50).
    Run from the repository root:
        luajit tests/lua/test_json_tolerant.lua
    Lightroom globals are stubbed. JSON.lua is the real one: the point is to check that nothing it
    raises (asserts, "HTML passed to JSON:decode()", trailing garbage) escapes the decoder.
]]

-- Lightroom / plugin globals stubs
-- import 'LrPrefs'.prefsForPlugin() gives the live plug-in prefs: `livePrefs` when a test sets it,
-- the global `prefs` otherwise
livePrefs = nil
import = function(name)
    if name == "LrPrefs" then
        return { prefsForPlugin = function() return livePrefs or prefs end }
    end
    return {}
end
local warnings = {}
log = { info = function() end, warn = function(_, msg) warnings[#warnings + 1] = tostring(msg) end }
-- LOC stub: English default text after "=", with ^1..^9 replaced by the arguments
LOC = function(s, ...)
    local args = { ... }
    local text = s:match("^%$%$%$/[^=]*=(.*)$") or s
    return (text:gsub("%^(%d)", function(n) return tostring(args[tonumber(n)]) end))
end
JSON = dofile("piwigoPublish.lrplugin/JSON.lua")
utils = dofile("piwigoPublish.lrplugin/utils.lua")
prefs = {}
local dialogs = {}
LrDialogs = { message = function(msg, info, style)
    dialogs[#dialogs + 1] = { msg = tostring(msg), info = tostring(info or ""), style = style }
end }
LrTasks = { startAsyncTask = function(f) f() end, sleep = function() end, pcall = pcall }
-- HTTP layer: each test sets the reply it wants
local httpReply = {}
LrHttp = {
    get = function(url) return httpReply.get(url) end,
    post = function(url, body) return httpReply.post(url, body) end,
    postMultipart = function(url, params) return httpReply.postMultipart(url, params) end,
}
PWConnectionManager = {
    storeSession = function() return true end,
    ensureConnection = function(pt) return pt.Connected and true or false end,
}

local PiwigoAPI = dofile("piwigoPublish.lrplugin/PiwigoAPI.lua")

local failures, total = 0, 0
local function check(name, got, expected)
    total = total + 1
    if got ~= expected then
        failures = failures + 1
        print(string.format("FAIL %s: expected %s, got %s", name, tostring(expected), tostring(got)))
    end
end
local function contains(text, needle)
    return type(text) == "string" and text:find(needle, 1, true) ~= nil
end

-- *************************************************
-- decodeJsonTolerant
-- *************************************************
-- returns decoded, noise, number of log:warn calls ; never lets an error out (it is reported as a value)
local function decode(body)
    if type(PiwigoAPI.decodeJsonTolerant) ~= "function" then
        return "decodeJsonTolerant missing"
    end
    warnings = {}
    local ok, decoded, noise = pcall(PiwigoAPI.decodeJsonTolerant, body)
    if not ok then
        return "raised: " .. tostring(decoded)
    end
    return decoded, noise, #warnings
end
local function stat(decoded)
    return type(decoded) == "table" and decoded.stat or decoded
end

local OK_JSON = '{"stat":"ok","result":{"status":"webmaster","pwg_token":"abc123","version":"16.1.0"}}'
local HTML_WARNING = '<br />\n<b>Warning</b>:  Undefined variable $conf in ' ..
    '<b>/var/www/plugins/foo/main.inc.php</b> on line <b>12</b><br />\n'
-- real PHP 8.2+ message, with braces
local DEPRECATED = '<br />\n<b>Deprecated</b>:  Using ${var} in strings is deprecated, use {$var} instead in ' ..
    '<b>/var/www/themes/bar/themeconf.inc.php</b> on line <b>12</b><br />\n'

-- clean JSON: decoded as is, no noise, nothing logged
local d, noise, warned = decode(OK_JSON)
check("clean: stat", stat(d), "ok")
check("clean: nested value", type(d) == "table" and d.result and d.result.status, "webmaster")
check("clean: no noise", noise, nil)
check("clean: no warning logged", warned, 0)

-- leading / trailing whitespace is not noise
d, noise, warned = decode("\n  " .. OK_JSON .. "\r\n")
check("whitespace: stat", stat(d), "ok")
check("whitespace: no noise", noise, nil)
check("whitespace: no warning logged", warned, 0)

-- HTML warning before the JSON
d, noise, warned = decode(HTML_WARNING .. OK_JSON)
check("html prefix: stat", stat(d), "ok")
check("html prefix: noise", noise, HTML_WARNING)
check("html prefix: one warning logged", warned, 1)

-- prefix with ${var} and {$var}: the old "first brace" cut broke here
d, noise = decode(DEPRECATED .. OK_JSON)
check("brace prefix: stat", stat(d), "ok")
check("brace prefix: token kept", type(d) == "table" and d.result and d.result.pwg_token, "abc123")
check("brace prefix: noise", noise, DEPRECATED)

-- prefix containing {" that is not the start of the reply
local FALSE_START = 'Notice: could not read {"broken in /var/www/x.php on line 3\n'
d, noise = decode(FALSE_START .. OK_JSON)
check("false start: stat", stat(d), "ok")
check("false start: noise", noise, FALSE_START)

-- prefix containing a complete JSON object that is not a Piwigo reply (debug output)
d, noise = decode('{"debug":1}\n' .. OK_JSON)
check("foreign object prefix: stat", stat(d), "ok")
check("foreign object prefix: result", type(d) == "table" and d.result and d.result.version, "16.1.0")

-- a few false starts are searched through, a pathological body is given up
d = decode(string.rep('{"x" ', 3) .. OK_JSON)
check("3 false starts: stat", stat(d), "ok")
d, noise = decode(string.rep('{"x" ', 50) .. OK_JSON)
check("50 false starts: given up", d, nil)
check("50 false starts: no noise", noise, nil)

-- noise after the JSON
local TRAILING = '<br />\n<b>Warning</b>:  Cannot modify header information in <b>/var/www/x.php</b> on line <b>7</b><br />'
d, noise, warned = decode(OK_JSON .. TRAILING)
check("suffix: stat", stat(d), "ok")
check("suffix: noise", noise, TRAILING)
check("suffix: one warning logged", warned, 1)

-- noise after the JSON, with braces in it
d, noise = decode(OK_JSON .. DEPRECATED)
check("brace suffix: stat", stat(d), "ok")
check("brace suffix: noise", noise, DEPRECATED)

-- noise before and after
d, noise, warned = decode(HTML_WARNING .. OK_JSON .. DEPRECATED)
check("both sides: stat", stat(d), "ok")
check("both sides: noise has the prefix", contains(noise, "Undefined variable $conf"), true)
check("both sides: noise has the suffix", contains(noise, "Using ${var} in strings"), true)
check("both sides: noise has no JSON", contains(noise, '"stat"'), false)
check("both sides: one warning logged", warned, 1)

-- a Piwigo error reply is salvaged the same way
d = decode(HTML_WARNING .. '{"stat":"fail","err":401,"message":"Access denied"}')
check("fail reply: stat", stat(d), "fail")
check("fail reply: message", type(d) == "table" and d.message, "Access denied")

-- string values containing braces, brackets and {"
local TRICKY = '{"stat":"ok","result":{"name":"a {weird} album [1] {\\"x\\":1} }","comment":"${var} {$var} }"}}'
d, noise = decode(TRICKY)
check("braces in strings: stat", stat(d), "ok")
check("braces in strings: value", type(d) == "table" and d.result and d.result.name, 'a {weird} album [1] {"x":1} }')
check("braces in strings: no noise", noise, nil)
d, noise = decode(DEPRECATED .. TRICKY .. TRAILING)
check("braces in strings + noise: value", type(d) == "table" and d.result and d.result.comment, "${var} {$var} }")
check("braces in strings + noise: noise has no JSON", contains(noise, "weird"), false)

-- undecodable bodies: nil, never an error
d, noise, warned = decode("<html><head><title>500</title></head><body><h1>Internal Server Error</h1></body></html>")
check("pure html: nil", d, nil)
check("pure html: no noise", noise, nil)
check("pure html: no warning logged", warned, 0)
check("html with braces: nil", (decode(DEPRECATED)), nil)
check("empty string: nil", (decode("")), nil)
check("blank string: nil", (decode("  \n ")), nil)
check("nil: nil", (decode(nil)), nil)
check("number: nil", (decode(42)), nil)
check("table: nil", (decode({ stat = "ok" })), nil)
check("boolean: nil", (decode(true)), nil)
check("plain text: nil", (decode("Forbidden file type")), nil)
check("JSON scalar: nil", (decode('"just a string"')), nil)
-- a reply cut short must not be mistaken for one of its inner objects
check("truncated reply: nil", (decode('{"stat":"ok","result":{"categories":[{"id":1},{"id":2},{"id":3')), nil)
check("truncated reply after noise: nil",
    (decode(HTML_WARNING .. '{"stat":"ok","result":{"categories":[{"id":1},{"id":2}')), nil)

-- the noise is logged redacted and truncated
decode('<b>Notice</b>: url was ws.php?pwg_token=SECRETTOKEN&x=1 ' .. string.rep("z", 5000) .. OK_JSON)
check("log: one warning", #warnings, 1)
check("log: token masked", contains(warnings[1], "SECRETTOKEN"), false)
check("log: beginning of the noise kept", contains(warnings[1], "Notice"), true)
check("log: truncated", #(warnings[1] or "") < 1000, true)

-- the shared JSON object keeps its strict behaviour
check("global JSON still rejects trailing text", (pcall(JSON.decode, JSON, '{"a":1} xyz')), false)

-- *************************************************
-- notifyServerNoise
-- *************************************************
local function notify(host, text)
    if type(PiwigoAPI.notifyServerNoise) ~= "function" then
        return "notifyServerNoise missing"
    end
    local ok, err = pcall(PiwigoAPI.notifyServerNoise, host, text)
    if not ok then
        return "raised: " .. tostring(err)
    end
    return "done"
end
local function marked(host)
    return type(prefs.serverNoiseShown) == "table" and prefs.serverNoiseShown[host] ~= nil
end
local function notices()
    local n = 0
    for _, dlg in ipairs(dialogs) do
        if dlg.style == "info" then n = n + 1 end
    end
    return n
end

local HOST_A, HOST_B = "https://a.example.org/piwigo", "https://b.example.org"
prefs = {}
dialogs = {}

-- first noise: one dialog, host marked
check("first noise: call", notify(HOST_A, DEPRECATED), "done")
check("first noise: one dialog", #dialogs, 1)
check("first noise: info style", dialogs[1] and dialogs[1].style, "info")
check("first noise: text shown without tags",
    contains(dialogs[1] and dialogs[1].info, "Deprecated: Using ${var} in strings is deprecated"), true)
check("first noise: no html in the dialog", contains(dialogs[1] and dialogs[1].info, "<b>"), false)
check("first noise: host marked", marked(HOST_A), true)

-- same noise again: nothing
notify(HOST_A, DEPRECATED)
check("second noise: no new dialog", #dialogs, 1)

-- another host is independent
notify(HOST_B, HTML_WARNING)
check("other host: its own dialog", #dialogs, 2)
check("other host: marked", marked(HOST_B), true)
check("other host: first one still marked", marked(HOST_A), true)

-- noise gone: mark cleared, without touching the other host
notify(HOST_A, nil)
check("noise gone: no dialog", #dialogs, 2)
check("noise gone: mark cleared", marked(HOST_A), false)
check("noise gone: other host still marked", marked(HOST_B), true)
notify(HOST_A, nil)
check("still clean: no dialog", #dialogs, 2)

-- noise back: reported again
notify(HOST_A, HTML_WARNING)
check("noise back: dialog again", #dialogs, 3)
check("noise back: marked again", marked(HOST_A), true)
notify(HOST_B, HTML_WARNING)
check("other host unchanged: no dialog", #dialogs, 3)

-- the host is matched whatever its case
notify(string.upper(HOST_A), HTML_WARNING)
check("host case: no new dialog", #dialogs, 3)

-- noise with nothing readable once the tags are removed counts as no noise
prefs = {}
dialogs = {}
notify(HOST_A, "<br />\n<br />  ")
check("html only: no dialog", #dialogs, 0)
check("html only: not marked", marked(HOST_A), false)
notify(HOST_A, "\239\187\191")
check("BOM only: no dialog", #dialogs, 0)
notify(HOST_A, "")
check("empty noise: no dialog", #dialogs, 0)
notify(HOST_A, HTML_WARNING)
check("html only, marked host: setup", marked(HOST_A), true)
notify(HOST_A, "<br />")
check("html only, marked host: mark cleared", marked(HOST_A), false)

-- a long text is cut, a missing host is ignored
prefs = {}
dialogs = {}
notify(HOST_A, "<b>Warning</b>: " .. string.rep("long text ", 500))
check("long noise: one dialog", #dialogs, 1)
check("long noise: text cut", #(dialogs[1] and dialogs[1].info or "") < 1500, true)
-- the cut never leaves half of a multi-byte UTF-8 character ("é" = \195\169, cut falling on its first byte)
prefs = {}
notify(HOST_B, "x" .. string.rep("\195\169", 400))
check("long utf-8 noise: no half character", (dialogs[2] and dialogs[2].info or ""):find("\195%.%.%.") == nil, true)
check("long utf-8 noise: text cut", contains(dialogs[2] and dialogs[2].info, "\195\169..."), true)
prefs = {}
dialogs = { dialogs[1] }
check("no host: no error", notify(nil, HTML_WARNING), "done")
check("empty host: no error", notify("", HTML_WARNING), "done")
check("no host: no dialog", #dialogs, 1)

-- LrPrefs only persists an assignment of the top-level key: the stored table is replaced, not mutated
prefs = {}
dialogs = {}
notify(HOST_A, HTML_WARNING)
local before = prefs.serverNoiseShown
notify(HOST_B, HTML_WARNING)
check("prefs: new table assigned on mark", prefs.serverNoiseShown ~= before, true)
check("prefs: previous table left alone", type(before) == "table" and before[HOST_B] == nil, true)
before = prefs.serverNoiseShown
notify(HOST_B, nil)
check("prefs: new table assigned on clear", prefs.serverNoiseShown ~= before, true)
check("prefs: previous table still has the mark", type(before) == "table" and before[HOST_B] ~= nil, true)

-- the mark is in prefs before the dialog opens (a dialog that fails cannot make it repeat)
prefs = {}
dialogs = {}
local markedWhenShown
local realMessage = LrDialogs.message
LrDialogs.message = function(...)
    markedWhenShown = marked(HOST_A)
    return realMessage(...)
end
notify(HOST_A, HTML_WARNING)
LrDialogs.message = realMessage
check("prefs: marked before the dialog", markedWhenShown, true)

-- the mark goes to the live plug-in prefs, read at each call as PWConnectionManager and
-- PWStatusManager do (#16), not to the global captured when the plug-in started
prefs = {}
livePrefs = {}
dialogs = {}
notify(HOST_A, HTML_WARNING)
check("prefs: mark written to the live prefs",
    type(livePrefs.serverNoiseShown) == "table" and next(livePrefs.serverNoiseShown) ~= nil, true)
check("prefs: start-up global left alone", prefs.serverNoiseShown, nil)
check("prefs: live prefs, one notice", notices(), 1)
livePrefs = nil

-- *************************************************
-- wiring: replies go through the real call sites with a stubbed LrHttp
-- *************************************************
local STATUS_JSON = '{"stat":"ok","result":{"username":"admin","status":"webmaster","pwg_token":"tok","version":"16.1.0"}}'
local HTML_PAGE = "<html><body><h1>Fatal error</h1> Uncaught Error in /var/www/ws.php</body></html>"
local function call(fn, ...)
    if type(fn) ~= "function" then
        return "function missing"
    end
    local res = { pcall(fn, ...) }
    if not res[1] then
        return "raised: " .. tostring(res[2])
    end
    return res[2], res[3]
end

-- session re-check (pwg.session.getStatus through httpGet)
prefs = {}
dialogs = {}
local pt = { host = HOST_A, userName = "admin", userPW = "pw" }
httpReply.get = function() return DEPRECATED .. STATUS_JSON, { status = 200 } end
check("session check, noisy reply: alive", call(PiwigoAPI.pwSessionCheck, pt, "pwg_id=1"), true)
check("session check, noisy reply: one notice", notices(), 1)
check("session check, noisy reply: host marked", marked(HOST_A), true)
check("session check, noisy again: alive", call(PiwigoAPI.pwSessionCheck, pt, "pwg_id=1"), true)
check("session check, noisy again: no new notice", notices(), 1)
httpReply.get = function() return HTML_PAGE, { status = 200 } end
check("session check, html reply: not alive", call(PiwigoAPI.pwSessionCheck, pt, "pwg_id=1"), false)
check("session check, html reply: mark kept", marked(HOST_A), true)
httpReply.get = function() return STATUS_JSON, { status = 200 } end
check("session check, clean reply: alive", call(PiwigoAPI.pwSessionCheck, pt, "pwg_id=1"), true)
check("session check, clean reply: mark cleared", marked(HOST_A), false)
check("session check: dialogs are notices only", #dialogs, notices())
-- the notice is informative: if it fails, the connection check is not affected
local realPrefs = prefs
prefs = nil
httpReply.get = function() return DEPRECATED .. STATUS_JSON, { status = 200 } end
check("session check, notice failing: still alive", call(PiwigoAPI.pwSessionCheck, pt, "pwg_id=1"), true)
prefs = realPrefs

-- login: every reply is noisy, the connection still works and the notice shows once
prefs = {}
dialogs = {}
pt = { host = HOST_A, userName = "admin", userPW = "pw" }
httpReply.post = function()
    return DEPRECATED .. '{"stat":"ok","result":true}' .. TRAILING,
        { status = 200, { field = "Set-Cookie", value = "pwg_id=abc; path=/; HttpOnly" } }
end
httpReply.get = function(url)
    local body = '{"stat":"fail","err":501,"message":"Method name is not valid"}'
    if contains(url, "pwg.session.getStatus") then
        body = STATUS_JSON
    elseif contains(url, "pwg.tags.getAdminList") then
        body = '{"stat":"ok","result":{"tags":[{"id":"3","name":"sea"}]}}'
    elseif contains(url, "pwg.plugins.getList") then
        body = '{"stat":"ok","result":[{"id":"lightroom_companion","name":"Lightroom Companion","state":"active"}]}'
    end
    return DEPRECATED .. body .. TRAILING, { status = 200 }
end
check("pwConnect, noisy server: connected", call(PiwigoAPI.pwConnect, pt), true)
check("pwConnect, noisy server: session cookie", pt.SessionCookie, "pwg_id=abc")
check("pwConnect, noisy server: token", pt.token, "tok")
check("pwConnect, noisy server: tags loaded", type(pt.tagTable) == "table" and #pt.tagTable, 1)
check("pwConnect, noisy server: companion seen", pt.companionServerPluginActive, true)
check("pwConnect, noisy server: one notice", notices(), 1)
check("pwConnect, noisy server: no error dialog", #dialogs, 1)

-- login: the server answers with an HTML page
prefs = {}
dialogs = {}
pt = { host = HOST_A, userName = "admin", userPW = "pw" }
httpReply.post = function() return HTML_PAGE, { status = 200 } end
check("pwConnect, html login reply: refused", call(PiwigoAPI.pwConnect, pt), false)
check("pwConnect, html login reply: one dialog", #dialogs, 1)
check("pwConnect, html login reply: says HTML", contains(dialogs[1] and dialogs[1].info, "HTML"), true)
check("pwConnect, html login reply: not connected", pt.Connected, false)

-- login accepted, then pwg.session.getStatus answers with an HTML page
dialogs = {}
pt = { host = HOST_A, userName = "admin", userPW = "pw" }
httpReply.post = function()
    return '{"stat":"ok","result":true}', { status = 200, { field = "Set-Cookie", value = "pwg_id=abc; path=/" } }
end
httpReply.get = function() return HTML_PAGE, { status = 200 } end
check("pwConnect, html status reply: refused", call(PiwigoAPI.pwConnect, pt), false)
check("pwConnect, html status reply: one dialog", #dialogs, 1)
check("pwConnect, html status reply: says HTML", contains(dialogs[1] and dialogs[1].msg, "HTML"), true)

-- generic multipart POST
pt = { host = HOST_A, userName = "admin", userPW = "pw", Connected = true, pwurl = HOST_A .. "/ws.php?format=json",
    SessionCookie = "pwg_id=abc", token = "tok" }
local params = { { name = "method", value = "pwg.images.setInfo" }, { name = "image_id", value = "12" } }
httpReply.postMultipart = function()
    return HTML_WARNING .. '{"stat":"ok","result":{"image_id":12}}' .. DEPRECATED, { status = 200 }
end
local resp = call(PiwigoAPI.httpPostMultiPart, pt, params)
check("multipart, noisy reply: ok", type(resp) == "table" and resp.status, true)
check("multipart, noisy reply: result", type(resp) == "table" and resp.result and resp.result.image_id, 12)
httpReply.postMultipart = function() return HTML_PAGE, { status = 200, statusDes = "OK" } end
resp = call(PiwigoAPI.httpPostMultiPart, pt, params)
check("multipart, html reply: failure", type(resp) == "table" and resp.status, false)
check("multipart, html reply: says HTML", contains(type(resp) == "table" and resp.statusMsg, "HTML"), true)
httpReply.postMultipart = function() return "", { status = 200, statusDes = "OK" } end
resp = call(PiwigoAPI.httpPostMultiPart, pt, params)
check("multipart, empty reply: failure", type(resp) == "table" and resp.status, false)
httpReply.postMultipart = function()
    return '{"stat":"fail","err":401,"message":"Access denied"}', { status = 401, statusDes = "Unauthorized" }
end
resp = call(PiwigoAPI.httpPostMultiPart, pt, params)
check("multipart, piwigo error: message kept", type(resp) == "table" and resp.statusMsg, "Access denied")

-- a function with its own decode: pwg.images.delete
httpReply.postMultipart = function() return DEPRECATED .. '{"stat":"ok","result":true}', { status = 200 } end
resp = call(PiwigoAPI.deletePhoto, pt, "5", "12", {})
check("deletePhoto, noisy reply: ok", type(resp) == "table" and resp.status, true)
httpReply.postMultipart = function() return HTML_PAGE, { status = 200 } end
resp = call(PiwigoAPI.deletePhoto, pt, "5", "12", {})
check("deletePhoto, html reply: failure", type(resp) == "table" and resp.status, false)
check("deletePhoto, html reply: says HTML", contains(type(resp) == "table" and resp.statusMsg, "HTML"), true)
httpReply.postMultipart = function() return HTML_PAGE, { status = 500 } end
resp = call(PiwigoAPI.deletePhoto, pt, "5", "12", {})
check("deletePhoto, http 500 html: failure", type(resp) == "table" and resp.status, false)
check("deletePhoto, http 500 html: says 500", contains(type(resp) == "table" and resp.statusMsg, "500"), true)
httpReply.postMultipart = function()
    return '{"stat":"fail","err":404,"message":"image_id not found"}', { status = 404 }
end
resp = call(PiwigoAPI.deletePhoto, pt, "5", "12", {})
check("deletePhoto, piwigo error: message kept", type(resp) == "table" and resp.statusMsg, "image_id not found")
httpReply.postMultipart = function() return nil, { error = { errorCode = "timedOut", name = "Timed out" } } end
resp = call(PiwigoAPI.deletePhoto, pt, "5", "12", {})
check("deletePhoto, network error: says unreachable",
    contains(type(resp) == "table" and resp.statusMsg, "Server unreachable"), true)

-- what an undecodable reply printed is quoted in the failure message: it must not be read as a
-- rejected session (#16), or a PHP error "on line 401" would trigger a new login
httpReply.postMultipart = function()
    return "<b>Fatal error</b>: Uncaught Error: bad token in /var/www/x.php on line 401", { status = 200, statusDes = "OK" }
end
resp = call(PiwigoAPI.httpPostMultiPart, pt, params)
check("quoted output: shown in the message", contains(type(resp) == "table" and resp.statusMsg, "on line 401"), true)
check("quoted output: not a rejected session", call(PiwigoAPI.isSessionRejected, resp), false)
resp = call(PiwigoAPI.deletePhoto, pt, "5", "12", {})
check("quoted output, own decode: not a rejected session", call(PiwigoAPI.isSessionRejected, resp), false)
httpReply.postMultipart = function() return HTML_PAGE, { status = 401, statusDes = "Unauthorized" } end
resp = call(PiwigoAPI.httpPostMultiPart, pt, params)
check("http 401 with html: still a rejected session", call(PiwigoAPI.isSessionRejected, resp), true)
check("piwigo token error: still a rejected session",
    call(PiwigoAPI.isSessionRejected, { statusMsg = "Invalid security token" }), true)
check("plain failure: not a rejected session",
    call(PiwigoAPI.isSessionRejected, { statusMsg = "image_id not found" }), false)

print(string.format("%d checks, %d failure(s)", total, failures))
os.exit(failures == 0 and 0 or 1)
