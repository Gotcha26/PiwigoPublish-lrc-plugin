--[[

    CustomeMetadata.lua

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
    schemaVersion = 6,
    metadataFieldsForPhotos = {

        {
            dataType = 'url',
            readOnly = true,
            searchable = true,
            browsable = true,
            id = 'pwHostURL',
            title = LOC "$$$/Piwigo/CustomMetadata/PiwigoHost=Piwigo Host",
            version = 3
        },
        {
            dataType = 'string',
            readOnly = true,
            searchable = true,
            browsable = true,
            id = 'pwAlbumName',
            title = LOC "$$$/Piwigo/CustomMetadata/AlbumName=Album Name",
            version = 2
        },
        {
            dataType = 'url',
            readOnly = true,
            searchable = false,
            browsable = false,
            id = 'pwAlbumURL',
            title = LOC "$$$/Piwigo/CustomMetadata/AlbumUrl=Album URL",
            version = 4
        },
        {
            dataType = 'url',
            readOnly = true,
            searchable = false,
            browsable = false,
            id = 'pwImageURL',
            title = LOC "$$$/Piwigo/CustomMetadata/PhotoUrl=Photo URL",
            version = 4
        },
        {
            dataType = 'string',
            readOnly = true,
            searchable = true,
            browsable = true,
            id = 'pwUploadDate',
            title = LOC "$$$/Piwigo/CustomMetadata/UploadDate=Upload Date",
            version = 2
        },
        {
            dataType = 'string',
            readOnly = true,
            searchable = true,
            browsable = true,
            id = 'pwUploadTime',
            title = LOC "$$$/Piwigo/CustomMetadata/UploadTime=Upload Time",
            version = 2
        },
        {
            dataType = 'string',
            readOnly = true,
            searchable = false,
            browsable = false,
            id = 'pwCommentSync',
            title = 'pwCommentSync',
            version = 1
        },
        {
            dataType = 'string',
            readOnly = true,
            searchable = false,
            browsable = false,
            id = 'pwVideoPreset',
            title = LOC "$$$/Piwigo/CustomMetadata/VideoPreset=Video Preset",
            version = 6
        },
    }
}
