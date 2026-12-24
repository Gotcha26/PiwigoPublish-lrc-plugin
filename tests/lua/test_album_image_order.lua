--[[
    Tests for the album sort mode set while syncing the photo order (issue #55).
    Ranks sent by pwg.images.setRank only show when the album is sorted by rank: Lightroom
    Companion sets that mode when it announces pwg.companion.setAlbumImageOrder, else the
    upstream server plugin does, else only the ranks are sent.
    Run from the repository root:
        luajit tests/lua/test_album_image_order.lua
    Lightroom globals are stubbed; the real PublishTask callback talks to a fake Piwigo.
]]

-- Lightroom / plugin globals stubs
import = function() return {} end
log = { info = function() end, warn = function() end }
LOC = function(s) return s:match("^%$%$%$/[^=]*=(.*)$") or s end
JSON = dofile("piwigoPublish.lrplugin/JSON.lua")
utils = dofile("piwigoPublish.lrplugin/utils.lua")
local dialogs = 0
LrDialogs = { message = function() dialogs = dialogs + 1 end }
LrTasks = { startAsyncTask = function(f) f() end, sleep = function() end, pcall = pcall }
local renewed = 0
PWConnectionManager = {
    ensureConnection = function() return true end,
    renew = function(propertyTable)
        renewed = renewed + 1
        propertyTable.token = "fresh"
        return true
    end,
}

-- fake Piwigo: records the methods called, in order, and the parameters of the last call of each
local COMPANION = "pwg.companion.setAlbumImageOrder"
local UPSTREAM = "pwg.piwigopublish.categories.setSortOrder"
local RANKS = "pwg.images.setRank"
local server, calls, sent
LrHttp = {
    get = function(url)
        if url:find("getConfig", 1, true) then
            return server.config, { status = server.configStatus or 200 }
        end
        return '{"stat":"fail","err":501,"message":"Method name is not valid"}', { status = 501 }
    end,
    postMultipart = function(_, params)
        local byName = {}
        for _, p in ipairs(params) do byName[p.name] = p.value end
        calls[#calls + 1] = byName.method
        sent[byName.method] = byName
        if byName.method == COMPANION and server.companionReply then
            return server.companionReply(byName)
        end
        return '{"stat":"ok","result":{"changed":true}}', { status = 200 }
    end,
}

PiwigoAPI = dofile("piwigoPublish.lrplugin/PiwigoAPI.lua")
PublishTask = {}
local loaded = dofile("piwigoPublish.lrplugin/PublishTask.lua")
PublishTask = type(loaded) == "table" and loaded or PublishTask

local failures, total = 0, 0
local function check(name, got, expected)
    total = total + 1
    if got ~= expected then
        failures = failures + 1
        print(string.format("FAIL %s: expected %s, got %s", name, tostring(expected), tostring(got)))
    end
end

local CAPABLE = '{"stat":"ok","result":{"companion":{"pro_active":false,"capabilities":["pwg.companion.alignImageFormat","' ..
    COMPANION .. '"]}}}'
local OLD = '{"stat":"ok","result":{"companion":{"pro_active":false,"capabilities":["pwg.companion.alignImageFormat"]}}}'
local MISSING = '{"stat":"fail","err":501,"message":"Method name is not valid"}'

-- runs the real callback and returns the methods posted, in order
local function publish(options)
    server, calls, sent, dialogs, renewed = options.server, {}, {}, 0, 0
    local settings = {
        host = "https://piwigo.example", userName = "u", userPW = "p", userStatus = "webmaster",
        pwurl = "https://piwigo.example/ws.php?format=json", token = "tok",
        cookieHeader = "pwg_id=abc", SessionCookie = "pwg_id=abc", Connected = true,
        syncPhotoSortOrder = options.sync ~= false,
        piwigoPublishServerPluginAvailable = options.upstream or false,
    }
    local sequence = { "3", "1", "2" }
    local ok, result = pcall(PublishTask.imposeSortOrderOnPublishedCollection, settings,
        { remoteCollectionId = 12, collectionSettings = { syncSortOrderOverride = options.override } }, sequence)
    check(options.name .. ": sequence returned unchanged", ok and result == sequence, true)
    check(options.name .. ": no dialog", dialogs, 0)
    check(options.name .. ": calls", table.concat(calls, " "), options.expected)
end

publish({ name = "companion able", server = { config = CAPABLE }, expected = COMPANION .. " " .. RANKS })
check("companion able: album", sent[COMPANION] and sent[COMPANION].category_id, "12")
check("companion able: order", sent[COMPANION] and sent[COMPANION].image_order, "rank ASC")
check("companion able: token", sent[COMPANION] and sent[COMPANION].pwg_token, "tok")

publish({ name = "both plugins, companion first", server = { config = CAPABLE }, upstream = true,
    expected = COMPANION .. " " .. RANKS })
publish({ name = "old companion, upstream plugin", server = { config = OLD }, upstream = true,
    expected = UPSTREAM .. " " .. RANKS })
publish({ name = "old companion alone", server = { config = OLD }, expected = RANKS })
publish({ name = "no server plugin", server = { config = MISSING, configStatus = 501 }, expected = RANKS })
publish({ name = "upstream plugin alone", server = { config = MISSING, configStatus = 501 }, upstream = true,
    expected = UPSTREAM .. " " .. RANKS })

publish({ name = "companion refuses", expected = COMPANION .. " " .. RANKS, server = { config = CAPABLE,
    companionReply = function() return '{"stat":"fail","err":500,"message":"not saved"}', { status = 500 } end } })
publish({ name = "expired token", expected = COMPANION .. " " .. COMPANION .. " " .. RANKS, server = { config = CAPABLE,
    companionReply = function(p)
        if p.pwg_token == "fresh" then
            return '{"stat":"ok","result":{"changed":false}}', { status = 200 }
        end
        return '{"stat":"fail","err":403,"message":"invalid_token"}', { status = 403 }
    end } })
check("expired token: session renewed once", renewed, 1)
publish({ name = "PHP noise around the reply", expected = COMPANION .. " " .. RANKS, server = { config = CAPABLE,
    companionReply = function() return 'Deprecated: x {$y}\n{"stat":"ok","result":{"changed":true}}', { status = 200 } end } })

publish({ name = "sync off in the service", sync = false, server = { config = CAPABLE }, expected = "" })
publish({ name = "sync off in the collection", override = "never", server = { config = CAPABLE }, expected = "" })
publish({ name = "sync forced in the collection", sync = false, override = "always", server = { config = CAPABLE },
    expected = COMPANION .. " " .. RANKS })

-- format alignment (#14) reads the same announcement
server = { config = OLD }
check("alignment still detected", PiwigoAPI.getFormatAlignSupport({ pwurl = "https://piwigo.example/ws.php" }), true)
server = { config = MISSING, configStatus = 501 }
local pt = { pwurl = "https://piwigo.example/ws.php" }
check("alignment absent", PiwigoAPI.getFormatAlignSupport(pt), false)
check("alignment absent: cached", pt._formatAlignSupport, false)
server = { config = "", configStatus = 503 }
pt = { pwurl = "https://piwigo.example/ws.php" }
check("alignment, server failure", PiwigoAPI.getFormatAlignSupport(pt), false)
check("alignment, server failure: not cached", pt._formatAlignSupport, nil)

print(string.format("%d checks, %d failure(s)", total, failures))
os.exit(failures == 0 and 0 or 1)
