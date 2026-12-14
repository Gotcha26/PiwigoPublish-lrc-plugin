# PiwigoPublish-lrc-plugin

A Lightroom Classic plugin which publishes images to a Piwigo host via the Piwigo API.

Please see the [Wiki](https://github.com/Piwigo/PiwigoPublish-lrc-plugin/wiki) for documentation

---

## Changing the export format of a published service

Republishing a photo replaces it on Piwigo in place: it keeps its Piwigo id, albums, comments and links. Piwigo itself, however, writes the new content to the **existing** file on the server, so after a format change (for example PNG to JPEG) the server file kept its old extension — a `.png` file containing a JPEG image. Tools that read the extension then build image URLs that do not exist.

- **With the Lightroom Companion plugin** installed and active on your Piwigo server (the Free edition is enough), the plugin now renames the server file to match its new format right after each republish, and the photo keeps its Piwigo id.
- **Without it**, photos are still updated as before, and one message at the end of the publish tells you how many photos kept their old extension.
- **Photos already affected** can be fixed with *Library > Plug-in Extras > Piwigo Publisher Extra Options > Check Image Formats on Piwigo*. It only looks at the photos published by the selected service, lists those whose file extension no longer matches their format, and aligns them on confirmation. It needs the Lightroom Companion plugin.

---

## Sharing the log file in a bug report

The plugin log (`PiwigoPublishPlugin.log`) masks your Piwigo password, the `pwg_token` and the session cookies (`****`) before writing requests, parameters, headers or server responses.

**Logs written by earlier versions may contain your password in clear** (it was logged when a connection failed). Delete the old log file before sharing it, or check it first and remove any `password=...` line. Its location:

- Windows: `%USERPROFILE%\AppData\Local\Adobe\Lightroom\Logs\LrClassicLogs\PiwigoPublishPlugin.log` (Lightroom Classic 14 and later) or `%USERPROFILE%\Documents\LrClassicLogs\PiwigoPublishPlugin.log` (earlier versions)
- macOS: `~/Library/Logs/Adobe/Lightroom/LrClassicLogs/PiwigoPublishPlugin.log` (Lightroom Classic 14 and later) or `~/Documents/LrClassicLogs/PiwigoPublishPlugin.log` (earlier versions)

---

## HDR Bracketing plugin

The HDR Bracketing plugin (stacking bracket sequences, fixing the EXIF of merged HDR DNGs) started in this repository and now lives in its own: [Gotcha26/lrc-hdr-bracketing](https://github.com/Gotcha26/lrc-hdr-bracketing), with its history and issues.

---

## Disclaimer

With the exception of JSON.lua, Copyright 2010-2017 Jeffrey Friedl, which is released under a Creative Commons CC-BY "Attribution" License: http://creativecommons.org/licenses/by/3.0/deed.en_US, and md5.lua, Copyright (c) 2013 Enrique García Cota + Adam Baldwin + hanzao + Equi 4 Software which is released under an MIT license, this software is released under the GNU General Public License version 3 as published by the Free Software Foundation.
         
This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License along with this program.  If not, see <https://www.gnu.org/licenses/>.

---

## CREDITS

As a user of both Lightroom Classic and Piwigo, the ability use the powerful Publishing Service in LrC to keep my Piwigo galleries up to date is very appealing. I've been a long time user of a popular plugin that has been providing this functionality, but unfortunately since the version 15 release of LrC that has not been available. 

This plugin was developed to allow me to continue publishing to Piwigo from LrC, and I have looked at the work of others for help and ideas in developing this plugin. In particular, the following should be credited:

[All the contributers to Piwigo](https://piwigo.org/)

[Julien Moreau for contributing various improvements](https://julien-moreau.fr/)

[Jeffrey Friedl for JSON.lua](http://regex.info/blog/lua/json)

[Bastian Machek with his Immich Plugin](https://github.com/bmachek/lrc-immich-plugin)

[Min Idzelis with his Immich Plugin](https://github.com/midzelis/mi.Immich.Publisher)

