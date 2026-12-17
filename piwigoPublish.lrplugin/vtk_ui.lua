--[[
    vtk_ui.lua - Video Toolkit UI section

    Extracted from PublishDialogSections.lua. Provides:
      - vtk_ui.videoDialog(f, propertyTable) : LrView section for Video Settings

    All globals (LrView, LrTasks, LrDialogs, LrPathUtils, LrSystemInfo,
    utils, JSON) are provided by Init.lua.

    Copyright (C) 2024 Fiona Boston <fiona@fbphotography.uk>.
    This file is part of PiwigoPublish (GPLv3).
]]

---@diagnostic disable: undefined-global

local vtk_ui = {}

local VTK_PRESETS       = { "small", "medium", "large", "xlarge", "xxl", "origin" }
local VTK_PRESET_LABELS = { LOC "$$$/Piwigo/PublishTask/SmallP=Small (480p)", LOC "$$$/Piwigo/PublishTask/MediumP=Medium (720p)", LOC "$$$/Piwigo/PublishTask/LargeP=Large (1080p)", LOC "$$$/Piwigo/PublishTask/XlargeP=XLarge (1440p)", LOC "$$$/Piwigo/PublishTask/XxlP=XXL (2160p)", LOC "$$$/Piwigo/PublishTask/OriginNoTranscode=Origin (no transcode)" }

-- Download URLs for external tools
local DL_PYTHON   = "https://www.python.org/downloads/"
local DL_FFMPEG   = "https://ffmpeg.org/download.html"
local DL_EXIFTOOL = "https://exiftool.org/"

-- One check at a time: two runs writing the same output file at once make the second
-- fail on Windows (file locked) and report "ffprobe not found" next to a valid result (#43)
local checkRunning = false
-- Property tables already observed: Lightroom may build the video section more than once
-- for the same service, and each build would add one more observer (#43)
local observedTables = setmetatable({}, { __mode = "k" })

-- *************************************************
-- Runs the Video Toolkit check (Python, FFmpeg, FFprobe, ExifTool) and fills the
-- detected paths. Used by the "Check Tools" button and when the toolkit is enabled (#43).
-- *************************************************
local function runToolCheck(propertyTable)
	do
		local python     = utils.resolveTool(propertyTable.vtkPythonPath, "python")
		local plugin     = rawget(_G, "_PLUGIN")
		local toolkitPath = utils.resolveToolkitPath(propertyTable.vtkToolkitPath, plugin.path)
		local isWindows  = (LrSystemInfo.osVersion():lower():find("win") ~= nil)
		local installCmd = isWindows and "winget install --id Gyan.FFmpeg" or "brew install ffmpeg"

		local tools = {
			{ key = "vtkFFmpegPath",   name = "FFmpeg",   val = propertyTable.vtkFFmpegPath },
			{ key = "vtkFFprobePath",  name = "FFprobe",  val = propertyTable.vtkFFprobePath },
			{ key = "vtkExifToolPath", name = "ExifTool", val = propertyTable.vtkExifToolPath },
		}
		for _, t in ipairs(tools) do
			if t.val and t.val ~= "" and not utils.fileExists(t.val) then
				LrDialogs.message(LOC "$$$/Piwigo/vtk_ui/VideoToolkitInvalidPath=Video Toolkit - Invalid Path",
					LOC "$$$/Piwigo/vtk_ui/ConfiguredPath=The configured path for" .. " " .. t.name .. " " .. LOC "$$$/Piwigo/vtk_ui/InvalidColon=is invalid:\n" .. t.val .. LOC "$$$/Piwigo/vtk_ui/FixPathAdvancedSettings=\n\nFix the path in Advanced settings, or clear the field to let the toolkit detect it automatically.", "critical")
				return
			end
		end

		if not utils.fileExists(python) then
			LrDialogs.message(LOC "$$$/Piwigo/vtk_ui/VideoToolkitPythonFound=Video Toolkit - Python Not Found",
				LOC "$$$/Piwigo/vtk_ui/PythonFoundAtColon=Python was not found at:\n" .. python .. LOC "$$$/Piwigo/vtk_ui/FixPathAdvancedSettings2=\n\nFix the path in Advanced settings, or clear the field for auto-detect.", "critical")
			return
		end
		if not utils.fileExists(toolkitPath) then
			LrDialogs.message(LOC "$$$/Piwigo/vtk_ui/VideoToolkitScriptFound=Video Toolkit - Script Not Found",
				LOC "$$$/Piwigo/vtk_ui/VideoToolkitPyFoundColon=video_toolkit.py not found at:\n" .. toolkitPath .. LOC "$$$/Piwigo/vtk_ui/FixPathAdvancedSettings2=\n\nFix the path in Advanced settings, or clear the field for auto-detect.", "critical")
			return
		end

		local outFile = LrPathUtils.child(LrPathUtils.getStandardFilePath("temp"), "vtk_check.json")
		local innerCmd = '"' .. python .. '" "' .. toolkitPath .. '" --mode check > "' .. outFile .. '" 2>&1'
		local cmd = isWindows and ('cmd /c "' .. innerCmd .. '"') or innerCmd
		local result = LrTasks.execute(cmd)
		local checkOutput = ""
		local fh = io.open(outFile, "r")
		if fh then checkOutput = fh:read("*a"); fh:close() end

		if result == 0 then
			local ok, parsed = pcall(JSON.decode, JSON, checkOutput)
			if ok and parsed then
				local function fillIfEmpty(key, val)
					if val and val ~= "not found" and (not propertyTable[key] or propertyTable[key] == "") then
						propertyTable[key] = val
					end
				end
				fillIfEmpty("vtkFFmpegPath",  parsed.ffmpeg)
				fillIfEmpty("vtkFFprobePath", parsed.ffprobe)
				fillIfEmpty("vtkExifToolPath", parsed.exiftool)
			end
			if not (propertyTable.vtkPythonPath and propertyTable.vtkPythonPath ~= "") then
				propertyTable.vtkPythonPath = python
			end
			if not (propertyTable.vtkToolkitPath and propertyTable.vtkToolkitPath ~= "") then
				propertyTable.vtkToolkitPath = toolkitPath
			end
			LrDialogs.message(LOC "$$$/Piwigo/vtk_ui/VideoToolkitOk=Video Toolkit - OK",
				LOC "$$$/Piwigo/vtk_ui/AllToolsVerifiedWorking=All tools verified and working.\n\nDetected paths have been filled in Advanced settings.", "info")
		else
			LrDialogs.message(LOC "$$$/Piwigo/vtk_ui/VideoToolkitFfprobeFound=Video Toolkit - FFprobe Not Found",
				LOC "$$$/Piwigo/vtk_ui/PythonToolkitWorking=Python and the toolkit are working, but ffprobe was not found.\n\n"
				.. LOC "$$$/Piwigo/vtk_ui/InstallFfmpegIncludesFfprobeColon=Install FFmpeg (includes ffprobe):\n" .. "  " .. installCmd .. "\n\n"
				.. LOC "$$$/Piwigo/vtk_ui/SetFfprobePath=Or set the FFprobe path in Advanced settings.", "critical")
		end
	end
end

function vtk_ui.checkTools(propertyTable)
	if checkRunning then
		log:info("vtk_ui.checkTools - a check is already running, request ignored")
		return
	end
	checkRunning = true
	LrTasks.startAsyncTask(function()
		local ok, err = LrTasks.pcall(runToolCheck, propertyTable)
		checkRunning = false
		if not ok then
			log:warn("vtk_ui.checkTools - check failed: " .. tostring(err))
		end
	end)
end

function vtk_ui.videoDialog(f, propertyTable)
	-- #43: enabling the toolkit checks the tools right away (not when it is disabled)
	if not observedTables[propertyTable] then
		observedTables[propertyTable] = true
		propertyTable:addObserver('vtkEnabled', function(_, _, enabled)
			if enabled then
				vtk_ui.checkTools(propertyTable)
			end
		end)
	end

	local bind = LrView.bind
	local share = LrView.share

	-- Build preset items list for popup_menu
	local presetItems = {}
	for i, key in ipairs(VTK_PRESETS) do
		presetItems[#presetItems + 1] = { title = VTK_PRESET_LABELS[i], value = key }
	end

	-- Helper: section header row
	local function sectionHeader(title)
		return f:row {
			f:static_text {
				title = title,
				fill_horizontal = 1,
				font = "<system/bold>",
				text_color = LrColor(0.4, 0.4, 0.4),
			},
		}
	end

	-- Helper: download button (small, opens URL)
	local function dlButton(url, tip)
		return f:push_button {
			title = LOC "$$$/Piwigo/UpdateChecker/Download=Download",
			tooltip = tip,
			width_in_chars = 9,
			action = function() LrHttp.openUrlInBrowser(url) end,
		}
	end

	return {
		title = LOC "$$$/Piwigo/vtk_ui/VideoSettings=Video Settings",
		bind_to_object = propertyTable,

		f:group_box {
			title = LOC "$$$/Piwigo/vtk_ui/VideoToolkit=Video Toolkit",
			fill_horizontal = 1,

			f:spacer { height = 2 },

			-- "Include" first (intent), then "Enable" (mechanism)
			f:row {
				fill_horizontal = 1,
				f:checkbox {
					title = LOC "$$$/Piwigo/vtk_ui/IncludeVideoFilesPublications=Include video files in publications",
					fill_horizontal = 1,
					value = bind "vtkIncludeVideo",
					tooltip = LOC "$$$/Piwigo/vtk_ui/IncludeVideoFilesPublications2=Include video files in publications.",
				},
			},

			f:row {
				fill_horizontal = 1,
				f:checkbox {
					title = LOC "$$$/Piwigo/vtk_ui/EnableVideoToolkitLocal=Enable Video Toolkit (local transcoding)",
					fill_horizontal = 1,
					value = bind "vtkEnabled",
					tooltip = LOC "$$$/Piwigo/vtk_ui/WhenEnabledVideosTranscoded=When enabled, videos are transcoded locally by the Video Toolkit before upload.",
					enabled = bind "vtkIncludeVideo",
				},
			},

			f:spacer { height = 4 },

			-- Encoding Settings
			f:separator { fill_horizontal = 1 },
			sectionHeader(LOC "$$$/Piwigo/vtk_ui/EncodingSettings=Encoding Settings"),
			f:column {
				fill_horizontal = 1,
				enabled = bind "vtkEnabled",

				f:spacer { height = 2 },

				-- Default preset + Hardware accel on same row
				f:row {
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/DefaultPresetColon=Default preset:",
						alignment = 'right',
						width = share 'vtk_label_w',
					},
					f:popup_menu {
						value = bind "vtkDefaultPreset",
						items = presetItems,
						tooltip = LOC "$$$/Piwigo/vtk_ui/PresetAppliedAllVideos=Preset applied to all videos unless overridden per collection.",
					},
					f:spacer { width = 16 },
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/HardwareAccelColon=Hardware accel:",
						alignment = 'right',
					},
					f:popup_menu {
						value = bind "vtkHardwareAccel",
						items = {
							{ title = LOC "$$$/Piwigo/vtk_ui/AutoDetectGpu=Auto (detect GPU)", value = "auto" },
							{ title = LOC "$$$/Piwigo/vtk_ui/CpuOnlyLibx=CPU only (libx264)", value = "cpu" },
							{ title = LOC "$$$/Piwigo/vtk_ui/GpuForce=GPU (force)", value = "gpu" },
						},
						tooltip = LOC "$$$/Piwigo/vtk_ui/GpuHardwareAccelerationAuto=GPU hardware acceleration. Auto detects the best available encoder. HDR sources always use CPU (tonemap).",
					},
				},

				f:spacer { height = 2 },

				-- Poster thumbnail + Poster at on same row
				f:row {
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/PosterThumbnailColon=Poster thumbnail:",
						alignment = 'right',
						width = share 'vtk_label_w',
					},
					f:checkbox {
						title = LOC "$$$/Piwigo/vtk_ui/GeneratePosterJpg=Generate poster (JPG)",
						value = bind "vtkGeneratePoster",
						tooltip = LOC "$$$/Piwigo/vtk_ui/ExtractJpgThumbnailFrom=Extract a JPG thumbnail from the video and upload as representative image.",
					},
					f:spacer { width = 16 },
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/PosterAtColon=Poster at:",
						alignment = 'right',
					},
					f:edit_field {
						value = bind "vtkPosterTimestamp",
						width_in_chars = 4,
						tooltip = LOC "$$$/Piwigo/vtk_ui/PercentageVideoDuration=Percentage of video duration for the thumbnail frame (0-95).",
						enabled = bind "vtkGeneratePoster",
					},
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/Duration=% of duration",
						alignment = 'left',
					},
				},
			},

			f:spacer { height = 4 },

			-- Status (before Advanced)
			f:separator { fill_horizontal = 1 },
			sectionHeader(LOC "$$$/Piwigo/Info/Status=Status"),
			f:column {
				fill_horizontal = 1,
				enabled = bind "vtkEnabled",

				f:spacer { height = 2 },

				f:row {
					f:static_text {
						title = LrView.bind {
							keys = { "vtkEnabled", "vtkIncludeVideo" },
							operation = function(_, values, _)
								if not values.vtkIncludeVideo then
									return LOC "$$$/Piwigo/vtk_ui/VideoFilesIncluded=Video files not included."
								end
								if not values.vtkEnabled then
									return LOC "$$$/Piwigo/vtk_ui/VideoToolkitDisabledVideos=Video Toolkit disabled - videos uploaded as-is."
								end
								return LOC "$$$/Piwigo/vtk_ui/UseCheckToolsVerify=Use 'Check Tools' to verify installation."
							end,
						},
						fill_horizontal = 1,
						alignment = 'left',
						font = "<system/small>",
					},
				},

				f:spacer { height = 2 },

				f:row {
					f:push_button {
						title = LOC "$$$/Piwigo/vtk_ui/CheckTools=Check Tools" .. "...",
						width = share 'buttonwidth',
						enabled = bind "vtkEnabled",
						tooltip = LOC "$$$/Piwigo/vtk_ui/RunVideoToolkitVerify=Run Video Toolkit to verify Python, FFmpeg and ExifTool installations.",
						action = function(_)
							vtk_ui.checkTools(propertyTable)
						end,
					},
				},

				f:spacer { height = 2 },
			},

			f:spacer { height = 4 },

			-- Advanced paths (after Status)
			f:separator { fill_horizontal = 1 },
			sectionHeader(LOC "$$$/Piwigo/vtk_ui/AdvancedToolPaths=Advanced - Tool Paths"),
			f:column {
				fill_horizontal = 1,
				enabled = bind "vtkEnabled",

				f:spacer { height = 2 },

				f:row {
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/PythonColon=Python:",
						alignment = 'right',
						width = share 'vtk_label_w',
					},
					f:edit_field {
						value = bind "vtkPythonPath",
						fill_horizontal = 1,
						tooltip = LOC "$$$/Piwigo/vtk_ui/FullPathPythonExe=Full path to python.exe (leave blank for auto-detect).",
						placeholder_string = LOC "$$$/Piwigo/vtk_ui/AutoDetect=(auto-detect)",
					},
					dlButton(DL_PYTHON, LOC "$$$/Piwigo/vtk_ui/DownloadPythonFromPython=Download Python from python.org"),
				},

				f:row {
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/FfmpegColon=FFmpeg:",
						alignment = 'right',
						width = share 'vtk_label_w',
					},
					f:edit_field {
						value = bind "vtkFFmpegPath",
						fill_horizontal = 1,
						tooltip = LOC "$$$/Piwigo/vtk_ui/FullPathFfmpegExe=Full path to ffmpeg.exe (leave blank for auto-detect).",
						placeholder_string = LOC "$$$/Piwigo/vtk_ui/AutoDetect=(auto-detect)",
					},
					dlButton(DL_FFMPEG, LOC "$$$/Piwigo/vtk_ui/DownloadFfmpegFromFfmpeg=Download FFmpeg from ffmpeg.org (includes ffprobe)"),
				},

				f:row {
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/FfprobeColon=FFprobe:",
						alignment = 'right',
						width = share 'vtk_label_w',
					},
					f:edit_field {
						value = bind "vtkFFprobePath",
						fill_horizontal = 1,
						tooltip = LOC "$$$/Piwigo/vtk_ui/FullPathFfprobeExe=Full path to ffprobe.exe (leave blank for auto-detect). Included in the FFmpeg package.",
						placeholder_string = LOC "$$$/Piwigo/vtk_ui/AutoDetect=(auto-detect)",
					},
					dlButton(DL_FFMPEG, LOC "$$$/Piwigo/vtk_ui/DownloadFfmpegFromFfmpeg=Download FFmpeg from ffmpeg.org (includes ffprobe)"),
				},

				f:row {
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/ExiftoolColon=ExifTool:",
						alignment = 'right',
						width = share 'vtk_label_w',
					},
					f:edit_field {
						value = bind "vtkExifToolPath",
						fill_horizontal = 1,
						tooltip = LOC "$$$/Piwigo/vtk_ui/FullPathExiftoolExe=Full path to exiftool.exe (leave blank for auto-detect, optional).",
						placeholder_string = LOC "$$$/Piwigo/vtk_ui/AutoDetectOptional=(auto-detect, optional)",
					},
					dlButton(DL_EXIFTOOL, LOC "$$$/Piwigo/vtk_ui/DownloadExiftoolFromExiftool=Download ExifTool from exiftool.org"),
				},

				f:row {
					f:static_text {
						title = LOC "$$$/Piwigo/vtk_ui/PresetsFileColon=Presets file:",
						alignment = 'right',
						width = share 'vtk_label_w',
					},
					f:edit_field {
						value = bind "vtkPresetsFile",
						fill_horizontal = 1,
						tooltip = LOC "$$$/Piwigo/vtk_ui/PathCustomPresetsJson=Path to a custom presets.json file (leave blank for built-in presets).",
						placeholder_string = LOC "$$$/Piwigo/vtk_ui/BuiltPresets=(built-in presets)",
					},
				},

				f:spacer { height = 2 },
			},
		},
	}
end

return vtk_ui
