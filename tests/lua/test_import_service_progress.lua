--[[
    Tests for the progress scopes of "Clone Existing Publish Service" (PWImportService, issue #53):
    they were given `functionContext = context`, a variable defined nowhere, so nothing removed them
    when the clone raised an error.
    Run from the repository root:
        luajit tests/lua/test_import_service_progress.lua
    Lightroom globals are stubbed. Function contexts follow the SDK contract that matters here: a
    progress scope created with `functionContext` is marked done when that context exits, error or
    not. The clone runs through its real entry point, PWIMportService.selectService, against a fake
    catalog; both dialogs answer "ok".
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
LrDialogs = {
    message = function(msg, info) dialogs[#dialogs + 1] = tostring(msg) .. " | " .. tostring(info or "") end,
    presentModalDialog = function() return "ok" end,
}
LrTasks = { startAsyncTask = function(f) f() end, sleep = function() end, pcall = pcall }
LrErrors = { throwUserError = function(msg) error(msg, 0) end }
-- any f:xxx { ... } of the view factory gives an empty table
LrView = {
    osFactory = function()
        return setmetatable({}, { __index = function() return function() return {} end end })
    end,
    bind = function(t) return t end,
}
LrBinding = { makePropertyTable = function() return {} end }
PWStatusManager = {
    setisCloningSync = function() end,
    getServiceState = function() return {} end,
    storeRemoteInfo = function() end,
}
-- progress scopes, by title; a scope given a function context is done when that context exits
local scopes = {}
LrProgressScope = function(args)
    local scope = { isDone = false }
    scopes[args.title] = scope
    if args.functionContext then
        table.insert(args.functionContext.scopes, scope)
    end
    return {
        setPortionComplete = function() end,
        setCaption = function() end,
        isCanceled = function() return false end,
        done = function() scope.isDone = true end,
    }
end
LrFunctionContext = { callWithContext = function(_, f, ...)
    local context = { scopes = {} }
    local ok, err = pcall(f, context, ...)
    for _, scope in ipairs(context.scopes) do
        scope.isDone = true
    end
    if not ok then
        error(err, 0)
    end
end }

PiwigoAPI = dofile("piwigoPublish.lrplugin/PiwigoAPI.lua")
local PWImportService = dofile("piwigoPublish.lrplugin/PWImportService.lua")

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
local COLLECTIONS, IMAGES = "Cloning Collections...", "Cloning Images..."

-- *************************************************
-- fake catalog
-- *************************************************
-- `world` describes one run: the service cloned from, and what the service cloned into does
local world

-- a photo published in the source service
local lrPhoto = { localIdentifier = 5001, getFormattedMetadata = function() return "IMG_0001.jpg" end }
local pubPhoto = {
    getPhoto = function() return lrPhoto end,
    getRemoteId = function() return 900 end,
    getRemoteUrl = function() return HOST .. "/picture.php?/900" end,
}

-- a published collection of the source service
local function sourceCollection(id, name, isSmart)
    return {
        localIdentifier = id,
        getName = function() return name end,
        getRemoteId = function() return 12 end,
        getRemoteUrl = function() return HOST .. "/index.php?/category/12" end,
        type = function() return "LrPublishedCollection" end,
        getParent = function() return nil end,
        getCollectionInfoSummary = function() return { collectionSettings = {}, publishSettings = {} } end,
        getPublishedPhotos = function() return { pubPhoto } end,
        getPhotos = function() return { lrPhoto } end,
        isSmartCollection = function() return isSmart end,
        getSearchDescription = function() return {} end,
    }
end

-- the collection created in the target service
local function targetCollection(name)
    local coll = { localIdentifier = 7001, added = 0, publishCallbacks = {} }
    coll.getName = function() return name end
    coll.getRemoteUrl = function() return HOST .. "/index.php?/category/12" end
    coll.getCollectionInfoSummary = function() return { collectionSettings = {}, publishSettings = {} } end
    coll.setRemoteId = function() end
    coll.setRemoteUrl = function() end
    coll.setCollectionSettings = function() end
    coll.addPhotoByRemoteId = function()
        if world.addPhotoError then
            error(world.addPhotoError, 0)
        end
        coll.added = coll.added + 1
    end
    coll.addPhotos = function(_, photos) coll.added = coll.added + #photos end
    coll.getPhotos = function() return {} end
    coll.getPublishedPhotos = function() return {} end
    -- publishNow only keeps its callback: Lightroom calls it later, from another task
    coll.publishNow = function(_, callback) table.insert(coll.publishCallbacks, callback) end
    return coll
end

local function newWorld(sourceColl, options)
    world = options or {}
    world.source = {
        localIdentifier = 2,
        getName = function() return "Old Piwigo" end,
        getPluginId = function() return "fiona.boston.PwigoPublish" end,
        getPublishSettings = function()
            return { LR_exportServiceProviderTitle = "Piwigo Publisher", host = HOST, userName = "lr" }
        end,
        getChildCollectionSets = function() return {} end,
        getChildCollections = function() return { sourceColl } end,
    }
    local function create(_, name)
        if world.createError then
            error(world.createError, 0)
        end
        world.created = targetCollection(name)
        return world.created
    end
    world.target = {
        localIdentifier = 1,
        getName = function() return "New Piwigo" end,
        getChildCollectionSets = function() return {} end,
        getChildCollections = function() return {} end,
        createPublishedCollection = create,
        createPublishedSmartCollection = create,
    }
    world.sourceColl = sourceColl
end

LrApplication = { activeCatalog = function()
    return {
        getPublishServices = function() return { world.target, world.source } end,
        getPublishedCollectionByLocalIdentifier = function(_, id)
            return id == world.sourceColl.localIdentifier and world.sourceColl or nil
        end,
        withReadAccessDo = function(_, f) f() end,
        withWriteAccessDo = function(_, _, f) f() end,
    }
end }
-- what the clone asks Piwigo or writes to the photos is not the subject here
PiwigoAPI.getPublishService = function() return true, world.target end
PiwigoAPI.pwCategoriesGetThis = function() return { id = 12, status = "public" } end
PiwigoAPI.checkPhoto = function() return { status = true, imageDets = { page_url = HOST .. "/picture.php?/900" } } end
PiwigoAPI.storeMetaData = function() end

-- runs the clone; returns "none" or the error text, and whether an undefined global `context` was read
local function clone()
    dialogs, scopes = {}, {}
    local undefinedReads = {}
    setmetatable(_G, { __index = function(_, k) undefinedReads[k] = true end })
    local ok, err = pcall(PWImportService.selectService, { host = HOST, userName = "lr" })
    setmetatable(_G, nil)
    return ok and "none" or tostring(err), undefinedReads.context == true
end
local function isDone(title)
    return scopes[title] and scopes[title].isDone
end

-- *************************************************
-- a service with one collection and one published photo: nothing left behind
-- *************************************************
newWorld(sourceCollection(3001, "Holidays", false))
local raised, contextRead = clone()
check("clone: no error raised", raised, "none")
check("clone: no undefined global `context` read", contextRead, false)
check("clone: photo added to the new collection", world.created and world.created.added, 1)
check("clone: collections scope done", isDone(COLLECTIONS), true)
check("clone: images scope done", isDone(IMAGES), true)
check("clone: completion announced", contains(dialogs[#dialogs], "Clone completed"), true)

-- *************************************************
-- the collection cannot be created: the error reaches the caller, no scope is left behind
-- *************************************************
newWorld(sourceCollection(3001, "Holidays", false), { createError = "cannot create collection" })
raised, contextRead = clone()
check("create fails: error reaches the caller", raised, "cannot create collection")
check("create fails: no undefined global `context` read", contextRead, false)
check("create fails: collections scope done", isDone(COLLECTIONS), true)
check("create fails: images scope never opened", scopes[IMAGES], nil)

-- *************************************************
-- a photo cannot be added: the error reaches the caller, the images scope is ended
-- *************************************************
newWorld(sourceCollection(3001, "Holidays", false), { addPhotoError = "catalog busy" })
raised, contextRead = clone()
check("add fails: error reaches the caller", raised, "catalog busy")
check("add fails: no undefined global `context` read", contextRead, false)
check("add fails: collections scope done", isDone(COLLECTIONS), true)
check("add fails: images scope done", isDone(IMAGES), true)

-- *************************************************
-- a smart collection: its photos are linked later, from the publishNow callback. The images scope
-- must outlive the clone function and be ended by the queue.
-- *************************************************
newWorld(sourceCollection(3002, "Best of", true))
raised, contextRead = clone()
check("smart: no error raised", raised, "none")
check("smart: no undefined global `context` read", contextRead, false)
check("smart: collections scope done", isDone(COLLECTIONS), true)
check("smart: publish requested", world.created and #world.created.publishCallbacks, 1)
check("smart: images scope still open while the publish is pending", isDone(IMAGES), false)
check("smart: completion not announced yet", contains(dialogs[#dialogs], "Clone completed"), false)
-- Lightroom calls back once the publish is over: the queue moves on and ends
if world.created and world.created.publishCallbacks[1] then
    world.created.publishCallbacks[1]("ok")
end
check("smart: images scope done once the queue is over", isDone(IMAGES), true)
check("smart: completion announced", contains(dialogs[#dialogs], "Clone completed"), true)

print(string.format("%d checks, %d failure(s)", total, failures))
os.exit(failures == 0 and 0 or 1)
