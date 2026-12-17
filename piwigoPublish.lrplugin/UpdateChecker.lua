--[[
    UpdateChecker.lua
    
    Auto-update functionality for Piwigo Publisher plugin
    Checks GitHub Releases API for new versions

    Copyright (C) 2024 Fiona Boston <fiona@fbphotography.uk>.
    Copyright (C) 2026 Julien Moreau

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

local LrHttp = import 'LrHttp'
local LrTasks = import 'LrTasks'
local LrDialogs = import 'LrDialogs'
local LrDate = import 'LrDate'

local UpdateChecker = {}

-- Configuration
UpdateChecker.GITHUB_OWNER = "Gotcha26"
UpdateChecker.GITHUB_REPO = "PiwigoPublish-lrc-plugin"
UpdateChecker.CHECK_INTERVAL_DAYS = 1

-- *************************************************
function UpdateChecker.parseVersion(versionStr)
    -- Converts version strings to comparable numbers
    -- Supports two formats:
    --   Date-based: "20260111.26" or "v20260111.26" → YYYYMMDD * 1000 + revision
    --   SemVer: "1.2.3" or "v1.2.3" → major * 1000000 + minor * 1000 + patch
    
    if not versionStr or versionStr == "" then
        return 0, "unknown"
    end
    
    -- Remove 'v' prefix if present
    versionStr = tostring(versionStr):gsub("^[vV]", "")
    
    -- Check if it's date-based (starts with 20xx) or Semantic Versioning (starts with 1.x, 2.x, etc.)
    local firstPart = versionStr:match("^(%d+)")
    if not firstPart then
        return 0, "unknown"
    end
    
    if tonumber(firstPart) >= 20000000 then
        -- Date-based format: YYYYMMDD.revision
        local major, minor = versionStr:match("^(%d+)%.?(%d*)")
        major = tonumber(major) or 0
        minor = tonumber(minor) or 0
        return major * 1000 + minor, "date"
    else
        -- Semantic Versioning format: major.minor.patch
        local major, minor, patch = versionStr:match("^(%d+)%.?(%d*)%.?(%d*)")
        major = tonumber(major) or 0
        minor = tonumber(minor) or 0
        patch = tonumber(patch) or 0
        return major * 1000000 + minor * 1000 + patch, "semver"
    end
end

-- *************************************************
function UpdateChecker.isDevBuild(info)
    -- #6: the repository carries version 0.0.0; the release workflow injects the real one.
    -- A 0.0.0 install is a development checkout: no update check.
    info = info or _G.versionInfo
    if not info then return true end
    return (info.major or 0) == 0 and (info.minor or 0) == 0 and (info.revision or 0) == 0
end

-- *************************************************
function UpdateChecker.isNewer(remoteVersion, currentVersion)
    -- True if remoteVersion (a release tag) is newer than currentVersion.
    -- Old date-based numbers (pre-#6) always rank below any semantic version.
    local remoteNum, remoteFormat = UpdateChecker.parseVersion(remoteVersion)
    local currentNum, currentFormat = UpdateChecker.parseVersion(currentVersion)
    if remoteFormat == "unknown" then return false end
    if currentFormat == "unknown" then return true end
    if remoteFormat == currentFormat then return remoteNum > currentNum end
    return remoteFormat == "semver"
end

-- *************************************************
function UpdateChecker.shouldCheckForUpdates()
    -- Returns true if enough time has passed since last check
    local lastCheck = prefs.lastUpdateCheck or 0
    local now = LrDate.currentTime()
    local daysSinceCheck = (now - lastCheck) / (24 * 60 * 60)
    
    log:info("UpdateChecker.shouldCheckForUpdates - days since last check: " .. string.format("%.1f", daysSinceCheck))
    
    return daysSinceCheck >= UpdateChecker.CHECK_INTERVAL_DAYS
end

-- *************************************************
function UpdateChecker.checkForUpdates(silent)
    log:info("UpdateChecker.checkForUpdates - silent: " .. tostring(silent))

    if UpdateChecker.isDevBuild() then
        log:info("UpdateChecker.checkForUpdates - development build (0.0.0), update check disabled")
        if not silent then
            LrDialogs.message(
                LOC "$$$/Piwigo/UpdateChecker/UpdateCheck=Update Check",
                LOC "$$$/Piwigo/UpdateChecker/DevelopmentBuildUpdateCheck=Development build (0.0.0): update check is disabled.",
                "info"
            )
        end
        return
    end

    LrTasks.startAsyncTask(function()
        -- Build GitHub API URL
        local url = string.format(
            "https://api.github.com/repos/%s/%s/releases/latest",
            UpdateChecker.GITHUB_OWNER,
            UpdateChecker.GITHUB_REPO
        )
        
        log:info("UpdateChecker.checkForUpdates - fetching: " .. url)
        
        -- Make HTTP request
        local response, headers = LrHttp.get(url, {
            { field = "Accept", value = "application/vnd.github.v3+json" },
            { field = "User-Agent", value = "PiwigoPublish-Lightroom-Plugin" }
        })
        
        log:info("UpdateChecker.checkForUpdates - HTTP status: " .. tostring(headers and headers.status))
        
        -- Update last check timestamp
        prefs.lastUpdateCheck = LrDate.currentTime()
        log:info("UpdateChecker.checkForUpdates - response\n" .. utils.serialiseForLog(response))
        log:info("UpdateChecker.checkForUpdates - headers\n" .. utils.serialiseForLog(headers))        
        -- Handle errors

        if not response or (headers and headers.status ~= 200) then
            log:info("UpdateChecker.checkForUpdates - failed to fetch release info")
            if not silent then
                LrDialogs.message(
                    LOC "$$$/Piwigo/UpdateChecker/UpdateCheckFailed=Update Check Failed",
                    LOC "$$$/Piwigo/UpdateChecker/CouldConnectGithub=Could not connect to GitHub to check for updates.\nPlease check your internet connection.",
                    "warning"
                )
            end
            return
        end
        
        -- Parse JSON response
        local ok, data = pcall(function() return JSON:decode(response) end)
        if not ok or not data then
            log:info("UpdateChecker.checkForUpdates - failed to parse JSON response")
            if not silent then
                LrDialogs.message(
                    LOC "$$$/Piwigo/UpdateChecker/UpdateCheckFailed=Update Check Failed",
                    LOC "$$$/Piwigo/UpdateChecker/CouldParseUpdateInformation=Could not parse update information from GitHub.",
                    "warning"
                )
            end
            return
        end
        
        -- Extract version info
        local remoteVersion = data.tag_name
        local publishedAt = data.published_at
        
        if not remoteVersion then
            log:info("UpdateChecker.checkForUpdates - no tag_name in response")
            if not silent then
                LrDialogs.message(
                    LOC "$$$/Piwigo/UpdateChecker/UpdateCheckFailed=Update Check Failed",
                    LOC "$$$/Piwigo/UpdateChecker/NoReleaseInformationFound=No release information found on GitHub.",
                    "warning"
                )
            end
            return
        end
        
        log:info("UpdateChecker.checkForUpdates - remote version: " .. remoteVersion)
        log:info("UpdateChecker.checkForUpdates - published_at: " .. tostring(publishedAt))
        log:info("UpdateChecker.checkForUpdates - current version: " .. pluginVersion)
        
        local updateAvailable = UpdateChecker.isNewer(remoteVersion, pluginVersion)
        log:info("UpdateChecker.checkForUpdates - update available: " .. tostring(updateAvailable))
        
        if updateAvailable then
            -- New version available
            local changelog = data.body or LOC "$$$/Piwigo/UpdateChecker/NoChangelogAvailable=No changelog available."
            -- Truncate changelog if too long
            if #changelog > 500 then
                changelog = changelog:sub(1, 500) .. "..."
            end
            
            local downloadUrl = data.html_url or 
                string.format("https://github.com/%s/%s/releases/latest", 
                    UpdateChecker.GITHUB_OWNER, UpdateChecker.GITHUB_REPO)
            
            -- Store for later use
            prefs.latestVersion = remoteVersion
            prefs.latestVersionUrl = downloadUrl
            
            log:info("UpdateChecker.checkForUpdates - new version available!")
            
            local result = LrDialogs.confirm(
                LOC "$$$/Piwigo/UpdateChecker/UpdateAvailable=Update Available",
                string.format(
                    LOC "$$$/Piwigo/UpdateChecker/ANewVersionPiwigo=A new version of Piwigo Publisher is available!\n\n" ..
                    LOC "$$$/Piwigo/UpdateChecker/CurrentVersionS=Current version: %s\n" ..
                    LOC "$$$/Piwigo/UpdateChecker/NewVersionS=New version: %s\n\n" ..
                    LOC "$$$/Piwigo/UpdateChecker/ChangesS=Changes:\n%s\n\n" ..
                    LOC "$$$/Piwigo/UpdateChecker/WouldYouLikeDownloadQuestion=Would you like to download it now?",
                    pluginVersion,
                    remoteVersion,
                    changelog
                ),
                LOC "$$$/Piwigo/UpdateChecker/Download=Download",
                LOC "$$$/Piwigo/UpdateChecker/Later=Later"
            )
            
            if result == "ok" then
                UpdateChecker.openDownloadPage(downloadUrl)
            end
        else
            log:info("UpdateChecker.checkForUpdates - already up to date")
            if not silent then
                LrDialogs.message(
                    LOC "$$$/Piwigo/UpdateChecker/NoUpdatesAvailable=No Updates Available",
                    string.format(LOC "$$$/Piwigo/UpdateChecker/YouRunningLatestVersion=You are running the latest version (%s).", pluginVersion),
                    "info"
                )
            end
        end
    end)
end

-- *************************************************
function UpdateChecker.openDownloadPage(url)
    log:info("UpdateChecker.openDownloadPage - opening: " .. url)
    LrHttp.openUrlInBrowser(url)
    
    LrDialogs.message(
        LOC "$$$/Piwigo/UpdateChecker/DownloadStarted=Download Started",
        LOC "$$$/Piwigo/UpdateChecker/DownloadPageOpened=The download page has been opened in your browser.\n\n" ..
        LOC "$$$/Piwigo/UpdateChecker/AfterDownloadingColon=After downloading:\n" ..
        LOC "$$$/Piwigo/UpdateChecker/QuitLightroomClassic=1. Quit Lightroom Classic\n" ..
        LOC "$$$/Piwigo/UpdateChecker/ReplacePluginFolderWith=2. Replace the plugin folder with the new version\n" ..
        LOC "$$$/Piwigo/UpdateChecker/RestartLightroomClassic=3. Restart Lightroom Classic",
        "info"
    )
end

-- *************************************************
-- Update state, a stable code meant to be tested by the code (#26):
-- "dev", "available", "uptodate" or "unchecked". Never compare the displayed label,
-- which is translatable: use getUpdateStatusLabel(state) to show it.
function UpdateChecker.getUpdateState()
    if UpdateChecker.isDevBuild() then
        return "dev"
    end
    local latestVersion = prefs.latestVersion

    if latestVersion and UpdateChecker.isNewer(latestVersion, pluginVersion) then
        return "available"
    elseif latestVersion then
        return "uptodate"
    else
        return "unchecked"
    end
end

-- *************************************************
-- Label shown in the Plug-in Manager for an update state
function UpdateChecker.getUpdateStatusLabel(state)
    if state == "dev" then
        return LOC "$$$/Piwigo/UpdateChecker/StatusDevelopmentBuild=Development build\nUpdate check disabled" -- own line: keeps the header column narrow
    elseif state == "available" then
        return LOC("$$$/Piwigo/UpdateChecker/StatusUpdateAvailable=Update available: ^1", tostring(prefs.latestVersion))
    elseif state == "uptodate" then
        return LOC "$$$/Piwigo/UpdateChecker/StatusUpToDate=Up to date"
    end
    return LOC "$$$/Piwigo/UpdateChecker/StatusNotChecked=Not checked yet"
end

return UpdateChecker