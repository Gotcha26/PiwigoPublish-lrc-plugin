--[[

    PiwigoAPI.lua

    lua functions to accss the Piwigo Web API
    see https://github.com/Piwigo/Piwigo/wiki/Piwigo-Web-API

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
local PiwigoAPI = {}

-- *************************************************
-- L O C A L   F U N C T I O N S
-- *************************************************

-- *************************************************
-- #50: a server that displays PHP warnings (display_errors on, deprecations raised by a Piwigo
-- plugin or theme under a newer PHP) prints them before or after the JSON of its ws.php replies.
local SALVAGE_MAX_STARTS = 10 -- candidate starts tried in a noisy body (bounds the work on a pathological one)
local NOISE_LOG_MAX = 300     -- bytes of discarded text written to the log
local NOISE_NOTICE_MAX = 500  -- bytes of discarded text shown in the notice
local REPLY_EXCERPT_MAX = 200 -- bytes of an undecodable reply quoted in an error message

-- *************************************************
-- First `max` bytes of text, never leaving a multi-byte UTF-8 character cut in half.
local function excerpt(text, max)
    if #text <= max then
        return text
    end
    local cut = text:sub(1, max):gsub("[\192-\255][\128-\191]*$", "")
    return cut .. "..."
end

-- *************************************************
-- Decode `text`, which starts with a JSON value, ignoring whatever follows that value.
-- Returns the decoded table and the position in `text` of the trailing text (nil when there is none).
-- Uses its own JSON.lua instance, so the shared `JSON` object keeps rejecting trailing text.
local lenientJson
local function decodeLeadingJson(text)
    if not lenientJson then
        lenientJson = JSON:new()
        lenientJson.onTrailingGarbage = function(self, _, location, parsedValue)
            self.trailingAt = location
            return parsedValue
        end
    end
    lenientJson.trailingAt = nil
    local ok, value = pcall(lenientJson.decode, lenientJson, text)
    if ok and type(value) == "table" then
        return value, lenientJson.trailingAt
    end
    return nil
end

-- *************************************************
-- Decode a ws.php reply even when PHP output surrounds the JSON. Never raises.
-- Returns the decoded table, plus the discarded text when there was some.
-- Returns nil when body is not a string, is empty, or holds nothing decodable.
function PiwigoAPI.decodeJsonTolerant(body)
    if type(body) ~= "string" or body == "" then
        return nil
    end
    -- usual case: a clean reply
    local ok, decoded = pcall(JSON.decode, JSON, body)
    if ok and type(decoded) == "table" then
        return decoded
    end
    -- look for the reply inside the PHP output. ws.php?format=json always answers with an object
    -- holding "stat": that key is required here, so that neither a JSON-looking fragment of a
    -- warning nor an inner object of a reply cut short is taken for the reply.
    local searchFrom = 1
    for _ = 1, SALVAGE_MAX_STARTS do
        local startAt = body:find('{"', searchFrom, true)
        if not startAt then
            break
        end
        local candidate, trailingAt = decodeLeadingJson(body:sub(startAt))
        if candidate and candidate.stat ~= nil then
            local noise = body:sub(1, startAt - 1)
            if trailingAt then
                local after = body:sub(startAt + trailingAt - 1)
                noise = (noise ~= "" and (noise .. "\n") or "") .. after
            end
            log:warn("PiwigoAPI.decodeJsonTolerant - ignored " .. #noise ..
                " bytes of non-JSON output around the reply: " .. excerpt(utils.redactString(noise), NOISE_LOG_MAX))
            return candidate, noise
        end
        searchFrom = startAt + 1
    end
    return nil
end

-- *************************************************
-- Text for the user/log about a reply that decodeJsonTolerant could not decode.
-- The beginning of what the server printed is quoted after SERVER_OUTPUT_MARK: that part is not
-- Piwigo speaking, PiwigoAPI.isSessionRejected leaves it out (it searches lowercased text: keep
-- the mark in lower case).
local SERVER_OUTPUT_MARK = " - server output: "
local function describeUndecodableReply(body)
    if type(body) ~= "string" or body:match("^%s*$") then
        return "Empty reply from the server"
    end
    local text = excerpt(utils.redactString(utils.stripHtml(body:sub(1, 2000))), REPLY_EXCERPT_MAX)
    local what = "The server reply is not JSON"
    if body:match("^%s*<") then
        what = "The server returned HTML/PHP output instead of JSON " ..
            "(check that the display of PHP errors is turned off on the host)"
    end
    return what .. (text ~= "" and (SERVER_OUTPUT_MARK .. text) or "")
end

-- *************************************************
-- Describe an HTTP failure for the user/log. When LrHttp got no HTTP response at all
-- (DNS, refused connection, SSL, timeout) httpHeaders has no `status`, only `error`.
-- Returns a short explicit message, or nil when the call actually got an HTTP status.
local function describeNetworkError(httpHeaders)
    if httpHeaders and tonumber(httpHeaders.status) then
        return nil
    end
    local err = httpHeaders and httpHeaders.error or {}
    return LOC "$$$/Piwigo/PiwigoAPI/ServerUnreachable=Server unreachable" .. " - " .. tostring(err.errorCode or err.nativeCode or LOC "$$$/Piwigo/PiwigoAPI/NoResponse=no response") ..
        (err.name and (", " .. tostring(err.name)) or "")
end

-- *************************************************
-- Failure text of a call whose reply is not a Piwigo "ok": Piwigo's own message when the reply
-- was decoded (`decoded` is the result of decodeJsonTolerant), else what is known about the
-- transport or about the undecodable body.
local function replyFailureMessage(decoded, httpResponse, httpHeaders)
    if decoded and decoded.message then
        return decoded.message
    end
    local netErr = describeNetworkError(httpHeaders)
    if netErr then
        return netErr
    end
    if decoded then
        return "" -- a Piwigo reply without a message: nothing more is known
    end
    local status = tonumber(httpHeaders.status)
    local text = describeUndecodableReply(httpResponse)
    if status < 200 or status > 299 then
        text = "HTTP error " .. tostring(status) .. " - " .. text
    end
    return text
end

-- *************************************************
-- #50: tell the user, once per server, that it prints PHP output around its API replies.
-- `noiseText` is the text discarded by decodeJsonTolerant (nil when the reply was clean).
-- The state lives in prefs.serverNoiseShown, a table keyed by host: a host is marked when the
-- notice is shown and unmarked as soon as a reply is clean again, so a later regression is reported.
-- Returns true when the notice is shown.
function PiwigoAPI.notifyServerNoise(host, noiseText)
    if utils.nilOrEmpty(host) then
        return false
    end
    local key = string.lower(tostring(host))
    -- readable part of the noise: no UTF-8 BOM, no HTML tags. Nothing left counts as no noise.
    local text = ""
    if type(noiseText) == "string" then
        text = utils.stripHtml((noiseText:sub(1, 4000):gsub("\239\187\191", ""))) or ""
    end
    -- the live plug-in prefs, read at each call as PWConnectionManager and PWStatusManager do (#16):
    -- callbacks can run in separate Lua environments, the global captured at start-up is not shared
    local prefs = import 'LrPrefs'.prefsForPlugin()
    local shown = prefs.serverNoiseShown
    local alreadyShown = type(shown) == "table" and shown[key] ~= nil
    if (text ~= "") == alreadyShown then
        return false -- nothing new: still noisy and already told, or still clean
    end

    -- LrPrefs only persists the assignment of a top-level key: copy, change the copy, assign it back
    local updated = {}
    if type(shown) == "table" then
        for k, v in pairs(shown) do
            updated[k] = v
        end
    end
    if text == "" then
        updated[key] = nil
        prefs.serverNoiseShown = updated
        log:info("PiwigoAPI.notifyServerNoise - " .. key .. " no longer prints PHP output into its replies")
        return false
    end
    updated[key] = true
    prefs.serverNoiseShown = updated -- marked before the dialog: whatever happens next, no second notice
    log:warn("PiwigoAPI.notifyServerNoise - " .. key .. " prints PHP output into its replies, user notified")

    local info = "Server: " .. tostring(host) .. "\n\n" ..
        "Connecting and publishing still work: the plugin ignores this extra text.\n\n" ..
        "The problem is on the server side (a Piwigo plugin, a theme, or the PHP version in use) and is " ..
        "worth fixing there, for instance by updating the faulty extension or by turning off the display " ..
        "of PHP errors.\n\n" ..
        "Beginning of the text received:\n" .. excerpt(utils.redactString(text), NOISE_NOTICE_MAX) .. "\n\n" ..
        "This notice will not be shown again for this server, unless the warnings stop and come back."
    -- in its own task: the connection being checked (and the login lock held meanwhile, #16) must
    -- not wait for the user to close the dialog
    LrTasks.startAsyncTask(function()
        LrDialogs.message("The Piwigo server prints warnings into its API replies", info, "info")
    end)
    return true
end

-- *************************************************
-- #50: run the notice above on a reply of pwg.session.getStatus (`getResponse` comes from httpGet).
-- Protected: an informative notice must never break a connection.
local function reportServerNoise(host, getResponse)
    if type(getResponse.response) ~= "table" then
        return -- nothing decoded: nothing is known about what the server prints
    end
    local ok, err = pcall(PiwigoAPI.notifyServerNoise, host, getResponse.noise)
    if not ok then
        log:warn("PiwigoAPI.notifyServerNoise - failed: " .. tostring(err))
    end
end

-- *************************************************
local function httpGet(url, params, headers)
    -- generic function to call LrHttp.Get
    local getResponse = {}
    local getUrl = utils.buildGet(url, params)

    -- log:info("PWAPI.httpGet - calling " .. utils.redactString(getUrl))
    -- log:info("PWAPI.httpGet - headers are " .. utils.serialiseForLog(headers))

    local body, hdrs = LrHttp.get(getUrl, headers)

    -- log:info("PWAPI.httpGet - httpHeaders\n" .. utils.serialiseForLog(hdrs))
    -- log:info("PWAPI.httpGet - httpResponse\n" .. utils.serialiseForLog(body))

    -- Missing or empty HTTP body
    if not body then
        log:info("PWAPI.httpGet - calling " .. utils.redactString(getUrl))
        log:info("PWAPI.httpGet - headers are " .. utils.serialiseForLog(headers))
        log:info("PWAPI.httpGet - httpHeaders\n" .. utils.serialiseForLog(hdrs))
        log:info("PWAPI.httpGet - httpResponse\n" .. utils.serialiseForLog(body))
        getResponse.status = "error"
        getResponse.errorMessage = describeNetworkError(hdrs) or LOC "$$$/Piwigo/PiwigoAPI/NoResponseBodyReceived=No response body received"
        getResponse.response = nil
        return getResponse
    end

    -- HTTP status check
    local statusCode = hdrs and hdrs.status or nil
    if not statusCode or statusCode < 200 or statusCode > 299 then
        log:info("PWAPI.httpGet - calling " .. utils.redactString(getUrl))
        log:info("PWAPI.httpGet - headers are " .. utils.serialiseForLog(headers))
        log:info("PWAPI.httpGet - httpHeaders\n" .. utils.serialiseForLog(hdrs))
        log:info("PWAPI.httpGet - httpResponse\n" .. utils.serialiseForLog(body))
        getResponse.status = "error"
        getResponse.errorMessage = string.format(LOC "$$$/Piwigo/PiwigoAPI/HttpErrorS=HTTP error %s", tostring(statusCode))
        -- Piwigo mirrors its API error code in the HTTP status: keep its message when the body is JSON
        local errBody = PiwigoAPI.decodeJsonTolerant(body)
        if errBody and errBody.message then
            getResponse.errorMessage = getResponse.errorMessage .. " - " .. tostring(errBody.message)
        end
        getResponse.response = nil
        return getResponse
    end

    -- Decode the JSON, ignoring PHP output printed around it (#50)
    local decoded, noise = PiwigoAPI.decodeJsonTolerant(body)
    if not decoded then
        log:info("PWAPI.httpGet - calling " .. utils.redactString(getUrl))
        log:info("PWAPI.httpGet - headers are " .. utils.serialiseForLog(headers))
        log:info("PWAPI.httpGet - httpHeaders\n" .. utils.serialiseForLog(hdrs))
        log:info("PWAPI.httpGet - httpResponse\n" .. utils.serialiseForLog(body))
        getResponse.status = "error"
        getResponse.errorMessage = describeUndecodableReply(body)
        getResponse.response = nil
        return getResponse
    end
    -- text discarded around the JSON, nil when the reply was clean (see PiwigoAPI.notifyServerNoise)
    getResponse.noise = noise

    -- Piwigo API uses its own status
    if decoded.stat == "fail" or decoded.status == "fail" then
        log:info("PWAPI.httpGet - calling " .. utils.redactString(getUrl))
        log:info("PWAPI.httpGet - headers are " .. utils.serialiseForLog(headers))
        log:info("PWAPI.httpGet - httpHeaders\n" .. utils.serialiseForLog(hdrs))
        log:info("PWAPI.httpGet - httpResponse\n" .. utils.serialiseForLog(body))
        getResponse.status = "error"
        getResponse.errorMessage = tostring(decoded.err) .. " - " .. tostring(decoded.message)
        getResponse.response = decoded
        return getResponse
    end

    -- Return success
    getResponse.status = "ok"
    getResponse.errorMessage = nil
    getResponse.response = decoded
    return getResponse
end

-- *************************************************
local function httpPost(propertyTable, params, headers)
    -- generic function to call LrHttp.Post
    -- LrHttp.post( url, postBody, headers, method, timeout, totalSize )

    -- convert table of name, value pairs to a urlencoded string
    local body = utils.buildBodyFromParams(params)

    log:info("PiwigoAPI.pwConnect - connecting to " .. propertyTable.pwurl)
    log:info("PiwigoAPI.pwConnect - body:\n" .. utils.serialiseForLog(body))

    local httpResponse, httpHeaders = LrHttp.post(propertyTable.pwurl, body, headers)

    log:info("PiwigoAPI.pwConnect - response headers:\n" .. utils.serialiseForLog(httpHeaders))
    log:info("PiwigoAPI.pwConnect - response body:\n" .. utils.redactString(tostring(httpResponse)))

    if (httpHeaders.status == 201) or (httpHeaders.status == 200) then
        -- successful connection to Piwigo
        -- Now check login result
        local rtnBody = PiwigoAPI.decodeJsonTolerant(httpResponse)
        if rtnBody and rtnBody.stat == "ok" then
            -- login ok - store session cookies
            local cookies = {}
            local SessionCookie = ""
            local allCookies = {}
            local fixedHeaders = utils.mergeSplitCookies(httpHeaders)
            for _, h in ipairs(fixedHeaders or {}) do
                if h.field:lower() == "set-cookie" then
                    table.insert(allCookies, h.value)
                    local nameValue = h.value:match("^([^;]+)")
                    if nameValue and string.sub(nameValue, 1, 3) == "pwg" then
                        table.insert(cookies, nameValue)
                        if nameValue:match("^pwg_id=") then
                            SessionCookie = nameValue
                        end
                    end
                end
            end
            propertyTable.SessionCookie = SessionCookie
            propertyTable.cookies = cookies
            propertyTable.cookieHeader = table.concat(propertyTable.cookies, "; ")
            propertyTable.Connected = true
        else
            LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotLogPiwigo=Cannot log in to Piwigo" .. " -", (rtnBody and (tostring(rtnBody.err) .. ", " .. tostring(rtnBody.message)) or describeUndecodableReply(httpResponse)))
            return false
        end
    else
        if httpHeaders.error then
            statusDes = httpHeaders.error.name
            status = httpHeaders.error.errorCode
        else
            statusDes = httpHeaders.statusDes
            status = httpHeaders.status
        end
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotLogPiwigo=Cannot log in to Piwigo" .. " -", status .. ", " .. statusDes)
        return false
    end
end

-- *************************************************
local function getVersion(propertyTable)
    -- call pwg.getVersion to get the Piwigo version
    local versionInfo = {}
    local params = { {
        name = "method",
        value = "pwg.getVersion"
    } }

    -- build headers to include cookies from pwConnect call
    local headers = {}

    if propertyTable.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end

    local getResponse = httpGet(propertyTable.pwurl, params, headers)

    if getResponse.errorMessage or (not getResponse.response) then
        versionInfo.version = nil
        versionInfo.errormessage = getResponse.errorMessage
        return versionInfo
    end

    if getResponse.status == "ok" then
        versionInfo.version = getResponse.response.result
        versionInfo.errormessage = nil
        return versionInfo
    else
        versionInfo.version = nil
        versionInfo.errormessage = LOC "$$$/Piwigo/PiwigoAPI/ApiErrorColon=API Error:" .. " " .. (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error")
        return versionInfo
    end
end

-- *************************************************
local function pwGetSessionStatus(propertyTable)
    -- successful connection, now get user role and token via pwg.session.getStatus
    log:info("pwGetSessionStatus")
    local Params = { {
        name = "method",
        value = "pwg.session.getStatus"
    } }
    -- build headers to include cookies from pwConnect call
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end
    local getResponse = httpGet(propertyTable.pwurl, Params, headers)
    -- #50: this reply tells whether the server prints PHP output around its JSON
    reportServerNoise(propertyTable.host, getResponse)
    if getResponse.errorMessage or (not getResponse.response) then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotGetUserStatus=Cannot get user status from Piwigo" .. " - " .. (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"))
        return false
    end
    if getResponse.status == "ok" then
        if getResponse.response.result.status and (getResponse.response.result.status == "webmaster") then
            propertyTable.userStatus = getResponse.response.result.status
            propertyTable.token = getResponse.response.result.pwg_token
            propertyTable.pwVersion = getResponse.response.result.version or "unknown"
            propertyTable.Connected = true
            propertyTable.ConCheck = false
            -- keep it short: host and user are already shown above, a long line truncates the version (#42)
            propertyTable.ConStatus = LOC("$$$/Piwigo/PiwigoAPI/ConnectedPiwigoGalleryV=Connected to your Piwigo gallery v^1", propertyTable.pwVersion)
            return true
        else
            propertyTable.Connected = false
            propertyTable.ConCheck = true
            LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/LogPiwigoSuccessfulBut=Log in to Piwigo successful but user does not have Webmaster status")
            return false
        end
    else
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotLogPiwigo=Cannot log in to Piwigo" .. " -", (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"))
        return false
    end
end

-- *************************************************
local function buildCatHierarchy(allCats)
    -- convert flat list of categories to hierarchical table with children tables
    -- log:info("buildCatHierarchy - allCats\n" .. utils.serialiseForLog(allCats))
    -- 1. Create all nodes (no hierarchy yet)
    local nodes = {}
    local roots = {}
    for _, cat in ipairs(allCats) do
        if cat then
            local id = tonumber(cat.id)
            if id then
                nodes[id] = {
                    id = id,
                    name = cat.name,
                    comment = cat.comment,
                    status = cat.status,
                    children = {}
                }
            end
        end
    end
    -- 2. Attach nodes to parents
    for _, cat in ipairs(allCats) do
        if cat then
            -- uppercats is a comma-separated list like "16,28" or "24,27"
            local path = utils.stringtoTable(cat.uppercats, ",")
            local id = tonumber(cat.id)
            if id then
                local node = nodes[id]

                if #path == 1 then
                    -- Top-level category
                    roots[#roots + 1] = node
                else
                    -- Parent is the second-to-last element
                    local parent_id = tonumber(path[#path - 1])
                    local parent = nodes[parent_id]
                    if parent then
                        parent.children[#parent.children + 1] = node
                    end
                end
            end
        end
    end
    -- log:info("buildCatHierarchy - hierarchy\n" .. utils.serialiseForLog(roots))
    return roots
end

-- *************************************************
local function findCat(allCats, findID)
    -- return cat from allCats based on cat id
    local foundCat = {}
    for jj, thisCat in pairs(allCats) do
        if thisCat.id == findID then
            foundCat = thisCat
            break
        end
    end

    return foundCat
end

-- *************************************************
local function buildCategoryPath(cat, allCats)
    -- Given a leaf category `cat` and the full list `allCats`,
    -- return a table representing the ordered path of category objects
    -- from root → leaf, each entry being { id, name, nb_categories }

    local path = {}

    -- cat.uppercats might look like "1,3,5"
    local upper = cat.uppercats
    if not upper or upper == "" then
        return { {
            id = cat.id,
            name = cat.name,
            nb_categories = cat.nb_categories
        } }
    end

    -- Split by comma
    for idStr in string.gmatch(upper, "([^,]+)") do
        local idNum = tonumber(idStr)
        -- Find the matching category in allCats
        for _, c in ipairs(allCats) do
            if tonumber(c.id) == idNum then
                table.insert(path, {
                    id = c.id,
                    name = c.name,
                    nb_categories = c.nb_categories
                })
                break
            end
        end
    end

    return path
end

-- *************************************************
local function normalisePiwigoAlbums(piwigoTree)
    -- build normalised view of Piwigo album tree
    local indexByPath = {}
    local indexById = {}
    -- *************************************************
    local function visit(node, parentPath, parentId)
        if not node.name or not node.id then
            return
        end

        -- Album paths must be composed ONLY from normalized keys.
        -- Raw names are for display only.
        local key = utils.makePathKey(node.name)
        local name = node.name
        local path = parentPath and (parentPath .. "/" .. key) or key

        local entry = {
            id = node.id,
            name = name,
            key = key,
            path = path,
            parentId = parentId,
            children = {}
        }

        indexByPath[path] = entry
        indexById[node.id] = entry

        if node.children then
            for _, child in ipairs(node.children) do
                visit(child, path, node.id)
                table.insert(entry.children, path .. "/" .. child.name)
            end
        end
    end
    -- *************************************************
    for _, root in ipairs(piwigoTree) do
        visit(root, nil, nil)
    end

    return indexByPath, indexById
end

-- *************************************************
local function normalisePublishService(publishService)
    local indexByPath = {}
    local indexById = {}
    local visit
    local visitSet
    local visitCollection
    -- log:info("normalisePublishService - processing\n" .. utils.serialiseForLog(publishService))
    -- *************************************************
    visit = function(container, parentPath, parentId)
        local children = container:getChildCollectionSets()
        local collections = container:getChildCollections()

        -- Visit child collection sets first
        for _, set in ipairs(children) do
            visitSet(set, parentPath, parentId)
        end

        -- Then collections
        for _, col in ipairs(collections) do
            visitCollection(col, parentPath, parentId)
        end
    end
    -- *************************************************
    -- Forward declarations
    visitSet = function(set, parentPath, parentId)
        local name = set:getName()
        local key = utils.makePathKey(name)
        local path = parentPath and (parentPath .. "/" .. key) or key

        local entry = {
            id = set.localIdentifier,
            name = name,
            key = key,
            path = path,
            parentId = parentId,
            kind = "set",
            remoteId = set:getRemoteId(),
            children = {}
        }

        indexByPath[path] = entry
        indexById[entry.id] = entry

        -- recurse into this set
        visit(set, path, entry.id)
    end
    -- *************************************************
    visitCollection = function(col, parentPath, parentId)
        local name = col:getName()
        local key = utils.makePathKey(name)
        local path = parentPath and (parentPath .. "/" .. key) or key

        local entry = {
            id = col.localIdentifier,
            name = name,
            key = key,
            path = path,
            parentId = parentId,
            kind = "collection",
            remoteId = col:getRemoteId(),
            children = {} -- always empty
        }

        indexByPath[path] = entry
        indexById[entry.id] = entry

        -- attach to parent
        if parentPath then
            table.insert(indexByPath[parentPath].children, path)
        end
    end

    visit(publishService, nil, nil)
    return indexByPath, indexById
end

-- *************************************************

local function validatePublishAgainstPiwigo(lrIndexByPath, piwigoIndexByPath)
    local issues = {
        missingRemote = {},     -- local collection missing on Piwigo
        remoteIdMismatch = {},  -- remoteId != Piwigo ID
        orphanPiwigo = {},      -- Piwigo albums missing locally
        specialCollections = {} -- Special collections
    }

    -- 1. Check Lightroom collections against Piwigo
    for path, lrEntry in pairs(lrIndexByPath) do
        if lrEntry.kind == "collection" or lrEntry.kind == "set" then
            -- check for special collections that won't / shouldn't exist on Piwigo as a separate album

            if (string.sub(lrEntry.key, 1, 1) == "[" and string.sub(lrEntry.key, -1) == "]") or
                (lrEntry.key:match("^※")) then
                -- special collection from pwigo published or piwigo export plugins
                -- check remote id is that of parent piwgo album
                table.insert(issues.specialCollections, {
                    key = lrEntry.key,
                    path = path,
                    id = lrEntry.id
                })
            else
                local piwigoEntry = piwigoIndexByPath[path]
                if not piwigoEntry then
                    table.insert(issues.missingRemote, {
                        path = path,
                        kind = lrEntry.kind,
                        id = lrEntry.id
                    })
                else
                    -- compare remoteId
                    local remoteId = lrEntry.remoteId
                    local piwigoId = piwigoEntry.id
                    if tostring(remoteId) ~= tostring(piwigoId) then
                        table.insert(issues.remoteIdMismatch, {
                            path = path,
                            kind = lrEntry.kind,
                            localId = lrEntry.id,
                            remoteId = remoteId,
                            piwigoId = piwigoId
                        })
                    end
                end
            end
        end
    end

    -- 2. Optional: detect Piwigo albums missing locally
    for path, piwigoEntry in pairs(piwigoIndexByPath) do
        local lrEntry = lrIndexByPath[path]
        if (piwigoEntry.kind == nil or piwigoEntry.kind == "collection" or piwigoEntry.kind == "set") and not lrEntry then
            table.insert(issues.orphanPiwigo, {
                path = path,
                kind = "collection",
                piwigoId = piwigoEntry.id
            })
        end
    end

    return issues
end
-- *************************************************
local function vps_fixRemoteIdMismatchesAndUpdateDets(catalog, propertyTable, publishService, lrIndexByPath,
                                                      lrIndexById, pwIndexByPath, issues)
    -- fix mismtach between collection/set remote id and Piwigo album id  identified in issues.remoteIdMismatch
    local fixRemote = 0
    for _, mismatch in ipairs(issues.remoteIdMismatch) do
        local lrEntry = lrIndexById[mismatch.localId]
        if lrEntry then
            local oldId = lrEntry.remoteId
            lrEntry.remoteId = mismatch.piwigoId
            local colOrSet = catalog:getPublishedCollectionByLocalIdentifier(mismatch.localId)
            -- Determine parent set for setCollectionDets
            local parentSet = nil

            if lrEntry.parentId then
                parentSet = catalog:getPublishedCollectionByLocalIdentifier(lrEntry.parentId)
            end

            -- Call PiwigoAPI to update collection details in the catalog
            PiwigoAPI.setCollectionDets(colOrSet, catalog, propertyTable, lrEntry.name, lrEntry.remoteId, parentSet)

            -- Logging
            if not oldId or oldId == "" then
                log:info(string.format("Set missing remoteId and updated collection details for %s: %s -> %s",
                    lrEntry.path, lrEntry.kind, tostring(lrEntry.remoteId)))
            else
                log:info(string.format("Updated remoteId and collection details for %s: %s (old: %s, new: %s)",
                    lrEntry.path, lrEntry.kind, tostring(oldId), tostring(lrEntry.remoteId)))
            end
            fixRemote = fixRemote + 1
        else
            log:warn(string.format("Cannot find Lightroom entry for localId %s (path: %s)", tostring(mismatch.localId),
                mismatch.path))
        end
    end
    return fixRemote
end

-- *************************************************
local function vps_createMissingPiwigoAlbumsFromIssues(context, catalog, propertyTable, publishService, lrIndexByPath,
                                                       lrIndexById, pwIndexByPath, issues)
    -- create Piwigo albums identified in issues.missingRemote
    -- context: the caller's LrFunctionContext, which owns the progress scope (removed if an error is raised)

    local missing = issues.missingRemote
    -- Sort paths top-down so parents are created before children
    table.sort(missing, function(a, b)
        return #a.path < #b.path
    end)
    -- log:info("createMissingPiwigoAlbumsFromIssues - missing\n",utils.serialiseForLog(missing))
    -- log:info("createMissingPiwigoAlbumsFromIssues - lrIndexByPath\n",utils.serialiseForLog(lrIndexByPath))
    -- log:info("createMissingPiwigoAlbumsFromIssues - lrIndexById\n",utils.serialiseForLog(lrIndexById))

    -- add progressScope
    local progressScope = LrProgressScope {
        title = LOC "$$$/Piwigo/PiwigoAPI/CreatingMissingPiwigoAlbums=Creating missing Piwigo albums",
        caption = LOC "$$$/Piwigo/PiwigoAPI/Processing=Processing" .. "...",
        functionContext = context
    }
    if not progressScope then
        log:warn("Failed to create progress scope")
    end
    local numMissing = #missing
    local numCreated = 0
    local numFailed = 0
    for i, miss in ipairs(missing) do
        progressScope:setPortionComplete(i, numMissing)
        local lrEntry = lrIndexByPath[miss.path]
        local colLocalIdentifier = miss.id
        -- Determine parent remote ID
        local parentRemoteId = nil
        local parentSet = nil
        local parentLocalIdentifier = nil
        if lrEntry.parentId then
            local parentEntry = lrIndexById[lrEntry.parentId]
            if parentEntry then
                parentRemoteId = parentEntry.remoteId
                parentLocalIdentifier = parentEntry.id
                parentSet = catalog:getPublishedCollectionByLocalIdentifier(parentLocalIdentifier)
            end
        end

        -- get publishedCollection

        local ColOrSet = catalog:getPublishedCollectionByLocalIdentifier(colLocalIdentifier)

        -- log:info("createMissingPiwigoAlbumsFromIssues - ColOrSet is " .. ColOrSet:getName() ..", a " .. ColOrSet:type())
        -- Create album in Piwigo
        local metaData = {}
        local callStatus = {}
        local albumName = lrEntry.name
        metaData.name = albumName
        metaData.parentCat = parentRemoteId
        local albumId
        local albumUrl

        -- log:info("createMissingPiwigoAlbumsFromIssues - creating pwAlbum " .. albumName .. " under " .. (parentRemoteId or ""))
        callStatus = PiwigoAPI.pwCategoriesAdd(propertyTable, ColOrSet, metaData, callStatus)

        if callStatus.status then
            -- reset album id to newly created one
            albumId = callStatus.newCatId
            albumUrl = callStatus.albumURL
            PiwigoAPI.setCollectionDets(ColOrSet, catalog, propertyTable, albumName, albumId, parentSet)
            numCreated = numCreated + 1
        else
            log:info("createMissingPiwigoAlbumsFromIssues - unable to create pwAlbum " .. albumName .. " under " ..
                (parentRemoteId or ""))
            numFailed = numFailed + 1
        end

        -- Update Lightroom entry
        lrEntry.remoteId = albumId

        -- Update Piwigo index
        pwIndexByPath[miss.path] = {
            id = albumId,
            name = lrEntry.name,
            key = lrEntry.key,
            path = miss.path,
            parentId = lrEntry.parentId,
            kind = lrEntry.kind,
            children = {}
        }
        -- Attach to parent in Piwigo index
        if parentRemoteId and lrEntry.parentId then
            local lrIndexByIdEntry = lrIndexById[lrEntry.parentId]
            local parentPath = lrIndexByIdEntry.path
            table.insert(pwIndexByPath[parentPath].children, miss.path)
        end
        log:info(string.format("Created missing Piwigo %s: %s (ID %s)", lrEntry.kind, miss.path, tostring(albumId)))
    end
    progressScope:done()
    return numCreated, numFailed
end

-- *************************************************
local function vps_fixSpecialCollections(catalog, propertyTable, publishService, lrIndexByPath, lrIndexById,
                                         pwIndexByPath, issues)
    -- fix mismtach between collection/set remote id and Piwigo album id  identified in issues.remoteIdMismatch
    local fixSpecial = 0

    for _, specialCollection in ipairs(issues.specialCollections) do
        local scIdentifier = specialCollection.id

        local scColOrSet = catalog:getPublishedCollectionByLocalIdentifier(scIdentifier)

        if scColOrSet then
            -- if this is a special collection created by this plugin, check remote is correct
            -- if an alloyphoto imported special collection, rename and check remote id is correct
            -- get parent
            local scName = scColOrSet:getName()
            local scRemoteId = scColOrSet:getRemoteId()
            local parentColSet = scColOrSet:getParent()

            if parentColSet then
                local parentName = parentColSet:getName()
                local parentRemoteId = parentColSet:getRemoteId()
                local checkName = PiwigoAPI.buildSpecialCollectionName(parentName)
                if (checkName ~= scName) or (scRemoteId ~= parentRemoteId) then
                    PiwigoAPI.setCollectionDets(scColOrSet, catalog, propertyTable, checkName, parentRemoteId,
                        parentColSet)
                    fixSpecial = fixSpecial + 1
                end
            end
        end
    end
    return fixSpecial
end

-- *************************************************
local function createCollectionsFromCatHierarchy(catNode, parentNode, propertyTable, statusData, progressScope, depth)
    -- Traverses the category hierarchy recursively, creating collections or collections sets as needed
    -- catNode is an category table item returned by pwg.categories.getList
    -- parenNode is the category table item of which this node is a child (blank for top level category)
    -- statusData tracks new and existing collections and sets
    -- depth is used internally to track nesting level.

    -- log:info("createCollectionsFromCatHierarchy - processing " .. catNode.id, catNode.name)


    statusData.numAlbumsProcessed = statusData.numAlbumsProcessed + 1
    progressScope:setCaption(LOC "$$$/Piwigo/PiwigoAPI/Processed=Processed" .. " " .. statusData.numAlbumsProcessed .. " of " .. statusData.numAlbums)
    progressScope:setPortionComplete(statusData.numAlbumsProcessed, statusData.numAlbums)
    if progressScope:isCanceled() then
        return statusData
    end

    depth = depth or 0
    if depth > statusData.maxDepth then
        statusData.maxDepth = depth
    end
    -- process catNode
    local rtnColl
    if type(catNode) == 'table' and catNode.id then
        -- catNode is valid and processible
        -- create collection or collectionSet
        local isLeafNode = false
        if utils.nilOrEmpty(catNode.children) then
            -- this category doesn't contain children so it is a leaf node
            isLeafNode = true
        end
        statusData, rtnColl = PiwigoAPI.createCollection(propertyTable, catNode, parentNode, isLeafNode, statusData)
    end
    -- now recursively process children of catNode
    if catNode.children and type(catNode.children) == 'table' then
        for _, child in ipairs(catNode.children) do
            createCollectionsFromCatHierarchy(child, catNode, propertyTable, statusData, progressScope, depth + 1)
        end
    end
end

-- *************************************************
local function readAlbumSettings(coll, isSet)
    -- LrPublishedCollection and LrPublishedCollectionSet expose settings via
    -- different accessors -- normalise that here.
    if isSet then
        return coll:getCollectionSetInfoSummary().collectionSettings or {}
    else
        return coll:getCollectionInfoSummary().collectionSettings or {}
    end
end

-- *************************************************
local function buildAlbumSettings(existingSettings, collDescription, collStatus, propertyTable)
    -- merge the Piwigo album's description/status into a collection(-set)
    -- settings table, respecting the "sync descriptions" preference.
    local settings = existingSettings or {}
    settings.albumDescription = propertyTable.syncAlbumDescriptions and collDescription or ""
    settings.albumPrivate = (collStatus == "private")
    return settings
end

-- *************************************************
local function applyAlbumSettings(catalog, coll, isSet, settings, remoteId, remoteUrl, collName)
    -- Write settings back to Lightroom. remoteId/remoteUrl/collName are only
    -- passed for newly-created collections -- pass nil for all three when
    -- just refreshing settings on an already-published collection.
    catalog:withWriteAccessDo(LOC "$$$/Piwigo/PiwigoAPI/UpdatePiwigoDetailsCollection=Update Piwigo details on collection" .. (isSet and " " .. LOC "$$$/Piwigo/PiwigoAPI/Set=set" or ""), function()
        if remoteId then
            coll:setRemoteId(remoteId)
            coll:setRemoteUrl(remoteUrl)
            coll:setName(collName)
        end
        if isSet then
            coll:setCollectionSetSettings(settings)
        else
            coll:setCollectionSettings(settings)
        end
    end, { timeout = 120 })
end


-- *************************************************
-- G L O B A L   F U N C T I O N S
-- *************************************************

-- *************************************************
function PiwigoAPI.createCollection(propertyTable, node, parentNode, isLeafNode, statusData)
    -- Create a PublishedCollection or PublishedCollectionSet for a Piwigo
    -- album (node), or update/upgrade an existing one. isLeafNode tells us
    -- whether this album currently has child albums (false) or not (true).
    local catalog = LrApplication.activeCatalog()
    local stat = statusData

    log:info("createCollection for node " .. node.id .. ", " .. node.name)

    local rv = PiwigoAPI.getPublishService(propertyTable)
    if not rv then
        stat.errors = stat.errors + 1
        LrErrors.throwUserError(LOC "$$$/Piwigo/PiwigoAPI/ErrorCreatecollectionCannotFind=Error in createCollection: Cannot find Piwigo publish service for host/user.")
    end
    local publishService = propertyTable._service
    if not publishService then
        stat.errors = stat.errors + 1
        LrErrors.throwUserError(LOC "$$$/Piwigo/PiwigoAPI/ErrorCreatecollectionPiwigoPublish=Error in createCollection: Piwigo publish service is nil.")
    end

    -- resolve parent collection/set
    local parentColl
    if parentNode == "" then
        parentColl = publishService
    else
        parentColl = utils.recursivePubCollectionSearchByRemoteID(publishService, parentNode.id)
    end
    if not parentColl then
        stat.errors = stat.errors + 1
        LrErrors.throwUserError(LOC "$$$/Piwigo/PiwigoAPI/ErrorCreatecollectionNoParent=Error in createCollection: No parent collection for" .. " " .. node.name)
    end

    local remoteId = node.id
    local collName = node.name
    local collDescription = node.comment or ""
    local collStatus = node.status or "public"
    local remoteUrl = propertyTable.host .. "/index.php?/category/" .. remoteId

    local existingColl = utils.recursivePubCollectionSearchByRemoteID(publishService, remoteId)
    local rtnColl

    if not existingColl then
        -- Brand new node -- parent must be able to hold children.
        if parentColl and parentColl:type() ~= "LrPublishedCollectionSet" and parentColl:type() ~= "LrPublishService" then
            stat.errors = stat.errors + 1
            LrErrors.throwUserError(LOC "$$$/Piwigo/PiwigoAPI/ErrorCreatecollectionParentCollection=Error in createCollection: Parent collection for" .. " " ..
                collName .. " is " .. parentColl:type() .. " " .. LOC "$$$/Piwigo/PiwigoAPI/TCreateChildCollection=- can't create child collection")
        end

        local isSet = not isLeafNode
        local kind = isSet and "PublishedCollectionSet" or "PublishedCollection"

        log:info("createCollection - creating " .. kind .. " " .. collName .. " under parent " .. (parentColl and parentColl:getName() or ""))

        local newColl
        catalog:withWriteAccessDo(LOC "$$$/Piwigo/PublishDialogSections/Create=Create" .. " " .. kind, function()
            if isSet then
                newColl = publishService:createPublishedCollectionSet(collName, parentColl, true)
            else
                newColl = publishService:createPublishedCollection(collName, parentColl, true)
            end
        end, { timeout = 120 })

        if not newColl then
            stat.errors = stat.errors + 1
            LrErrors.throwUserError(LOC "$$$/Piwigo/PiwigoAPI/ErrorCreatecollectionFailedCreate=Error in createCollection: Failed to create" .. " " .. kind ..
                " " .. collName .. " " .. LOC "$$$/Piwigo/PiwigoAPI/UnderParent=under parent" .. " " .. (parentColl and parentColl:getName() or ""))
        end

        local settings = buildAlbumSettings(readAlbumSettings(newColl, isSet), collDescription, collStatus, propertyTable)
        applyAlbumSettings(catalog, newColl, isSet, settings, remoteId, remoteUrl, collName)

        if isSet then
            stat.collectionSets = stat.collectionSets + 1
        else
            stat.collections = stat.collections + 1
        end
        rtnColl = newColl
    else
        -- Node already published. May need upgrading Collection -> CollectionSet
        -- if it has gained child albums since it was last created.
        local isSet = existingColl:type() == "LrPublishedCollectionSet"
        if existingColl:type() == "LrPublishedCollection" and not isLeafNode then
            log:info("createCollection - converting existing PublishedCollection " ..
                existingColl:getName() .. " to PublishedCollectionSet")
            local newCollSet = utils.convertCollectionToSet(catalog, publishService, existingColl, true)
            if not newCollSet then
                stat.errors = stat.errors + 1
                error(LOC "$$$/Piwigo/PiwigoAPI/FailedConvertCollectionCollection=Failed to convert collection to collection set")
            end
            existingColl = newCollSet
            isSet = true
        end
        local albumSettings = readAlbumSettings(existingColl, isSet)
        local newsettings = buildAlbumSettings(albumSettings, collDescription, collStatus, propertyTable)
        applyAlbumSettings(catalog, existingColl, isSet, newsettings, nil, nil, nil)

        rtnColl = existingColl
        stat.existing = stat.existing + 1
    end

    return stat, rtnColl
end

-- *************************************************
function PiwigoAPI.buildNormalisedCollectionTables(publishService)
    -- builds tables of normalised collections for selected service

    local indexByPath, indexById = normalisePublishService(publishService)
    return indexByPath, indexById
end

-- *************************************************
function PiwigoAPI.fixSpecialCollectionNames(catalog, publishService, propertyTable)
    -- fix extra space in specialCollectionNames
    -- get all collectionsets
    local collSets = {}
    collSets = utils.recursePubCollectionSets(publishService, collSets)

    -- Now look for specialCollections for each collset
    for cs, collSet in pairs(collSets) do
        local childColls = collSet:getChildren()
        if childColls then
            local parentName = collSet:getName()
            for cc, childCol in pairs(childColls) do
                local ccName = childCol:getName()
                local remoteId = childCol:getRemoteId()
                if string.sub(ccName, 1, 11) == "[ Photos in" and string.sub(ccName, -2) == " ]" then
                    -- special collection - fix name by removing space prior to ]

                    local newName = PiwigoAPI.buildSpecialCollectionName(parentName)
                    log:info("PiwigoAPI.fixSpecialCollectionNames - " .. ccName .. " fixed to " .. newName)
                    catalog:withWriteAccessDo(LOC "$$$/Piwigo/PiwigoAPI/SetCollectionName=Set Collection Name", function()
                        childCol:setName(newName)
                    end, { timeout = 120 })
                end
            end
        end
    end
end

-- *************************************************
function PiwigoAPI.buildSpecialCollectionName(name)
    -- consistently build special collection name
    local scName = "[Photos in " .. name .. " ]"
    return scName
end

-- *************************************************
function PiwigoAPI.setCollectionDets(thisCollorSet, catalog, propertyTable, name, remoteId, parentSet)
    -- (catalog, propertyTable, thisCollorSet, parentSet, metaData)
    -- local name = metaData.name
    -- local remoteId = metaData.remoteId
    -- local albumDescription = metaData.albumDescription
    -- local albumPrivate = metaData.albumPrivate
    -- local isSpecialCollection = metaData.isSpecialCollection

    catalog:withWriteAccessDo(LOC "$$$/Piwigo/PiwigoAPI/AddPiwigoDetailsCollection=Add Piwigo details to collection", function()
        thisCollorSet:setRemoteId(remoteId)
        thisCollorSet:setRemoteUrl(propertyTable.host .. "/index.php?/category/" .. remoteId)
        thisCollorSet:setName(name)
        thisCollorSet:setParent(parentSet)
        --[[
        if thisCollorSet:type() == "LrPublishedCollection" then
            -- existing collection
            log:info("setCollectionDets - updating existing PublishedCollection " .. thisCollorSet:getName())
            local collectionSettings = thisCollorSet:getCollectionInfoSummary().collectionSettings or {}
            collectionSettings.albumDescription = albumDescription
            collectionSettings.albumPrivate = albumPrivate == "private"
            collectionSettings.isSpecialCollection = isSpecialCollection
            thisCollorSet:setCollectionSettings(collectionSettings)
        elseif thisCollorSet:type() == "LrPublishedCollectionSet" then
            -- existing collection set
            log:info("setCollectionDets - updating existing PublishedCollectionSet " .. thisCollorSet:getName())
            local collectionSettings = thisCollorSet:getCollectionSetInfoSummary().collectionSettings or {}
            collectionSettings.albumDescription = albumDescription
            collectionSettings.albumPrivate = albumPrivate == "private"
            thisCollorSet:setCollectionSetSettings(collectionSettings)
        end
]]
    end, { timeout = 120 })

    return true
end

-- *************************************************
function PiwigoAPI.createPublishCollectionSet(catalog, publishService, propertyTable, name, remoteId, parentSet)
    -- create new publish collection set or return existing
    log:info("createPublishCollectionSet - " .. name .. ", " .. remoteId)
    local newColl
    catalog:withWriteAccessDo(LOC "$$$/Piwigo/PiwigoAPI/CreatePublishedcollectionset=Create PublishedCollectionSet" .. " ", function()
        newColl = publishService:createPublishedCollectionSet(name, parentSet, true)
    end, { timeout = 120 })
    -- add remoteids and urls to collection
    -- local metaData = {}
    -- metaData.name = name
    -- metaData.remoteId = remoteId
    -- PiwigoAPI.setCollectionDets(catalog, propertyTable, newCollSet, parentSet, metaData)
    PiwigoAPI.setCollectionDets(newColl, catalog, propertyTable, name, remoteId, parentSet)

    return newColl
end

-- *************************************************
function PiwigoAPI.createPublishCollection(catalog, publishService, propertyTable, name, remoteId, parentSet)
    -- create new publish collection or return existing

    local newColl
    catalog:withWriteAccessDo(LOC "$$$/Piwigo/PiwigoAPI/CreatePublishedcollection=Create PublishedCollection" .. " ", function()
        newColl = publishService:createPublishedCollection(name, parentSet, true)
    end, { timeout = 120 })

    -- add remoteids and urls to collection
    PiwigoAPI.setCollectionDets(newColl, catalog, propertyTable, name, remoteId, parentSet)

    return newColl
end

-- *************************************************
function PiwigoAPI.validatePiwigoStructure(propertyTable)
    -- function to check remote Piwigo structure is consistent with local collection / set structure
    -- does each collection / set have a corresponding Piwigo album
    -- are collection / set remooteIds correct

    -- will create Piwigo albums if missing
    -- will add remoteIds to local collection / sets if missing
    -- will not create any new collection / sets

    local allCats
    local catalog = LrApplication.activeCatalog()
    local rv, publishService = PiwigoAPI.getPublishService(propertyTable)
    --if not PiwigoAPI.getPublishService(propertyTable) then
    if not rv then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PiwigoAPI/ErrorValidatepiwigostructureCannotFind=Error in validatePiwigoStructure: Cannot find Piwigo publish service for host/user.")
        return false
    end
    publishService = propertyTable._service
    if not publishService then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PiwigoAPI/ErrorValidatepiwigostructurePiwigoPublish=Error in validatePiwigoStructure: Piwigo publish service is nil.")
        return false
    end

    -- get all categories from Piwigo

    rv, allCats = PiwigoAPI.pwCategoriesGet(propertyTable, "")
    if not rv then
        utils.handleError('PiwigoAPI:validatePiwigoStructure - cannot get categories from piwigo',
            LOC "$$$/Piwigo/PiwigoAPI/ErrorCannotGetCategories=Error: Cannot get categories from Piwigo server.")
        return
    end

    local catHierarchy = {}

    if allCats then
        catHierarchy = buildCatHierarchy(allCats)
    end

    -- build normalised views of Piwigo Albums and local collection / sets
    local pwIndexByPath, pwIndexById = normalisePiwigoAlbums(catHierarchy)


    local lrIndexByPath, lrIndexById
    catalog:withReadAccessDo(function()
        lrIndexByPath, lrIndexById = normalisePublishService(publishService)
    end)

    -- compare tables of album paths and ceate table of issues e.g.
    local issues = validatePublishAgainstPiwigo(lrIndexByPath, pwIndexByPath)

    -- now process any issues
    local numCreated, numFailed
    LrFunctionContext.callWithContext("createMissingPiwigoAlbums", function(context)
        numCreated, numFailed = vps_createMissingPiwigoAlbumsFromIssues(context, catalog, propertyTable,
            publishService, lrIndexByPath, lrIndexById, pwIndexByPath, issues)
    end)
    local numFixed = vps_fixRemoteIdMismatchesAndUpdateDets(catalog, propertyTable, publishService, lrIndexByPath,
        lrIndexById, pwIndexByPath, issues)
    local numSpecial = vps_fixSpecialCollections(catalog, propertyTable, publishService, lrIndexByPath, lrIndexById,
        pwIndexByPath, issues)
    LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CheckPiwigoStructure=Check Piwigo Structure", string.format(
        LOC "$$$/Piwigo/PiwigoAPI/AlbumsCreatedPiwigoS=Albums created on Piwigo: %s, Piwigo links updated: %s, Albums unable to create: %s (check log file for details)",
        numCreated, numFixed, numFailed))
end

-- *************************************************
function PiwigoAPI.ConnectionChange(propertyTable)
    log:info('PublishDialogSections.ConnectionChange')
    propertyTable.ConStatus = LOC "$$$/Piwigo/PiwigoAPI/NotConnected=Not Connected"
    propertyTable.ServerPluginStatus = LOC "$$$/Piwigo/PiwigoAPI/ServerPluginUnknown=Server plugin: unknown"
    propertyTable.ServerPluginAvailable = false
    propertyTable.piwigoPublishServerPluginAvailable = nil
    propertyTable.Connected = false
    propertyTable.ConCheck = true
    propertyTable.SessionCookie = ""
    propertyTable.cookies = nil
    propertyTable.cookieHeader = nil
    propertyTable.userStatus = ""
    propertyTable.token = ""
    propertyTable.piwigoPublishServerPluginAvailable = nil

    if (propertyTable.savedHost ~= propertyTable.host) or (propertyTable.savedUsername ~= propertyTable.userName) then
        propertyTable.unsavedConnectionChanges = true
    end
end

-- *************************************************
function PiwigoAPI.storeMetaData(catalog, lrPhoto, pluginData)
    -- set metadata for photo
    catalog:withWriteAccessDo(LOC "$$$/Piwigo/PiwigoAPI/Updating=Updating" .. " " .. lrPhoto:getFormattedMetadata("fileName"), function()
        lrPhoto:setPropertyForPlugin(_PLUGIN, "pwHostURL", pluginData.pwHostURL)
        lrPhoto:setPropertyForPlugin(_PLUGIN, "pwAlbumName", pluginData.albumName)
        lrPhoto:setPropertyForPlugin(_PLUGIN, "pwAlbumURL", pluginData.albumUrl)
        lrPhoto:setPropertyForPlugin(_PLUGIN, "pwImageURL", pluginData.imageUrl)
        lrPhoto:setPropertyForPlugin(_PLUGIN, "pwUploadDate", pluginData.pwUploadDate)
        lrPhoto:setPropertyForPlugin(_PLUGIN, "pwUploadTime", pluginData.pwUploadTime)
        lrPhoto:setPropertyForPlugin(_PLUGIN, "pwCommentSync", pluginData.pwCommentSync)
        if pluginData.pwVideoPreset then
            lrPhoto:setPropertyForPlugin(_PLUGIN, "pwVideoPreset", pluginData.pwVideoPreset)
        end
    end, { timeout = 120 })
end

-- *************************************************
function PiwigoAPI.updateMetaDataforCollection(propertyTable, pubCollection, metaData)
    -- function to update metadata on all photos in a published collection
    log:info("PiwigoAPI.updateMetaDataforCollection - collection " .. pubCollection:getName())
    local catalog = LrApplication.activeCatalog()
    local pubphotos = pubCollection:getPublishedPhotos()
    local catId = pubCollection:getRemoteId()
    local albumName = metaData.name or ""

    for _, pubPhoto in ipairs(pubphotos) do
        local lrPhoto = pubPhoto:getPhoto()
        local photoRemoteId = pubPhoto:getRemoteId() or ""
        local mdRemoteUrl = lrPhoto:getPropertyForPlugin(_PLUGIN, "pwImageURL") or ""
        local checkUrl = string.format("%s/picture.php?/%s/category/%s", propertyTable.host, photoRemoteId,
            tostring(catId))

        if mdRemoteUrl == checkUrl then
            -- photo metadata is from this collection - update metadata fields
            -- update metadata fields in lrPhoto
            catalog:withWriteAccessDo(LOC "$$$/Piwigo/PiwigoAPI/Updating=Updating" .. " " .. lrPhoto:getFormattedMetadata("fileName"), function()
                lrPhoto:setPropertyForPlugin(_PLUGIN, "pwAlbumName", albumName)
            end, { timeout = 120 })
        end
    end
end

-- *************************************************
function PiwigoAPI.updateMetaDataforCollectionSet(propertyTable, pubCollectionSet, metaData)
    -- function to update metadata on all photos in a published collection
    log:info("PiwigoAPI.updateMetaDataforCollectionSet - collection " .. pubCollectionSet:getName())
    local catalog = LrApplication.activeCatalog()
    local collSetName = pubCollectionSet:getName()
    local remoteId = pubCollectionSet:getRemoteId()
    local scCollSetName = PiwigoAPI.buildSpecialCollectionName(metaData.name or "")
    -- look for special collection in children of this set
    if pubCollectionSet:getChildCollections() == nil then
        -- no child collections so nothing to do
        return
    end

    for _, childColl in ipairs(pubCollectionSet:getChildCollections()) do
        local thisName = childColl:getName()
        if string.sub(thisName, 1, 1) == "[" and string.sub(thisName, -1) == "]" then
            -- found special collection - update metadata for photos in this collection
            log:info("PiwigoAPI.updateMetaDataforCollectionSet - renaming special collection " .. thisName .. " to " ..
                scCollSetName)
            PiwigoAPI.setCollectionDets(childColl, catalog, propertyTable, scCollSetName, remoteId, pubCollectionSet)
            PiwigoAPI.updateMetaDataforCollection(propertyTable, childColl, metaData)
        end
    end
end

-- *************************************************
function PiwigoAPI.getPublishServicesForPlugin(pluginID)
    -- Helper to get all publish service connections for this plugin
    local catalog = LrApplication.activeCatalog()
    local services = catalog:getPublishServices() or {}
    local myServices = {}

    for _, s in ipairs(services) do
        if s:getPluginId() == pluginID then
            table.insert(myServices, s)
        end
    end

    return myServices
end

-- *************************************************
function PiwigoAPI.getPublishService(propertyTable)
    -- get reference to publish service matching name, host and userName in propertyTable
    local catalog = LrApplication.activeCatalog()
    local services = catalog:getPublishServices()
    local thisService = nil
    local foundService = false
    local thisHost = propertyTable.host
    local thisUser = propertyTable.userName
    local thisName = propertyTable.LR_publish_connectionName

    for _, s in ipairs(services) do
        local pluginSettings = s:getPublishSettings()
        local pluginID = s:getPluginId()
        local pluginName = s:getName()
        local pluginHost = pluginSettings.host or ""
        local pluginUser = pluginSettings.userName or ""
        if (pluginName == thisName) and (pluginHost == thisHost) and (pluginUser == thisUser) then
            thisService = s
            foundService = true
            break
        end
    end
    propertyTable._service = thisService -- store a reference for button callbacks
    return foundService, thisService
end

-- *************************************************
function PiwigoAPI.findPhotoInService(thisPublihsedCollection, publishService, lrPhoto)
    -- return all occurrences of lrPhoto in publisher

    local foundPhoto = false
    local photoDetails = {}
    local targetPhotoId = lrPhoto.localIdentifier
    local targetCollectionId = thisPublihsedCollection.localIdentifier


    -- Internal helper to recurse through collections and sets
    local function searchInContainer(container)
        local children = {}
        -- Get children
        if container.getChildCollections then
            children = container:getChildCollections()
        end
        for _, child in ipairs(children) do
            if child:type() == "LrPublishedCollection" then
                -- Search within this specific collection
                local pubPhotos = child:getPublishedPhotos()
                for _, pubPhoto in ipairs(pubPhotos) do
                    -- Compare the LrPhoto objects
                    local childLrPhoto = pubPhoto:getPhoto()
                    if childLrPhoto.localIdentifier == targetPhotoId then
                        foundPhoto = true
                        table.insert(photoDetails, {
                            publishedCollection = child,
                            publishedPhoto = pubPhoto
                        })
                    end
                end
            elseif child:type() == "LrPublishedCollectionSet" then
                -- Recurse into the set
                searchInContainer(child)
            end
        end
    end

    -- Start the search from the top level of the service
    searchInContainer(publishService)

    return foundPhoto, photoDetails
end

-- *************************************************
function PiwigoAPI.sanityCheckAndFixURL(url)
    if utils.nilOrEmpty(url) then
        utils.handleError('sanityCheckAndFixURL: URL is empty', LOC "$$$/Piwigo/PiwigoAPI/ErrorPiwigoServerUrl=Error: Piwigo server URL is empty.")
        return false
    end
    -- local sanitizedURL = string.match(url, "^https?://[%w%.%-]+[:%d]*")
    local sanitizedURL = url:gsub("/$", "")
    if sanitizedURL then
        if string.len(sanitizedURL) == string.len(url) then
            log:info('sanityCheckAndFixURL: URL is completely sane.')
            url = sanitizedURL
        else
            log:info('sanityCheckAndFixURL: Fixed URL: removed trailing paths.')
            url = sanitizedURL
        end
    elseif not string.match(url, "^https?://") then
        utils.handleError('sanityCheckAndFixURL: URL is missing protocol (http:// or https://).')
    else
        utils.handleError('sanityCheckAndFixURL: Unknown error in URL')
    end

    return url
end

-- *************************************************
function PiwigoAPI.login(propertyTable)
    if utils.nilOrEmpty(propertyTable.host) or utils.nilOrEmpty(propertyTable.userName) or
        utils.nilOrEmpty(propertyTable.userPW) then
        log:info('PiwigoAPI:login - missing host, username or password',
            "Error: Piwigo server URL, username or password is empty.")
        return false
    end
    -- set default connectionname if blank
    if not (propertyTable.LR_publish_connectionName) or propertyTable.LR_publish_connectionName == "" then
        propertyTable.LR_publish_connectionName = propertyTable.userName .. "@" .. propertyTable.host
    end

    -- #16: reuse the session shared by all tasks; a real pwg.session.login (pwConnect) only happens
    -- when none is usable, and never two at the same time
    return PWConnectionManager.ensureConnection(propertyTable)
end

-- *************************************************
-- #16: silent liveness check of a session (pwg.session.getStatus, no new login, no dialog).
-- true when Piwigo still sees that cookie as a webmaster session.
function PiwigoAPI.pwSessionCheck(propertyTable, cookieHeader)
    local pwurl = propertyTable.host .. "/ws.php?format=json"
    local getResponse = httpGet(pwurl, { { name = "method", value = "pwg.session.getStatus" } },
        { ["Cookie"] = cookieHeader })
    -- #50: same notice as at login (shown from its own task: this check still never blocks on a dialog)
    reportServerNoise(propertyTable.host, getResponse)
    if getResponse.errorMessage or getResponse.status ~= "ok" or type(getResponse.response) ~= "table" then
        return false
    end
    local result = getResponse.response.result
    return type(result) == "table" and result.status == "webmaster"
end

-- *************************************************
function PiwigoAPI.pwConnect(propertyTable)
    -- set up connection to piwigo database
    log:info("PiwigoAPI.pwConnect")
    local status, statusDes
    propertyTable.pwurl = propertyTable.host .. "/ws.php?format=json"
    propertyTable.Connected = false
    propertyTable.ConCheck = true
    propertyTable.ConStatus = LOC "$$$/Piwigo/PiwigoAPI/NotConnected=Not Connected"
    propertyTable.userStatus = ""

    -- Try to login using pwg.session.login
    local urlParams = { {
        name = "method",
        value = "pwg.session.login"
    }, {
        name = "username",
        value = propertyTable.userName
    }, {
        name = "password",
        value = propertyTable.userPW
    }, {
        name = "format",
        value = "json"
    } }
    local body = utils.buildPostBodyFromParams(urlParams)

    local headers = { {
        field = "Content-Type",
        value = "application/x-www-form-urlencoded"
    }, {
        field = "Accept-Encoding",
        value = "identity"
    } }

    local httpResponse, httpHeaders = LrHttp.post(propertyTable.pwurl, body, headers)
    -- en cas d'échec réseau (DNS, connexion refusée, SSL, timeout), httpHeaders existe mais sans `status`
    local httpStatus = httpHeaders and tonumber(httpHeaders.status)
    local httpOK = httpStatus and (httpStatus >= 200 and httpStatus < 300)
    if httpOK then
        -- successful connection to Piwigo
        -- Now check login result
        -- Decode JSON safely, ignoring PHP output printed around it (#50)
        local rtnBody = PiwigoAPI.decodeJsonTolerant(httpResponse)
        if not rtnBody then
            log:info("PiwigoAPI.pwConnect - connecting to " .. propertyTable.pwurl)
            log:info("PiwigoAPI.pwConnect - body:\n" .. utils.serialiseForLog(body))
            log:info("PiwigoAPI.pwConnect - response headers:\n" .. utils.serialiseForLog(httpHeaders))
            log:info("PiwigoAPI.pwConnect - response body:\n" .. utils.redactString(tostring(httpResponse)))
            LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotLogPiwigo=Cannot log in to Piwigo", describeUndecodableReply(httpResponse))
            return false
        end
        if rtnBody and rtnBody.stat == "ok" then
            -- login ok - store session cookies
            local cookies = {}
            local SessionCookie = ""
            local allCookies = {}
            local fixedHeaders = utils.mergeSplitCookies(httpHeaders)
            for _, h in ipairs(fixedHeaders or {}) do
                if h.field:lower() == "set-cookie" then
                    table.insert(allCookies, h.value)
                    local nameValue = h.value:match("^([^;]+)")
                    if nameValue and string.sub(nameValue, 1, 3) == "pwg" then
                        table.insert(cookies, nameValue)
                        if nameValue:match("^pwg_id=") then
                            SessionCookie = nameValue
                        end
                    end
                end
            end
            propertyTable.SessionCookie = SessionCookie
            propertyTable.cookies = cookies
            propertyTable.cookieHeader = table.concat(propertyTable.cookies, "; ")
            propertyTable.Connected = true
        else
            log:info("PiwigoAPI.pwConnect - connecting to " .. propertyTable.pwurl)
            log:info("PiwigoAPI.pwConnect - body:\n" .. utils.serialiseForLog(body))
            LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotLogPiwigo=Cannot log in to Piwigo", tostring(rtnBody.err or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error") ..
                (rtnBody.message and (", " .. rtnBody.message) or ""))
            return false
        end
    else
        log:info("PiwigoAPI.pwConnect - connecting to " .. propertyTable.pwurl)
        log:info("PiwigoAPI.pwConnect - body:\n" .. utils.serialiseForLog(body))
        log:info("PiwigoAPI.pwConnect - response headers:\n" .. utils.serialiseForLog(httpHeaders))
        log:info("PiwigoAPI.pwConnect - response body:\n" .. utils.redactString(tostring(httpResponse)))
        local statusCode, statusDesc
        status = httpHeaders and httpHeaders.status
        if not httpStatus then
            -- aucune réponse HTTP : le serveur n'a pas pu être joint
            local errCode = httpHeaders and httpHeaders.error and httpHeaders.error.errorCode
            local errName = httpHeaders and httpHeaders.error and httpHeaders.error.name
            local msg = LOC("$$$/Piwigo/PiwigoAPI/CannotReachPiwigoServer=Cannot reach the Piwigo server:\n^1\n\nCheck the address (typo? https/http? server online?) and your network connection.",
                tostring(propertyTable.host))
            if errCode or errName then
                msg = msg .. LOC("$$$/Piwigo/PiwigoAPI/DetailsColon=\n\nDetails: ^1", tostring(errCode or "?") ..
                    (errName and (", " .. tostring(errName)) or ""))
            end
            propertyTable.ConStatus = LOC "$$$/Piwigo/PiwigoAPI/ServerUnreachableCheckHost=Server unreachable - check the Piwigo Host address"
            LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotLogPiwigo=Cannot log in to Piwigo", msg)
            return false
        end
        statusCode = status
        statusDesc = (httpHeaders.statusDes or httpHeaders.statusDesc) or ""

        propertyTable.ConStatus = LOC("$$$/Piwigo/PiwigoAPI/HttpErrorStatus=HTTP error ^1", tostring(statusCode))
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotLogPiwigo=Cannot log in to Piwigo",
            tostring(statusCode) .. (statusDesc ~= "" and (", " .. statusDesc) or ""))
        return false
    end

    -- successful connection, now get user role and token via pwg.session.getStatus
    local rv = pwGetSessionStatus(propertyTable)

    if not rv then
        return false
    end

    -- #16: share the session with every other task right away (before the calls below, which may
    -- themselves go through PWConnectionManager.ensureConnection)
    PWConnectionManager.storeSession(propertyTable)

    -- now check if piwigo publish plugin is available
    rv = PiwigoAPI.hasPiwigoPublishServerPlugin(propertyTable, true)
    if not rv then
        log:info("PiwigoAPI.pwConnect - Piwigo publish plugin not available")
        -- piwigo server side plugin not available - warn user but continue as they can still use publish service just without some features
        -- LrDialogs.message("Piwigo publish plugin not available","Some features of this plugin require the Piwigo publish plugin to be installed and activated on your Piwigo server. You can still use the publish service without the plugin but some features will not be available. Please check the plugin documentation for more details.")
    end
    propertyTable.ServerPluginAvailable = rv
    propertyTable.ServerPluginStatus = PiwigoAPI.serverPluginStatusText(
        utils.getEffectivePropertyTable(propertyTable), rv)

    -- get list of all tagIDs
    rv, propertyTable.tagTable = PiwigoAPI.getTagList(propertyTable)
    if not rv then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwconnectCannotGet=PiwigoAPI.pwConnect - cannot get taglist from Piwigo")
        return false
    end
    utils.buildTagIndex(propertyTable)
    return rv
end

-- *************************************************
function PiwigoAPI.checkAdmin(propertyTable)
    local rv
    local callStatus = {}
    callStatus.status = false
    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiCheckadminCannotConnect=PiwigoAPI.checkAdmin - cannot connect to piwigo"
        return callStatus
    end

    -- check role is admin level
    if propertyTable.userStatus == "webmaster" then
        callStatus.status = true
    end
    return callStatus
end

-- *************************************************
function PiwigoAPI.getInfos(propertyTable)
    -- return output from pwg.getInfos
    log:info("PiwigoAPI.getInfos")
    local rtnStatus = {}
    rtnStatus.status = false
    -- successful connection, now get user role and token via pwg.session.getStatus
    local Params = { {
        name = "method",
        value = "pwg.getInfos"
    } }
    -- build headers to include cookies from pwConnect call
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end
    local getResponse = httpGet(propertyTable.pwurl, Params, headers)
    if getResponse.errorMessage or (not getResponse.response) then
        log:info("PiwigoAPI.getInfos - Params\n" .. utils.serialiseForLog(Params))
        log:info("PiwigoAPI.getInfos - headers\n" .. utils.serialiseForLog(headers))
        log:info("PiwigoAPI.getInfos - getResponse\n" .. utils.serialiseForLog(getResponse))
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiGetinfosCannotGet=PiwigoAPI.getInfos - Cannot get host information from Piwigo" .. " - " ..
            (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"))
        return false
    end

    if getResponse.status == "ok" then
        rtnStatus.status = true
        local apiResult = getResponse.response.result
        -- pwg.getInfos returns a PwgNamedArray: {infos: [{name, value}, ...]}
        -- Try both structures
        if type(apiResult) == "table" then
            if apiResult.infos then
                rtnStatus.result = apiResult.infos
            elseif #apiResult > 0 then
                rtnStatus.result = apiResult
            else
                rtnStatus.result = apiResult
            end
        end
    else
        log:info("PiwigoAPI.getInfos - Params\n" .. utils.serialiseForLog(Params))
        log:info("PiwigoAPI.getInfos - headers\n" .. utils.serialiseForLog(headers))
        log:info("PiwigoAPI.getInfos - getResponse\n" .. utils.serialiseForLog(getResponse))
        rtnStatus.message = LOC "$$$/Piwigo/PiwigoAPI/CannotGetHostInformation=Cannot get host information from Piwigo" .. " - " ..
            ((getResponse.status .. " - " .. (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error")) or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error")
    end


    return rtnStatus
end

-- *************************************************
function PiwigoAPI.getCommentInfos(propertyTable)
    -- return output from pwg.userComments.getList
    -- primarily used to check if comments are enabled on this Piwigo host
    log:info("PiwigoAPI.getCommentInfos")
    local rtnStatus = {}
    rtnStatus.status = false
    rtnStatus.commentsEnabled = false
    -- successful connection, now get user role and token via pwg.session.getStatus
    local Params = { {
        name = "method",
        value = "pwg.userComments.getList"
    } }
    -- build headers to include cookies from pwConnect call
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end
    -- httpGet returns an envelope { status, response, errorMessage }: Piwigo's reply is in `response`
    local getResponse = httpGet(propertyTable.pwurl, Params, headers)
    local reply = getResponse.response
    if getResponse.status == "ok" and type(reply) == "table" and type(reply.result) == "table" then
        rtnStatus.status = true
        rtnStatus.commentsEnabled = true
        rtnStatus.summary = reply.result.summary
        rtnStatus.comments = reply.result.comments
        log:info("PiwigoAPI.getCommentInfos - comments are enabled")
        return rtnStatus
    end

    local errorText = getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"
    -- Piwigo answers "Comments are disabled" as an HTTP 403, so httpGet has no `response` to give:
    -- its message is only in errorMessage. That is an answer to the question, not a failure.
    local disabledMsg = "Comments are disabled"
    if string.find(errorText, disabledMsg, 1, true) then
        rtnStatus.status = true
        rtnStatus.message = disabledMsg
        log:info("PiwigoAPI.getCommentInfos - comments are disabled")
        return rtnStatus
    end

    log:info("PiwigoAPI.getCommentInfos - Params\n" .. utils.serialiseForLog(Params))
    log:info("PiwigoAPI.getCommentInfos - headers\n" .. utils.serialiseForLog(headers))
    log:info("PiwigoAPI.getCommentInfos - getResponse\n" .. utils.serialiseForLog(getResponse))
    rtnStatus.message = LOC "$$$/Piwigo/PiwigoAPI/CannotGetCommentsInformation2=Cannot get comments information from  Piwigo" .. " - " .. errorText
    LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotGetCommentsInformation2=Cannot get comments information from  Piwigo", errorText)
    return rtnStatus
end

-- *************************************************
function PiwigoAPI.importAlbums(propertyTable)
    -- Import albums from piwigo and build local album structure based on piwigo categories
    -- will use remoteId in collections and collection sets to track piwigo category ids
    -- if collections or collections sets already exist they are maintained

    log:info("PiwigoAPI:importAlbums")
    -- getPublishService to get reference to this publish service - returned in propertyTable._service
    local rv, publishService = PiwigoAPI.getPublishService(propertyTable)
    if not rv then
        utils.handleError('PiwigoAPI:importAlbums - cannot find publish service - has it been saved?',
            LOC "$$$/Piwigo/PiwigoAPI/ErrorCannotFindPiwigoQuestion=Error: Cannot find Piwigo publish service - has it been saved?")
        return
    end
    publishService = propertyTable._service
    if not publishService then
        utils.handleError('PiwigoAPI:importAlbums - publish service is nil', LOC "$$$/Piwigo/PiwigoAPI/ErrorPiwigoPublishService=Error: Piwigo publish service is nil.")
        return
    end
    local publishSettings = publishService:getPublishSettings()
    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        utils.handleError('PiwigoAPI:importAlbums - cannot connect to piwigo',
            LOC "$$$/Piwigo/PiwigoAPI/ErrorCannotConnectPiwigo=Error: Cannot connect to Piwigo server.")
        return
    end
    -- get categories from piwigo
    local allCats

    rv, allCats = PiwigoAPI.pwCategoriesGet(propertyTable, "")
    if not rv then
        utils.handleError('PiwigoAPI:importAlbums - cannot get categories from piwigo',
            LOC "$$$/Piwigo/PiwigoAPI/ErrorCannotGetCategories=Error: Cannot get categories from Piwigo server.")
        return
    end
    if utils.nilOrEmpty(allCats) then
        utils.handleError('PiwigoAPI:importAlbums - no categories found in piwigo',
            LOC "$$$/Piwigo/PiwigoAPI/ErrorNoCategoriesFound=Error: No categories found in Piwigo server.")
        return
    end

    -- hierarchical table of categories
    local catHierarchy = buildCatHierarchy(allCats)

    local statusData = {
        existing = 0,
        collectionSets = 0,
        collections = 0,
        errors = 0,
        maxDepth = 0,
        numAlbums = 0,
        numAlbumsProcessed = 0,
    }
    statusData.numAlbums = #allCats
    if statusData.numAlbums == 0 then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/ImportPiwigoAlbums=Import Piwigo Albums", LOC "$$$/Piwigo/PiwigoAPI/NoAlbumsFoundImport=No albums found to import.")
        return
    end
    local numAlbumsProcessed = 0
    local result = LrDialogs.confirm(LOC "$$$/Piwigo/PiwigoAPI/ImportPiwigoAlbums=Import Piwigo Albums",
        LOC "$$$/Piwigo/PiwigoAPI/Process=This will process" .. " " .. statusData.numAlbums .. " " .. LOC "$$$/Piwigo/PiwigoAPI/AlbumsFromPiwigo=albums from Piwigo", "Ok", LOC "$$$/Piwigo/PiwigoAPI/Cancel=Cancel")
    if result ~= 'ok' then
        return false
    end
    LrFunctionContext.callWithContext("importAlbumStructure", function(context)
        local progressScope = LrDialogs.showModalProgressDialog({
            title = LOC "$$$/Piwigo/PiwigoAPI/ImportAlbums=Import albums" .. " - " .. statusData.numAlbums .. " " .. LOC "$$$/Piwigo/PiwigoAPI/Process2=to process",
            caption = LOC "$$$/Piwigo/PiwigoAPI/Starting=Starting" .. "...",
            width = 300,
            cannotCancel = false,
            functionContext = context,
        })


        for cc, thisNode in pairs(catHierarchy) do
            -- each thisNode is a top level Piwigo album
            if progressScope:isCanceled() then
                break
            end
            progressScope:setCaption(LOC "$$$/Piwigo/PiwigoAPI/Processed=Processed" .. " " .. statusData.numAlbumsProcessed .. " of " .. statusData.numAlbums)
            progressScope:setPortionComplete(statusData.numAlbumsProcessed, statusData.numAlbums)

            local parentNode = "" -- set to empty string to start at publishservice collection root
            -- now create publishcollectionsets and publishcollections for this album and it's sub albums
            createCollectionsFromCatHierarchy(thisNode, parentNode, propertyTable, statusData, progressScope, 0)
        end
        progressScope:setCaption(LOC "$$$/Piwigo/PiwigoAPI/Done=Done")
        progressScope:setPortionComplete(1, 1)
        progressScope:done()
    end)
    LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/ImportPiwigoAlbums=Import Piwigo Albums",
        string.format(LOC "$$$/Piwigo/PiwigoAPI/SNewCollectionsS=%s new collections, %s new collection sets, %s existing, %s errors", statusData.collections,
            statusData.collectionSets, statusData.existing, statusData.errors))
end

-- *************************************************
function PiwigoAPI.pwCategoriesGetThis(propertyTable, thisCat)
    log:info("PiwigoAPI.pwCategoriesGetThis")
    local rv

    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriesgetthisCannotConnect=PiwigoAPI.pwCategoriesGetThis - cannot connect to piwigo" .. " -")
        return nil
    end

    -- check role is admin level
    if propertyTable.userStatus ~= "webmaster" then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriesgetthisUserNeeds=PiwigoAPI.pwCategoriesGetThis - user needs webmaster role" .. " ")
        return nil
    end

    -- return single category info from Piwigo
    if utils.nilOrEmpty(thisCat) then
        log:info("PiwigoAPI.pwCategoriesGetThis - thisCat is empty")
        return nil
    end
    -- use piwigoapi.pwCategoriesGet to get all categerioes under thisCat

    local rv, allCats = PiwigoAPI.pwCategoriesGet(propertyTable, tostring(thisCat))
    if not rv then
        log:info("PiwigoAPI.pwCategoriesGetThis - cannot get category " .. thisCat)
        return nil
    end
    if utils.nilOrEmpty(allCats) then
        log:info("PiwigoAPI.pwCategoriesGetThis - no categories found in piwigo for category " .. thisCat)
        return nil
    end
    -- go through allCats to find thisCat
    allCats = allCats or {}
    for _, cat in ipairs(allCats) do
        if tostring(cat.id) == tostring(thisCat) then
            return cat
        end
    end
    log:info("PiwigoAPI.pwCategoriesGetThis - cannot find category " .. thisCat .. " in returned categories")
    return nil
end

-- *************************************************
function PiwigoAPI.pwCategoriesGet(propertyTable, thisCat, quiet)
    -- get list of categories from Piwigo
    -- if thisCat is set then return this category and children, otherwise all categories
    -- quiet: no dialog on failure (the caller reports it); the error text is returned instead
    log:info("PiwigoAPI.pwCategoriesGet")
    local Params = { {
        name = "method",
        value = "pwg.categories.getAdminList"
    }, {
        name = "recursive",
        value = "true"
    } }

    if not (utils.nilOrEmpty(thisCat)) then
        table.insert(Params, {
            name = "cat_id",
            value = tostring(thisCat)
        })
    end

    -- build headers to include cookies from pwConnect call
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end
    local getResponse = httpGet(propertyTable.pwurl, Params, headers)
    if getResponse.status == "ok" and getResponse.response and not getResponse.errorMessage then
        local allCats = getResponse.response.result.categories
        return true, allCats
    end
    local errorText = getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"
    if not quiet then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotGetCategoriesFrom=Cannot get categories from Piwigo" .. " -", errorText)
    end
    return false, nil, errorText
end

-- *************************************************
function PiwigoAPI.pwCategoriesMove(propertyTable, info, thisCat, newCat, callStatus)
    -- move piwigo categeory to a different parent using pwg.categories.move

    callStatus.status = false
    callStatus.statusMsg = ""
    local rv

    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriesmoveCannotConnect=PiwigoAPI:pwCategoriesMove - cannot connect to piwigo"
        return callStatus
    end

    -- check role is admin level
    if propertyTable.userStatus ~= "webmaster" then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriesmoveUserNeeds=PiwigoAPI:pwCategoriesMove - User needs webmaster role on piwigo gallery at" .. " " ..
            propertyTable.host .. " " .. LOC "$$$/Piwigo/PiwigoAPI/ReorderAlbums=to reorder albums"
        return callStatus
    end

    -- check parent category exists
    -- newCat of 0 means move to root so no parent album
    if newCat ~= 0 then
        local checkCats
        rv, checkCats = PiwigoAPI.pwCategoriesGet(propertyTable, tostring(newCat))
        if utils.nilOrEmpty(checkCats) then
            callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriesmoveCannotFind=PiwigoAPI:pwCategoriesMove - Cannot find parent category" .. " " .. newCat .. " " .. LOC "$$$/Piwigo/PiwigoAPI/Piwigo=in Piwigo"
            return callStatus
        end
    end
    -- move album on piwigo
    -- parameters for POST
    local params = { {
        name = "method",
        value = "pwg.categories.move"
    }, {
        name = "category_id",
        value = tostring(thisCat)
    }, {
        name = "parent",
        value = newCat
    }, {
        name = "pwg_token",
        value = propertyTable.token
    } }

    local httpResponse, httpHeaders = LrHttp.postMultipart(propertyTable.pwurl, params, {
        headers = {
            field = "Cookie",
            --value = propertyTable.cookies
            value = propertyTable.SessionCookie
        }
    })

    local parseResp
    if httpResponse then
        parseResp = PiwigoAPI.decodeJsonTolerant(httpResponse)
    end
    if httpHeaders.status == 201 or httpHeaders.status == 200 then
        if parseResp and parseResp.stat == "ok" then
            callStatus.status = true
            callStatus.statusMsg = ""
        else
            callStatus.status = false
            callStatus.statusMsg = replyFailureMessage(parseResp, httpResponse, httpHeaders)
        end
    else
        callStatus.status = false
        callStatus.statusMsg = replyFailureMessage(parseResp, httpResponse, httpHeaders)
    end

    return callStatus
end

-- *************************************************
function PiwigoAPI.pwCategoriesAdd(propertyTable, info, metaData, callStatus)
    -- create new pwigo category
    callStatus.status = false
    local status, statusDes
    local rv
    -- get parent collection for publishedCollection
    -- if root then create new category with no parent otherwise use remote id for pareent

    -- use pwg.categories.add
    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriesaddCannotConnect=PiwigoAPI:pwCategoriesAdd - cannot connect to piwigo"
        return callStatus
    end

    -- check role is admin level
    if propertyTable.userStatus ~= "webmaster" then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriesaddUserNeeds=PiwigoAPI:pwCategoriesAdd - User needs webmaster role on piwigo gallery at" .. " " ..
            propertyTable.host .. " to create albums"
        return callStatus
    end

    local name = metaData.name or ""
    local description = metaData.description or ""
    local albumstatus = metaData.status or "public"

    local Params = { {
        name = "method",
        value = "pwg.categories.add"
    }, {
        name = "name",
        value = name
    }, {
        name = "pwg_token",
        value = propertyTable.token
    } }

    if propertyTable.syncAlbumDescriptions then
        table.insert(Params, {
            name = "comment",
            value = description
        })
    end
    table.insert(Params, {
        name = "status",
        value = albumstatus
    })


    if metaData.parentCat ~= "" then
        table.insert(Params, {
            name = "parent",
            value = metaData.parentCat
        })
    end

    -- build headers to include cookies from pwConnect call
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end
    local getResponse = httpGet(propertyTable.pwurl, Params, headers)

    if getResponse.errorMessage or (not getResponse.response) then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotAddNewCategory=Cannot add new category to Piwigo" .. " -", getResponse.errorMessage)
        callStatus.status = false
        return callStatus
    end
    if getResponse.status == "ok" then
        callStatus.newCatId = getResponse.response.result.id
        callStatus.albumURL = propertyTable.host .. "/index.php?/category/" .. callStatus.newCatId
        callStatus.status = true
    else
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotAddNewCategory=Cannot add new category to Piwigo" .. " -", getResponse.errorMessage)
        callStatus.status = false
    end
    return callStatus
end

-- *************************************************
function PiwigoAPI.pwCategoriesDelete(propertyTable, info, metaData, callStatus)
    -- delete category on Piwigo using pwg.categories.delete

    callStatus.status = false
    local status, statusDes
    local rv

    local checkCats
    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriesdeleteCannotConnect=PiwigoAPI:pwCategoriesDelete - cannot connect to piwigo"
        return callStatus
    end

    -- check role is admin level
    if propertyTable.userStatus ~= "webmaster" then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriesdeleteUserNeeds=PiwigoAPI:pwCategoriesDelete - User needs webmaster role on piwigo gallery at" .. " " ..
            propertyTable.host .. " to delete albums"
        return callStatus
    end

    -- Check that collection exists as an album on Piwigo
    rv, checkCats = PiwigoAPI.pwCategoriesGet(propertyTable, metaData.catToDelete)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/DeleteAlbumCannotCheck=Delete Album - cannot check album exists on piwigo at" .. " " .. propertyTable.host
        return callStatus
    end

    if utils.nilOrEmpty(checkCats) then
        -- if album is missing from Piwigo we can still go ahead and delete collection on LrC
        -- so set callStatus.status to true
        callStatus.status = true
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/DeleteAlbumAlbumDoes=Delete Album - Album does not exist on piwigo at" .. " " .. propertyTable.host
        return callStatus
    end
    -- delete album on piwigo
    -- parameters for POST
    -- photo_deletion_mode can be:
    --      "no_delete" (may create orphan photos),
    --      "delete_orphans" (default mode, only deletes photos linked to no other album)
    --      "force_delete" (delete all photos, even those linked to other albums)
    --
    local params = { {
        name = "method",
        value = "pwg.categories.delete"
    }, {
        name = "category_id",
        value = metaData.catToDelete
    }, {
        name = "photo_deletion_mode", -- #21: was "photo_delete_mode", ignored by Piwigo (same default)
        value = "delete_orphans"
    }, {
        name = "pwg_token",
        value = propertyTable.token
    } }

    local httpResponse, httpHeaders = LrHttp.postMultipart(propertyTable.pwurl, params, {
        headers = {
            field = "Cookie",
            --value = propertyTable.cookies
            value = propertyTable.SessionCookie
        }
    })

    local parseResp
    if httpResponse then
        parseResp = PiwigoAPI.decodeJsonTolerant(httpResponse)
    end
    if httpHeaders.status == 201 or httpHeaders.status == 200 then
        if parseResp and parseResp.stat == "ok" then
            callStatus.status = true
            callStatus.statusMsg = ""
        else
            callStatus.status = false
            callStatus.statusMsg = replyFailureMessage(parseResp, httpResponse, httpHeaders)
        end
    else
        callStatus.status = false
        callStatus.statusMsg = replyFailureMessage(parseResp, httpResponse, httpHeaders)
    end
    return callStatus
end

-- *************************************************
-- Parameters of a pwg.categories.setInfo call (pure: no HTTP, no Lightroom call).
-- Piwigo only changes the fields it receives, so what is left out stays as it is:
--   name        : when not empty
--   comment     : when the service synchronises album descriptions
--   status      : ONLY when metaData.status is given (#49). A status that differs from Piwigo's
--                 cascades: "private" to every sub-album, "public" to every parent album. The
--                 caller must therefore give it only when the user really asked for a change.
--   image_order : when requested and the piwigoPublish server plugin is there (serverPluginAvailable)
-- metaData.renameOnly sends the name alone (#47).
function PiwigoAPI.categorySetInfoParams(propertyTable, metaData, serverPluginAvailable)
    local name = metaData.name or ""
    local imageOrder = metaData.imageOrder or ""

    local params = { {
        name = "method",
        value = "pwg.categories.setInfo"
    }, {
        name = "category_id",
        value = tostring(metaData.remoteId)
    }, {
        name = "pwg_token",
        value = propertyTable.token
    } }
    if name ~= "" then
        table.insert(params, {
            name = "name",
            value = name
        })
    end
    if not metaData.renameOnly then
        if propertyTable.syncAlbumDescriptions then
            table.insert(params, {
                name = "comment",
                value = metaData.description or ""
            })
        end
        if metaData.status ~= nil and metaData.status ~= "" then
            table.insert(params, {
                name = "status",
                value = metaData.status
            })
        end
        if imageOrder ~= "" and serverPluginAvailable then
            table.insert(params, {
                name = "image_order",
                value = imageOrder
            })
        end
    end
    return params
end

-- *************************************************
function PiwigoAPI.pwCategoriesSetinfo(propertyTable, info, metaData)
    -- Set info on category - change name etc
    -- The album's status (visibility) is sent only when metaData.status is set: see categorySetInfoParams

    log:info("PiwigoAPI.pwCategoriesSetinfo")
    local callStatus = {}
    callStatus.status = false
    callStatus.statusMsg = ""
    local rv

    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriessetinfoCannotConnect=PiwigoAPI.pwCategoriesSetinfo - cannot connect to piwigo"
        return callStatus
    end

    -- check role is admin level
    if propertyTable.userStatus ~= "webmaster" then
        callStatus.statusMsg = "PiwigoAPI.pwCategoriesSetinfo - " ..
            LOC "$$$/Piwigo/PiwigoAPI/UserNeedsWebmasterRole=User needs webmaster role on piwigo gallery at" .. " " ..
            propertyTable.host .. " to update albums"
        return callStatus
    end

    local remoteId = metaData.remoteId

    -- the server plugin is only looked up (HTTP) when an image order is actually requested
    local serverPluginAvailable = false
    if not metaData.renameOnly and (metaData.imageOrder or "") ~= "" then
        serverPluginAvailable = PiwigoAPI.hasPiwigoPublishServerPlugin(propertyTable) and true or false
        if not serverPluginAvailable then
            log:info("PiwigoAPI.pwCategoriesSetinfo - image_order requested but server plugin not available")
        end
    end
    local params = PiwigoAPI.categorySetInfoParams(propertyTable, metaData, serverPluginAvailable)

    local httpResponse, httpHeaders = LrHttp.postMultipart(propertyTable.pwurl, params, {
        headers = {
            field = "Cookie",
            --value = propertyTable.cookies
            value = propertyTable.SessionCookie
        }
    })

    local body
    if httpResponse then
        body = PiwigoAPI.decodeJsonTolerant(httpResponse)
    end
    if (httpHeaders.status == 201 or httpHeaders.status == 200) and body and body.stat == "ok" then
        callStatus.status = true
        callStatus.statusMsg = ""
    else
        log:info("PiwigoAPI.pwCategoriesSetinfo - params \n" .. utils.serialiseForLog(params))
        log:info("PiwigoAPI.pwCategoriesSetinfo - httpHeaders\n" .. utils.serialiseForLog(httpHeaders))
        log:info("PiwigoAPI.pwCategoriesSetinfo - httpResponse\n" .. utils.serialiseForLog(httpResponse))
        callStatus.status = false
        -- callers show this text as it is: never end on the dash, even when Piwigo gave no reason
        local reason = replyFailureMessage(body, httpResponse, httpHeaders)
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/Category=Category" .. " " .. tostring(remoteId) .. " - " ..
            (reason ~= "" and reason or LOC "$$$/Piwigo/PiwigoAPI/UnknownError2=unknown error")
    end

    return callStatus
end

-- *************************************************
-- Calls the server-side companion plugin's dedicated method to set image_order
-- for an album. Unlike pwCategoriesSetinfo, this method is always explicitly
-- handled by the plugin, so success guarantees the DB was updated.
function PiwigoAPI.pwCategoriesSetSortOrder(propertyTable, categoryId, imageOrder)
    log:info("PiwigoAPI.pwCategoriesSetSortOrder - categoryId=" .. tostring(categoryId) ..
        " imageOrder=" .. tostring(imageOrder))
    local callStatus = { status = false, statusMsg = "" }

    local rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcategoriessetsortorderCannotConnect=PiwigoAPI.pwCategoriesSetSortOrder - cannot connect to piwigo"
        return callStatus
    end

    local params = {
        { name = "method",      value = "pwg.piwigopublish.categories.setSortOrder" },
        { name = "category_id", value = tostring(categoryId) },
        { name = "image_order", value = tostring(imageOrder) },
        { name = "pwg_token",   value = propertyTable.token },
    }


    local httpResponse, httpHeaders = LrHttp.postMultipart(propertyTable.pwurl, params, {
        headers = {
            field = "Cookie",
            value = propertyTable.SessionCookie
        }
    })

    local body
    if httpResponse then
        body = PiwigoAPI.decodeJsonTolerant(httpResponse)
    end

    if httpHeaders.status == 200 or httpHeaders.status == 201 then
        if body and body.stat == "ok" then
            callStatus.status = true
            log:info("PiwigoAPI.pwCategoriesSetSortOrder - success, image_order=" ..
                tostring(body.result and body.result.image_order or imageOrder))
            return callStatus
        end
    end

    local errCode = body and tostring(body.err or "") or ""
    local errMsg = body and tostring(body.message or "") or ""
    local methodMissing = (errCode == "501") or string.find(string.lower(errMsg), "method name is not valid", 1, true)

    log:info("PiwigoAPI.pwCategoriesSetSortOrder - params \n" .. utils.serialiseForLog(params))
    log:info("PiwigoAPI.pwCategoriesSetSortOrder - httpHeaders\n" .. utils.serialiseForLog(httpHeaders))
    log:info("PiwigoAPI.pwCategoriesSetSortOrder - httpResponse\n" .. utils.serialiseForLog(httpResponse))

    if methodMissing then
        callStatus.status = false
        callStatus.statusMsg =
            LOC "$$$/Piwigo/PiwigoAPI/ServerPluginMethodPwg=Server plugin method pwg.categories.setSortOrder is unavailable." .. " " ..
            LOC "$$$/Piwigo/PWExtraOptions/SetAlbumSortOrder=Set album sort order manually in Piwigo (Album -> Edit -> Sort order: Manual)."
        log:info("PiwigoAPI.pwCategoriesSetSortOrder - " .. callStatus.statusMsg)

        return callStatus
    end



    callStatus.status = false
    if httpHeaders.status == 200 or httpHeaders.status == 201 then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PwgCategoriesSetsortorderFailedColon=pwg.categories.setSortOrder failed:" .. " " ..
            tostring((body and (body.message or body.err or LOC "$$$/Piwigo/PiwigoAPI/UnknownError2=unknown error")) or describeUndecodableReply(httpResponse))
        log:info("PiwigoAPI.pwCategoriesSetSortOrder - " .. callStatus.statusMsg)
    else
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/Http=HTTP" .. " " .. tostring(httpHeaders.status) ..
            " " .. LOC "$$$/Piwigo/PiwigoAPI/CallingPwgCategoriesSetsortorder=calling pwg.categories.setSortOrder"
        log:info("PiwigoAPI.pwCategoriesSetSortOrder - " .. callStatus.statusMsg)
    end

    return callStatus
end

-- *************************************************
-- A L B U M   V I S I B I L I T Y   (#49)
-- Piwigo cascades an album's status (core set_cat_status): a private album makes all its
-- sub-albums private, a public album makes all its parent albums public, and an album created or
-- moved under a private album becomes private. The "Album is Private" setting of a collection
-- (collectionSettings.albumPrivate) is only a copy of that status: it must never be sent back
-- unless the user changed it, and it has to be read back after anything that can cascade.
-- *************************************************

-- *************************************************
-- What to do with an album's status when its collection settings are saved (pure).
--   desiredPrivate : collectionSettings.albumPrivate as the dialog was closed
--   shownPrivate   : what the dialog showed when it was opened (collectionSettings.albumPrivateShown),
--                    nil when unknown
--   piwigoStatus   : the album's status on Piwigo right now, "private" or "public"
-- Returns:
--   "none"  : the wanted value already is Piwigo's - send no status
--   "send"  : it differs from Piwigo's and the user toggled the checkbox - send the status
--   "adopt" : it differs from Piwigo's but the user did not toggle - the local setting is stale:
--             send no status and align the local setting on Piwigo
function PiwigoAPI.decideAlbumStatus(desiredPrivate, shownPrivate, piwigoStatus)
    local desired = (desiredPrivate == true)
    local toggled = (shownPrivate ~= nil) and (desired ~= (shownPrivate == true))
    if piwigoStatus ~= "private" and piwigoStatus ~= "public" then
        -- Piwigo's status is unknown: nothing to adopt, and a status only goes out on a real toggle
        return toggled and "send" or "none"
    end
    if desired == (piwigoStatus == "private") then
        return "none"
    end
    return toggled and "send" or "adopt"
end

-- *************************************************
-- Which local "Album is Private" settings no longer match Piwigo (pure).
--   allCats     : flat list from pwg.categories.getAdminList (items with id, status)
--   localAlbums : array of { remoteId = <string or number>, albumPrivate = <boolean or nil>,
--                 albumPrivateShown = <boolean or nil> }
-- Returns an array of { index = <i in localAlbums>, albumPrivate = <boolean, Piwigo's value> } for
-- the entries whose album is in allCats and whose local value differs (nil counts as public), or
-- whose recorded shown value differs (nil = never recorded, left alone).
-- Entries whose album is not in allCats are left alone.
function PiwigoAPI.planVisibilitySync(allCats, localAlbums)
    local privateById = {} -- album id (string) -> true / false
    for _, cat in ipairs(allCats or {}) do
        if cat.id ~= nil and (cat.status == "private" or cat.status == "public") then
            privateById[tostring(cat.id)] = (cat.status == "private")
        end
    end
    local plan = {}
    for i, album in ipairs(localAlbums or {}) do
        local piwigoPrivate = nil
        if album.remoteId ~= nil then
            piwigoPrivate = privateById[tostring(album.remoteId)]
        end
        if piwigoPrivate ~= nil then
            local valueStale = (album.albumPrivate == true) ~= piwigoPrivate
            -- the value recorded when the dialog was opened follows Piwigo too: a leftover
            -- difference would pass for a fresh toggle at the next save
            local shownStale = album.albumPrivateShown ~= nil and (album.albumPrivateShown == true) ~= piwigoPrivate
            if valueStale or shownStale then
                plan[#plan + 1] = { index = i, albumPrivate = piwigoPrivate }
            end
        end
    end
    return plan
end

-- *************************************************
-- Reads Piwigo's visibility back into the collections of ONE publish service, after something
-- that can cascade (status sent, album created, album moved).
--   albumId : the Piwigo album that was changed; the whole tree of its root ancestor is read,
--             which is everything the cascade can reach
--   live    : optional { collection = info.publishedCollection, settings = info.collectionSettings }
--             of a collection dialog being saved. Lightroom may store that table after the
--             callback returns, which would overwrite what is written here: it is aligned too.
-- Only albumPrivate and albumPrivateShown change; every other setting is written back as it was.
-- Never shows a dialog. Returns { status, statusMsg, changed = <number of collections realigned> }.
-- It yields (HTTP, catalog): callers protect it with LrTasks.pcall, never plain pcall.
function PiwigoAPI.syncAlbumVisibility(propertyTable, publishService, albumId, live)
    local callStatus = { status = false, statusMsg = "", changed = 0 }
    local function fail(msg)
        callStatus.statusMsg = msg
        log:info("PiwigoAPI.syncAlbumVisibility - " .. msg)
        return callStatus
    end

    if utils.nilOrEmpty(albumId) or not publishService then
        return fail("no album or no publish service")
    end
    if not PiwigoAPI.login(propertyTable) then
        return fail("cannot connect to Piwigo")
    end

    -- 1. the album, then the whole tree of its root ancestor
    local ok, allCats, errorText = PiwigoAPI.pwCategoriesGet(propertyTable, albumId, true)
    if not ok then
        return fail("cannot read album " .. tostring(albumId) .. " from Piwigo: " .. tostring(errorText))
    end
    local rootId = nil
    for _, cat in ipairs(allCats or {}) do
        if tostring(cat.id) == tostring(albumId) then
            -- uppercats is the path of album ids from the root, e.g. "16,28,31"
            rootId = string.match(tostring(cat.uppercats or ""), "%d+") or tostring(albumId)
            break
        end
    end
    if not rootId then
        return fail("album " .. tostring(albumId) .. " not found on Piwigo")
    end
    if rootId ~= tostring(albumId) then
        ok, allCats, errorText = PiwigoAPI.pwCategoriesGet(propertyTable, rootId, true)
        if not ok then
            return fail("cannot read album tree " .. rootId .. " from Piwigo: " .. tostring(errorText))
        end
    end
    local statusById = {} -- album id (string) -> "private" / "public"
    for _, cat in ipairs(allCats or {}) do
        statusById[tostring(cat.id)] = cat.status
    end

    -- 2. the collections and sets of this service linked to an album of that tree. A special
    --    collection "[Photos in X ]" carries the album id of its set and is handled like the others.
    local entries = {}     -- { coll, isSet, settings, name, remoteId }
    local localAlbums = {} -- same indexes: { remoteId, albumPrivate }
    local function add(coll, isSet)
        local remoteId = coll:getRemoteId()
        if not utils.nilOrEmpty(remoteId) and statusById[tostring(remoteId)] ~= nil then
            local settings = readAlbumSettings(coll, isSet)
            entries[#entries + 1] = {
                coll = coll,
                isSet = isSet,
                settings = settings,
                name = coll:getName(),
                remoteId = remoteId,
            }
            localAlbums[#localAlbums + 1] = {
                remoteId = remoteId,
                albumPrivate = settings.albumPrivate,
                albumPrivateShown = settings.albumPrivateShown,
            }
        end
    end
    local function visit(container)
        for _, coll in ipairs(container:getChildCollections() or {}) do
            add(coll, false)
        end
        for _, set in ipairs(container:getChildCollectionSets() or {}) do
            add(set, true)
            visit(set)
        end
    end
    visit(publishService)

    -- 3. one catalog write for everything that differs
    local plan = PiwigoAPI.planVisibilitySync(allCats, localAlbums)
    local catalogBusy = false
    if #plan > 0 then
        local catalog = LrApplication.activeCatalog()
        local writeResult = catalog:withWriteAccessDo("Update Piwigo album visibility", function()
            for _, change in ipairs(plan) do
                local entry = entries[change.index]
                entry.settings.albumPrivate = change.albumPrivate
                entry.settings.albumPrivateShown = change.albumPrivate
                if entry.isSet then
                    entry.coll:setCollectionSetSettings(entry.settings)
                else
                    entry.coll:setCollectionSettings(entry.settings)
                end
            end
        end, { timeout = 120 })
        if writeResult == "aborted" then
            -- the catalog stayed locked for the whole timeout: nothing was written
            catalogBusy = true
        else
            for _, change in ipairs(plan) do
                local entry = entries[change.index]
                log:info("PiwigoAPI.syncAlbumVisibility - " .. tostring(entry.name) .. " (album " ..
                    tostring(entry.remoteId) .. ") is " .. (change.albumPrivate and "private" or "public") ..
                    " on Piwigo, collection setting realigned")
            end
            callStatus.changed = #plan
        end
    end

    -- 4. the settings table of the dialog being saved
    if live and live.settings then
        local liveId = live.collection and live.collection:getRemoteId() or nil
        if utils.nilOrEmpty(liveId) then
            -- a remote id written a moment ago may not be readable yet: it is the album just handled
            liveId = albumId
        end
        local liveStatus = statusById[tostring(liveId)]
        if liveStatus == "private" or liveStatus == "public" then
            live.settings.albumPrivate = (liveStatus == "private")
            live.settings.albumPrivateShown = live.settings.albumPrivate
        end
    end

    if catalogBusy then
        return fail("catalog busy, " .. #plan .. " collection(s) not realigned")
    end
    callStatus.status = true
    log:info("PiwigoAPI.syncAlbumVisibility - album " .. tostring(albumId) .. " (tree " .. rootId .. "): " ..
        #entries .. " collection(s) checked, " .. callStatus.changed .. " realigned")
    return callStatus
end

-- *************************************************
function PiwigoAPI.checkPhoto(propertyTable, pwImageID)
    log:info("PiwigoAPI.checkPhoto")
    -- check if image with this id exists on Piwigo
    -- pwg.images.getInfo
    local rtnStatus = {}
    rtnStatus.status = false
    if not (pwImageID) or pwImageID == "" then
        return rtnStatus
    end

    local status, statusDes
    local Params = { {
        name = "method",
        value = "pwg.images.getInfo"
    }, {
        name = "image_id",
        value = pwImageID
    } }

    -- build headers to include cookies from pwConnect call
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end
    local getResponse = httpGet(propertyTable.pwurl, Params, headers)
    if getResponse.errorMessage or (not getResponse.response) then
        rtnStatus.httpStatus = getResponse.status
        rtnStatus.httpStatusDes = (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error")
    end
    if getResponse.status == "ok" then
        local imageDets = getResponse.response.result
        rtnStatus.status = true
        rtnStatus.httpStatus = getResponse.status
        rtnStatus.httpStatusDes = ""
        rtnStatus.imageDets = imageDets
    else
        rtnStatus.httpStatus = getResponse.status
        rtnStatus.httpStatusDes = (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error")
    end
    return rtnStatus
end

-- *************************************************
function PiwigoAPI.getCategoryImages(propertyTable, categoryId)
    -- Lists every image directly associated to a Piwigo album (not its sub-albums)
    -- via pwg.categories.getImages, following pagination.
    -- Returns { status = bool, statusMsg = "...", images = { {id = "123", file = "x.jpg", name = "..."}, ... } }
    log:info("PiwigoAPI.getCategoryImages - categoryId: " .. tostring(categoryId))

    local callStatus = { status = false, images = {} }

    if not PiwigoAPI.login(propertyTable) then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/CannotConnectPiwigo=Cannot connect to Piwigo"
        return callStatus
    end

    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = { ["Cookie"] = propertyTable.cookieHeader }
    end

    local perPage = 500
    local page = 0
    while true do
        local params = {
            { name = "method",    value = "pwg.categories.getImages" },
            { name = "cat_id",    value = tostring(categoryId) },
            { name = "recursive", value = "false" },
            { name = "per_page",  value = tostring(perPage) },
            { name = "page",      value = tostring(page) },
        }
        local getResponse = httpGet(propertyTable.pwurl, params, headers)
        if getResponse.status ~= "ok" or not getResponse.response or not getResponse.response.result then
            callStatus.statusMsg = getResponse.errorMessage or getResponse.errormessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"
            log:info("PiwigoAPI.getCategoryImages - failed on page " .. page .. ": " .. callStatus.statusMsg)
            return callStatus
        end

        local result = getResponse.response.result
        local images = result.images or {}
        for _, img in ipairs(images) do
            table.insert(callStatus.images, {
                id = tostring(img.id),
                file = img.file or "",
                name = img.name or "",
            })
        end

        local paging = result.paging or {}
        local totalCount = tonumber(paging.total_count)
        if #images < perPage or (totalCount and #callStatus.images >= totalCount) then
            break
        end
        page = page + 1
    end

    log:info("PiwigoAPI.getCategoryImages - " .. #callStatus.images .. " images found in category " ..
        tostring(categoryId))
    callStatus.status = true
    return callStatus
end

-- *************************************************
function PiwigoAPI.associateImageToCategory(propertyTable, imageId, categoryId)
    -- Associates an existing Piwigo image to an additional category without re-uploading
    log:info("PiwigoAPI.associateImageToCategory - imageId: " ..
        tostring(imageId) .. ", categoryId: " .. tostring(categoryId))

    local callStatus = { status = false }
    local rv

    -- Check connection
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/CannotConnectPiwigo=Cannot connect to Piwigo"
        return callStatus
    end

    local params = {
        { name = "method",              value = "pwg.images.setInfo" },
        { name = "image_id",            value = tostring(imageId) },
        { name = "categories",          value = tostring(categoryId) },
        { name = "multiple_value_mode", value = "append" },
        { name = "pwg_token",           value = propertyTable.token }
    }

    local postResponse = PiwigoAPI.httpPostMultiPart(propertyTable, params)

    if postResponse.status then
        callStatus.status = true
        callStatus.remoteid = imageId
        callStatus.remoteurl = string.format("%s/picture.php?/%s/category/%s", propertyTable.host, imageId, categoryId)
    else
        callStatus.statusMsg = postResponse.statusMsg or LOC "$$$/Piwigo/PiwigoAPI/AssociationFailed=Association failed"
    end

    return callStatus
end

-- *************************************************
function PiwigoAPI.dissociateImageFromCategory(propertyTable, imageId, categoryId)
    -- Removes an image from a specific category WITHOUT deleting the image
    -- Uses pwg.images.setInfo to update categories list (excluding the target category)
    log:info("PiwigoAPI.dissociateImageFromCategory - imageId: " ..
        tostring(imageId) .. ", categoryId: " .. tostring(categoryId))

    local callStatus = { status = false }
    local rv

    -- Check connection
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/CannotConnectPiwigo=Cannot connect to Piwigo"
        return callStatus
    end

    -- First, get current categories for this image
    local checkStatus = PiwigoAPI.checkPhoto(propertyTable, imageId)
    if not checkStatus.status then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/CannotFindImage=Cannot find image" .. " " .. tostring(imageId) .. " " .. LOC "$$$/Piwigo/PiwigoAPI/Piwigo2=on Piwigo (" ..
            tostring(checkStatus.httpStatusDes) .. ")"
        -- image no longer exists on Piwigo (deleted outside Lightroom): callers may treat this as removed.
        if PiwigoAPI.isImageNotFound(checkStatus) then
            callStatus.notFound = true
        end
        return callStatus
    end

    local imageDets = checkStatus.imageDets
    local currentCategories = imageDets.categories or {}

    log:info("PiwigoAPI.dissociateImageFromCategory - image currently in " .. #currentCategories .. " categories")

    -- Build new categories list excluding the target category
    local newCategoryIds = {}
    for _, cat in ipairs(currentCategories) do
        if tostring(cat.id) ~= tostring(categoryId) then
            table.insert(newCategoryIds, tostring(cat.id))
        end
    end

    log:info("PiwigoAPI.dissociateImageFromCategory - remaining categories: " .. #newCategoryIds)
    callStatus.deletedImage = false
    -- If image would be orphaned (no remaining categories), delete it entirely
    if #newCategoryIds == 0 then
        log:info("PiwigoAPI.dissociateImageFromCategory - image would be orphaned, deleting entirely")
        local delcallStatus = PiwigoAPI.deletePhoto(propertyTable, categoryId, imageId, callStatus)
        if delcallStatus.status then
            callStatus.status = true
            callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/ImageRemovedFromCategory=Image removed from category and deleted (was orphaned)"
        else
            callStatus.statusMsg = delcallStatus.statusMsg or LOC "$$$/Piwigo/PiwigoAPI/FailedDeleteOrphanedImage=Failed to delete orphaned image"
        end

        callStatus.deletedImage = true
    else
        -- Update image with new categories list (replaces all associations)
        local categoriesStr = table.concat(newCategoryIds, ";")

        local params = {
            { name = "method",              value = "pwg.images.setInfo" },
            { name = "image_id",            value = tostring(imageId) },
            { name = "categories",          value = categoriesStr },
            { name = "multiple_value_mode", value = "replace" },
            { name = "pwg_token",           value = propertyTable.token }
        }

        log:info("PiwigoAPI.dissociateImageFromCategory - new categories string: " .. categoriesStr)

        local postResponse = PiwigoAPI.httpPostMultiPart(propertyTable, params)

        if postResponse.status then
            callStatus.status = true
            log:info("PiwigoAPI.dissociateImageFromCategory - success")
        else
            callStatus.statusMsg = postResponse.statusMsg or LOC "$$$/Piwigo/PiwigoAPI/DissociationFailed=Dissociation failed"
            log:info("PiwigoAPI.dissociateImageFromCategory - failed: " .. callStatus.statusMsg)
        end
    end
    return callStatus
end

-- *************************************************
function PiwigoAPI.isImageNotFound(checkStatus)
    -- true when a checkPhoto result proves the image no longer exists on Piwigo.
    -- Requires Piwigo's own message, not just a 404, so a wrong URL never looks like "deleted".
    local des = string.lower(tostring(checkStatus and checkStatus.httpStatusDes or ""))
    return string.find(des, "404", 1, true) ~= nil and string.find(des, "image_id not found", 1, true) ~= nil
end

-- *************************************************
function PiwigoAPI.withTokenRetry(propertyTable, label, fn)
    -- runs fn() (returning a callStatus) and, if it failed because the session or pwg_token was
    -- rejected (session renewed by a concurrent operation - issues #8, #16), reconnects and retries once.
    -- Only for idempotent calls.
    local usedCookie = propertyTable.cookieHeader
    local callStatus = fn()
    if not callStatus.status and PiwigoAPI.isSessionRejected(callStatus) then
        log:info("PiwigoAPI.withTokenRetry - " .. tostring(label) .. ": session rejected, reconnecting and retrying")
        if PWConnectionManager.renew(propertyTable, usedCookie) then
            callStatus = fn()
        end
    end
    return callStatus
end

-- *************************************************
-- #16: true when a failed callStatus means "session lost" (401 / rejected pwg_token)
function PiwigoAPI.isSessionRejected(callStatus)
    local msg = string.lower(tostring(callStatus and callStatus.statusMsg or ""))
    -- #50: the quoted output of an undecodable reply (a PHP error "on line 401") says nothing about the session
    local quotedAt = string.find(msg, SERVER_OUTPUT_MARK, 1, true)
    if quotedAt then
        msg = string.sub(msg, 1, quotedAt - 1)
    end
    -- "401" only as a whole number (not inside an image id such as 14012)
    local padded = " " .. msg .. " "
    return string.find(msg, "token", 1, true) ~= nil
        or string.find(msg, "unauthorized", 1, true) ~= nil
        or string.find(padded, "[^%d]401[^%d]") ~= nil
end

-- *************************************************
function PiwigoAPI.removeImageFromCategory(propertyTable, imageId, categoryId)
    -- dissociateImageFromCategory (deletes the image if orphaned), with token retry
    return PiwigoAPI.withTokenRetry(propertyTable, "remove image " .. tostring(imageId), function()
        return PiwigoAPI.dissociateImageFromCategory(propertyTable, imageId, categoryId)
    end)
end

-- *************************************************
-- #14: true when two file names carry the same format extension
-- (case-insensitive, jpg and jpeg being the same format)
local function sameFormatExt(a, b)
    local function canon(name)
        local ext = string.lower(LrPathUtils.extension(name) or "")
        if ext == "jpeg" then ext = "jpg" end
        return ext
    end
    return canon(a) == canon(b)
end

-- #14: does the remote image carry another format than the exported file?
-- pwg.images.getInfo does NOT return `path` (the core unsets it), so two signals are used:
--  * `file` before the upload: it still holds the previous export name, so it catches a
--    format change at the moment it happens (PNG -> JPEG republish);
--  * `element_url`, only when it is a plain /upload/ URL (with original_url_protection it is
--    action.php?…): its extension is the one of `path`, so it also catches an older drift.
-- A false positive only costs one alignImageFormat call answering "already".
local function remoteFormatDiffers(imageDets, exportFilename)
    if type(imageDets) ~= "table" then return false end
    if type(imageDets.file) == "string" and imageDets.file ~= ""
        and not sameFormatExt(imageDets.file, exportFilename) then
        return true, "file " .. imageDets.file
    end
    if type(imageDets.element_url) == "string" then
        local url = imageDets.element_url:gsub("[?#].*$", "")
        if url:find("/upload/", 1, true) and not sameFormatExt(url, exportFilename) then
            return true, "element_url " .. url
        end
    end
    return false
end

-- *************************************************
function PiwigoAPI.updateGallery(propertyTable, exportFilename, metaData)
    -- update gallery with image via pwg.images.addSimple

    local callStatus = {}
    callStatus.status = false

    local params = { {
        name = "method",
        value = "pwg.images.addSimple"
    }, {
        name = "category",
        value = metaData.Albumid
    } }
    if metaData.Title and metaData.Title ~= "" then
        table.insert(params, {
            name = "name",
            value = metaData.Title
        })
    end
    if metaData.Creator and metaData.Creator ~= "" then
        table.insert(params, {
            name = "author",
            value = metaData.Creator
        })
    end
    if metaData.Caption and metaData.Caption ~= "" then
        table.insert(params, {
            name = "comment",
            value = metaData.Caption
        })
    end
    -- keywords
    if metaData.tagString and metaData.tagString ~= "" then
        table.insert(params, {
            name = "tags",
            value = metaData.tagString
        })
    end

    -- #14: an in-place update (image_id) keeps the remote path, so a format change
    -- (e.g. PNG -> JPEG) leaves the old extension on the server file. Detect it here,
    -- from what checkPhoto already returns (see remoteFormatDiffers).
    local formatChanged = false
    if metaData.Remoteid ~= "" then
        -- check if remote photo exists and ignore parameter if not
        log:info("PiwigoAPI.updateGallery - checking for existing photo with remoteid " .. metaData.Remoteid)
        local rtnStatus = PiwigoAPI.checkPhoto(propertyTable, metaData.Remoteid)
        if rtnStatus.status then
            -- image exists - so we will update
            table.insert(params, {
                name = "image_id",
                value = tostring(metaData.Remoteid)
            })
            local differs, why = remoteFormatDiffers(rtnStatus.imageDets, exportFilename)
            if differs then
                formatChanged = true
                log:info("PiwigoAPI.updateGallery - format change detected: " .. tostring(why) ..
                    " -> " .. LrPathUtils.extension(exportFilename))
            end
        end
    end
    local fileType = LrPathUtils.extension(exportFilename):lower()
    local contentTypeMap = {
        png  = "image/png",
        jpg  = "image/jpeg",
        jpeg = "image/jpeg",
        mp4  = "video/mp4",
        m4v  = "video/mp4",
        mov  = "video/quicktime",
        avi  = "video/x-msvideo",
        mpg  = "video/mpeg",
        mpeg = "video/mpeg",
        ogg  = "video/ogg",
        ogv  = "video/ogg",
        webm = "video/webm",
    }
    local contentType = contentTypeMap[fileType]
    if not contentType then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UploadFailedUnsupportedFileColon=Upload failed - unsupported file type:" .. " " .. fileType
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotUpload=Cannot upload" .. " " .. LrPathUtils.leafName(exportFilename) ..
            " " .. LOC "$$$/Piwigo/PiwigoAPI/PiwigoUnsupportedFileType=to Piwigo - unsupported file type (" .. fileType .. LOC "$$$/Piwigo/PiwigoAPI/CheckFileSettingsPublishing=). Check file settings in Publishing Manager.")
        return callStatus
    end
    table.insert(params, {
        name = "image",
        filePath = exportFilename,
        fileName = LrPathUtils.leafName(exportFilename),
        contentType = contentType
    })

    local uploadSuccess = false
    -- Build multipart POST request to pwg.images.addSimple


    local status, statusDes
    local httpResponse, httpHeaders = LrHttp.postMultipart(propertyTable.pwurl, params, {
        headers = {
            field = "Cookie",
            --value = propertyTable.cookies
            value = propertyTable.SessionCookie
        }
    })

    if httpHeaders.status == 201 or httpHeaders.status == 200 then
        local response = PiwigoAPI.decodeJsonTolerant(httpResponse)
        if not response then
            log:info("PiwigoAPI.updateGallery - params \n" .. utils.serialiseForLog(params))
            log:info("PiwigoAPI.updateGallery - httpHeaders\n" .. utils.serialiseForLog(httpHeaders))
            log:info("PiwigoAPI.updateGallery - httpResponse\n" .. utils.serialiseForLog(httpResponse))
            -- Detect Piwigo server-side file type rejection (die() responses, not JSON)
            local rawResponse = tostring(httpResponse):lower()
            if rawResponse:find("forbidden file type") or rawResponse:find("unexpected file type") then
                callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UploadRejectedByPiwigo=Upload rejected by Piwigo server - file type not allowed"
                LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotUpload=Cannot upload" .. " " .. LrPathUtils.leafName(exportFilename) ..
                    " " .. LOC "$$$/Piwigo/PiwigoAPI/PiwigoServerRejected=to Piwigo — the server rejected this file type.\n\n" ..
                    LOC "$$$/Piwigo/PiwigoAPI/AllowVideoUploadsConfigureColon=To allow video uploads, configure your Piwigo server:\n" ..
                    LOC "$$$/Piwigo/PiwigoAPI/EditLocalConfigConfig=1. Edit local/config/config.inc.php\n" ..
                    LOC "$$$/Piwigo/PiwigoAPI/AddConfUploadForm=2. Add: $conf['upload_form_all_types'] = true;\n" ..
                    LOC "$$$/Piwigo/PiwigoAPI/AddVideoExtensionsConf=3. Add video extensions to $conf['file_ext']")
            else
                local why = describeUndecodableReply(httpResponse)
                callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UploadFailedInvalidJson=Upload failed - Invalid JSON response" .. " - " .. why
                LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotUpload=Cannot upload" .. " " .. LrPathUtils.leafName(exportFilename) ..
                    " " .. LOC "$$$/Piwigo/PiwigoAPI/PiwigoInvalidJsonResponse=to Piwigo - Invalid JSON response" .. " - " .. why)
            end
            return callStatus
        end
        if response and response.stat == "ok" then
            callStatus.remoteid = response.result.image_id
            callStatus.remoteurl = response.result.url
            callStatus.status = true
            callStatus.statusMsg = ""

            -- finalise upload via pwg.images.uploadCompleted
            params = { {
                name = "method",
                value = "pwg.images.uploadCompleted"
            }, {
                name = "image_id",
                value = tostring(callStatus.remoteid)
            }, {
                name = "pwg_token",
                value = propertyTable.token
            }, {
                name = "category_id",
                value = metaData.Albumid
            } }
            local headers = {}
            if propertyTable.cookieHeader ~= nil then
                headers = {
                    ["Cookie"] = propertyTable.cookieHeader
                }
            end
            local getResponse = httpGet(propertyTable.pwurl, params, headers)
            if getResponse.errorMessage or (not getResponse.response) then
                log:info("PiwigoAPI.updateGallery - params \n" .. utils.serialiseForLog(params))
                log:info("PiwigoAPI.updateGallery - getResponse\n" .. utils.serialiseForLog(getResponse))
                callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/CannotFinaliseUpload=Cannot finalise upload" .. " - " .. metaData.fileName .. " " .. LOC "$$$/Piwigo/PiwigoAPI/Piwigo3=to Piwigo" .. " - " ..
                    (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error")
                LrDialogs.message(callStatus.statusMsg)
                return callStatus
            else
                if getResponse.status == "ok" then
                    callStatus.status = true
                    uploadSuccess = true
                    if formatChanged then
                        -- never alters callStatus.status: an alignment failure must not fail the publish
                        -- "unsupported": no companion able to align ; "failed": it tried and could not
                        callStatus.formatAlign = "unsupported"
                        if PiwigoAPI.getFormatAlignSupport(propertyTable) then
                            local alignStatus = PiwigoAPI.alignImageFormat(propertyTable, callStatus.remoteid)
                            if alignStatus.status and alignStatus.aligned then
                                callStatus.formatAlign = "aligned"
                            elseif alignStatus.status and alignStatus.reason == "already" then
                                -- false positive of remoteFormatDiffers: nothing to align
                                callStatus.formatAlign = nil
                            else
                                callStatus.formatAlign = "failed"
                                if type(propertyTable._formatAlignStats) == "table" then
                                    propertyTable._formatAlignStats.failed = propertyTable._formatAlignStats.failed + 1
                                end
                                log:info("PiwigoAPI.updateGallery - format alignment failed for image " ..
                                    tostring(callStatus.remoteid) .. ": " .. tostring(alignStatus.statusMsg) ..
                                    " / " .. tostring(alignStatus.reason))
                            end
                        else
                            -- counted here (not by the caller) so the video stack (vtk_core) is counted too
                            if type(propertyTable._formatAlignStats) == "table" then
                                propertyTable._formatAlignStats.unsupported = propertyTable._formatAlignStats.unsupported + 1
                            end
                            log:info("PiwigoAPI.updateGallery - companion cannot align formats, image " ..
                                tostring(callStatus.remoteid) .. " keeps its old file extension on Piwigo")
                        end
                    end
                else
                    log:info("PiwigoAPI.updateGallery - params \n" .. utils.serialiseForLog(params))
                    callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/CannotFinaliseUpload=Cannot finalise upload" .. " - " .. metaData.fileName .. " " .. LOC "$$$/Piwigo/PiwigoAPI/Piwigo3=to Piwigo" .. " - " ..
                        (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error")
                    LrDialogs.message(callStatus.statusMsg)
                    return callStatus
                end
            end
        else
            log:info("PiwigoAPI.updateGallery - params \n" .. utils.serialiseForLog(params))
            log:info("PiwigoAPI.updateGallery - httpHeaders\n" .. utils.serialiseForLog(httpHeaders))
            log:info("PiwigoAPI.updateGallery - httpResponse\n" .. utils.serialiseForLog(httpResponse))
        end
    end
    if not (uploadSuccess) then
        if httpHeaders.error then
            statusDes = httpHeaders.error.name or ""
            status = httpHeaders.error.errorCode
        else
            statusDes = httpHeaders.statusDes or ""
            status = httpHeaders.status
        end
        status = tostring(status or "?")
        local netErr = describeNetworkError(httpHeaders)
        if netErr then
            statusDes = netErr .. " (" .. tostring(propertyTable.host) .. ")"
        end
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotUpload=Cannot upload" .. " - " .. metaData.fileName .. " " .. LOC "$$$/Piwigo/PiwigoAPI/Piwigo3=to Piwigo" .. " - " .. status, statusDes)
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/CannotUpload=Cannot upload" .. " - " .. metaData.fileName .. " " .. LOC "$$$/Piwigo/PiwigoAPI/Piwigo3=to Piwigo" .. " - " .. status .. ", " .. statusDes
    end
    return callStatus
end

-- *************************************************
function PiwigoAPI.updateMetadata(propertyTable, lrPhoto, metaData)
    -- update metadata of photo on Piwigo
    local callStatus = {}
    callStatus.status = false
    local rv
    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiUpdatemetadataCannotConnect=PiwigoAPI:updateMetadata - cannot connect to piwigo"
        return callStatus
    end
    -- check role is admin level
    if propertyTable.userStatus ~= "webmaster" then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UserNeedsWebmasterRole=User needs webmaster role on piwigo gallery at" .. " " .. propertyTable.host ..
            " " .. LOC "$$$/Piwigo/PiwigoAPI/UpdateMetadata=to update metadata"
        return callStatus
    end
    if metaData.Remoteid ~= "" then
        local rtnStatus = PiwigoAPI.checkPhoto(propertyTable, metaData.Remoteid)
        if not rtnStatus.status then
            log:info("PiwigoAPI.updateMetadata - checking for existing photo with remoteid " .. metaData.Remoteid)
            callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiUpdatemetadataCannotLocate=PiwigoAPI.updateMetadata - cannot locate image" .. " " .. metaData.Remoteid ..
                " " .. LOC "$$$/Piwigo/PiwigoAPI/PiwigoCannotUpdateMetadata=on Piwigo - cannot update metadata"
            return callStatus
        end
    else
        log:info("PiwigoAPI.updateMetadata - checking for existing photo with remoteid " .. metaData.Remoteid)
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiUpdatemetadataMissingPiwigo=PiwigoAPI.updateMetadata - missing Piwigo image ID - cannot update metadata"
        return callStatus
    end

    -- sanity check metadata
    metaData.Creator = metaData.Creator or ""
    metaData.Title = metaData.Title or ""
    metaData.Caption = metaData.Caption or ""
    metaData.dateCreated = metaData.dateCreated or ""
    metaData.tagString = metaData.tagString or ""
    -- parameters for POST

    local params = { {
        name = "method",
        value = "pwg.images.setInfo"
    }, {
        name = "image_id",
        value = tostring(metaData.Remoteid)
    }, {
        name = "single_value_mode",
        value = "replace"
    }, -- force metadata to be replaced rather than appended
        {
            name = "multiple_value_mode",
            value = "replace"
        }, -- force tags to be replaced rather than appended
        {
            name = "pwg_token",
            value = propertyTable.token
        } }

    if metaData.Title and metaData.Title ~= "" then
        table.insert(params, {
            name = "name",
            value = metaData.Title
        })
    end
    if metaData.Creator and metaData.Creator ~= "" then
        table.insert(params, {
            name = "author",
            value = metaData.Creator
        })
    end
    if metaData.dateCreated and metaData.dateCreated ~= "" then
        table.insert(params, {
            name = "date_creation",
            value = metaData.dateCreated
        })
    end
    if metaData.Caption and metaData.Caption ~= "" then
        table.insert(params, {
            name = "comment",
            value = metaData.Caption
        })
    end

    -- GPS coordinates
    if metaData.latitude and metaData.longitude then
        table.insert(params, {
            name = "latitude",
            value = tostring(metaData.latitude)
        })
        table.insert(params, {
            name = "longitude",
            value = tostring(metaData.longitude)
        })
    end

    -- keywords
    if metaData.tagString and metaData.tagString ~= "" then
        -- convert tagString to list of tagIDS
        if not (propertyTable.tagTable) then
            -- get list of all tagIDs if not already available
            rv, propertyTable.tagTable = PiwigoAPI.getTagList(propertyTable)
            if not rv then
                callStatus.statusMsg = LOC "$$$/Piwigo/PublishTaskImageProcessing/PiwigoapiUpdatemetadataCannotGet=PiwigoAPI:updateMetadata - cannot get taglist from Piwigo"
                return callStatus
            end
            utils.buildTagIndex(propertyTable)
        end
        local tagIdList, missingTags = utils.tagsToIds(propertyTable, metaData.tagString)

        if #missingTags > 0 then
            -- need to create tags for missingTags
            local rv, newTags = PiwigoAPI.createTags(propertyTable, missingTags)
            if rv then
                -- add new tags to image's tag id list
                tagIdList = tagIdList .. "," .. utils.tabletoString(newTags, ",")
            end
        end

        if tagIdList and tagIdList ~= "" then
            table.insert(params, {
                name = "tag_ids",
                value = tagIdList
            })
        end
    end

    -- now update Piwigo
    local postResponse = PiwigoAPI.httpPostMultiPart(propertyTable, params)
    if not postResponse.status then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UnableSetMetadata=Unable to set metadata" .. " - " .. postResponse.statusMsg
        return callStatus
    end
    callStatus.status = true
    return callStatus
end

-- *************************************************
function PiwigoAPI.deletePhoto(propertyTable, pwCatID, pwImageID, callStatus)
    -- delete image from piwigo via pwg.images.delete
    callStatus.status = false
    local rv
    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiDeletephotoCannotConnect=PiwigoAPI:deletePhoto - cannot connect to piwigo"
        return callStatus
    end
    if pwImageID == "" then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiDeletephotoMissingPiwigo=PiwigoAPI:deletePhoto - missing Piwigo image ID - cannot delete photo"
        return callStatus
    end
    local params = { {
        name = "method",
        value = "pwg.images.delete"
    }, {
        name = "image_id",
        value = tostring(pwImageID)
    }, {
        name = "pwg_token",
        value = propertyTable.token
    } }

    local httpResponse, httpHeaders = LrHttp.postMultipart(propertyTable.pwurl, params, {
        headers = {
            field = "Cookie",
            --value = propertyTable.cookies
            value = propertyTable.SessionCookie
        }
    })

    local body
    if httpResponse then
        body = PiwigoAPI.decodeJsonTolerant(httpResponse)
    end

    if httpHeaders.status == 201 or httpHeaders.status == 200 then
        if body and body.stat == "ok" then
            callStatus.status = true
            callStatus.statusMsg = ""
        else
            log:info("PiwigoAPI.deletePhoto - propertyTable \n " ..
                utils.serialiseForLog(utils.anonymisePropertyTable(propertyTable)))
            log:info("PiwigoAPI.deletePhoto - params \n" .. utils.serialiseForLog(params))
            log:info("PiwigoAPI.deletePhoto - httpResponse \n" .. utils.serialiseForLog(httpResponse))
            log:info("PiwigoAPI.deletePhoto - httpHeaders \n" .. utils.serialiseForLog(httpHeaders))
            callStatus.status = false
            callStatus.statusMsg = replyFailureMessage(body, httpResponse, httpHeaders)
        end
    else
        log:info("PiwigoAPI.deletePhoto - propertyTable \n " ..
            utils.serialiseForLog(utils.anonymisePropertyTable(propertyTable)))
        log:info("PiwigoAPI.deletePhoto - params \n" .. utils.serialiseForLog(params))
        log:info("PiwigoAPI.deletePhoto - httpResponse \n" .. utils.serialiseForLog(httpResponse))
        log:info("PiwigoAPI.deletePhoto - httpHeaders \n" .. utils.serialiseForLog(httpHeaders))
        callStatus.status = false
        callStatus.statusMsg = replyFailureMessage(body, httpResponse, httpHeaders)
    end
    return callStatus
end

-- *************************************************
function PiwigoAPI.pwImagesSetRank(publishSettings, categoryId, imageIdSequence)
    -- Set the display rank (sort order) of images within a Piwigo album
    -- pwg.images.setRank expects image_id as an array (WS_PARAM_FORCE_ARRAY).
    -- We therefore send repeated image_id[] form fields in the order Lightroom provides.

    log:info("PiwigoAPI.pwImagesSetRank - category " .. tostring(categoryId) ..
        ", " .. #imageIdSequence .. " images")

    local callStatus = {}
    callStatus.status = false
    callStatus.statusMsg = ""

    if not categoryId or #imageIdSequence == 0 then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwimagessetrankMissingCategoryid=PiwigoAPI.pwImagesSetRank - missing categoryId or empty sequence"
        return callStatus
    end

    local rv
    -- check connection to piwigo
    rv = PiwigoAPI.login(publishSettings)
    if not rv then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwimagessetrankCannotConnect=PiwigoAPI.pwImagesSetRank - cannot connect to piwigo"
        return callStatus
    end

    -- check role is admin level
    if publishSettings.userStatus ~= "webmaster" then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwimagessetrankUserNeeds=PiwigoAPI.pwImagesSetRank - User needs webmaster role on piwigo gallery at" .. " " ..
            publishSettings.host .. " " .. LOC "$$$/Piwigo/PiwigoAPI/SetPhotoSortOrder=to set photo sort order"
        return callStatus
    end

    local params = { {
        name = "method",
        value = "pwg.images.setRank"
    }, {
        name = "category_id",
        value = tostring(categoryId)
    } }

    -- Add ordered image ids as array entries: image_id[]=123&image_id[]=456...
    local validIdCount = 0
    for _, id in ipairs(imageIdSequence) do
        local n = tonumber(id)
        if n and n > 0 then
            table.insert(params, {
                name = "image_id[]",
                value = tostring(math.floor(n))
            })
            validIdCount = validIdCount + 1
        end
    end

    if validIdCount == 0 then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwimagessetrankNoValid=PiwigoAPI.pwImagesSetRank - no valid positive image IDs in sequence"
        return callStatus
    end

    local postResponse = PiwigoAPI.httpPostMultiPart(publishSettings, params)

    if postResponse.status then
        callStatus.status = true
        log:info("PiwigoAPI.pwImagesSetRank - success for category " .. tostring(categoryId))
    else
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwimagessetrank=PiwigoAPI.pwImagesSetRank" .. " - " .. (postResponse.statusMsg or LOC "$$$/Piwigo/PiwigoAPI/UnknownError2=unknown error")
        log:info(callStatus.statusMsg)
    end

    return callStatus
end

-- *************************************************
function PiwigoAPI.pwCheckComments(publishSettings)
    -- check if Piwigo has comments enabled
    -- use pwg.userComments.getList
    log:info("PiwigoAPI.pwCheckComments")
    local rv
    -- check connection to piwigo
    rv = PiwigoAPI.login(publishSettings)
    if not rv then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcheckcommentsCannotConnect=PiwigoAPI.pwCheckComments - cannot connect to piwigo")
        return nil
    end

    -- check role is admin level
    if publishSettings.userStatus ~= "webmaster" then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiPwcheckcommentsUserNeeds=PiwigoAPI.pwCheckComments - user needs webmaster role" .. " ")
        return nil
    end

    local callStatus = {}
    local pwCommentsEnabled = false
    callStatus = PiwigoAPI.getCommentInfos(publishSettings)
    if callStatus.status then
        if callStatus.commentsEnabled then
            pwCommentsEnabled = true
        end
    end

    return pwCommentsEnabled
end

-- *************************************************
function PiwigoAPI.getComments(publishSettings, metaData)
    -- get comments for photo from Piwigo


    local rv
    -- check connection to piwigo
    rv = PiwigoAPI.login(publishSettings)
    if not rv then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiGetcommentsCannotConnect=PiwigoAPI.getComments - cannot connect to piwigo")
        return nil
    end

    -- check role is admin level
    if publishSettings.userStatus ~= "webmaster" then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiGetcommentsUserNeeds=PiwigoAPI.getComments - user needs webmaster role" .. " ")
        return nil
    end


    local remoteId = metaData.remoteId
    local rtnStatus = PiwigoAPI.checkPhoto(publishSettings, remoteId)

    local rtnComments = {}
    if rtnStatus.status then
        local imageDets = rtnStatus.imageDets
        rtnComments = imageDets.comments
    end

    return rtnComments
end

-- *************************************************
function PiwigoAPI.addComment(publishSettings, metaData)
    log:info("PiwigoAPI.addComment")
    -- use pwg.images.addComment
    local rv
    -- check connection to piwigo
    --if not (publishSettings.Connected) then
    log:info("PiwigoAPI.addComment - PiwigoAPI.login")
    rv = PiwigoAPI.login(publishSettings)
    if not rv then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiAddcommentCannotConnect=PiwigoAPI.addComment - cannot connect to piwigo")
        return false
    end
    --end

    -- get antispam token from image details (unique for each image)
    local rtnStatus = PiwigoAPI.checkPhoto(publishSettings, metaData.remoteId)
    if not rtnStatus.status then
        log:info("PiwigoAPI.addComment - unanble to retrieve token\n" ..
            utils.serialiseForLog(utils.anonymisePropertyTable(publishSettings)))
        return false
    end
    local imageDets = rtnStatus.imageDets

    if (not imageDets.comment_post) then
        log:info("PiwigoAPI.addComment - metaData\n" .. utils.serialiseForLog(imageDets))
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/UnableAddCommentComments=Unable to add comment - are comments enabled on" .. " " .. publishSettings.host .. "?")
        return false
    end
    local author = imageDets.comment_post.author or ""
    local key = imageDets.comment_post.key or ""

    -- sanity check metaData
    if utils.nilOrEmpty(metaData.remoteId) then
        log:info("PiwigoAPI.addComment - metaData\n" .. utils.serialiseForLog(metaData))
        return false
    end
    if utils.nilOrEmpty(metaData.comment) then
        log:info("PiwigoAPI.addComment - metaData\n" .. utils.serialiseForLog(metaData))
        return false
    end
    if utils.nilOrEmpty(author) then
        log:info("PiwigoAPI.addComment - missing author\n" ..
            utils.serialiseForLog(utils.anonymisePropertyTable(publishSettings)))
        return false
    end
    if utils.nilOrEmpty(key) then
        log:info("PiwigoAPI.addComment - missing key\n" ..
            utils.serialiseForLog(utils.anonymisePropertyTable(publishSettings)))
        return false
    end
    -- Piwigo antispam forces a delay between the key being created and used
    -- Extract delay from key
    local ts, delay = key:match("^([^:]+):([^:]+):")
    delay = tonumber(delay)
    if not delay then
        log:info("PiwigoAPI.addComment - unexpected ephemeral key format\n" .. utils.serialiseForLog(imageDets))
        return false
    end
    local sleepSeconds = math.ceil(delay) + 1
    LrTasks.sleep(sleepSeconds)

    -- now update Piwigo
    local params = {
        { name = "method",   value = "pwg.images.addComment" },
        { name = "image_id", value = tostring(metaData.remoteId) },
        { name = "author",   value = author },
        { name = "content",  value = metaData.comment },
        { name = "key",      value = key },
    }

    local postResponse = PiwigoAPI.httpPostMultiPart(publishSettings, params)
    if not postResponse.status then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/UnableAddComment=Unable to add comment" .. " - " .. postResponse.statusMsg)
        return false
    end
    LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CommentAddedPiwigo=Comment added to Piwigo" .. postResponse.statusMsg)
    return true
end

-- *************************************************
local function createSpecialCollections(context, propertyTable)
    -- create special collections to allow photos to be published to Piwigo albums with sub albums
    -- for each publishedCollectionSet look for child collection with name format
    -- [Photos in collectionname]
    -- if missing, create it using the same remoteId as the publishedCollectionSet uses
    -- context: the caller's LrFunctionContext, which owns the progress scope (removed if an error is raised)

    log:info("PiwigoAPI.specialCollections")

    local catalog = LrApplication.activeCatalog()
    local allSets = {}

    -- getPublishService to get reference to this publish service - returned in propertyTable._service
    local rv, publishService = PiwigoAPI.getPublishService(propertyTable)
    if not rv then
        LrErrors.throwUserError(
            LOC "$$$/Piwigo/PiwigoAPI/ErrorPiwigoapiSpecialcollectionsCannot=Error in PiwigoAPI.specialCollections: Cannot find Piwigo publish service for host/user.")
        return false
    end
    publishService = propertyTable._service
    if not publishService then
        LrErrors.throwUserError(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiSpecialcollectionsPiwigoPublish=PiwigoAPI.specialCollections: Piwigo publish service is nil.")
        return false
    end

    -- get all publishedcollectionsets in this publish service
    utils.recursePubCollectionSets(publishService, allSets)
    if #allSets == 0 then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CreateSpecialCollections=Create Special Collections", LOC "$$$/Piwigo/PiwigoAPI/NoCollectionSetsFound=No collection sets found so no special collections created")
        return false
    end
    local progressScope = LrProgressScope {
        title = LOC "$$$/Piwigo/PiwigoAPI/CreateSpecialCollections=Create Special Collections" .. "...",
        caption = LOC "$$$/Piwigo/PiwigoAPI/Starting=Starting" .. "...",
        functionContext = context
    }

    for s, thisSet in pairs(allSets) do
        progressScope:setPortionComplete(s, #allSets)
        progressScope:setCaption(LOC "$$$/Piwigo/PiwigoAPI/Processing=Processing" .. " " .. s .. " of " .. #allSets .. " " .. LOC "$$$/Piwigo/PiwigoAPI/CollctionSets=collction sets")
        local remoteId = thisSet:getRemoteId()
        local name = thisSet:getName()
        local scName = PiwigoAPI.buildSpecialCollectionName(name)
        log:info("Processing collection set " .. thisSet:getName() .. ", " .. scName .. ", remoteId " ..
            tostring(remoteId))
        local scColl = PiwigoAPI.createPublishCollection(catalog, publishService, propertyTable, scName, remoteId,
            thisSet)
        if scColl == nil then
            LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/FailedCreateSpecialCollection=Failed to create special collection for" .. " " .. name, "", "warning")
        end
    end

    progressScope:done()
    LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CreateSpecialCollections=Create Special Collections", string.format(LOC "$$$/Piwigo/PiwigoAPI/SCollectionSetsProcessed=%s collection sets processed", #allSets))
    return true
end

-- *************************************************
function PiwigoAPI.specialCollections(propertyTable)
    local rv
    LrFunctionContext.callWithContext("createSpecialCollections", function(context)
        rv = createSpecialCollections(context, propertyTable)
    end)
    return rv
end

-- *************************************************
function PiwigoAPI.setAlbumCover(publishService)
    -- Set album cover on Piwigo Album

    log:info("PiwigoAPI.setAlbumCover")
    log:info("publishservice" .. publishService:getName())
    local catalog = LrApplication.activeCatalog()
    local publishSettings = publishService:getPublishSettings()
    log:info("publishSettings\n" .. utils.serialiseForLog(utils.anonymisePropertyTable(publishSettings)))

    if not publishSettings then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiSetalbumcoverTFind=PiwigoAPI.setAlbumCover - Can't find PublishSettings for this publish collection", "",
            "warning")
        return false
    end
    local selPhotos = catalog:getTargetPhotos()
    local sources = catalog:getActiveSources()
    if utils.nilOrEmpty(selPhotos) then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PleaseSelectPhotoSet=Please select a photo to set as album cover", "", "warning")
        return false
    end
    if #selPhotos > 1 then
        LrDialogs.message(
            LOC "$$$/Piwigo/PiwigoAPI/PleaseSelectSinglePhoto=Please select a single photo to set as album cover (" .. #selPhotos .. " " .. LOC "$$$/Piwigo/PiwigoAPI/CurrentlySelected=currently selected)", "",
            "warning")
        return false
    end

    -- we now have a single photo.
    local selPhoto = selPhotos[1]
    log:info("Selected photo is " .. selPhoto.localIdentifier)

    -- is source a LrPublishedCollection or LrPublishedCollectionSet in selected published service
    local useService = nil
    local useSource = nil
    local catId = nil
    for s, source in pairs(sources) do
        if source:type() == "LrPublishedCollection" or source:type() == "LrPublishedCollectionSet" then
            log:info("Source " .. s .. " is " .. source:getName())
            local thisService = source:getService()
            if thisService:getName() == publishService:getName() then
                useService = thisService
                useSource = source
                catId = source:getRemoteId()
                break
            end
        end
    end
    if not useService then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PleaseSelectPhoto=Please select a photo in the selected publish service (" .. publishService:getName() .. ")",
            "", "warning")
        return false
    end
    if not useSource then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PleaseSelectPhoto=Please select a photo in the selected publish service (" .. publishService:getName() .. ")",
            "", "warning")
        return false
    end
    if not catId then
        LrDialogs.message(
            LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiSetalbumcoverTFind2=PiwigoAPI.setAlbumCover - Can't find Piwigo album ID for remoteId for this publish collection", "",
            "warning")
        return false
    end
    log:info("Source is " .. useSource:getName())
    -- is photo in that source
    -- if so then we can set it as reference photo for album on Piwigo
    -- find publised photo in this collection / set
    local thisPubPhoto = utils.findPhotoInCollectionSet(useSource, selPhoto)
    if not thisPubPhoto then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiSetalbumcoverTFind3=PiwigoAPI.setAlbumCover - Can't find this photo in collection set or collections", "",
            "warning")
        return false
    end
    local remoteId = thisPubPhoto:getRemoteId()
    if not remoteId then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiSetalbumcoverTFind4=PiwigoAPI.setAlbumCover - Can't find Piwigo photo ID for this photo", "", "warning")
        return false
    end
    -- get reference to this photo in useSource to get remoteId

    log:info("useService is " .. useService:getName())
    local result = LrDialogs.confirm(LOC "$$$/Piwigo/PiwigoAPI/SetPiwigoAlbumCover=Set Piwigo Album Cover",
        LOC "$$$/Piwigo/PiwigoAPI/SetSelectPhotoCover=Set select photo as cover photo for" .. " " .. useSource:getName() .. "?", "Ok", LOC "$$$/Piwigo/PiwigoAPI/Cancel=Cancel")
    if result ~= 'ok' then
        return false
    end

    log:info("Setting  photo " .. remoteId .. " as cover for " .. catId)
    -- set as the representative photo for an album.
    -- the Piwigo web service doesn't require that the photo belongs to the album but this function does
    -- use pwg.categories.setRepresentative(categoryId, photoId), POST only, Admin only

    local rv

    -- check connection to piwigo
    rv = PiwigoAPI.login(publishSettings)
    if not rv then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiSetalbumcoverCannotConnect=PiwigoAPI.setAlbumCover - cannot connect to piwigo")
        return false
    end

    -- check role is admin level
    if publishSettings.userStatus ~= "webmaster" then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/UserNeedsWebmasterRole=User needs webmaster role on piwigo gallery at" .. " " .. publishSettings.host ..
            " " .. LOC "$$$/Piwigo/PiwigoAPI/SetAlbumCover=to set album cover")
        return false
    end

    -- now update Piwigo
    local params = { {
        name = "method",
        value = "pwg.categories.setRepresentative"
    }, {
        name = "category_id",
        value = catId
    }, {
        name = "image_id",
        value = remoteId
    } }
    local postResponse = PiwigoAPI.httpPostMultiPart(publishSettings, params)

    if not postResponse.status then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/UnableSetCoverPhoto=Unable to set cover photo" .. " - " .. postResponse.statusMsg)
        return false
    end

    return true
end

-- *************************************************
function PiwigoAPI.getTagList(propertyTable)
    -- return table of all tags on Piwigo
    -- return as allTags

    local rv
    -- check connection to piwigo
    rv = PiwigoAPI.login(propertyTable)
    if not rv then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiGettaglistCannotConnect=PiwigoAPI.getTagList - cannot connect to piwigo")
        return false
    end
    local callStatus = PiwigoAPI.checkAdmin(propertyTable)
    if not callStatus.status then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UserNeedsWebmasterRole=User needs webmaster role on piwigo gallery at" .. " " ..
            propertyTable.host .. " " .. LOC "$$$/Piwigo/PiwigoAPI/DownloadAllTags=to download all tags"
        return false
    end
    local Params = { -- { name = "method", value = "pwg.tags.getList"},
        {
            name = "method",
            value = "pwg.tags.getAdminList"
        } }
    -- build headers to include cookies from pwConnect call
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end
    local getResponse = httpGet(propertyTable.pwurl, Params, headers)
    if getResponse.errorMessage or (not getResponse.response) then
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiGettaglistCannotGet=PiwigoAPI.getTagList - cannot get tag list from Piwigo" .. " -",
            (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"))
        return false
    end
    if getResponse.status == "ok" then
        local allTags = getResponse.response.result.tags
        propertyTable.tagTable = allTags
        return true, allTags
    else
        LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/PiwigoapiGettaglistCannotGet=PiwigoAPI.getTagList - cannot get tag list from Piwigo" .. " -",
            (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"))
        return false
    end
end

-- *************************************************
function PiwigoAPI.createTags(propertyTable, missingTags)
    -- create a Piwigo tag for each entry in missingTags using pwg.tags.add
    -- return comma speparated list of created id
    -- update propertyTable.allTags

    local rv
    local createdTagIds = {}
    if #missingTags == 0 then
        return false, createdTagIds
    end
    local callStatus = PiwigoAPI.checkAdmin(propertyTable)
    if not callStatus.status then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UserNeedsWebmasterRole=User needs webmaster role on piwigo gallery at" .. " " .. propertyTable.host .. " " .. LOC "$$$/Piwigo/PiwigoAPI/AddTags=to add tags"
        return false, createdTagIds
    end

    for _, tagString in pairs(missingTags) do
        local Params = { {
            name = "method",
            value = "pwg.tags.add"
        }, {
            name = "name",
            value = tagString
        } }

        -- build headers to include cookies from pwConnect call
        local headers = {}
        if propertyTable.cookieHeader ~= nil then
            headers = {
                ["Cookie"] = propertyTable.cookieHeader
            }
        end
        local getResponse = httpGet(propertyTable.pwurl, Params, headers)
        if getResponse.errorMessage or (not getResponse.response) then
            LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotAddTag=Cannot add tag" .. " " .. tagString .. " " .. LOC "$$$/Piwigo/PiwigoAPI/Piwigo3=to Piwigo" .. " -",
                (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"))
        else
            if getResponse.status == "ok" then
                local tagID = getResponse.response.result.id
                table.insert(createdTagIds, tagID)
            else
                LrDialogs.message(LOC "$$$/Piwigo/PiwigoAPI/CannotAddTag=Cannot add tag" .. " " .. tagString .. " " .. LOC "$$$/Piwigo/PiwigoAPI/Piwigo3=to Piwigo" .. " -",
                    (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError=Unknown error"))
            end
        end
    end

    -- refresh cached tag list
    rv, propertyTable.tagTable = PiwigoAPI.getTagList(propertyTable)
    utils.buildTagIndex(propertyTable)
    return true, createdTagIds
end

-- *************************************************
function PiwigoAPI.httpPostMultiPart(propertyTable, params)
    -- generic function to call LrHttp.PostMultiPart
    -- LrHttp.postMultipart( url, content, headers, timeout, callbackFn, suppressFormData )
    local postResponse = {}
    local postHeaders = {}
    local sendHeaders = {
        field = "Cookie",
        value = propertyTable.SessionCookie
    }

    local method = ""
    for _, p in ipairs(params) do
        if p.name == "method" then method = tostring(p.value) end
    end

    local httpResponse, httpHeaders = LrHttp.postMultipart(propertyTable.pwurl, params, {
        headers = sendHeaders
    })

    -- Transport-level failure (no HTTP status at all, e.g. WinHTTP 12032 "operation must be retried"
    -- on a keep-alive connection closed by the server): retry once. Not for addComment, which is
    -- not idempotent; the other callers replace values and can safely be sent twice.
    if not (httpHeaders and httpHeaders.status) and method ~= "pwg.images.addComment" then
        local errName = httpHeaders and httpHeaders.error and httpHeaders.error.name or LOC "$$$/Piwigo/PiwigoAPI/NoResponse=no response"
        log:info("PiwigoAPI.httpPostMultiPart - " .. method .. " transport error (" ..
            tostring(errName):gsub("%s+$", "") .. "), retrying once")
        LrTasks.sleep(1)
        httpResponse, httpHeaders = LrHttp.postMultipart(propertyTable.pwurl, params, {
            headers = sendHeaders
        })
    end

    local body
    if httpResponse then
        body = PiwigoAPI.decodeJsonTolerant(httpResponse)
    end
    if httpHeaders then
        postHeaders.status = httpHeaders.status
        postHeaders.statusDesc = (httpHeaders and (httpHeaders.statusDes or httpHeaders.statusDesc)) or ""
    end
    if not body then
        log:info("PiwigoAPI.httpPostMultiPart - params\n" .. utils.serialiseForLog(params))
        log:info("PiwigoAPI.httpPostMultiPart - sendHeaders\n" .. utils.serialiseForLog(sendHeaders))
        log:info("PiwigoAPI.httpPostMultiPart - httpResponse \n" .. utils.serialiseForLog(httpResponse))
        log:info("PiwigoAPI.httpPostMultiPart - httpHeaders \n" .. utils.serialiseForLog(httpHeaders))
        postResponse.status = false
        if postHeaders.status then
            -- an HTTP reply that is not JSON (#50): HTTP status first, as before, then what was received
            postResponse.statusMsg = tostring(postHeaders.status) .. " - " .. tostring(postHeaders.statusDesc) ..
                " - " .. describeUndecodableReply(httpResponse)
        else
            -- no HTTP status: network error reported by LrHttp (httpHeaders.error)
            local netErr = httpHeaders and httpHeaders.error or {}
            postResponse.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/NetworkError=Network error" .. " " .. tostring(netErr.nativeCode or netErr.errorCode or "?") ..
                " - " .. (tostring(netErr.name or LOC "$$$/Piwigo/PiwigoAPI/NoResponseFromServer=no response from server"):gsub("%s+$", ""))
        end
        return postResponse
    end
    if httpHeaders.status == 201 or httpHeaders.status == 200 then
        if body and body.stat == "ok" then
            postResponse.status = true
            postResponse.statusMsg = ""
            postResponse.result = body.result
        else
            log:info("PiwigoAPI.httpPostMultiPart - params\n" .. utils.serialiseForLog(params))
            log:info("PiwigoAPI.httpPostMultiPart - sendHeaders\n" .. utils.serialiseForLog(sendHeaders))
            log:info("PiwigoAPI.httpPostMultiPart - httpResponse \n" .. utils.serialiseForLog(httpResponse))
            log:info("PiwigoAPI.httpPostMultiPart - httpHeaders \n" .. utils.serialiseForLog(httpHeaders))
            postResponse.status = false
            postResponse.statusMsg = (body and body.message) or ""
        end
    else
        log:info("PiwigoAPI.httpPostMultiPart - params\n" .. utils.serialiseForLog(params))
        log:info("PiwigoAPI.httpPostMultiPart - sendHeaders\n" .. utils.serialiseForLog(sendHeaders))
        log:info("PiwigoAPI.httpPostMultiPart - httpResponse \n" .. utils.serialiseForLog(httpResponse))
        log:info("PiwigoAPI.httpPostMultiPart - httpHeaders \n" .. utils.serialiseForLog(httpHeaders))
        postResponse.status = false
        postResponse.statusMsg = (body and body.message) or ""
    end
    return postResponse
end

-- *************************************************
function PiwigoAPI.createHeaders(propertyTable)
    return { {
        field = 'pwg_token',
        value = propertyTable.token
    }, {
        field = 'Accept',
        value = 'application/json'
    }, {
        field = 'Content-Type',
        value = 'application/json'
    } }
end

-- *************************************************
function PiwigoAPI.createHeadersForMultipart(propertyTable)
    return { {
        field = 'pwg_token',
        value = propertyTable.token
    }, {
        field = 'Accept',
        value = 'application/json'
    } }
end

-- *************************************************
function PiwigoAPI.createHeadersForMultipartPut(propertyTable, boundary, length)
    return { {
        field = 'pwg_token',
        value = propertyTable.token
    }, {
        field = 'Accept',
        value = 'application/json'
    }, {
        field = 'Content-Type',
        value = 'multipart/form-data;boundary="' .. boundary .. '"'
    }, {
        field = 'Content-Length',
        value = length
    } }
end

-- *************************************************
local function extractPluginsFromResponse(response)
    if not response or response.status ~= "ok" or not response.response or not response.response.result then
        return nil
    end

    local responseResult = response.response.result
    if type(responseResult) ~= "table" then
        return nil
    end
    if responseResult.plugins and type(responseResult.plugins) == "table" then
        return responseResult.plugins
    end
    if #responseResult > 0 then
        return responseResult
    end
    return nil
end

-- *************************************************
local function ensureWsUrlFromHost(effectivePT, originalPT)
    if not effectivePT then
        return false
    end
    if not utils.nilOrEmpty(effectivePT.pwurl) then
        return true
    end
    if utils.nilOrEmpty(effectivePT.host) then
        return false
    end

    effectivePT.pwurl = tostring(effectivePT.host) .. "/ws.php?format=json"
    if originalPT and originalPT ~= effectivePT then
        originalPT.pwurl = effectivePT.pwurl
    end
    log:info("PiwigoAPI.ensureWsUrlFromHost - reconstructed pwurl from host")
    return true
end

-- *************************************************
function PiwigoAPI.hasPiwigoPublishServerPlugin(propertyTable, forceRefresh)
    -- Detect whether the server-side companion plugin is installed/active.
    local effectivePT, originalPT = utils.getEffectivePropertyTable(propertyTable)

    if not forceRefresh then
        if effectivePT.piwigoPublishServerPluginAvailable ~= nil then
            return effectivePT.piwigoPublishServerPluginAvailable
        end
        if originalPT ~= effectivePT and originalPT.piwigoPublishServerPluginAvailable ~= nil then
            return originalPT.piwigoPublishServerPluginAvailable
        end
    end
    log:info("PiwigoAPI.hasPiwigoPublishServerPlugin - checking server plugin availability with forceRefresh=" ..
        tostring(forceRefresh))

    local pluginParams = { {
        name = "method",
        value = "pwg.plugins.getList"
    } }

    if not ensureWsUrlFromHost(effectivePT, originalPT) then
        log:info("PiwigoAPI.hasPiwigoPublishServerPlugin - missing host/pwurl in propertyTable")
        effectivePT.piwigoPublishServerPluginAvailable = false
        if originalPT ~= effectivePT then
            originalPT.piwigoPublishServerPluginAvailable = false
        end
        return false
    end

    -- Some Lightroom callbacks pass a reduced publish settings table that has host/user
    -- but omits runtime session fields (Connected/cookieHeader). Re-login here so the
    -- capability probe can still call pwg.plugins.getList reliably.
    if (not effectivePT.Connected) or utils.nilOrEmpty(effectivePT.cookieHeader) then
        if not utils.nilOrEmpty(effectivePT.userName) and not utils.nilOrEmpty(effectivePT.userPW) then
            local loginOk = PiwigoAPI.login(effectivePT)
            if originalPT and originalPT ~= effectivePT then
                originalPT.Connected = effectivePT.Connected
                originalPT.cookieHeader = effectivePT.cookieHeader
                originalPT.SessionCookie = effectivePT.SessionCookie
                originalPT.cookies = effectivePT.cookies
                originalPT.userStatus = effectivePT.userStatus
                originalPT.token = effectivePT.token
                originalPT.pwVersion = effectivePT.pwVersion
            end
            if not loginOk then
                log:info("PiwigoAPI.hasPiwigoPublishServerPlugin - login failed while checking plugin capability")
                effectivePT.piwigoPublishServerPluginAvailable = false
                if originalPT ~= effectivePT then
                    originalPT.piwigoPublishServerPluginAvailable = false
                end
                return false
            end
        else
            log:info("PiwigoAPI.hasPiwigoPublishServerPlugin - missing credentials for capability check")
            effectivePT.piwigoPublishServerPluginAvailable = false
            if originalPT ~= effectivePT then
                originalPT.piwigoPublishServerPluginAvailable = false
            end
            return false
        end
    end

    local headers = {}
    if effectivePT.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = effectivePT.cookieHeader
        }
    end

    local getResponse = httpGet(effectivePT.pwurl, pluginParams, headers)
    local plugins = extractPluginsFromResponse(getResponse)

    effectivePT.piwigoPublishServerPluginAvailable = false
    effectivePT.companionServerPluginActive = false
    if originalPT ~= effectivePT then
        originalPT.piwigoPublishServerPluginAvailable = false
        originalPT.companionServerPluginActive = false
    end
    if not plugins then
        return false
    end

    for _, plugin in ipairs(plugins) do
        if type(plugin) == "table" then
            local pluginId = tostring(plugin.id or "")
            local pluginName = tostring(plugin.name or "")
            local idLower = pluginId:lower()
            local nameLower = pluginName:lower()
            if idLower == "piwigopublish-lrc-plugin" or idLower:find("piwigopublish") or
                nameLower:find("piwigopublish") then
                local state = plugin.state and tostring(plugin.state):lower() or "unknown"
                local available = (state == "active" or state == "")
                effectivePT.piwigoPublishServerPluginAvailable = available
                if originalPT ~= effectivePT then
                    originalPT.piwigoPublishServerPluginAvailable = available
                end
                log:info("PiwigoAPI.hasPiwigoPublishServerPlugin - detected id=" .. pluginId ..
                    ", name=" .. pluginName .. ", state=" .. state)
            elseif idLower == "lightroom_companion" then
                local state = plugin.state and tostring(plugin.state):lower() or "unknown"
                effectivePT.companionServerPluginActive = (state == "active")
                if originalPT ~= effectivePT then
                    originalPT.companionServerPluginActive = effectivePT.companionServerPluginActive
                end
                log:info("PiwigoAPI.hasPiwigoPublishServerPlugin - Lightroom Companion state=" .. state)
            end
        end
    end

    return effectivePT.piwigoPublishServerPluginAvailable
end

-- *************************************************
-- Status line shown under the connection settings. Reports the upstream piwigoPublish
-- server plugin (sort order sync) and/or the fork's Lightroom Companion (video support).
function PiwigoAPI.serverPluginStatusText(propertyTable, piwigoPublishAvailable)
    local found = {}
    if piwigoPublishAvailable then
        table.insert(found, "piwigoPublish-lrc-plugin")
    end
    if propertyTable.companionServerPluginActive then
        table.insert(found, "Lightroom Companion")
    end
    if #found == 0 then
        return LOC "$$$/Piwigo/PiwigoAPI/ServerPluginNotDetected=Server plugin: not detected"
    end
    return LOC("$$$/Piwigo/PiwigoAPI/ServerPluginDetected=Server plugin: ^1 detected", table.concat(found, " + "))
end

-- *************************************************
function PiwigoAPI.refreshServerPluginStatus(propertyTable, forceRefresh)
    local effectivePT, originalPT = utils.getEffectivePropertyTable(propertyTable)

    -- #29: write through originalPT first. In the dialog it is the observable table: a value
    -- already put in "< contents >" would not be seen as a change, and the UI not refreshed.
    local function publish(available, statusText)
        originalPT.ServerPluginAvailable = available
        originalPT.ServerPluginStatus = statusText
        if originalPT ~= effectivePT then
            effectivePT.ServerPluginAvailable = available
            effectivePT.ServerPluginStatus = statusText
        end
    end

    if not effectivePT.Connected then
        publish(false, LOC "$$$/Piwigo/PiwigoAPI/ServerPluginUnavailableNot=Server plugin: unavailable (not connected)")
        return false
    end

    local available = PiwigoAPI.hasPiwigoPublishServerPlugin(propertyTable, forceRefresh)
    publish(available, PiwigoAPI.serverPluginStatusText(effectivePT, available))

    return available
end

-- *************************************************
function PiwigoAPI.getServerVideoSupport(propertyTable)
    -- Check server capabilities for video support
    -- Returns { status, piwigoVersion, videoJsInstalled, videoJsActive, serverInfos }
    log:info("PiwigoAPI.getServerVideoSupport")
    local result = {
        status = false,
        piwigoVersion = propertyTable.pwVersion or "unknown",
        videoJsInstalled = false,
        videoJsActive = false,
        serverInfos = {},
    }

    -- 1. Get server infos (photo/album counts etc.)
    local infosResult = PiwigoAPI.getInfos(propertyTable)
    if infosResult.status and infosResult.result then
        -- pwg.getInfos returns a named array of {name, value} items
        for _, item in ipairs(infosResult.result) do
            if item.name and item.value then
                result.serverInfos[item.name] = item.value
            end
        end
    end

    -- 2. Check for VideoJS plugin via pwg.plugins.getList
    local pluginParams = { {
        name = "method",
        value = "pwg.plugins.getList"
    } }
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end
    local getResponse = httpGet(propertyTable.pwurl, pluginParams, headers)
    if getResponse.status == "ok" and getResponse.response and getResponse.response.result then
        local responseResult = getResponse.response.result
        log:info("PiwigoAPI.getServerVideoSupport - plugin list response keys: " ..
            utils.serialiseForLog(responseResult))

        local plugins = extractPluginsFromResponse(getResponse)

        if plugins then
            for _, plugin in ipairs(plugins) do
                if type(plugin) == "table" then
                    local pluginId = tostring(plugin.id or "")
                    local pluginName = tostring(plugin.name or "")
                    -- Match on id or name, covering "piwigo-videojs", "videojs", "VideoJS", etc.
                    local idLower = pluginId:lower()
                    local nameLower = pluginName:lower()
                    if idLower:find("videojs") or idLower:find("video_js")
                        or nameLower:find("videojs") or nameLower:find("video_js") then
                        result.videoJsInstalled = true
                        local state = plugin.state and tostring(plugin.state) or "unknown"
                        result.videoJsActive = (state == "active")
                        result.videoJsName = plugin.name or pluginId
                        log:info("PiwigoAPI.getServerVideoSupport - VideoJS plugin found: id=" ..
                            pluginId .. " name=" .. pluginName .. " state=" .. state)
                        break
                    end
                end
            end
            if not result.videoJsInstalled then
                log:info("PiwigoAPI.getServerVideoSupport - scanned " .. #plugins ..
                    " plugins, VideoJS not found")
            end
        else
            log:info("PiwigoAPI.getServerVideoSupport - unexpected plugin list structure")
        end
    else
        log:info("PiwigoAPI.getServerVideoSupport - cannot retrieve plugin list: " ..
            (getResponse.errorMessage or "unknown error"))
    end

    -- 3. Get detailed server config via pwg.companion.getConfig (PiwigoPublish Companion plugin)
    result.serverConfig = nil
    result.companionAvailable = false
    local configParams = { {
        name = "method",
        value = "pwg.companion.getConfig"
    } }
    local cfgHeaders = {}
    if propertyTable.cookieHeader ~= nil then
        cfgHeaders = {
            ["Cookie"] = propertyTable.cookieHeader
        }
    end
    local cfgResponse = httpGet(propertyTable.pwurl, configParams, cfgHeaders)
    if cfgResponse.status == "ok" and cfgResponse.response and cfgResponse.response.result then
        result.serverConfig = cfgResponse.response.result
        result.companionAvailable = true
        log:info("PiwigoAPI.getServerVideoSupport - companion plugin detected, config retrieved")
    else
        log:info("PiwigoAPI.getServerVideoSupport - serverinfo plugin not available: " ..
            (cfgResponse.errorMessage or "unknown error"))
    end

    -- companionAvailable alone no longer means "Pro" : since lightroom_companion #231,
    -- getConfig also answers on a Free (unlicensed) server — it is read-only server
    -- diagnostics, not a licensed feature. The write methods (enableVideoSupport,
    -- setRepresentative, setVideoInfo, setVideoMeta) require the licensed Pro layer,
    -- so gate on the server's OWN licence verdict, never on config heuristics
    -- (upload_form_all_types/file_ext) that a Free admin could set by hand.
    --
    -- Default TRUE for backward compatibility: an OLDER Companion (pre-#231) never
    -- sends a 'companion' key at all, and on such a server getConfig only ever
    -- answered when Pro was already active — treating a missing key as "not Pro"
    -- would wrongly re-block video upload for existing, already-licensed users who
    -- have not yet updated their server plugin.
    result.companionProActive = true
    if result.serverConfig and type(result.serverConfig) == "table"
        and type(result.serverConfig.companion) == "table"
        and result.serverConfig.companion.pro_active == false then
        result.companionProActive = false
        log:info("PiwigoAPI.getServerVideoSupport - companion plugin reachable but NOT licensed (Free edition)")
    end

    -- Since lightroom_companion #233, the Pro layer ships its own HTML5 gallery player
    -- (registered under the same pro_active gate), so VideoJS is no longer required for
    -- playback. Prefer an explicit 'builtin_player' flag when the server sends one;
    -- otherwise infer it from an explicit pro_active = true (a pre-#231 Companion sends no
    -- 'companion' key and has no built-in player: VideoJS is then still needed).
    result.builtinPlayer = false
    local comp = type(result.serverConfig) == "table" and result.serverConfig.companion or nil
    if type(comp) == "table" then
        if comp.builtin_player ~= nil then
            result.builtinPlayer = (comp.builtin_player == true)
        else
            result.builtinPlayer = (comp.pro_active == true)
        end
    end
    log:info("PiwigoAPI.getServerVideoSupport - built-in Companion video player: " .. tostring(result.builtinPlayer))

    result.status = true
    return result
end

-- *************************************************
function PiwigoAPI.getFormatAlignSupport(propertyTable)
    -- #14: true when the server companion announces pwg.companion.alignImageFormat
    -- in getConfig's companion.capabilities. Cached in propertyTable._formatAlignSupport
    -- (reset to nil at the start of each publish batch): one getConfig call per batch.
    if propertyTable._formatAlignSupport ~= nil then
        return propertyTable._formatAlignSupport
    end
    local supported = false
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = { ["Cookie"] = propertyTable.cookieHeader }
    end
    local cfgResponse = httpGet(propertyTable.pwurl, { { name = "method", value = "pwg.companion.getConfig" } }, headers)
    if cfgResponse.status == "ok" and cfgResponse.response and type(cfgResponse.response.result) == "table" then
        local comp = cfgResponse.response.result.companion
        if type(comp) == "table" and type(comp.capabilities) == "table" then
            for _, name in ipairs(comp.capabilities) do
                if name == "pwg.companion.alignImageFormat" then
                    supported = true
                end
            end
        end
    end
    log:info("PiwigoAPI.getFormatAlignSupport - " .. tostring(supported))
    -- Cache only a definitive answer: success, or a Piwigo API error that kept its message
    -- (e.g. unknown method on a server without the companion). A transient network or 5xx
    -- failure is not cached, so one hiccup does not disable alignment for the whole batch.
    local definitive = cfgResponse.status == "ok"
        or string.find(tostring(cfgResponse.errorMessage or ""), " - ", 1, true) ~= nil
    if definitive then
        propertyTable._formatAlignSupport = supported
    else
        log:info("PiwigoAPI.getFormatAlignSupport - transient failure, not cached: " ..
            tostring(cfgResponse.errorMessage))
    end
    return supported
end

-- *************************************************
function PiwigoAPI.alignImageFormat(propertyTable, imageId)
    -- #14: asks the companion to rename the image file so that its path and file
    -- extensions match its real content, keeping the image id.
    -- Returns { status, statusMsg, aligned, reason, newPath }
    return PiwigoAPI.withTokenRetry(propertyTable, "align format " .. tostring(imageId), function()
        local callStatus = { status = false, statusMsg = "", aligned = false, reason = "" }
        local postResp = PiwigoAPI.httpPostMultiPart(propertyTable, {
            { name = "method",    value = "pwg.companion.alignImageFormat" },
            { name = "image_id",  value = tostring(imageId) },
            { name = "pwg_token", value = propertyTable.token },
        })
        if postResp.status then
            local res = type(postResp.result) == "table" and postResp.result or {}
            callStatus.status = true
            callStatus.aligned = (res.aligned == true)
            callStatus.reason = tostring(res.reason or "")
            callStatus.newPath = res.new_path
            log:info("PiwigoAPI.alignImageFormat - image " .. tostring(imageId) .. ": aligned=" ..
                tostring(callStatus.aligned) .. " reason=" .. callStatus.reason ..
                " path=" .. tostring(callStatus.newPath))
        else
            callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/AlignimageformatFailedColon=alignImageFormat - failed:" .. " " .. (postResp.statusMsg or "")
            log:info("PiwigoAPI." .. callStatus.statusMsg)
        end
        return callStatus
    end)
end

-- *************************************************
function PiwigoAPI.listFormatMismatches(propertyTable, imageIds)
    -- #14: images among imageIds whose path and file extensions differ on Piwigo
    -- (pwg.companion.listFormatMismatches). Sent in chunks of 200 ids to keep URLs short.
    -- Returns { status, statusMsg, images = { {id, file, path}, ... } }
    local callStatus = { status = true, statusMsg = "", images = {} }
    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = { ["Cookie"] = propertyTable.cookieHeader }
    end
    local chunkSize = 200
    for first = 1, #imageIds, chunkSize do
        local params = { { name = "method", value = "pwg.companion.listFormatMismatches" } }
        for i = first, math.min(first + chunkSize - 1, #imageIds) do
            table.insert(params, { name = "image_ids[]", value = tostring(imageIds[i]) })
        end
        local getResponse = httpGet(propertyTable.pwurl, params, headers)
        if getResponse.status == "ok" and getResponse.response and type(getResponse.response.result) == "table" then
            for _, img in ipairs(getResponse.response.result.images or {}) do
                table.insert(callStatus.images, img)
            end
        else
            callStatus.status = false
            callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/Listformatmismatches=listFormatMismatches" .. " - " .. (getResponse.errorMessage or LOC "$$$/Piwigo/PiwigoAPI/UnknownError2=unknown error")
            log:info("PiwigoAPI." .. callStatus.statusMsg)
            return callStatus
        end
    end
    log:info("PiwigoAPI.listFormatMismatches - " .. #callStatus.images .. " mismatch(es) among " .. #imageIds .. " image(s)")
    return callStatus
end

-- *************************************************
-- lightroom_companion #304: the companion write methods (enableVideoSupport,
-- setRepresentative, setVideoInfo, setVideoMeta) are POST-only and require pwg_token
-- (CSRF guard). The token is appended at send time, inside withTokenRetry, so a retry
-- after re-login carries the renewed token. Older companions ignore the extra parameter.
local function companionWrite(propertyTable, label, params)
    return PiwigoAPI.withTokenRetry(propertyTable, label, function()
        local sent = {}
        for _, p in ipairs(params) do table.insert(sent, p) end
        table.insert(sent, { name = "pwg_token", value = propertyTable.token })
        return PiwigoAPI.httpPostMultiPart(propertyTable, sent)
    end)
end

-- *************************************************
function PiwigoAPI.enableVideoSupport(propertyTable)
    -- Call pwg.companion.enableVideoSupport to auto-configure video uploads on the server
    log:info("PiwigoAPI.enableVideoSupport")
    local postResp = companionWrite(propertyTable, "enableVideoSupport", {
        { name = "method", value = "pwg.companion.enableVideoSupport" },
    })
    if postResp.status and type(postResp.result) == "table" then
        log:info("PiwigoAPI.enableVideoSupport - result: " .. utils.serialiseForLog(postResp.result))
        return postResp.result
    else
        local msg = (postResp.statusMsg ~= nil and postResp.statusMsg ~= "") and postResp.statusMsg or LOC "$$$/Piwigo/PiwigoAPI/UnknownError2=unknown error"
        log:info("PiwigoAPI.enableVideoSupport - failed: " .. msg)
        return { status = "error", message = msg }
    end
end

-- *************************************************
function PiwigoAPI.uploadVideoChunked(propertyTable, filePath, metaData, chunkSizeBytes)
    -- Upload a video file in chunks via pwg.images.upload (bypasses PHP upload_max_filesize)
    -- chunkSizeBytes defaults to 512 KB
    -- Returns { status, remoteid, remoteurl, statusMsg }

    local callStatus = { status = false, remoteid = "", remoteurl = "", statusMsg = "" }
    chunkSizeBytes = chunkSizeBytes or (512 * 1024)

    local headers = {}
    if propertyTable.cookieHeader ~= nil then
        headers = { ["Cookie"] = propertyTable.cookieHeader }
    end

    -- Open file
    local fh = io.open(filePath, "rb")
    if not fh then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UploadvideochunkedCannotOpenFileColon=uploadVideoChunked - cannot open file:" .. " " .. filePath
        log:info("PiwigoAPI." .. callStatus.statusMsg)
        return callStatus
    end

    local fileSize = fh:seek("end")
    fh:seek("set", 0)

    local originalFilename = LrPathUtils.leafName(filePath)
    local fileType = LrPathUtils.extension(filePath):lower()
    local contentTypeMap = {
        mp4 = "video/mp4", m4v = "video/mp4", mov = "video/quicktime",
        avi = "video/x-msvideo", mpg = "video/mpeg", mpeg = "video/mpeg",
        ogg = "video/ogg",  ogv = "video/ogg",  webm = "video/webm",
    }
    local contentType = contentTypeMap[fileType] or "application/octet-stream"

    local totalChunks = math.ceil(fileSize / chunkSizeBytes)
    local uploadedImageId = nil
    log:info(string.format("PiwigoAPI.uploadVideoChunked - %s, size=%d, chunks=%d",
        originalFilename, fileSize, totalChunks))

    for chunkIdx = 0, totalChunks - 1 do
        PWStatusManager.touchBusy() -- #16: a big video keeps the busy lock alive chunk after chunk
        local data = fh:read(chunkSizeBytes)
        if not data then break end

        -- Write chunk to a temp file (LrHttp.postMultipart needs a file path)
        local tmpPath = LrPathUtils.child(LrPathUtils.getStandardFilePath("temp"),
            "vtk_chunk_" .. chunkIdx .. ".bin")
        local tmpFh = io.open(tmpPath, "wb")
        if not tmpFh then
            fh:close()
            callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UploadvideochunkedCannotWriteTempColon=uploadVideoChunked - cannot write temp chunk:" .. " " .. tmpPath
            log:info("PiwigoAPI." .. callStatus.statusMsg)
            return callStatus
        end
        tmpFh:write(data)
        tmpFh:close()

        local params = {
            { name = "method",            value = "pwg.images.upload" },
            { name = "category",          value = tostring(metaData.Albumid) },
            { name = "pwg_token",         value = propertyTable.token },
            { name = "original_sum",      value = "" },  -- filled after all chunks if needed
            { name = "position",          value = tostring(chunkIdx) },
            { name = "type",              value = "file" },
            { name = "filename",          value = originalFilename },
            {
                name        = "file",
                filePath    = tmpPath,
                fileName    = originalFilename,
                contentType = contentType,
            },
        }
        if uploadedImageId then
            table.insert(params, { name = "image_id", value = tostring(uploadedImageId) })
        end
        if metaData.Title and metaData.Title ~= "" then
            table.insert(params, { name = "name", value = metaData.Title })
        end

        local httpResponse, httpHeaders = LrHttp.postMultipart(propertyTable.pwurl, params, {
            headers = { field = "Cookie", value = propertyTable.SessionCookie }
        })
        LrFileUtils.delete(tmpPath)

        if not httpHeaders or (httpHeaders.status ~= 200 and httpHeaders.status ~= 201) then
            fh:close()
            callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UploadvideochunkedHttpErrorChunk=uploadVideoChunked - HTTP error on chunk" .. " " .. chunkIdx
            local netErr = describeNetworkError(httpHeaders)
            if netErr then
                callStatus.statusMsg = callStatus.statusMsg .. " - " .. netErr
            end
            log:info("PiwigoAPI." .. callStatus.statusMsg)
            return callStatus
        end

        local body = PiwigoAPI.decodeJsonTolerant(httpResponse)
        if not body or body.stat ~= "ok" then
            fh:close()
            local msg
            if body then
                msg = tostring(body.message or httpResponse)
            else
                msg = describeUndecodableReply(httpResponse)
            end
            callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UploadvideochunkedApiErrorChunk=uploadVideoChunked - API error on chunk" .. " " .. chunkIdx .. ": " .. msg
            log:info("PiwigoAPI." .. callStatus.statusMsg)
            return callStatus
        end

        -- After first chunk Piwigo returns the image_id
        if body.result and body.result.image_id then
            uploadedImageId = tostring(body.result.image_id)
        end
        if body.result and body.result.url and callStatus.remoteurl == "" then
            callStatus.remoteurl = body.result.url
        end

        log:info(string.format("PiwigoAPI.uploadVideoChunked - chunk %d/%d ok, image_id=%s",
            chunkIdx + 1, totalChunks, tostring(uploadedImageId)))
    end

    fh:close()

    if not uploadedImageId then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UploadvideochunkedNoImageId=uploadVideoChunked - no image_id returned by Piwigo"
        log:info("PiwigoAPI." .. callStatus.statusMsg)
        return callStatus
    end

    -- Finalise upload
    local finalParams = {
        { name = "method",      value = "pwg.images.uploadCompleted" },
        { name = "image_id",    value = uploadedImageId },
        { name = "pwg_token",   value = propertyTable.token },
        { name = "category_id", value = tostring(metaData.Albumid) },
    }
    local finalResp = httpGet(propertyTable.pwurl, finalParams, headers)
    if finalResp.status ~= "ok" then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/UploadvideochunkedUploadcompletedFailedColon=uploadVideoChunked - uploadCompleted failed:" .. " "
            .. (finalResp.errorMessage or "unknown")
        log:info("PiwigoAPI." .. callStatus.statusMsg)
        return callStatus
    end

    callStatus.status   = true
    callStatus.remoteid = uploadedImageId
    log:info("PiwigoAPI.uploadVideoChunked - done, image_id=" .. uploadedImageId)
    return callStatus
end

-- *************************************************
function PiwigoAPI.setRepresentative(propertyTable, imageId, posterPath)
    -- Upload a poster/thumbnail image for a video via pwg.companion.setRepresentative
    -- Returns { status, statusMsg }

    local callStatus = { status = false, statusMsg = "" }

    if not LrFileUtils.exists(posterPath) then
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/SetrepresentativePosterFileFoundColon=setRepresentative - poster file not found:" .. " " .. posterPath
        log:info("PiwigoAPI." .. callStatus.statusMsg)
        return callStatus
    end

    local params = {
        { name = "method",   value = "pwg.companion.setRepresentative" },
        { name = "image_id", value = tostring(imageId) },
        {
            name        = "file",
            filePath    = posterPath,
            fileName    = LrPathUtils.leafName(posterPath),
            contentType = "image/jpeg",
        },
    }

    local postResp = companionWrite(propertyTable, "setRepresentative " .. tostring(imageId), params)
    if postResp.status then
        callStatus.status = true
        log:info("PiwigoAPI.setRepresentative - ok for image_id=" .. tostring(imageId))
    else
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/SetrepresentativeFailedColon=setRepresentative - failed:" .. " " .. (postResp.statusMsg or "")
        log:info("PiwigoAPI." .. callStatus.statusMsg)
    end
    return callStatus
end

-- *************************************************
function PiwigoAPI.setVideoInfo(propertyTable, imageId, width, height, filesize)
    -- Set video dimensions and filesize via pwg.companion.setVideoInfo
    -- Returns { status, statusMsg }

    local callStatus = { status = false, statusMsg = "" }

    local params = {
        { name = "method",   value = "pwg.companion.setVideoInfo" },
        { name = "image_id", value = tostring(imageId) },
    }

    if width and width > 0 then
        table.insert(params, { name = "width", value = tostring(width) })
    end
    if height and height > 0 then
        table.insert(params, { name = "height", value = tostring(height) })
    end
    if filesize and filesize > 0 then
        table.insert(params, { name = "filesize", value = tostring(filesize) })
    end

    local postResp = companionWrite(propertyTable, "setVideoInfo " .. tostring(imageId), params)
    if postResp.status then
        callStatus.status = true
        log:info("PiwigoAPI.setVideoInfo - ok for image_id=" .. tostring(imageId)
            .. " (" .. tostring(width) .. "x" .. tostring(height) .. ")")
    else
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/SetvideoinfoFailedColon=setVideoInfo - failed:" .. " " .. (postResp.statusMsg or "")
        log:info("PiwigoAPI." .. callStatus.statusMsg)
    end
    return callStatus
end

-- *************************************************
function PiwigoAPI.setVideoMeta(propertyTable, imageId, origData, convData)
    -- Send extended video metadata to pwg.companion.setVideoMeta
    -- origData / convData : { width, height, fps, bitrate, codec, format, filesize }
    local callStatus = { status = false, statusMsg = "" }

    local params = {
        { name = "method",   value = "pwg.companion.setVideoMeta" },
        { name = "image_id", value = tostring(imageId) },
    }

    local function addField(prefix, key, val)
        if val and val ~= 0 and val ~= "" then
            table.insert(params, { name = prefix .. "_" .. key, value = tostring(val) })
        end
    end

    if origData then
        addField("orig", "width",    origData.width)
        addField("orig", "height",   origData.height)
        addField("orig", "fps",      origData.fps)
        addField("orig", "bitrate",  origData.bitrate)
        addField("orig", "codec",    origData.codec)
        addField("orig", "format",   origData.format)
        addField("orig", "filesize", origData.filesize)
    end
    if convData then
        addField("conv", "width",    convData.width)
        addField("conv", "height",   convData.height)
        addField("conv", "fps",      convData.fps)
        addField("conv", "bitrate",  convData.bitrate)
        addField("conv", "codec",    convData.codec)
        addField("conv", "format",   convData.format)
        addField("conv", "filesize", convData.filesize)
    end

    local postResp = companionWrite(propertyTable, "setVideoMeta " .. tostring(imageId), params)
    if postResp.status then
        callStatus.status = true
        log:info("PiwigoAPI.setVideoMeta - ok for image_id=" .. tostring(imageId))
    else
        callStatus.statusMsg = LOC "$$$/Piwigo/PiwigoAPI/SetvideometaFailedColon=setVideoMeta failed:" .. " " .. (postResp.statusMsg or "")
        log:warn("PiwigoAPI." .. callStatus.statusMsg)
    end
    return callStatus
end

return PiwigoAPI
