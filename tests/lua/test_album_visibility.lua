--[[
    Tests for album visibility (issue #49).
    Run from the repository root:
        luajit tests/lua/test_album_visibility.lua

    Piwigo cascades album visibility (core set_cat_status): a private album makes its sub-albums
    private, a public album makes its parents public, an album created or moved under a private
    album becomes private. The plug-in must read that back, and must send a status only when the
    user really toggled the "Album is Private" checkbox.

    Part 1 exercises the pure functions. Part 2 drives the real callbacks of PublishTask.lua
    against a fake Piwigo (which applies the cascade) and a fake Lightroom catalog.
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
JSON = dofile("piwigoPublish.lrplugin/JSON.lua")

local PiwigoAPI = dofile("piwigoPublish.lrplugin/PiwigoAPI.lua")

local failures, total = 0, 0
local function check(name, got, expected)
    total = total + 1
    if got ~= expected then
        failures = failures + 1
        print(string.format("FAIL %s: expected %s, got %s", name, tostring(expected), tostring(got)))
    end
end

-- calls PiwigoAPI[fnName], or reports it missing instead of aborting the whole run
local function call(fnName, ...)
    if type(PiwigoAPI[fnName]) ~= "function" then
        return fnName .. " missing"
    end
    return PiwigoAPI[fnName](...)
end

-- ************************************************
-- Part 1 - pure functions
-- ************************************************

-- decideAlbumStatus(desiredPrivate, shownPrivate, piwigoStatus)
check("decide: same as Piwigo (private)", call("decideAlbumStatus", true, true, "private"), "none")
check("decide: same as Piwigo (public)", call("decideAlbumStatus", false, false, "public"), "none")
check("decide: nil desired counts as public", call("decideAlbumStatus", nil, nil, "public"), "none")
check("decide: user ticked private", call("decideAlbumStatus", true, false, "public"), "send")
check("decide: user unticked private", call("decideAlbumStatus", false, true, "private"), "send")
-- the bug: Lightroom still says public, Piwigo cascaded to private, the user edits something else
check("decide: stale public, not toggled", call("decideAlbumStatus", false, false, "private"), "adopt")
check("decide: stale private, not toggled", call("decideAlbumStatus", true, true, "public"), "adopt")
-- no record of what the dialog showed: never trust the local value
check("decide: shown unknown, differs (public)", call("decideAlbumStatus", false, nil, "private"), "adopt")
check("decide: shown unknown, differs (private)", call("decideAlbumStatus", true, nil, "public"), "adopt")
check("decide: shown unknown, same", call("decideAlbumStatus", true, nil, "private"), "none")
-- toggled while stale: the user's choice already is what Piwigo has
check("decide: stale public, ticked", call("decideAlbumStatus", true, false, "private"), "none")
check("decide: stale private, unticked", call("decideAlbumStatus", false, true, "public"), "none")
-- Piwigo's status unknown: nothing to adopt, a status goes out only on a real toggle
check("decide: Piwigo unknown, not toggled", call("decideAlbumStatus", false, false, nil), "none")
check("decide: Piwigo unknown, toggled", call("decideAlbumStatus", true, false, nil), "send")

-- planVisibilitySync(allCats, localAlbums)
local function plan(allCats, localAlbums)
    local result = call("planVisibilitySync", allCats, localAlbums)
    if type(result) ~= "table" then
        return {}, tostring(result)
    end
    return result, "ok"
end
-- "index=private/public" list, in plan order
local function planText(result)
    local parts = {}
    for i, change in ipairs(result) do
        parts[i] = tostring(change.index) .. "=" .. (change.albumPrivate and "private" or "public")
    end
    return table.concat(parts, " ")
end

local p, state = plan({ { id = 1, status = "public" } }, { { remoteId = "1", albumPrivate = false } })
check("plan: callable", state, "ok")
check("plan: nothing to change", #p, 0)

p = plan({ { id = 7, status = "private" } }, { { remoteId = "7", albumPrivate = false } })
check("plan: number id on Piwigo, string id in Lightroom", planText(p), "1=private")
check("plan: albumPrivate is a boolean", p[1] and p[1].albumPrivate, true)
p = plan({ { id = "7", status = "private" } }, { { remoteId = 7, albumPrivate = false } })
check("plan: string id on Piwigo, number id in Lightroom", planText(p), "1=private")

p = plan({ { id = 7, status = "private" }, { id = 8, status = "public" } },
    { { remoteId = "7" }, { remoteId = "8" } })
check("plan: nil local value counts as public", planText(p), "1=private")

p = plan({ { id = 7, status = "public" } },
    { { remoteId = "99", albumPrivate = true }, { remoteId = "7", albumPrivate = true }, { albumPrivate = true } })
check("plan: album absent from Piwigo is ignored", planText(p), "2=public")

-- cascade down: album 1 made private, Piwigo made 2 and 3 private; 4 is another tree
local tree = {
    { id = 1, uppercats = "1", status = "private" },
    { id = 2, uppercats = "1,2", status = "private" },
    { id = 3, uppercats = "1,2,3", status = "private" },
}
p = plan(tree, {
    { remoteId = "1", albumPrivate = true },
    { remoteId = "2", albumPrivate = false },
    { remoteId = "3", albumPrivate = false },
    { remoteId = "4", albumPrivate = false },
    { remoteId = "1", albumPrivate = false }, -- special collection, shares the id of its set
})
check("plan: cascade down a tree", planText(p), "2=private 3=private 5=private")

-- cascade up: album 3 made public, Piwigo made 1 and 2 public
tree = {
    { id = 1, uppercats = "1", status = "public" },
    { id = 2, uppercats = "1,2", status = "public" },
    { id = 3, uppercats = "1,2,3", status = "public" },
    { id = 9, uppercats = "1,9", status = "private" },
}
p = plan(tree, {
    { remoteId = "1", albumPrivate = true },
    { remoteId = "2", albumPrivate = true },
    { remoteId = "3", albumPrivate = false },
    { remoteId = "9", albumPrivate = true },
})
check("plan: cascade up to parents", planText(p), "1=public 2=public")

-- the value recorded when the dialog was opened (albumPrivateShown) must follow Piwigo too,
-- or a later save would take the leftover difference for a fresh toggle
p = plan({ { id = 1, status = "private" } },
    { { remoteId = 1, albumPrivate = true, albumPrivateShown = false } })
check("plan: stale shown value is rewritten", planText(p), "1=private")
p = plan({ { id = 1, status = "private" } },
    { { remoteId = 1, albumPrivate = true, albumPrivateShown = true } })
check("plan: shown value already right", #p, 0)
p = plan({ { id = 1, status = "public" } },
    { { remoteId = 1, albumPrivate = false, albumPrivateShown = nil } })
check("plan: shown value never recorded is left alone", #p, 0)

check("plan: empty inputs", #plan({}, {}), 0)
check("plan: nil inputs", #plan(nil, nil), 0)

-- categorySetInfoParams(propertyTable, metaData, serverPluginAvailable)
local function params(propertyTable, metaData, serverPluginAvailable)
    local result = call("categorySetInfoParams", propertyTable, metaData, serverPluginAvailable)
    local byName, count = {}, 0
    if type(result) == "table" then
        for _, param in ipairs(result) do
            byName[param.name] = param.value
            count = count + 1
        end
    else
        byName.error = tostring(result)
    end
    return byName, count
end

local byName, count = params({ token = "tok", syncAlbumDescriptions = false },
    { remoteId = 12, name = "Rome", description = "text" }, false)
check("params: callable", byName.error, nil)
check("params: method", byName.method, "pwg.categories.setInfo")
check("params: category_id", byName.category_id, "12")
check("params: pwg_token", byName.pwg_token, "tok")
check("params: name", byName.name, "Rome")
check("params: no status when metaData.status is nil", byName.status, nil)
check("params: no comment without syncAlbumDescriptions", byName.comment, nil)
check("params: nothing else", count, 4)

byName = params({ token = "tok" }, { remoteId = 12, name = "Rome", status = "private" }, false)
check("params: status private when given", byName.status, "private")
byName = params({ token = "tok" }, { remoteId = 12, name = "Rome", status = "public" }, false)
check("params: status public when given", byName.status, "public")

byName, count = params({ token = "tok", syncAlbumDescriptions = true },
    { remoteId = 12, name = "Rome", description = "text" }, false)
check("params: comment with syncAlbumDescriptions", byName.comment, "text")
check("params: still no status", byName.status, nil)
check("params: name + comment", count, 5)

byName, count = params({ token = "tok", syncAlbumDescriptions = true },
    { remoteId = 12, name = "Roma", description = "text", status = "public", imageOrder = "rank ASC", renameOnly = true },
    true)
check("params: renameOnly sends the name", byName.name, "Roma")
check("params: renameOnly sends no status", byName.status, nil)
check("params: renameOnly sends no comment", byName.comment, nil)
check("params: renameOnly sends no image_order", byName.image_order, nil)
check("params: renameOnly sends only the name", count, 4)

byName = params({ token = "tok" }, { remoteId = 12, name = "Rome", imageOrder = "rank ASC" }, true)
check("params: image_order with the server plugin", byName.image_order, "rank ASC")
byName = params({ token = "tok" }, { remoteId = 12, name = "Rome", imageOrder = "rank ASC" }, false)
check("params: no image_order without the server plugin", byName.image_order, nil)

byName, count = params({ token = "tok" }, { remoteId = 12, name = "" }, false)
check("params: empty name is not sent", byName.name, nil)
check("params: empty name, nothing else", count, 3)

-- ************************************************
-- Part 2 - the callbacks, against a fake Piwigo and a fake Lightroom
-- ************************************************

local function copy(t)
    local c = {}
    for k, v in pairs(t) do
        c[k] = v
    end
    return c
end

-- ---- fake Piwigo: albums by id, with the core's cascade rules ----
local piwigo
local function resetPiwigo()
    piwigo = { cats = {}, nextId = 100, setInfoRequests = {}, getCalls = {}, getFailure = nil }
end
local function addCat(id, parentId, status)
    local parent = parentId and piwigo.cats[parentId]
    piwigo.cats[id] = {
        id = id,
        name = "album " .. id,
        comment = "",
        uppercats = parent and (parent.uppercats .. "," .. id) or tostring(id),
        status = status,
    }
    return piwigo.cats[id]
end
local function inPath(cat, id)
    return string.find("," .. cat.uppercats .. ",", "," .. tostring(id) .. ",", 1, true) ~= nil
end
-- core set_cat_status
local function setCatStatus(id, value)
    if value == "public" then
        for upperId in string.gmatch(piwigo.cats[id].uppercats, "%d+") do
            piwigo.cats[tonumber(upperId)].status = "public"
        end
    else
        for _, cat in pairs(piwigo.cats) do
            if inPath(cat, id) then
                cat.status = "private"
            end
        end
    end
end
-- "1=public 2=private ..." for the given ids
local function piwigoStatus(...)
    local parts = {}
    for i, id in ipairs({ ... }) do
        parts[i] = id .. "=" .. piwigo.cats[id].status
    end
    return table.concat(parts, " ")
end

PiwigoAPI.login = function() return true end

-- pwg.categories.getAdminList, recursive, optional cat_id
PiwigoAPI.pwCategoriesGet = function(_, thisCat, quiet)
    piwigo.getCalls[#piwigo.getCalls + 1] = { cat = thisCat, quiet = quiet }
    if piwigo.getFailure == "error" then
        error("network down")
    elseif piwigo.getFailure then
        return false, nil, piwigo.getFailure
    end
    local ids = {}
    for id, cat in pairs(piwigo.cats) do
        if utils.nilOrEmpty(thisCat) or inPath(cat, thisCat) then
            ids[#ids + 1] = id
        end
    end
    table.sort(ids)
    local list = {}
    for i, id in ipairs(ids) do
        list[i] = copy(piwigo.cats[id])
    end
    return true, list
end

-- pwg.categories.add: an album created under a private album is private
PiwigoAPI.pwCategoriesAdd = function(_, _, metaData, callStatus)
    piwigo.nextId = piwigo.nextId + 1
    local parentId = tonumber(metaData.parentCat)
    local cat = addCat(piwigo.nextId, parentId, metaData.status or "public")
    cat.name = metaData.name
    if parentId and piwigo.cats[parentId].status == "private" then
        cat.status = "private"
    end
    callStatus.status = true
    callStatus.newCatId = piwigo.nextId
    return callStatus
end

-- pwg.categories.move: an album moved under a private album becomes private, with its sub-albums
PiwigoAPI.pwCategoriesMove = function(_, _, thisCat, newCat, callStatus)
    local id, parentId = tonumber(thisCat), tonumber(newCat)
    local moved = piwigo.cats[id]
    local oldPrefix = moved.uppercats
    local newPrefix = (parentId ~= 0) and (piwigo.cats[parentId].uppercats .. "," .. id) or tostring(id)
    for _, cat in pairs(piwigo.cats) do
        if inPath(cat, id) then
            cat.uppercats = newPrefix .. string.sub(cat.uppercats, #oldPrefix + 1)
        end
    end
    if parentId ~= 0 and piwigo.cats[parentId].status == "private" then
        setCatStatus(id, "private")
    end
    callStatus.status = true
    callStatus.statusMsg = ""
    return callStatus
end

PiwigoAPI.updateMetaDataforCollection = function() end
PiwigoAPI.updateMetaDataforCollectionSet = function() end
PiwigoAPI.hasPiwigoPublishServerPlugin = function() return false end

-- the real pwCategoriesSetinfo posts here: pwg.categories.setInfo only changes what it is given
LrHttp = {
    postMultipart = function(_, postParams)
        local request = {}
        for _, param in ipairs(postParams) do
            request[param.name] = param.value
        end
        if request.method == "pwg.categories.setInfo" then
            piwigo.setInfoRequests[#piwigo.setInfoRequests + 1] = request
            if piwigo.setInfoFailure then
                return '{"stat":"fail","err":500,"message":"' .. piwigo.setInfoFailure .. '"}', { status = 500 }
            end
            local cat = piwigo.cats[tonumber(request.category_id)]
            if request.name then cat.name = request.name end
            if request.comment then cat.comment = request.comment end
            if request.status and request.status ~= cat.status then
                setCatStatus(cat.id, request.status)
            end
        end
        return '{"stat":"ok","result":null}', { status = 200 }
    end,
}

-- ---- fake Lightroom ----
local lr
local function resetLightroom()
    lr = { nextLocalId = 0, writing = false, writeBlocks = 0, timeouts = {}, messages = {}, asyncTasks = {} }
end

-- a published collection or set; only the accessors of its own kind exist, as in the SDK
local function newColl(kind, name, remoteId, settings)
    lr.nextLocalId = lr.nextLocalId + 1
    local coll = {
        localIdentifier = lr.nextLocalId,
        name = name,
        remoteId = remoteId,
        settings = settings or {},
        colls = {},
        sets = {},
        settingsWrites = 0,
    }
    local function store(self, newSettings)
        assert(lr.writing, "settings written outside withWriteAccessDo")
        self.settings = copy(newSettings)
        self.settingsWrites = self.settingsWrites + 1
    end
    function coll:type() return kind end
    function coll:getName() return self.name end
    function coll:getRemoteId() return self.remoteId end
    function coll:setRemoteId(id)
        assert(lr.writing, "remote id written outside withWriteAccessDo")
        self.remoteId = id
    end
    function coll:setRemoteUrl() end
    if kind == "LrPublishedCollectionSet" then
        function coll:getChildCollections() return self.colls end
        function coll:getChildCollectionSets() return self.sets end
        function coll:getCollectionSetInfoSummary() return { collectionSettings = copy(self.settings) } end
        coll.setCollectionSetSettings = store
    else
        function coll:getCollectionInfoSummary() return { collectionSettings = copy(self.settings) } end
        coll.setCollectionSettings = store
    end
    return coll
end

local catalog = {}
function catalog:withWriteAccessDo(_, fn, options)
    lr.writeBlocks = lr.writeBlocks + 1
    lr.timeouts[#lr.timeouts + 1] = options and options.timeout
    lr.writing = true
    fn()
    lr.writing = false
    return "executed"
end

LrApplication = { activeCatalog = function() return catalog end }
LrDialogs = {
    message = function(title, text)
        lr.messages[#lr.messages + 1] = tostring(title) .. " | " .. tostring(text)
    end,
}
LrErrors = { throwUserError = function(text) error(text, 0) end }
LrTasks = {
    pcall = pcall,
    startAsyncTask = function(fn) lr.asyncTasks[#lr.asyncTasks + 1] = fn end,
}
LrFunctionContext = { callWithContext = function(_, fn) return fn({}) end }
LrView = { bind = function() return {} end, share = function() return {} end }
PWStatusManager = {
    getServiceState = function() return {} end,
    isPiwigoBusy = function() return false end,
}
UIHelpers = setmetatable({}, { __index = function() return function() return {} end end })
-- view factory: every control is an empty table
local viewFactory = setmetatable({}, { __index = function() return function() return {} end end })

_G.PiwigoAPI = PiwigoAPI
dofile("piwigoPublish.lrplugin/PublishTask.lua")

local publishSettings = { host = "https://example.test", userStatus = "webmaster", token = "tok",
    syncAlbumDescriptions = true }

local function runAsyncTasks()
    local tasks = lr.asyncTasks
    lr.asyncTasks = {}
    for _, task in ipairs(tasks) do
        task()
    end
end

-- the error message raised by fn(...), nil when it raised none
local function errorOf(fn, ...)
    local ok, err = pcall(fn, ...)
    return (not ok) and tostring(err) or nil
end

-- The "Edit album" dialog: Lightroom builds it from the stored settings, the user edits, then OK.
-- storeFirst = Lightroom stores the dialog's table before calling the update callback (what the
-- callback changes in it afterwards is lost); otherwise it stores it after the callback returned.
-- Both orders must give the same result.
local function editAlbum(service, coll, parents, edits, storeFirst)
    local isSet = coll:type() == "LrPublishedCollectionSet"
    local settings = copy(coll.settings)
    local info = {
        name = coll:getName(),
        publishedCollection = coll,
        publishService = service,
        collectionSettings = settings,
        parents = parents or {},
        remoteId = coll:getRemoteId(),
    }
    if isSet then
        PublishTask.viewForCollectionSetSettings(viewFactory, publishSettings, info)
    else
        PublishTask.viewForCollectionSettings(viewFactory, publishSettings, info)
    end
    for key, value in pairs(edits or {}) do
        settings[key] = value
    end
    if storeFirst then
        coll.settings = copy(settings)
    end
    local ok, err
    if isSet then
        ok, err = pcall(PublishTask.updateCollectionSetSettings, publishSettings, info)
    else
        ok, err = pcall(PublishTask.updateCollectionSettings, publishSettings, info)
    end
    if not storeFirst then
        coll.settings = copy(settings)
    end
    runAsyncTasks()
    -- the callbacks return a callStatus on success: only an error message is reported
    return (not ok) and tostring(err) or nil
end

local function lastSetInfo()
    return piwigo.setInfoRequests[#piwigo.setInfoRequests] or {}
end

-- Piwigo:    1 Trips > 2 Italy > 3 Rome        4 Other > 5 Misc        (all public)
-- Lightroom: set Trips { [Photos in Trips ], set Italy { Rome } }      set Other { Misc }
local function buildWorld()
    resetPiwigo()
    resetLightroom()
    addCat(1, nil, "public")
    addCat(2, 1, "public")
    addCat(3, 2, "public")
    addCat(4, nil, "public")
    addCat(5, 4, "public")
    local w = {}
    w.service = newColl("LrPublishedCollectionSet", "service")
    w.trips = newColl("LrPublishedCollectionSet", "Trips", "1", { albumPrivate = false, albumDescription = "trips" })
    w.special = newColl("LrPublishedCollection", "[Photos in Trips ]", "1", {})
    w.italy = newColl("LrPublishedCollectionSet", "Italy", 2, { albumPrivate = false, albumDescription = "italy" })
    w.rome = newColl("LrPublishedCollection", "Rome", "3", { albumPrivate = false, reSize = true })
    w.other = newColl("LrPublishedCollectionSet", "Other", "4", { albumPrivate = false })
    w.misc = newColl("LrPublishedCollection", "Misc", "5", { albumPrivate = false })
    w.unpublished = newColl("LrPublishedCollection", "Not on Piwigo yet", nil, { albumPrivate = true })
    w.service.sets = { w.trips, w.other }
    w.service.colls = { w.unpublished }
    w.trips.colls = { w.special }
    w.trips.sets = { w.italy }
    w.italy.colls = { w.rome }
    w.other.colls = { w.misc }
    w.parentsOfItaly = { { name = "Trips", remoteCollectionId = "1" } }
    w.parentsOfRome = { { name = "Trips", remoteCollectionId = "1" }, { name = "Italy", remoteCollectionId = 2 } }
    return w
end

local function scenario(storeFirst)
    local tag = storeFirst and " [stored before callback]" or " [stored after callback]"
    local function c(name, got, expected)
        check(name .. tag, got, expected)
    end
    local w = buildWorld()

    -- 1. the user makes the set "Trips" private: Piwigo makes Italy and Rome private
    local err = editAlbum(w.service, w.trips, {}, { albumPrivate = true }, storeFirst)
    c("1 make set private: no error", err, nil)
    c("1 status sent", lastSetInfo().status, "private")
    c("1 Piwigo cascaded down", piwigoStatus(1, 2, 3, 4, 5), "1=private 2=private 3=private 4=public 5=public")
    c("1 Trips private in Lightroom", w.trips.settings.albumPrivate, true)
    c("1 Italy read back", w.italy.settings.albumPrivate, true)
    c("1 Rome read back", w.rome.settings.albumPrivate, true)
    c("1 special collection read back", w.special.settings.albumPrivate, true)
    c("1 Rome: shown value follows", w.rome.settings.albumPrivateShown, true)
    c("1 Italy description untouched", w.italy.settings.albumDescription, "italy")
    c("1 Rome other settings untouched", w.rome.settings.reSize, true)
    c("1 other tree not written", w.other.settingsWrites + w.misc.settingsWrites, 0)
    c("1 collection without album not written", w.unpublished.settingsWrites, 0)
    c("1 no dialog", #lr.messages, 0)
    c("1 one catalog write", lr.writeBlocks, 1)
    c("1 write timeout", lr.timeouts[1], 120)
    c("1 Piwigo read quietly", piwigo.getCalls[#piwigo.getCalls].quiet, true)

    -- 2. later, the user edits the description of Rome only
    lr.writeBlocks = 0
    err = editAlbum(w.service, w.rome, w.parentsOfRome, { albumDescription = "eternal city" }, storeFirst)
    c("2 edit description: no error", err, nil)
    c("2 description sent", lastSetInfo().comment, "eternal city")
    c("2 name sent", lastSetInfo().name, "Rome")
    c("2 no status sent", lastSetInfo().status, nil)
    c("2 Piwigo unchanged", piwigoStatus(1, 2, 3), "1=private 2=private 3=private")
    c("2 no dialog", #lr.messages, 0)
    c("2 no catalog write", lr.writeBlocks, 0)

    -- 3. the bug of #49: Lightroom still says "public" for Rome (cascade never read back, as in
    --    catalogs published before the fix), and the user edits the description
    w.rome.settings.albumPrivate = false
    w.rome.settings.albumPrivateShown = nil
    err = editAlbum(w.service, w.rome, w.parentsOfRome, { albumDescription = "caput mundi" }, storeFirst)
    c("3 stale public: no error", err, nil)
    c("3 description sent", lastSetInfo().comment, "caput mundi")
    c("3 no status sent", lastSetInfo().status, nil)
    c("3 nothing exposed on Piwigo", piwigoStatus(1, 2, 3), "1=private 2=private 3=private")
    c("3 Rome corrected in Lightroom", w.rome.settings.albumPrivate, true)
    c("3 Rome description kept", w.rome.settings.albumDescription, "caput mundi")
    c("3 the user is told once", #lr.messages, 1)
    lr.messages = {}

    -- 4. the user really makes Rome public: Piwigo makes Italy and Trips public
    err = editAlbum(w.service, w.rome, w.parentsOfRome, { albumPrivate = false }, storeFirst)
    c("4 make album public: no error", err, nil)
    c("4 status sent", lastSetInfo().status, "public")
    c("4 Piwigo cascaded up", piwigoStatus(1, 2, 3), "1=public 2=public 3=public")
    c("4 Rome public in Lightroom", w.rome.settings.albumPrivate, false)
    c("4 Italy read back", w.italy.settings.albumPrivate, false)
    c("4 Trips read back", w.trips.settings.albumPrivate, false)
    c("4 special collection read back", w.special.settings.albumPrivate, false)
    c("4 no dialog", #lr.messages, 0)

    -- 5. toggled while stale: Rome was made private in Piwigo's admin, the user ticks the box
    setCatStatus(3, "private")
    local requestsBefore = #piwigo.setInfoRequests
    err = editAlbum(w.service, w.rome, w.parentsOfRome, { albumPrivate = true }, storeFirst)
    c("5 ticked while stale: no error", err, nil)
    c("5 setInfo still called", #piwigo.setInfoRequests, requestsBefore + 1)
    c("5 no status sent", lastSetInfo().status, nil)
    c("5 Rome private in Lightroom", w.rome.settings.albumPrivate, true)
    -- the toggle is consumed: a later save without a dialog must not see it as a fresh toggle
    c("5 Rome: shown value follows", w.rome.settings.albumPrivateShown, true)
    c("5 no dialog", #lr.messages, 0)

    -- 6. a new album asked public, created under a private album: Piwigo creates it private
    setCatStatus(2, "private")
    local florence = newColl("LrPublishedCollection", "Florence", nil, {})
    w.italy.colls[#w.italy.colls + 1] = florence
    err = editAlbum(w.service, florence, w.parentsOfRome, {}, storeFirst)
    c("6 new album: no error", err, nil)
    c("6 remote id stored", florence.remoteId, piwigo.nextId)
    c("6 created private by Piwigo", piwigo.cats[piwigo.nextId].status, "private")
    c("6 Florence private in Lightroom", florence.settings.albumPrivate, true)
    c("6 Florence: shown value follows", florence.settings.albumPrivateShown, true)
    c("6 Italy read back too", w.italy.settings.albumPrivate, true)
    c("6 only the creation dialog", #lr.messages, 1)
    c("6 which says the album is private", string.find(lr.messages[1] or "", "private", 1, true) ~= nil, true)
    lr.messages = {}
    -- ... and one created as asked gets the plain creation message
    local siena = newColl("LrPublishedCollection", "Siena", nil, {})
    w.italy.colls[#w.italy.colls + 1] = siena
    err = editAlbum(w.service, siena, w.parentsOfRome, { albumPrivate = true }, storeFirst)
    c("6b new private album: no error", err, nil)
    c("6b Siena private in Lightroom", siena.settings.albumPrivate, true)
    c("6b only the creation dialog", #lr.messages, 1)
    c("6b nothing about visibility in it", string.find(lr.messages[1] or "", "private", 1, true), nil)
    lr.messages = {}

    -- 7. Misc (public) is moved under Italy (private): Piwigo makes it private
    local moveInfo = {
        name = "Misc",
        publishedCollection = w.misc,
        publishService = w.service,
        remoteId = "5",
        parents = w.parentsOfRome,
    }
    err = errorOf(PublishTask.reparentPublishedCollection, publishSettings, moveInfo)
    c("7 move: no error", err, nil)
    c("7 moved on Piwigo", piwigo.cats[5].uppercats, "1,2,5")
    c("7 made private by Piwigo", piwigo.cats[5].status, "private")
    c("7 read back in a separate task, not in the callback", w.misc.settings.albumPrivate, false)
    c("7 one task started", #lr.asyncTasks, 1)
    runAsyncTasks()
    c("7 Misc private in Lightroom", w.misc.settings.albumPrivate, true)
    c("7 no dialog", #lr.messages, 0)

    -- 8. a failing read-back never breaks the callback, and never undoes what was sent
    piwigo.getFailure = "error" -- every read of the album list throws from here on
    local realGetThis = PiwigoAPI.pwCategoriesGetThis
    PiwigoAPI.pwCategoriesGetThis = function(_, id) return copy(piwigo.cats[tonumber(id)]) end
    err = editAlbum(w.service, w.misc, w.parentsOfRome, { albumPrivate = false }, storeFirst)
    c("8 read-back throws: callback does not", err, nil)
    c("8 status was sent", lastSetInfo().status, "public")
    piwigo.getFailure = "HTTP error 500"
    err = editAlbum(w.service, w.misc, w.parentsOfRome, { albumPrivate = true }, storeFirst)
    c("8 read-back refused: callback does not throw", err, nil)
    c("8 status was sent again", lastSetInfo().status, "private")
    piwigo.getFailure = nil
    PiwigoAPI.pwCategoriesGetThis = realGetThis
    err = errorOf(PublishTask.reparentPublishedCollection, publishSettings, moveInfo)
    piwigo.getFailure = "error"
    local tasksErr = errorOf(runAsyncTasks)
    c("8 read-back throws after a move: task does not", tasksErr, nil)
    piwigo.getFailure = nil
    lr.messages = {}

    -- 9. renaming still changes the name only (#47)
    err = errorOf(PublishTask.renamePublishedCollection, publishSettings, {
        name = "Roma",
        publishedCollection = w.rome,
        publishService = w.service,
        remoteId = "3",
    })
    c("9 rename: no error", err, nil)
    c("9 name sent", lastSetInfo().name, "Roma")
    c("9 no status sent", lastSetInfo().status, nil)
    c("9 no description sent", lastSetInfo().comment, nil)

    -- 10. Piwigo refuses the change: Lightroom must not keep showing what was only asked
    setCatStatus(3, "public") -- Rome, Italy and Trips public on Piwigo
    w.rome.settings.albumPrivate = false
    piwigo.setInfoFailure = "boom"
    err = editAlbum(w.service, w.rome, w.parentsOfRome, { albumPrivate = true }, storeFirst)
    piwigo.setInfoFailure = nil
    c("10 refused change: no error", err, nil)
    c("10 status was sent", lastSetInfo().status, "private")
    c("10 still public on Piwigo", piwigoStatus(3), "3=public")
    c("10 Rome still public in Lightroom", w.rome.settings.albumPrivate, false)
    c("10 the user is told once", #lr.messages, 1)
    c("10 with Piwigo's reason", string.find(lr.messages[1] or "", "boom", 1, true) ~= nil, true)
end

for _, storeFirst in ipairs({ false, true }) do
    local ok, err = pcall(scenario, storeFirst)
    if not ok then
        check("scenario ran to the end (storeFirst=" .. tostring(storeFirst) .. ")", tostring(err), "no error")
    end
end

-- ---- syncAlbumVisibility on its own ----
local function syncChecks()
    local w = buildWorld()
    setCatStatus(2, "private") -- Italy and Rome private on Piwigo, Lightroom knows nothing

    -- from a leaf: the whole tree of its root ancestor is read, once for the album, once for the root
    local result = call("syncAlbumVisibility", publishSettings, w.service, "3")
    check("sync: returns a table", type(result), "table")
    if type(result) ~= "table" then
        return
    end
    check("sync: status", result.status, true)
    check("sync: changed", result.changed, 2)
    check("sync: album read first", tostring(piwigo.getCalls[1].cat), "3")
    check("sync: then its root ancestor", tostring(piwigo.getCalls[2].cat), "1")
    check("sync: two reads", #piwigo.getCalls, 2)
    check("sync: Italy realigned", w.italy.settings.albumPrivate, true)
    check("sync: Rome realigned", w.rome.settings.albumPrivate, true)
    check("sync: Trips untouched", w.trips.settingsWrites, 0)
    check("sync: one catalog write", lr.writeBlocks, 1)
    check("sync: no dialog", #lr.messages, 0)

    -- nothing left to change: no catalog write at all
    lr.writeBlocks = 0
    result = call("syncAlbumVisibility", publishSettings, w.service, "3")
    check("sync again: status", result.status, true)
    check("sync again: changed", result.changed, 0)
    check("sync again: no catalog write", lr.writeBlocks, 0)

    -- from a root album: one read is enough
    piwigo.getCalls = {}
    result = call("syncAlbumVisibility", publishSettings, w.service, 1)
    check("sync from root: one read", #piwigo.getCalls, 1)
    check("sync from root: changed", result.changed, 0)

    -- live settings table of the dialog being saved
    local liveSettings = { albumPrivate = false, albumDescription = "typed in the dialog" }
    result = call("syncAlbumVisibility", publishSettings, w.service, "3",
        { collection = w.rome, settings = liveSettings })
    check("sync live: albumPrivate", liveSettings.albumPrivate, true)
    check("sync live: albumPrivateShown", liveSettings.albumPrivateShown, true)
    check("sync live: description untouched", liveSettings.albumDescription, "typed in the dialog")

    -- album unknown to Piwigo: a failure status, no write, no error raised
    lr.writeBlocks = 0
    result = call("syncAlbumVisibility", publishSettings, w.service, "999")
    check("sync unknown album: status", result.status, false)
    check("sync unknown album: changed", result.changed, 0)
    check("sync unknown album: no catalog write", lr.writeBlocks, 0)

    -- Piwigo unreachable: a failure status with the reason
    piwigo.getFailure = "HTTP error 500"
    result = call("syncAlbumVisibility", publishSettings, w.service, "3")
    check("sync read failure: status", result.status, false)
    check("sync read failure: reason kept", string.find(result.statusMsg, "HTTP error 500", 1, true) ~= nil, true)
    piwigo.getFailure = nil

    -- no album id
    result = call("syncAlbumVisibility", publishSettings, w.service, nil)
    check("sync without album id: status", result.status, false)
    check("sync: still no dialog", #lr.messages, 0)
end
local syncOk, syncErr = pcall(syncChecks)
if not syncOk then
    check("syncAlbumVisibility checks ran to the end", tostring(syncErr), "no error")
end

print(string.format("%d checks, %d failure(s)", total, failures))
os.exit(failures == 0 and 0 or 1)
