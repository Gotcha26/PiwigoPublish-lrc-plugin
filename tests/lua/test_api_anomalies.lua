--[[
    Tests for three PiwigoAPI anomalies (issue #53):
      1. getCommentInfos read the httpGet envelope instead of the Piwigo reply it carries
      2. the "Creating missing Piwigo albums" progress scope was given an undefined `context`
      4. the "webmaster role" messages named the wrong function / the wrong action
    Run from the repository root:
        luajit tests/lua/test_api_anomalies.lua
    Lightroom globals are stubbed; JSON.lua and utils.lua are the real ones.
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
JSON = dofile("piwigoPublish.lrplugin/JSON.lua")
utils = dofile("piwigoPublish.lrplugin/utils.lua")
local dialogs = {}
LrDialogs = { message = function(msg, info, style)
    dialogs[#dialogs + 1] = tostring(msg) .. " | " .. tostring(info or "")
end }
LrTasks = { startAsyncTask = function(f) f() end, sleep = function() end, pcall = pcall }
-- HTTP layer: each test sets the reply it wants; every call is counted
local httpReply, httpCalls = {}, 0
LrHttp = {
    get = function(url)
        httpCalls = httpCalls + 1
        return httpReply.get(url)
    end,
    postMultipart = function(url, params)
        httpCalls = httpCalls + 1
        return httpReply.postMultipart(url, params)
    end,
}
PWConnectionManager = { ensureConnection = function() return true end }
-- function contexts and progress scopes: recorded, so a test can tell which context a scope got
local contexts, scopes = {}, {}
LrFunctionContext = { callWithContext = function(name, f, ...)
    local context = { name = name }
    contexts[#contexts + 1] = context
    return f(context, ...)
end }
LrProgressScope = function(args)
    scopes[#scopes + 1] = args
    return {
        setPortionComplete = function() end,
        setCaption = function() end,
        isCanceled = function() return false end,
        done = function() end,
    }
end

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

local HOST = "https://piwigo.example"

-- *************************************************
-- 1. getCommentInfos
-- *************************************************
-- returns what getCommentInfos returned, or { raised = <error text> }, and the dialogs it opened
local function commentInfos(body, headers)
    dialogs = {}
    httpReply.get = function() return body, headers end
    local ok, res = pcall(PiwigoAPI.getCommentInfos, { pwurl = HOST .. "/ws.php?format=json", cookieHeader = "pwg_id=abc" })
    if not ok then
        res = { raised = tostring(res) }
    end
    return res, table.concat(dialogs, "\n")
end

-- comments enabled: Piwigo answers 200 with the summary and the list
local r, shown = commentInfos(
    '{"stat":"ok","result":{"summary":{"all":2,"validated":1,"pending":1},"comments":[{"id":7,"content":"Nice"}]}}',
    { status = 200 })
check("enabled: no error raised", r.raised, nil)
check("enabled: call succeeded", r.status, true)
check("enabled: comments enabled", r.commentsEnabled, true)
check("enabled: summary passed on", type(r.summary) == "table" and r.summary.all, 2)
check("enabled: comments passed on", type(r.comments) == "table" and r.comments[1] and r.comments[1].id, 7)
check("enabled: no dialog", shown, "")

-- comments disabled: Piwigo answers HTTP 403 with its error as JSON (PwgError sets the HTTP status).
-- That is an answer, not a failure: no dialog.
r, shown = commentInfos('{"stat":"fail","err":403,"message":"Comments are disabled"}', { status = 403 })
check("disabled: no error raised", r.raised, nil)
check("disabled: call succeeded", r.status, true)
check("disabled: comments not enabled", r.commentsEnabled, false)
check("disabled: message", r.message, "Comments are disabled")
check("disabled: no dialog", shown, "")

-- Piwigo error carried by an HTTP 200 reply (codes outside 400-599 do not change the HTTP status)
r, shown = commentInfos('{"stat":"fail","err":1003,"message":"Invalid parameter"}', { status = 200 })
check("fail in 200: no error raised", r.raised, nil)
check("fail in 200: call failed", r.status, false)
check("fail in 200: comments not enabled", r.commentsEnabled, false)
check("fail in 200: message gives Piwigo's reason", contains(r.message, "Invalid parameter"), true)
check("fail in 200: dialog gives Piwigo's reason", contains(shown, "Invalid parameter"), true)

-- method unknown to the server (pwg.userComments.getList only exists since Piwigo 16)
r, shown = commentInfos('{"stat":"fail","err":501,"message":"Method name is not valid"}', { status = 501 })
check("unknown method: no error raised", r.raised, nil)
check("unknown method: call failed", r.status, false)
check("unknown method: message gives Piwigo's reason", contains(r.message, "Method name is not valid"), true)

-- no HTTP reply at all: the known cause is reported, not "Unknown error"
r, shown = commentInfos(nil, { error = { errorCode = "cannotFindHost", name = "Host not found" } })
check("unreachable: no error raised", r.raised, nil)
check("unreachable: call failed", r.status, false)
check("unreachable: comments not enabled", r.commentsEnabled, false)
check("unreachable: message gives the cause", contains(r.message, "Server unreachable - cannotFindHost"), true)
check("unreachable: dialog gives the cause", contains(shown, "Server unreachable - cannotFindHost"), true)
check("unreachable: dialog does not say unknown", contains(shown, "Unknown error"), false)

-- *************************************************
-- 4. "webmaster role" messages
-- *************************************************
-- a connected user who is not a webmaster: each call must refuse, naming itself and what it does
local function notWebmaster()
    httpCalls = 0
    return { host = HOST, userName = "lr", userPW = "secret", pwurl = HOST .. "/ws.php?format=json",
        userStatus = "admin", token = "tok" }
end
local function checkRoleMessage(label, callStatus, functionName, action)
    local msg = callStatus.statusMsg
    check(label .. ": refused", callStatus.status, false)
    check(label .. ": names itself", contains(msg, functionName), true)
    check(label .. ": names the host", contains(msg, HOST), true)
    check(label .. ": says what needs the role", contains(msg, action), true)
    check(label .. ": does not say reorder", contains(msg, "reorder"), false)
    check(label .. ": nothing sent to Piwigo", httpCalls, 0)
end

local st = PiwigoAPI.pwCategoriesSetinfo(notWebmaster(), nil, { remoteId = 12, name = "Holidays" })
checkRoleMessage("setInfo role", st, "pwCategoriesSetinfo", "to update albums")
check("setInfo role: does not name pwCategoriesMove", contains(st.statusMsg, "pwCategoriesMove"), false)

st = PiwigoAPI.pwCategoriesAdd(notWebmaster(), nil, { name = "Holidays", parentCat = "" }, {})
checkRoleMessage("add role", st, "pwCategoriesAdd", "to create albums")

st = PiwigoAPI.pwCategoriesDelete(notWebmaster(), nil, { catToDelete = 12 }, {})
checkRoleMessage("delete role", st, "pwCategoriesDelete", "to delete albums")

-- *************************************************
-- 3. pwCategoriesSetinfo: what the caller is told when Piwigo does not answer "ok"
-- *************************************************
-- callers show statusMsg as it is ("The Piwigo rename failed (<statusMsg>)"): it must give a reason
local function setInfoFailure(body, headers)
    httpReply.postMultipart = function() return body, headers end
    local pt = { host = HOST, userName = "lr", userPW = "secret", pwurl = HOST .. "/ws.php?format=json",
        userStatus = "webmaster", token = "tok", SessionCookie = "pwg_id=abc" }
    local ok, res = pcall(PiwigoAPI.pwCategoriesSetinfo, pt, nil, { remoteId = 12, name = "Holidays", renameOnly = true })
    if not ok then
        return { statusMsg = "raised: " .. tostring(res) }
    end
    return res
end
local HTML_ERROR = '<br />\n<b>Fatal error</b>:  Uncaught Error: Call to undefined function foo() in ' ..
    '<b>/var/www/plugins/bar/main.inc.php</b> on line <b>12</b><br />\n'

-- success, for reference
st = setInfoFailure('{"stat":"ok","result":null}', { status = 200 })
check("setInfo ok: status", st.status, true)
check("setInfo ok: no message", st.statusMsg, "")

-- Piwigo's own refusal: its message, as before
st = setInfoFailure('{"stat":"fail","err":403,"message":"Invalid security token"}', { status = 403 })
check("setInfo refused: status", st.status, false)
check("setInfo refused: Piwigo's message", st.statusMsg, "Category 12 - Invalid security token")

-- HTTP 200 carrying PHP output instead of JSON
st = setInfoFailure(HTML_ERROR, { status = 200 })
check("setInfo html in 200: status", st.status, false)
check("setInfo html in 200: names the album", contains(st.statusMsg, "Category 12 - "), true)
check("setInfo html in 200: says what came back", contains(st.statusMsg, "HTML/PHP output instead of JSON"), true)
check("setInfo html in 200: quotes the server", contains(st.statusMsg, "Call to undefined function foo()"), true)

-- HTTP 500 with an HTML error page
st = setInfoFailure(HTML_ERROR, { status = 500 })
check("setInfo html in 500: status", st.status, false)
check("setInfo html in 500: gives the HTTP status", contains(st.statusMsg, "Category 12 - HTTP error 500 - "), true)
check("setInfo html in 500: quotes the server", contains(st.statusMsg, "Call to undefined function foo()"), true)

-- HTTP 200 with nothing in it
st = setInfoFailure("", { status = 200 })
check("setInfo empty reply: message", st.statusMsg, "Category 12 - Empty reply from the server")

-- a decoded refusal that gives no reason: say so instead of ending on the dash
st = setInfoFailure('{"stat":"fail"}', { status = 200 })
check("setInfo no reason: status", st.status, false)
check("setInfo no reason: message", st.statusMsg, "Category 12 - unknown error")

-- no HTTP reply at all
st = setInfoFailure(nil, { error = { errorCode = "cannotFindHost", name = "Host not found" } })
check("setInfo unreachable: message", st.statusMsg, "Category 12 - Server unreachable - cannotFindHost, Host not found")

-- *************************************************
-- 2. progress scope of "Check / link Piwigo Structure" when albums are missing on Piwigo
-- *************************************************
-- One collection in the publish service, no album on Piwigo: validatePiwigoStructure creates the
-- album, showing a progress scope. The module functions that reach Lightroom or Piwigo are replaced.
local function fakeNode(id, name, sets, collections)
    return {
        localIdentifier = id,
        getName = function() return name end,
        getRemoteId = function() return nil end,
        getChildCollectionSets = function() return sets or {} end,
        getChildCollections = function() return collections or {} end,
    }
end
local album = fakeNode(101, "Holidays")
local service = fakeNode(1, "Piwigo", {}, { album })
LrApplication = { activeCatalog = function()
    return {
        withReadAccessDo = function(_, f) f() end,
        getPublishedCollectionByLocalIdentifier = function(_, id) return id == 101 and album or nil end,
    }
end }
PiwigoAPI.getPublishService = function(pt)
    pt._service = service
    return true, service
end
PiwigoAPI.pwCategoriesGet = function() return true, {} end
local created = {}
PiwigoAPI.pwCategoriesAdd = function(_, _, metaData, callStatus)
    created[#created + 1] = metaData.name
    callStatus.status = true
    callStatus.newCatId = 55
    return callStatus
end
PiwigoAPI.setCollectionDets = function() end

-- any read of a global that does not exist is recorded while the check runs
local undefinedReads = {}
setmetatable(_G, { __index = function(_, k) undefinedReads[k] = true end })
dialogs, contexts, scopes = {}, {}, {}
local ok, err = pcall(PiwigoAPI.validatePiwigoStructure, { host = HOST })
setmetatable(_G, nil)

check("structure: no error raised", ok and "none" or tostring(err), "none")
check("structure: album created on Piwigo", created[1], "Holidays")
check("structure: one progress scope", #scopes, 1)
local scopeContext = scopes[1] and scopes[1].functionContext
check("structure: scope bound to a function context", scopeContext ~= nil, true)
check("structure: bound to the context opened for it", scopeContext, contexts[#contexts])
check("structure: no undefined global `context` read", undefinedReads.context, nil)
check("structure: summary counts the album", contains(dialogs[1], "Albums created on Piwigo: 1,"), true)
check("structure: summary counts no failure", contains(dialogs[1], "Albums unable to create: 0 "), true)

-- *************************************************
-- 2 (same defect). progress scope of "Create Special Collections"
-- *************************************************
-- One collection set in the publish service: specialCollections creates its "[Photos in ... ]" collection
local tripsSet = fakeNode(201, "Trips")
tripsSet.type = function() return "LrPublishedCollectionSet" end
tripsSet.getRemoteId = function() return 7 end
service = fakeNode(1, "Piwigo", { tripsSet }, {})
service.type = function() return "LrPublishService" end
local specials = {}
PiwigoAPI.createPublishCollection = function(_, _, _, name, remoteId)
    specials[#specials + 1] = name .. " -> " .. tostring(remoteId)
    return {}
end

undefinedReads = {}
setmetatable(_G, { __index = function(_, k) undefinedReads[k] = true end })
dialogs, contexts, scopes = {}, {}, {}
ok, err = pcall(PiwigoAPI.specialCollections, { host = HOST })
setmetatable(_G, nil)

check("special: no error raised", ok and "none" or tostring(err), "none")
check("special: collection created with the set's album", specials[1], "[Photos in Trips ] -> 7")
check("special: one progress scope", #scopes, 1)
scopeContext = scopes[1] and scopes[1].functionContext
check("special: scope bound to a function context", scopeContext ~= nil, true)
check("special: bound to the context opened for it", scopeContext, contexts[#contexts])
check("special: no undefined global `context` read", undefinedReads.context, nil)
check("special: summary", contains(dialogs[#dialogs], "1 collection sets processed"), true)

-- an error raised while creating a collection still reaches the caller
PiwigoAPI.createPublishCollection = function() error("catalog busy", 0) end
ok, err = pcall(PiwigoAPI.specialCollections, { host = HOST })
check("special: error reaches the caller", ok and "none" or tostring(err), "catalog busy")

print(string.format("%d checks, %d failure(s)", total, failures))
os.exit(failures == 0 and 0 or 1)
