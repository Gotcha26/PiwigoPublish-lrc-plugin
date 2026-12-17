--[[

	PluginInfoDialogSections.lua

	Plugin Manager Dialog Sections for Piwigo Publisher plugin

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

---@diagnostic disable: undefined-global

local LrHttp = import 'LrHttp'

PluginInfoDialogSections = {}

-- *************************************************
-- CONSTANTS
-- *************************************************
local GITHUB_URL = "https://github.com/Gotcha26/PiwigoPublish-lrc-plugin"

-- The Plug-in Manager does not grow with its content: long texts get a fixed width (pixels)
-- + height_in_lines = -1 so they wrap instead of being clipped (#25)
-- Visible frame measured at about 580 px: no row may exceed it, otherwise the whole section
-- widens and right-aligned buttons are clipped
local TEXT_WIDTH = 520       -- text spanning a whole group box
local RADIO_TEXT_WIDTH = 360 -- radio button label followed by a push button on the same row
local CREDIT_TEXT_WIDTH = 300 -- left column of the header ("Made in England...")

-- *************************************************
-- HELPER FUNCTIONS
-- *************************************************
-- Reset plugin preferences (optionally filtered by prefix)
local function resetPluginPrefs(prefix)
    log:info("resetPluginPrefs \n" .. utils.serialiseForLog(prefs))
    for k, _ in prefs:pairs() do
        if prefix then
            if k:find(prefix, 1, true) == 1 then
                prefs[k] = nil
            end
        else
            prefs[k] = nil
        end
    end
end

-- *************************************************
-- DIALOG LIFECYCLE
-- *************************************************
function PluginInfoDialogSections.startDialog(propertyTable)
    -- Initialize update state (stable code; its label is derived for display)
    propertyTable.updateState = UpdateChecker.getUpdateState()

    -- Initialize debug preferences
    if prefs.debugEnabled == nil then
        prefs.debugEnabled = false
    end
    if prefs.debugToFile == nil then
        prefs.debugToFile = false
    end
    if prefs.debugFailedUpload == nil then
        prefs.debugFailedUpload = false
    end
    -- Initialize update check preference
    if prefs.checkUpdatesOnStartup == nil then
        prefs.checkUpdatesOnStartup = true
    end

    -- Apply debug settings
    if prefs.debugEnabled then
        if prefs.debugToFile then
            log:enable("logfile")
        else
            log:enable("print")
        end
    else
        log:disable()
    end

    propertyTable.debugEnabled = prefs.debugEnabled
    propertyTable.debugToFile = prefs.debugToFile
    propertyTable.checkUpdatesOnStartup = prefs.checkUpdatesOnStartup
    propertyTable.debugFailedUpload = prefs.debugFailedUpload

end

-- *************************************************
function PluginInfoDialogSections.sectionsForTopOfDialog(f, propertyTable)
    local bind = LrView.bind
    local share = LrView.share

    return {
        -- ===================================
        -- SECTION 1: PLUG-IN INFO
        -- ===================================
        {
            bind_to_object = propertyTable,
            title = LOC "$$$/Piwigo/PluginInfoDialogSections/PlugInfo=Plug-in Info",
            synopsis = LOC "$$$/Piwigo/PluginInfoDialogSections/PiwigoPublisherPluginVersion=Piwigo Publisher Plugin  •  Version" .. " " .. pluginVersion,
            fill = 1,
            spacing = f:control_spacing(),

            -- Two-column header layout (left: icon+identity, right: credits)
            f:row {
                spacing = f:dialog_spacing(),

                -- Left column: icon + plugin identity
                f:column {
                    spacing = f:control_spacing(),

                    f:row {
                        spacing = f:control_spacing(),

                        f:picture {
                            alignment = 'left',
                            value = iconPath,
                        },

                        f:column {
                            spacing = f:label_spacing(),

                            f:static_text {
                                title = LOC "$$$/Piwigo/Info/PiwigoPublisher=Piwigo Publisher",
                                font = "<system/bold>",
                                alignment = 'left',
                                width = 250,
                            },

                            -- Version @ UpdateStatus, red if not up to date. Wraps at the title width:
                            -- a longer (translated) status would widen this column and push the
                            -- credits column out of the frame (#25)
                            f:view {
                                bind_to_object = propertyTable,
                                f:static_text {
                                    title = LrView.bind {
                                        key = 'updateState',
                                        transform = function(value)
                                            return pluginVersion .. "  @  " .. UpdateChecker.getUpdateStatusLabel(value)
                                        end,
                                    },
                                    font = "<system/small>",
                                    text_color = LrView.bind {
                                        key = 'updateState',
                                        transform = function(value)
                                            -- Test the state, never the (translatable) label (#26)
                                            if value and value ~= "uptodate" then
                                                return LrColor(0.8, 0, 0)
                                            end
                                            return LrColor(0.5, 0.5, 0.5)
                                        end,
                                    },
                                    alignment = 'left',
                                    width = 250,
                                    height_in_lines = -1,
                                },
                            },
                        },
                    },

                    f:row {
                        f:push_button {
                            title = LOC "$$$/Piwigo/PluginInfoDialogSections/VisitPluginPage=Visit Plugin Page…",
                            action = function()
                                LrHttp.openUrlInBrowser(GITHUB_URL)
                            end,
                        },
                    },

                    f:row {
                        f:static_text {
                            title = LOC "$$$/Piwigo/PluginInfoDialogSections/MadeEnglandWithCider=Made in England with cider and cheddar cheese in Somerset,\n" ..
                                LOC "$$$/Piwigo/PluginInfoDialogSections/LandSummerPeople=the Land of the Summer People.",
                            font = "<system/small>",
                            text_color = LrColor(0.5, 0.5, 0.5),
                            alignment = 'center',
                            width = CREDIT_TEXT_WIDTH,
                            height_in_lines = -1,
                        },
                    },
                },

                -- Right column: credits (no outer border — plain column)
                f:column {
                    fill_horizontal = 1,
                    spacing = f:label_spacing(),
                    margin_left = f:dialog_spacing(),

                    -- Developer row
                    f:row {
                        spacing = f:control_spacing(),
                        f:static_text {
                            title = LOC "$$$/Piwigo/PluginInfoDialogSections/DeveloperColon=Developer:",
                            width = share 'credit_label_width',
                            alignment = 'right',
                        },
                        f:column {
                            spacing = f:label_spacing(),
                            f:static_text {
                                title = LOC "$$$/Piwigo/PluginInfoDialogSections/FionaBoston=Fiona Boston",
                                alignment = 'left',
                            },
                            f:static_text {
                                title = LOC "$$$/Piwigo/PluginInfoDialogSections/FionaFbphotographyUk=fiona@fbphotography.uk",
                                alignment = 'left',
                                text_color = LrColor("blue"),
                                mouse_down = function()
                                    LrHttp.openUrlInBrowser("mailto:fiona@fbphotography.uk")
                                end,
                            },
                            f:push_button {
                                title = LOC "$$$/Piwigo/PluginInfoDialogSections/VisitWebsite=Visit website…",
                                action = function()
                                    LrHttp.openUrlInBrowser("https://gallery.coastwisesomerset.org.uk/")
                                end,
                            },
                        },
                    },

                    f:separator { fill_horizontal = 1 },

                    -- Contributor row
                    f:row {
                        spacing = f:control_spacing(),
                        f:static_text {
                            title = LOC "$$$/Piwigo/PluginInfoDialogSections/ContributorColon=Contributor:",
                            width = share 'credit_label_width',
                            alignment = 'right',
                        },
                        f:column {
                            spacing = f:label_spacing(),
                            f:static_text {
                                title = LOC "$$$/Piwigo/PluginInfoDialogSections/JulienMoreau=Julien Moreau",
                                alignment = 'left',
                            },
                            f:static_text {
                                title = LOC "$$$/Piwigo/PluginInfoDialogSections/ContactJulienMoreauFr=contact@julien-moreau.fr",
                                alignment = 'left',
                                text_color = LrColor("blue"),
                                mouse_down = function()
                                    LrHttp.openUrlInBrowser("mailto:contact@julien-moreau.fr")
                                end,
                            },
                            f:push_button {
                                title = LOC "$$$/Piwigo/PluginInfoDialogSections/VisitWebsite=Visit website…",
                                action = function()
                                    LrHttp.openUrlInBrowser("https://julien-moreau.fr")
                                end,
                            },
                        },
                    },
                },
            },
        },

        -- ===================================
        -- SECTION 2: PLUG-IN PREFERENCES
        -- ===================================
        {
            bind_to_object = propertyTable,
            title = LOC "$$$/Piwigo/PluginInfoDialogSections/PlugPreferences=Plug-in Preferences",
            fill = 1,
            spacing = f:control_spacing(),

            -- Updates group box
            f:group_box {
                title = LOC "$$$/Piwigo/PluginInfoDialogSections/Updates=Updates" .. " ",
                fill_horizontal = 1,
                spacing = f:control_spacing(),

                f:row {
                    f:checkbox {
                        value = bind 'checkUpdatesOnStartup',
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/CheckUpdatesWhenLightroom=Check for updates when Lightroom starts",
                    },
                    f:spacer { fill_horizontal = 1 },
                    f:push_button {
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/CheckNow=Check now",
                        action = function()
                            UpdateChecker.checkForUpdates(false)
                        end,
                    },
                },
            },

            -- Debug logging group box
            f:group_box {
                title = LOC "$$$/Piwigo/PluginInfoDialogSections/DiagnosticLogging=Diagnostic Logging" .. " ",
                fill_horizontal = 1,
                spacing = f:control_spacing(),

                f:row {
                    fill_horizontal = 1,
                    f:static_text {
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/YouExperienceProblemEnable=If you experience a problem, enable logging below and reproduce the issue.\n" ..
                            LOC "$$$/Piwigo/PluginInfoDialogSections/YouThenShareLog=You can then share the log with support.",
                        width = TEXT_WIDTH,
                        height_in_lines = -1,
                        alignment = 'left',
                        text_color = LrColor(0.02, 0.15, 0.39),
                    },
                },

                f:row {
                    f:radio_button {
                        value = bind 'debugEnabled',
                        checked_value = false,
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/LoggingOff=Logging off",
                    },
                    f:spacer { fill_horizontal = 1 },
                },

                f:row {
                    -- A radio button title does not wrap: label moved to a neighbouring
                    -- static_text, as for the checkboxes below (#25)
                    f:radio_button {
                        value = bind 'debugEnabled',
                        checked_value = true,
                        title = "",
                    },
                    f:static_text {
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/LoggingLightroomConsoleUnless=Logging on (to Lightroom Console unless 'Log to file' is enabled)",
                        alignment = 'left',
                        width = RADIO_TEXT_WIDTH,
                        height_in_lines = -1,
                    },
                    f:spacer { fill_horizontal = 1 },
                    f:push_button {
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/OpenLogFile=Open log file",
                        enabled = bind 'debugEnabled',
                        action = function()
                            LrShell.revealInShell(utils.getLogfilePath())
                        end,
                    },
                },

                f:row {
                    f:checkbox {
                        value = bind 'debugToFile',
                        enabled = bind 'debugEnabled',
                    },
                    f:static_text {
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/LogFileDiskRecommended=Log to file on disk (recommended for sharing with support)",
                        alignment = 'left',
                        width = TEXT_WIDTH,
                        height_in_lines = -1,
                    },
                },

                f:row {
                    f:checkbox {
                        value = bind 'debugFailedUpload',
                        enabled = bind 'debugEnabled',
                    },
                    f:static_text {
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/LogExtraInformationFailed=Log extra information for failed uploads (creates PiwigoPublishDebug folder on your desktop)",
                        alignment = 'left',
                        width = TEXT_WIDTH,
                        height_in_lines = -1,
                    },
                },


            },

            -- Unsafe / developer group box
            f:group_box {
                title = LOC "$$$/Piwigo/PluginInfoDialogSections/UnsafeAreaDevelopmentOnly=Unsafe area — Development only" .. " ",
                fill_horizontal = 1,
                spacing = f:control_spacing(),

                f:row {
                    fill_horizontal = 1,
                    f:static_text {
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/IntendedPluginDevelopmentTroubleshooting=Intended for plugin development and troubleshooting only.",
                        fill_horizontal = 1,
                        alignment = 'left',
                        text_color = LrColor(0.85, 0.45, 0),
                    },
                    f:push_button {
                        title = LOC "$$$/Piwigo/PluginInfoDialogSections/ResetPreferences=Reset Preferences…",
                        action = function()
                            local result = LrDialogs.confirm(
                                LOC "$$$/Piwigo/PluginInfoDialogSections/ResetPluginPreferences=Reset Plugin Preferences",
                                LOC "$$$/Piwigo/PluginInfoDialogSections/DeleteAllSavedSettings=This will delete all saved settings for this plugin.\n\n" ..
                                LOC "$$$/Piwigo/PluginInfoDialogSections/CannotUndone=This cannot be undone.",
                                LOC "$$$/Piwigo/PluginInfoDialogSections/Reset=Reset",
                                LOC "$$$/Piwigo/PiwigoAPI/Cancel=Cancel"
                            )
                            if result == "ok" then
                                resetPluginPrefs()
                                LrDialogs.message(
                                    LOC "$$$/Piwigo/PluginInfoDialogSections/PreferencesReset=Preferences Reset",
                                    LOC "$$$/Piwigo/PluginInfoDialogSections/PluginPreferencesCleared=Plugin preferences have been cleared.",
                                    "info"
                                )
                            end
                        end,
                    },
                },
            },
        },

    }
end

-- *************************************************
function PluginInfoDialogSections.endDialog(propertyTable)
    prefs.debugEnabled = propertyTable.debugEnabled
    prefs.debugToFile = propertyTable.debugToFile
    prefs.checkUpdatesOnStartup = propertyTable.checkUpdatesOnStartup

    -- Apply debug settings
    if prefs.debugEnabled then
        if prefs.debugToFile then
            log:enable("logfile")
        else
            log:enable("print")
        end
    else
        log:disable()
    end
end
