--[[

    PublishTask.lua

    Publish Tasks for Piwigo Publisher plugin

    Copyright (C) 2024 Fiona Boston <fiona@fbphotography.uk>.

    This file is part of PiwigoPublish

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation; either version 3 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
]]

PublishTask = {}

-- ************************************************
function PublishTask.canAddCommentsToService(publishSettings)
    log:info("PublishTask.canAddCommentToPublishedPhoto")
    -- check if Piwgo has comments enabled
    --local commentsEnabled = PiwigoAPI.pwCheckComments(publishSettings)
    local commentsEnabled = true
    return commentsEnabled
end

-- ************************************************
function PublishTask.didCreateNewPublishService(publishSettings, info)
    log:info("PublishTask.didCreateNewPublishService")
    -- remove default collection if present
    local catalog = LrApplication.activeCatalog()
    local publishService = info.publishService
    local childCollections = publishService:getChildCollections() or {}
    for i, childColl in pairs(childCollections) do
        if childColl:getName() == "default" then
            catalog:withWriteAccessDo(LOC "$$$/Piwigo/PublishTask/DeleteDefaultCollection=Delete default collection", function()
                childColl:delete()
            end, { timeout = 120 })
        end
    end
end

-- ************************************************
function PublishTask.didUpdatePublishService(publishSettings, info)
    log:info("PublishTask.didUpdatePublishService")
end

-- ************************************************
function PublishTask.shouldDeletePublishService(publishSettings, info)
    -- TODO
    -- Add dialog with details of photos and sub collections that will be orphaned if delete goes ahead
    log:info("PublishTask.shouldDeletePublishService")
end

-- ************************************************
function PublishTask.willDeletePublishService(publishSettings, info)
    -- TODO
    -- Add dialog with details of photos and sub collections that will be orphaned if delete goes ahead
    log:info("PublishTask.willDeletePublishService")
end

-- ************************************************
function PublishTask.shouldDeletePublishedCollection(publishSettings, info)
    -- TODO
    -- Add dialog with details of photos and sub collections that will be orphaned if delete goes ahead
    log:info("PublishTask.shouldDeletePublishedCollection")
end

-- ************************************************
function PublishTask.shouldDeletePhotosFromServiceOnDeleteFromCatalog(publishSettings, nPhotos)
    return nil -- Show builtin Lightroom dialog.
end

-- ************************************************
function PublishTask.imposeSortOrderOnPublishedCollection(publishSettings, info, remoteIdSequence)
    -- Keep this callback intentionally minimal and rely only on fields that are
    -- consistently present in Lightroom's callback payload.
    log:info("PublishTask.imposeSortOrderOnPublishedCollection")

    local finalSequence = remoteIdSequence or {}

    local shouldSync = false
    local collectionSettings = (info and info.collectionSettings) or {}
    local override = collectionSettings.syncSortOrderOverride or "default"
    log:info("PublishTask.imposeSortOrderOnPublishedCollection - syncSortOrderOverride: " .. override)
    if override == "always" then
        shouldSync = true
    elseif override == "never" then
        shouldSync = false
    else
        shouldSync = publishSettings.syncPhotoSortOrder or false
    end

    if shouldSync and #finalSequence > 0 then
        local categoryId = (info and (info.remoteCollectionId or info.remoteId)) or nil
        if categoryId then
            log:info("PublishTask.imposeSortOrderOnPublishedCollection - syncing sort order for category " ..
                tostring(categoryId) .. ", " .. #finalSequence .. " photos")
            -- If the companion server plugin is available, force album sorting to use rank first.
            if PiwigoAPI.hasPiwigoPublishServerPlugin(publishSettings, false) then
                local orderStatus = PiwigoAPI.pwCategoriesSetSortOrder(publishSettings, categoryId, "rank ASC")
                if not orderStatus.status then
                    log:info("PublishTask.imposeSortOrderOnPublishedCollection - unable to set image_order: " ..
                        (orderStatus.statusMsg or "unknown error"))
                end
            end

            local callStatus = PiwigoAPI.pwImagesSetRank(publishSettings, categoryId, finalSequence)
            if not callStatus.status then
                log:info("PublishTask.imposeSortOrderOnPublishedCollection - setRank failed: " ..
                    (callStatus.statusMsg or "unknown error"))
            end
        else
            log:info("PublishTask.imposeSortOrderOnPublishedCollection - no remoteId for collection, skipping sort sync")
        end
    end

    -- Return Lightroom's computed order unchanged.
    return finalSequence
end

-- ************************************************
function PublishTask.validatePublishedCollectionName(name)
    -- look for [ and ]
    if string.sub(name, 1, 1) == "[" or string.sub(name, -1) == "]" then
        return false, LOC "$$$/Piwigo/PublishTask/CannotUseAtStart=Cannot use [ ] at start and end of album name - clashes with special collections"
    end

    return true
end

-- ************************************************
function PublishTask.getCollectionBehaviorInfo(publishSettings)
    return {
        defaultCollectionName = 'default',
        defaultCollectionCanBeDeleted = true,
        canAddCollection = true,
        -- Allow unlimited depth of collection sets
        -- maxCollectionSetDepth = 0,
    }
end

-- Functions for UI Management
-- *************************************************
local function valueEqual(a, b)
    -- Define a value_equal function for the popup_menu
    return a == b
end

-- ************************************************
-- ************************************************
-- Shared helpers for viewForCollectionSettings / viewForCollectionSetSettings
-- ************************************************
local function initCollectionSettingsDefaults(collectionSettings)
    local defaults = {
        albumDescription      = "",
        albumPrivate          = false,
        enableCustom          = false,
        reSize                = false,
        reSizeParam           = "Long Edge",
        reSizeNoEnlarge       = true,
        reSizeLongEdge        = 1024,
        reSizeShortEdge       = 1024,
        reSizeW               = 1024,
        reSizeH               = 1024,
        reSizeMP              = 5,
        reSizePC              = 50,
        metaData              = "All",
        metaDataNoPerson      = true,
        metaDataNoLocation    = false,
        mdTitle               = "{{title}}",
        mdDescription         = "{{caption}}",
        KwFullHierarchy       = true,
        KwSynonyms            = true,
        KwFilterInclude       = "",
        KwFilterExclude       = "",
        syncSortOrderOverride = "default",
        vtkPresetOverride     = "", -- "" = use service default video preset
    }
    for key, defaultVal in pairs(defaults) do
        if collectionSettings[key] == nil then
            collectionSettings[key] = defaultVal
        end
    end
    -- #49: remember what the dialog shows when it opens, to tell on save whether the user really
    -- toggled "Album is Private" (PiwigoAPI.decideAlbumStatus). Overwritten at every dialog.
    collectionSettings.albumPrivateShown = collectionSettings.albumPrivate
end

-- ************************************************
-- Shared helpers for updateCollectionSettings / updateCollectionSetSettings (#49)
-- Piwigo cascades an album's status: private goes down to every sub-album, public goes up to
-- every parent album, and an album created or moved under a private album becomes private.
-- ************************************************
-- Reads Piwigo's album visibility back into the collections of this service (see
-- PiwigoAPI.syncAlbumVisibility for `live`). Whatever precedes it on Piwigo is already done, so
-- a failure is logged and never raised. LrTasks.pcall, not pcall: the call yields.
local function syncVisibilityQuietly(publishSettings, publishService, albumId, live)
    local ok, result = LrTasks.pcall(PiwigoAPI.syncAlbumVisibility, publishSettings, publishService, albumId, live)
    if not ok then
        log:info("PublishTask.syncVisibilityQuietly - album " .. tostring(albumId) .. " not read back: " ..
            tostring(result))
    end
end

-- ************************************************
-- Saves the dialog of a collection or set whose album (thisCat, as read from Piwigo) already
-- exists. Name and description are sent as before; the status only when the user toggled it.
local function updateExistingAlbum(publishSettings, info, metaData, thisCat)
    local collectionSettings = info.collectionSettings
    local piwigoPrivate = (thisCat.status == "private")
    -- a toggle is consumed by this save, whatever the decision: the read-back below realigns the
    -- recorded shown value, so a later save does not take it for a fresh toggle
    local toggled = collectionSettings.albumPrivateShown ~= nil and
        (collectionSettings.albumPrivate == true) ~= (collectionSettings.albumPrivateShown == true)
    local decision = PiwigoAPI.decideAlbumStatus(collectionSettings.albumPrivate,
        collectionSettings.albumPrivateShown, thisCat.status)
    log:info("PublishTask.updateExistingAlbum - album " .. tostring(metaData.remoteId) .. ": private wanted=" ..
        tostring(collectionSettings.albumPrivate) .. ", shown=" .. tostring(collectionSettings.albumPrivateShown) ..
        ", Piwigo status=" .. tostring(thisCat.status) .. " -> status decision: " .. decision)

    metaData.status = nil
    if decision == "send" then
        metaData.status = collectionSettings.albumPrivate and "private" or "public"
    elseif decision == "adopt" then
        -- stale local value (a cascade that was never read back): Piwigo is right
        collectionSettings.albumPrivate = piwigoPrivate
        collectionSettings.albumPrivateShown = piwigoPrivate
    end

    local callStatus = PiwigoAPI.pwCategoriesSetinfo(publishSettings, info, metaData)

    local statusRefused = (decision == "send") and not callStatus.status
    if statusRefused and (thisCat.status == "private" or thisCat.status == "public") then
        -- Lightroom must not keep showing a visibility that Piwigo did not take
        collectionSettings.albumPrivate = piwigoPrivate
        collectionSettings.albumPrivateShown = piwigoPrivate
    end
    if decision ~= "none" or toggled then
        syncVisibilityQuietly(publishSettings, info.publishService, metaData.remoteId,
            { collection = info.publishedCollection, settings = collectionSettings })
    end

    local nowText = collectionSettings.albumPrivate and "private" or "public"
    if decision == "adopt" then
        LrDialogs.message(
            "Piwigo Album Visibility",
            "The visibility stored in Lightroom for album " .. tostring(metaData.name) ..
            " was out of date: this album is " .. nowText .. " on Piwigo.\n\n" ..
            "Lightroom has been corrected. The album's visibility was not changed on Piwigo.\n" ..
            "To change it, edit the album again and use the \"Album is Private\" checkbox.",
            "info"
        )
    elseif statusRefused then
        LrDialogs.message(
            "Piwigo Album Visibility",
            "The visibility of album " .. tostring(metaData.name) .. " could not be changed on Piwigo (" ..
            (utils.nilOrEmpty(callStatus.statusMsg) and "unknown error" or callStatus.statusMsg) .. ").\n\n" ..
            "This album is still " .. nowText .. ".",
            "warning"
        )
    end
    return callStatus
end

-- ************************************************
-- After a new album was created on Piwigo for info.publishedCollection: reads the visibility back
-- and returns the sentence to add to the creation message when Piwigo did not create the album
-- as asked (an album created under a private album is private), "" otherwise.
local function readBackNewAlbumVisibility(publishSettings, info, newCatId)
    local collectionSettings = info.collectionSettings
    local askedPrivate = (collectionSettings.albumPrivate == true)
    syncVisibilityQuietly(publishSettings, info.publishService, newCatId,
        { collection = info.publishedCollection, settings = collectionSettings })
    if collectionSettings.albumPrivate == true and not askedPrivate then
        return "\n\nThis album is private on Piwigo: an album created under a private album is always private."
    end
    return ""
end

-- ************************************************
local function buildCommonCollectionUI(f, bind, share, collectionSettings, publishSettings)
    local pwAlbumUI = UIHelpers.createPiwigoAlbumSettingsUI(f, share, bind, collectionSettings, publishSettings)

    local metaDataUI = UIHelpers.createMetaDataUI(f, bind, collectionSettings, publishSettings)

    local kwFilterUI = UIHelpers.createKeywordFilteringUI(f, bind, collectionSettings, publishSettings)

    local sortOrderUI = UIHelpers.createSortOrderUI(f, bind, collectionSettings, publishSettings)

    return pwAlbumUI, metaDataUI, sortOrderUI, kwFilterUI
end
-- ************************************************
-- Video preset override per collection (Video Toolkit)
local function buildVideoPresetUI(f, bind, collectionSettings)
    local vtkPresetItems = {
        { title = LOC "$$$/Piwigo/PublishTask/UseServiceDefault=Use service default",   value = "" },
        { title = LOC "$$$/Piwigo/PublishTask/SmallP=Small (480p)",          value = "small" },
        { title = LOC "$$$/Piwigo/PublishTask/MediumP=Medium (720p)",         value = "medium" },
        { title = LOC "$$$/Piwigo/PublishTask/LargeP=Large (1080p)",         value = "large" },
        { title = LOC "$$$/Piwigo/PublishTask/XlargeP=XLarge (1440p)",        value = "xlarge" },
        { title = LOC "$$$/Piwigo/PublishTask/XxlP=XXL (2160p)",           value = "xxl" },
        { title = LOC "$$$/Piwigo/PublishTask/OriginNoTranscode=Origin (no transcode)", value = "origin" },
    }
    return f:group_box {
        title = LOC "$$$/Piwigo/PublishTask/VideoPresetOverride=Video Preset Override",
        font = "<system/bold>",
        size = 'regular',
        fill_horizontal = 1,
        bind_to_object = assert(collectionSettings),
        f:spacer { height = 2 },
        f:row {
            fill_horizontal = 1,
            f:static_text {
                title = LOC "$$$/Piwigo/PublishTask/VideoPresetColon=Video preset:",
                font = "<system>",
                alignment = 'right',
            },
            f:popup_menu {
                value = bind 'vtkPresetOverride',
                items = vtkPresetItems,
                tooltip = LOC "$$$/Piwigo/PublishTask/OverrideServiceLevelVideo=Override the service-level video preset for this album only. 'Use service default' keeps the global setting.",
            },
        },
        f:spacer { height = 2 },
    }
end

-- ************************************************
function PublishTask.viewForCollectionSettings(f, publishSettings, info)
    log:info("PublishTask.viewForCollectionSettings")

    local thisName = info.name or ""
    if string.sub(thisName, 1, 1) == "[" and string.sub(thisName, -1) == "]" then
        LrDialogs.message(
            LOC "$$$/Piwigo/PublishTask/EditPiwigoAlbum=Edit Piwigo Album",
            LOC "$$$/Piwigo/PublishTask/CannotEditSpecialCollection=Cannot edit special collection" .. " " .. thisName .. " " .. LOC "$$$/Piwigo/PublishTask/CreatedByPiwigoPublisher=created by Piwigo Publisher plugin",
            "info"
        )
        return false
    end

    local bind = LrView.bind
    local share = LrView.share
    local collectionSettings = assert(info.collectionSettings)

    initCollectionSettingsDefaults(collectionSettings)
    local pwAlbumUI, metaDataUI, sortOrderUI, kwFilterUI = buildCommonCollectionUI(f, bind, share, collectionSettings,
        publishSettings)

    local videoPresetUI = buildVideoPresetUI(f, bind, collectionSettings)

    local allowCustomAlbumSettings = publishSettings and publishSettings.PWP_customAlbumSettings == true
    local UI
    if allowCustomAlbumSettings then
        local customSettingsUI = UIHelpers.createExportSettingsGroupBox(f, bind, collectionSettings, publishSettings)
        UI = f:column {
            spacing = f:control_spacing(),
            pwAlbumUI,
            metaDataUI,
            sortOrderUI,
            kwFilterUI,
            customSettingsUI,
            videoPresetUI,
        }
    else
        UI = f:column {
            spacing = f:control_spacing(),
            pwAlbumUI,
            videoPresetUI,
        }
    end
    return UI
end

-- ************************************************
function PublishTask.updateCollectionSettings(publishSettings, info)
    -- this callback is triggered by LrC when a change is made to an existing collection or a new one is created

    -- We use it for the creation of new collections to create a corresponding album on Piwigo
    -- and to update album description on existing albums if set

    local metaData = {}
    local CollectionName = info.name
    local Collection = info.publishedCollection
    local publishService = info.publishService


    if not publishService then
        log:info('updateCollectionSettings - publishSettings:\n' ..
            utils.serialiseForLog(utils.anonymisePropertyTable(publishSettings)))
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/UpdatecollectionsettingsCannotConnectFind=updateCollectionSettings - cannot connect find publishService")
        return nil
    end
    -- serviceState is a global table containing publishService specific statusData
    local serviceState = PWStatusManager.getServiceState(publishService)
    local serviceId = publishService.localIdentifier
    log:info("PublishTask.updateCollectionSettings")
    if PWStatusManager.isPiwigoBusy() then
        -- pwigo processing another request - throw error
        error(LOC "$$$/Piwigo/PublishTask/PiwigoPublisherBusyPlease=Piwigo Publisher is busy. Please try later.")
    end

    local callStatus = {
        status = false,
        statusMsg = ""
    }

    local collectionSettings = assert(info.collectionSettings)
    -- piwigo album settings
    if collectionSettings.albumDescription == nil then
        collectionSettings.albumDescription = ""
    end
    if collectionSettings.albumPrivate == nil then
        collectionSettings.albumPrivate = false
    end

    local remoteId = Collection:getRemoteId()

    metaData.name = CollectionName
    metaData.type = "collection"
    metaData.remoteId = remoteId
    metaData.description = collectionSettings.albumDescription or ""
    -- status of a NEW album; for an existing album updateExistingAlbum decides whether to send one (#49)
    if collectionSettings.albumPrivate then
        metaData.status = "private"
    else
        metaData.status = "public"
    end
    if not (utils.nilOrEmpty(remoteId)) then
        -- collection has a remoteId so get album from piwigo
        local thisCat = PiwigoAPI.pwCategoriesGetThis(publishSettings, remoteId)
        if not thisCat then
            LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/PublishPhotosPiwigoCannot=Publish photos to Piwigo - cannot check category exists on piwigo at" .. " " ..
                publishSettings.host)
            return nil
        end
        return updateExistingAlbum(publishSettings, info, metaData, thisCat)
    end

    -- create new album on Piwigo

    if utils.nilOrEmpty(info.parents) then
        -- creating album at root of publish service
        metaData.parentCat = ""
    else
        metaData.parentCat = info.parents[#info.parents].remoteCollectionId or ""
    end

    callStatus = PiwigoAPI.pwCategoriesAdd(publishSettings, info, metaData, callStatus)
    if callStatus.status then
        -- add remote id and url to collection
        local catalog = LrApplication.activeCatalog()

        -- switch to use PiwigoAPI.createPublishCollection
        catalog:withWriteAccessDo(LOC "$$$/Piwigo/PublishTask/AddPiwigoDetailsCollections=Add Piwigo details to collections", function()
            Collection:setRemoteId(callStatus.newCatId)
            Collection:setRemoteUrl(publishSettings.host .. "/index.php?/category/" .. callStatus.newCatId)
        end, { timeout = 120 })
        local visibilityNote = readBackNewAlbumVisibility(publishSettings, info, callStatus.newCatId)
        LrDialogs.message(
            LOC "$$$/Piwigo/PublishTask/NewPiwigoAlbum=New Piwigo Album",
            LOC "$$$/Piwigo/PublishTask/NewPiwigoAlbum=New Piwigo Album" .. " " .. metaData.name .. " " .. LOC "$$$/Piwigo/PublishTask/CreatedWithPiwigoCat=created with Piwigo Cat Id" .. " " .. callStatus.newCatId ..
            visibilityNote,
            "info"
        )
    end

    return callStatus
end

-- ************************************************
function PublishTask.viewForCollectionSetSettings(f, publishSettings, info)
    local bind = LrView.bind
    local share = LrView.share
    local collectionSettings = assert(info.collectionSettings)


    initCollectionSettingsDefaults(collectionSettings)

    local pwAlbumUI, metaDataUI, sortOrderUI, kwFilterUI = buildCommonCollectionUI(f, bind, share, collectionSettings,
        publishSettings)

    local videoPresetUI = buildVideoPresetUI(f, bind, collectionSettings)

    local allowCustomAlbumSettings = publishSettings and publishSettings.PWP_customAlbumSettings == true
    local UI
    if allowCustomAlbumSettings then
        local customSettingsUI = UIHelpers.createExportSettingsGroupBox(f, bind, collectionSettings, publishSettings)
        UI = f:column {
            spacing = f:control_spacing(),
            pwAlbumUI,
            metaDataUI,
            sortOrderUI,
            kwFilterUI,
            customSettingsUI,
            videoPresetUI,
        }
    else
        UI = f:column {
            spacing = f:control_spacing(),
            pwAlbumUI,
            videoPresetUI,
        }
    end

    return UI
end

-- ************************************************
function PublishTask.updateCollectionSetSettings(publishSettings, info)
    -- this callback is triggered by LrC when a change is made to an existing collectionset and when a new one is created
    -- We use it only for the creation of new collections to create a corresponding album on Piwigo
    -- therefore we need to check if the associated piwigo album already exists and do nothing if so
    log:info("PublishTask.updateCollectionSetSettings")
    local CollectionName = info.name
    local Collection = info.publishedCollection
    local publishService = info.publishService

    if not publishService then
        log:info('updateCollectionSettings - publishSettings:\n' ..
            utils.serialiseForLog(utils.anonymisePropertyTable(publishSettings)))
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/UpdatecollectionsettingsCannotConnectFind=updateCollectionSettings - cannot connect find publishService")
        return nil
    end
    -- serviceState is a global table containing publishService specific statusData
    local serviceState = PWStatusManager.getServiceState(publishService)
    local serviceId = publishService.localIdentifier
    if PWStatusManager.isPiwigoBusy() then
        -- pwigo processing another request - throw error
        error(LOC "$$$/Piwigo/PublishTask/PiwigoPublisherBusyPlease=Piwigo Publisher is busy. Please try later.")
    end
    local callStatus = {
        status = false,
        statusMsg = ""
    }



    local collectionSettings = assert(info.collectionSettings)
    local remoteId = Collection:getRemoteId()
    local name = info.name


    -- piwigo album settings
    if collectionSettings.albumDescription == nil then
        collectionSettings.albumDescription = ""
    end
    if collectionSettings.albumPrivate == nil then
        collectionSettings.albumPrivate = false
    end
    -- check if remoteId is present on this collection
    local metaData = {}
    metaData.name = name
    metaData.remoteId = remoteId

    metaData.description = collectionSettings.albumDescription or ""
    -- status of a NEW album; for an existing album updateExistingAlbum decides whether to send one (#49)
    if collectionSettings.albumPrivate then
        metaData.status = "private"
    else
        metaData.status = "public"
    end


    -- update albumdesc if album exists and set
    metaData.name = CollectionName
    metaData.type = "collectionset"
    metaData.description = collectionSettings.albumDescription
    log:info("PublishTask.updateCollectionSetSettings - info\n" .. utils.serialiseForLog(info))
    log:info("PublishTask.updateCollectionSetSettings - metaData\n" .. utils.serialiseForLog(metaData))
    if not (utils.nilOrEmpty(remoteId)) then
        -- collection has a remoteId so get album from piwigo
        local thisCat = PiwigoAPI.pwCategoriesGetThis(publishSettings, remoteId)
        if not thisCat then
            LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/PublishPhotosPiwigoCannot=Publish photos to Piwigo - cannot check category exists on piwigo at" .. " " ..
                publishSettings.host)
            return nil
        end
        return updateExistingAlbum(publishSettings, info, metaData, thisCat)
    end

    -- create new album on Piwigo

    if utils.nilOrEmpty(info.parents) then
        -- creating album at root of publish service
        metaData.parentCat = ""
    else
        metaData.parentCat = info.parents[#info.parents].remoteCollectionId or ""
    end

    callStatus = PiwigoAPI.pwCategoriesAdd(publishSettings, info, metaData, callStatus)
    if callStatus.status then
        -- add remote id and url to collection
        -- switch to use PiwigoAPI.createPublishCollectionSet
        local catalog = LrApplication.activeCatalog()
        catalog:withWriteAccessDo(LOC "$$$/Piwigo/PublishTask/AddPiwigoDetailsCollections=Add Piwigo details to collections", function()
            Collection:setRemoteId(callStatus.newCatId)
            Collection:setRemoteUrl(publishSettings.host .. "/index.php?/category/" .. callStatus.newCatId)
        end, { timeout = 120 })
        local visibilityNote = readBackNewAlbumVisibility(publishSettings, info, callStatus.newCatId)
        LrDialogs.message(
            LOC "$$$/Piwigo/PublishTask/NewPiwigoAlbum=New Piwigo Album",
            LOC "$$$/Piwigo/PublishTask/NewPiwigoAlbum=New Piwigo Album" .. " " .. metaData.name .. " " .. LOC "$$$/Piwigo/PublishTask/CreatedWithId=created with id" .. " " .. callStatus.newCatId .. visibilityNote,
            "info"
        )
    end

    return callStatus
end

-- ************************************************
function PublishTask.reparentPublishedCollection(publishSettings, info)
    -- ablums being rearranged in publish service
    -- neee to reflect this in piwigo
    log:info("PublishTask.reparentPublishedCollection")

    local publishService = info.publishService
    if not publishService then
        log:info('reparentPublishedCollection - publishSettings:\n' ..
            utils.serialiseForLog(utils.anonymisePropertyTable(publishSettings)))
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/ReparentpublishedcollectionCannotConnectFind=reparentPublishedCollection - cannot connect find publishService")
        return nil
    end
    -- serviceState is a global table containing publishService specific statusData
    local serviceState = PWStatusManager.getServiceState(publishService)
    local serviceId = publishService.localIdentifier
    if PWStatusManager.isPiwigoBusy() then
        -- pwigo processing another request - throw error
        error(LOC "$$$/Piwigo/PublishTask/PiwigoPublisherBusyPlease=Piwigo Publisher is busy. Please try later.")
    end

    -- check for special collection and prevent change if so
    local publishCollection = info.publishedCollection

    -- check for special collections and do not delete Piwigo album if so
    -- can't check remote id against parent remote id as parent will be new parent not current
    -- so just check name format
    -- #21 (upstream #79): Lightroom runs this callback in a task and reverts the move in the
    -- catalog when it throws. So the Piwigo move is done here, synchronously, and every refusal
    -- throws; it used to run in a separate task, and Lightroom kept moves that Piwigo refused.
    local thisName = info.name
    if string.sub(thisName, 1, 1) == "[" and string.sub(thisName, -1) == "]" then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/CannotReParentSpecial=Cannot re-parent a special collection")
    end

    local myCat = info.remoteId
    if utils.nilOrEmpty(myCat) then
        -- no Piwigo album yet: nothing to move on Piwigo
        log:info("PublishTask.reparentPublishedCollection - " .. tostring(thisName) ..
            " has no Piwigo album, nothing to move")
        return
    end

    local allParents = info.parents
    local parentCat
    -- which collection is being moved and to where
    if utils.nilOrEmpty(allParents) then
        parentCat = 0 -- move to root
    else
        parentCat = allParents[#allParents].remoteCollectionId
        if utils.nilOrEmpty(parentCat) then
            LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/CannotMove=Cannot move" .. " " .. tostring(thisName) .. LOC "$$$/Piwigo/PublishTask/Destination=: the destination" .. " " ..
                tostring(allParents[#allParents].name) .. " " .. LOC "$$$/Piwigo/PublishTask/NoPiwigoAlbum=has no Piwigo album.")
        end
    end

    local ok, callStatus = LrTasks.pcall(PiwigoAPI.withTokenRetry, publishSettings, "move album " .. tostring(myCat),
        function()
            return PiwigoAPI.pwCategoriesMove(publishSettings, info, myCat, parentCat, {})
        end)
    if not ok then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/ErrorMovingAlbumColon=Error moving album:" .. " " .. tostring(callStatus))
    end
    if not callStatus.status then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/ErrorMovingAlbumColon=Error moving album:" .. " " ..
            (utils.nilOrEmpty(callStatus.statusMsg) and LOC "$$$/Piwigo/PiwigoAPI/UnknownError2=unknown error" or callStatus.statusMsg))
    end

    -- #49: an album moved under a private album becomes private on Piwigo, with its sub-albums.
    -- Read that back in a separate task: the move is done and must stand, and Lightroom reverts
    -- it in the catalog if this callback throws (it has not moved the collection yet).
    LrTasks.startAsyncTask(function()
        syncVisibilityQuietly(publishSettings, publishService, myCat, nil)
    end)
end

-- ************************************************
function PublishTask.renamePublishedCollection(publishSettings, info)
    log:info("PublishTask.renamePublishedCollection")
    local callStatus = {}
    callStatus.status = false
    -- called for both collections and collectionsets
    local publishService = info.publishService
    if not publishService then
        log:info('renamePublishedCollection - publishSettings:\n' ..
            utils.serialiseForLog(utils.anonymisePropertyTable(publishSettings)))
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/RenamepublishedcollectionCannotConnectFind=renamePublishedCollection - cannot connect find publishService")
        return nil
    end
    -- serviceState is a global table containing publishService specific statusData
    local serviceState = PWStatusManager.getServiceState(publishService)
    local remoteId = info.remoteId
    local newName = info.name
    local collection = info.publishedCollection
    local oldName = collection:getName()
    local summary = (collection:type() == "LrPublishedCollectionSet")
        and collection:getCollectionSetInfoSummary()
        or collection:getCollectionInfoSummary()
    local collectionSettings = summary.collectionSettings or {}
    local metaData = {}
    metaData.name = newName
    metaData.remoteId = remoteId
    metaData.oldName = oldName
    metaData.description = collectionSettings.albumDescription or ""
    if collectionSettings.albumPrivate then
        metaData.status = "private"
    else
        metaData.status = "public"
    end
    -- un renommage ne doit changer que le nom de l'album (issue upstream #84)
    metaData.renameOnly = true
    local serviceId = publishService.localIdentifier
    if string.sub(oldName, 1, 1) == "[" and string.sub(oldName, -1) == "]" then
        callStatus.statusMsg = LOC "$$$/Piwigo/PublishTask/CannotReNameSpecial=Cannot re-name a special collection"
    else
        if utils.nilOrEmpty(remoteId) then
            callStatus.statusMsg = LOC "$$$/Piwigo/PublishTask/NoAlbumFoundPiwigo=no album found on Piwigo"
        else
            if PWStatusManager.isPiwigoBusy() then
                callStatus.statusMsg = LOC "$$$/Piwigo/PublishTask/PiwigoPublisherBusyPlease=Piwigo Publisher is busy. Please try later."
            else
                callStatus = PiwigoAPI.pwCategoriesSetinfo(publishSettings, info, metaData)
            end
        end
    end
    if (callStatus.status) then
        -- if this is Publishedcollection then need to update metadata in photos in this collection
        -- address metadata changes if any
        -- go through all published photos in this collection and update metadata
        -- need to check that remoteUrl is same as metadata field as photo may be in multiple publish collections
        -- check all published photos in this collection
        log:info(
            "PublishTask.renamePublishedCollection - updating photo metadata in renamed collection - collection is a " ..
            collection:type())
        if collection:type() == "LrPublishedCollection" then
            -- only PublishedCollections have photos
            PiwigoAPI.updateMetaDataforCollection(publishSettings, collection, metaData)
        end
        -- if this is a publishedCollectionSet then need to check for special collection rename that and update photos in it
        if collection:type() == "LrPublishedCollectionSet" then
            -- check for special collection within collectionset and rename that, and check meta of photos in that collection
            PiwigoAPI.updateMetaDataforCollectionSet(publishSettings, collection, metaData)
        end
    else
        LrTasks.startAsyncTask(function()
            LrFunctionContext.callWithContext("revertRename", function(context)
                local cat = LrApplication.activeCatalog()
                cat:withWriteAccessDo(LOC "$$$/Piwigo/PublishTask/RevertFailedRename=Revert failed rename", function()
                    collection:setName(oldName)
                end, { timeout = 120 })
            end)
        end)
        LrDialogs.message(
            LOC "$$$/Piwigo/PublishTask/RenameFailed=Rename Failed",
            LOC "$$$/Piwigo/PublishTask/PiwigoRenameFailed=The Piwigo rename failed (" .. callStatus.statusMsg .. LOC "$$$/Piwigo/PublishTask/CollectionNameReverted=).\nThe collection name has been reverted.",
            "warning"
        )
    end
end

-- ************************************************
-- #21: local ids of a published collection or set and of everything inside it
local function addSubtreeIds(collOrSet, ids)
    ids[collOrSet.localIdentifier] = true
    if collOrSet:type() == "LrPublishedCollectionSet" then
        for _, child in ipairs(collOrSet:getChildCollections()) do
            addSubtreeIds(child, ids)
        end
        for _, child in ipairs(collOrSet:getChildCollectionSets()) do
            addSubtreeIds(child, ids)
        end
    end
end

-- ************************************************
-- #21: published collections and sets, in every publish service of this plug-in on the same
-- Piwigo host, whose remote id is a key of albumIds (album ids as strings), except those whose
-- local id is a key of excludeIds. Returns a list of { albumId = "<id>", usedBy = "<service> > <name>" }.
local function findCollectionsUsingAlbums(albumIds, host, excludeIds)
    local found = {}
    local function check(collOrSet, serviceName)
        local remoteId = collOrSet:getRemoteId()
        if remoteId and albumIds[tostring(remoteId)] and not excludeIds[collOrSet.localIdentifier] then
            found[#found + 1] = {
                albumId = tostring(remoteId),
                usedBy = serviceName .. " > " .. collOrSet:getName(),
            }
        end
    end
    local function visit(container, serviceName)
        for _, coll in ipairs(container:getChildCollections()) do
            check(coll, serviceName)
        end
        for _, set in ipairs(container:getChildCollectionSets()) do
            check(set, serviceName)
            visit(set, serviceName)
        end
    end
    local function sameHost(h)
        return string.lower((tostring(h or ""):gsub("/+$", "")))
    end
    local wanted = sameHost(host)
    for _, service in ipairs(PiwigoAPI.getPublishServicesForPlugin(_PLUGIN.id)) do
        if sameHost(service:getPublishSettings().host) == wanted then
            visit(service, service:getName())
        end
    end
    return found
end

-- ************************************************
function PublishTask.deletePublishedCollection(publishSettings, info)
    log:info("PublishTask.deletePublishedCollection")

    local publishService = info.publishService
    local publishCollection = info.publishedCollection
    if not publishService then
        log:info('deletePublishedCollection - publishSettings:\n' ..
            utils.serialiseForLog(utils.anonymisePropertyTable(publishSettings)))
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/DeletepublishedcollectionCannotConnectFind=deletePublishedCollection - cannot connect find publishService")
        return nil
    end
    -- serviceState is a global table containing publishService specific statusData
    local serviceState = PWStatusManager.getServiceState(publishService)
    if PWStatusManager.isPiwigoBusy() then
        -- pwigo processing another request - throw error
        error(LOC "$$$/Piwigo/PublishTask/PiwigoPublisherBusyPlease=Piwigo Publisher is busy. Please try later.")
    end

    -- called for both collections and collectionsets
    local rv
    local callStatus = {}
    callStatus.status = false
    local catToDelete = info.remoteId



    -- check for special collections and do not delete Piwigo album if so
    local thisName = info.name
    local thisRemoteId = info.remoteId
    local parentName = ""
    local parentRemoteId = ""
    local parents = info.parents
    if #parents > 0 then
        parentName = parents[#parents].name
        parentRemoteId = parents[#parents].remoteCollectionId
    end

    if parentRemoteId == thisRemoteId then
        -- this is a special collection with the same remote id as it's parent so do not delete remote album
        -- check photos in collection and remove them from Piwigo
        if publishCollection:type() == "LrPublishedCollection" then
            local photosInCollection = publishCollection:getPublishedPhotos()
            for p, thisPhoto in pairs(photosInCollection) do
                log:info("PublishTask.deletePublishedCollection - delete photo " .. thisPhoto:getRemoteId())
                local pwImageID = thisPhoto:getRemoteId() or ""
                if pwImageID ~= "" then
                    -- delete photo from piwigo
                    local rtnStatus = PiwigoAPI.deletePhoto(publishSettings, thisRemoteId, pwImageID, callStatus)
                end
            end
        end
        --LrDialogs.message("Delete Album","Special Collection - no Piwigo album to delete.", "warning")
        return true
    end

    local metaData = {
        catToDelete = catToDelete,
        publishService = publishService
    }
    if utils.nilOrEmpty(catToDelete) then
        LrDialogs.message(LOC "$$$/Piwigo/PublishTask/DeleteAlbum=Delete Album", LOC "$$$/Piwigo/PublishTask/CollectionNoAssociatedPiwigo=This collection has no associated Piwigo album to delete.", "warning")
        return true
    end

    -- #21 (upstream #80): pwg.categories.delete also deletes every sub-album on Piwigo, and the
    -- photos that are in no other album. Keep the albums when another collection still uses one
    -- of them (two collections linked to one album, a sub-album moved elsewhere in Lightroom,
    -- another service on the same gallery). Lightroom reverts the delete when this throws.
    if not PiwigoAPI.login(publishSettings) then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/CannotConnectPiwigoDelete=Cannot connect to Piwigo to delete album" .. " " .. tostring(catToDelete))
    end
    local gotCats, albumsToDelete, getError = PiwigoAPI.pwCategoriesGet(publishSettings, catToDelete, true)
    if not gotCats then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/CannotReadAlbum=Cannot read album" .. " " .. tostring(catToDelete) .. " " .. LOC "$$$/Piwigo/PublishTask/FromPiwigoColon=from Piwigo:" .. " " ..
            tostring(getError))
    end
    local albumNames = {} -- album id (string) -> name, for this album and its sub-albums
    for _, cat in ipairs(albumsToDelete or {}) do
        albumNames[tostring(cat.id)] = cat.name or ""
    end
    local excludeIds = {}
    addSubtreeIds(publishCollection, excludeIds)
    local usedBy = findCollectionsUsingAlbums(albumNames, publishSettings.host, excludeIds)
    if #usedBy > 0 then
        local lines = {}
        for i, use in ipairs(usedBy) do
            lines[i] = '"' .. albumNames[use.albumId] .. '" (' .. use.albumId .. "): " .. use.usedBy
        end
        local MAX_LISTED = 10
        local listed = {}
        for i = 1, math.min(#lines, MAX_LISTED) do
            listed[i] = lines[i]
        end
        if #lines > MAX_LISTED then
            listed[#listed + 1] = LOC "$$$/Piwigo/PublishTask/And=... and" .. " " .. (#lines - MAX_LISTED) .. " " .. LOC "$$$/Piwigo/PublishTask/More=more"
        end
        local thisAlbum = '"' .. (albumNames[tostring(catToDelete)] or "") .. '" (' .. tostring(catToDelete) .. ")"
        log:info("PublishTask.deletePublishedCollection - keeping Piwigo album " .. thisAlbum ..
            ", albums still used by other collections:\n" .. table.concat(lines, "\n"))
        LrDialogs.message(LOC "$$$/Piwigo/PublishTask/PiwigoAlbumKept=Piwigo album kept",
            LOC "$$$/Piwigo/PublishTask/Collection=The collection" .. " " .. tostring(thisName) .. " " .. LOC "$$$/Piwigo/PublishTask/DeletedLightroomOnlyIts=is deleted in Lightroom only. Its Piwigo album" .. " " ..
            thisAlbum .. " " .. LOC "$$$/Piwigo/PublishTask/AllItsSubAlbumsColon=and all its sub-albums are kept, because other collections still use them:\n" ..
            table.concat(listed, "\n"),
            "warning")
        return true
    end

    local ok, delStatus = LrTasks.pcall(PiwigoAPI.withTokenRetry, publishSettings, "delete album " .. tostring(catToDelete),
        function()
            return PiwigoAPI.pwCategoriesDelete(publishSettings, info, metaData, { status = false })
        end)
    if not ok then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/CannotDeletePiwigoAlbum=Cannot delete Piwigo album" .. " " .. tostring(catToDelete) .. ": " .. tostring(delStatus))
    end
    if not delStatus.status then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PublishTask/CannotDeletePiwigoAlbum=Cannot delete Piwigo album" .. " " .. tostring(catToDelete) .. ": " ..
            (utils.nilOrEmpty(delStatus.statusMsg) and LOC "$$$/Piwigo/PiwigoAPI/UnknownError2=unknown error" or delStatus.statusMsg))
    end
    return true
end

-- ************************************************
function PublishTask.goToPublishedCollection(publishSettings, info)
    log:info("PublishTask.goToPublishedCollection")
    --local remoteId = info.remoteId or ""
end

-- ************************************************
function PublishTask.goToPublishedPhoto(publishSettings, info)
    log:info("PublishTask.goToPublishedPhoto")
    --local remoteId = info.remoteId or ""
end
