--[[
   
    Info.lua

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
return {
    LrSdkVersion = 14.3,
    LrSdkMinimumVersion = 6.0,
    LrPluginName = LOC "$$$/Piwigo/Info/PiwigoPublisher=Piwigo Publisher",
    -- typo in PwigoPublish is noted but can't be changed without forcing all services using this plugin to be re-initialised.
    LrToolkitIdentifier = "fiona.boston.PwigoPublish",
    LrMetadataProvider  = 'CustomMetadata.lua',
    LrMetadataTagsetFactory = 'Tagset.lua',
    LrInitPlugin = "Init.lua",
    -- #16: wipe the shared Piwigo session on quit (must call doneFunction, see upstream #77)
    LrShutdownApp = "PluginShutdown.lua",

	LrExportServiceProvider = {
		title = LOC "$$$/Piwigo/Info/PiwigoPublisher=Piwigo Publisher",
		file = "PublishServiceProvider.lua",
	},

-- define custom metadata data for this plugin
    PublishSettings = {
        publishMetadata = {
            { id = 'myCustomStatus', title = LOC "$$$/Piwigo/Info/Status=Status", type = 'string' },
            { id = 'syncToken', title = LOC "$$$/Piwigo/Info/Token=Token", type = 'string' },
        },
    },
    
    LrLibraryMenuItems = {
        -- Menu items for Library -> Plug In Extras -> Piwigo Publisher
        {        
            title = LOC "$$$/Piwigo/Info/PiwigoPublisherExtraOptions=Piwigo Publisher Extra Options",
            file = "PWExtraOptions.lua",
        },
        

    },
    
	LrPluginInfoProvider = 'PluginInfo.lua',

    -- #6: development version. The real one comes from the GitHub release tag, injected by
    -- .github/workflows/release.yml when a release is published. Do not edit by hand.
    VERSION = { major=0, minor=0, revision=0 },
}
