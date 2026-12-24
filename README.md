[Lire la version FR 🇫🇷](LISEZMOI.md)

# PiwigoPublish-lrc-plugin (Gotcha26 fork)

A Lightroom Classic plugin that publishes your photos and videos to a [Piwigo](https://piwigo.org/) gallery, straight from the Publish Services panel.

---

## About this fork

This is an independent fork of [Piwigo/PiwigoPublish-lrc-plugin](https://github.com/Piwigo/PiwigoPublish-lrc-plugin), created by Fiona Boston. It diverged in October 2026, starting from upstream version `20260920.36`. It has its own releases, version numbers and issue tracker: please report problems with this fork [here](https://github.com/Gotcha26/PiwigoPublish-lrc-plugin/issues), not to the original project.

On top of the original plugin, it adds:

- **Video publishing**, with optional compression before upload (see [Publishing videos](#publishing-videos)).
- **Clean format changes**: republish a PNG as a JPEG and the file on the server follows (see [Changing the export format](#changing-the-export-format-of-a-published-service)).
- **Safer logs**: your password and session tokens are masked.

```mermaid
flowchart LR
    LR["Lightroom Classic<br/>+ this plugin"] -->|Piwigo web API| PW["Your Piwigo gallery"]
    VT["Video Toolkit<br/>(optional, local)"] -.->|compresses videos| LR
    LC["Lightroom Companion<br/>(server plugin)"] -.->|video, format changes| PW
```

---

## Installation

1. Download `piwigoPublish-lrplugin-vX.Y.Z.zip` from the [latest release](https://github.com/Gotcha26/PiwigoPublish-lrc-plugin/releases/latest) and unzip it. Do **not** use the "Source code" archives: they are development copies, with update checks disabled.
2. Quit Lightroom Classic.
3. **Coming from the original plugin or an earlier version?** Replace your `piwigoPublish.lrplugin` folder with the new one. Your publish services are kept.
4. **First installation?** Start Lightroom, open *File > Plug-in Manager*, click **Add** and select the `piwigoPublish.lrplugin` folder.

You need a Piwigo gallery and a **webmaster** account on it.

---

## Documentation

The basics (connecting to your gallery, publishing, managing albums) are covered by the [wiki of the original project](https://github.com/Piwigo/PiwigoPublish-lrc-plugin/wiki). It describes the original plugin, so where this fork behaves differently, this page and the [release notes](https://github.com/Gotcha26/PiwigoPublish-lrc-plugin/releases) take precedence.

### Server plugins

Publishing photos needs nothing extra on the server. Some features do:

| Feature | Needed on your Piwigo server |
| --- | --- |
| Video publishing | [***Lightroom Companion***](https://fr.piwigo.org/ext/index.php?eid=1088) with a **Pro** licence |
| Server file renamed after a format change | ***Lightroom Companion*** (the Free edition is enough) |
| Custom sort order synchronisation | An up-to-date ***Lightroom Companion*** (the Free edition is enough), or the ***PiwigoPublish*** server plugin from the original project |

### Synchronising the photo order

Changing only the order of the photos does not make Lightroom send anything to Piwigo. After reordering, mark at least one photo of the collection to republish, then publish: the order of the whole album is sent.

### Publishing videos

1. Install ***Lightroom Companion*** on your server and activate its Pro licence.
2. In the publish service settings, use **Server Info > Enable Video Support**.
3. Optional: to compress videos before upload, set up the ***Video Toolkit*** bundled with the plugin. It needs Python and FFmpeg: see [its installation guide](video-toolkit/INSTALL.md) and [user guide](video-toolkit/VIDEO-TOOLKIT-USER-GUIDE.md).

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

## FAQ

**Do I have to remove the original plugin?**
Yes. Both share the same plugin identifier, so replace one with the other rather than installing them side by side.

**Do I need Lightroom Companion to publish photos?**
No. It is only needed for the features listed under [Server plugins](#server-plugins).

---

## Credits

PiwigoPublish was created by **Fiona Boston**. This fork is maintained by [Julien Moreau (Gotcha)](https://julien-moreau.fr/).

Thanks to:

- [All the contributors to Piwigo](https://piwigo.org/)
- [Jeffrey Friedl for JSON.lua](http://regex.info/blog/lua/json)
- [Bastian Machek and his Immich plugin](https://github.com/bmachek/lrc-immich-plugin)
- [Min Idzelis and his Immich plugin](https://github.com/midzelis/mi.Immich.Publisher)

---

## License

With the exception of JSON.lua, Copyright 2010-2017 Jeffrey Friedl, which is released under a Creative Commons CC-BY "Attribution" License: http://creativecommons.org/licenses/by/3.0/deed.en_US, this software is released under the GNU General Public License version 3 as published by the Free Software Foundation.

This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License along with this program.  If not, see <https://www.gnu.org/licenses/>.

---

##### Quick links:
| Resource | Link |
|---|---|
| Project | https://github.com/Gotcha26/PiwigoPublish-lrc-plugin |
| Releases | https://github.com/Gotcha26/PiwigoPublish-lrc-plugin/releases |
| Original project | https://github.com/Piwigo/PiwigoPublish-lrc-plugin |
| Lightroom Companion | https://fr.piwigo.org/ext/index.php?eid=1088 |
| Author | Gotcha (Julien Moreau) — https://julien-moreau.fr |
