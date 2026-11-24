-- CaptionCentre launcher for DaVinci Resolve: Workspace > Scripts > CaptionCentre
--
-- This file is a TEMPLATE. `scripts/resolve-bundle.js` embeds every Lua module
-- below (Resolve 21.1.2+ removed loadfile/require from this scripting state,
-- so modules travel inside the launcher and are compiled with load()). The
-- CaptionCentre app then writes the installed copy into Resolve's
-- Scripts/Utility folder on startup, baking the real install paths into the
-- [[...]] placeholders.
--
-- Running it starts the bridge the app talks to and asks the app's "Open from
-- Resolve" helper to open CaptionCentre. Running it again restarts the bridge.
---@diagnostic disable: undefined-global

local resources_folder = [[__CC_RESOURCES_FOLDER__]]
local app_executable = [[__CC_APP_EXECUTABLE__]]
-- ANSI-safe mailbox path from the app (nil in an unsubstituted copy).
local mailbox_dir = __CC_MAILBOX_DIR__
local module_bundle = __CC_MODULE_BUNDLE__

local function report(message)
    print("[CaptionCentre] " .. message)
end

if type(mailbox_dir) ~= "string" or mailbox_dir == "" then
    report("ERROR: this launcher was not installed by the CaptionCentre app.")
    report("Open CaptionCentre once (it installs this script), then run it again.")
    return
end

local ok, err = pcall(function()
    local chunk, load_err = load(module_bundle.bootstrap, "=CaptionCentre/bootstrap")
    if not chunk then
        error("could not compile bootstrap: " .. tostring(load_err))
    end
    local boot = chunk()
    -- mode = "manual": ask any running bridge to stop and take over with a
    -- fresh one. open_app: ask the "Open from Resolve" helper to open the app.
    boot(module_bundle, resources_folder, app_executable, false,
        { mode = "manual", mailbox_dir = mailbox_dir, open_app = true })
end)

if not ok then
    report("ERROR: the CaptionCentre bridge stopped: " .. tostring(err))
    report("Please run Workspace > Scripts > CaptionCentre again. If this keeps")
    report("happening, reinstall CaptionCentre and include this message in a bug report.")
end
