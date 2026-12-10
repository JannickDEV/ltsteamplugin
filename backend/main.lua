-- LuaTools injector stub.
-- The real backend is the LuaTools GUI desktop app (HTTP on 127.0.0.1:6767). This lua
-- backend has two jobs:
--   1. Put luatools.js onto the Steam store webkit context (copy into steamui/webkit +
--      Millennium.add_browser_js) — delivery is backend-only in Millennium.
--   2. Be the RPC bridge between the injected page and the app. luatools.js calls
--      window.Millennium.callServerMethod("luatools", "<Name>", args) — under real
--      Millennium that dispatches here (Millennium looks up a GLOBAL Lua function named
--      exactly "<Name>", NOT a member of the table this file returns — see
--      lua_host/main.cc's handle_evaluate). Each RPC function below just relays to the
--      app's HTTP API using Millennium's own http module (server-side, so — unlike a
--      page-context fetch() — it isn't subject to the browser's mixed-content blocking).
--
-- The non-Millennium ("LuaLoader") install mode has its own equivalent bridge:
-- LuaTools GUI's CefInjectorService, which polls the injected page over CDP and makes
-- the same HTTP calls from the app process itself. Any new RPC method added to
-- luatools.js needs a handler in BOTH places, or it only works under one loader.

local millennium  = require("millennium")
local fs          = require("fs")
local m_utils     = require("utils")
local logger      = require("plugin_logger")
local paths       = require("paths")
local steam_utils = require("steam_utils")
local http        = require("http")
local cjson       = require("json")

-- ── App backend bridge (127.0.0.1:6767) ────────────────────────────────────────

local BACKEND_BASE = "http://127.0.0.1:6767"

local function backend_request(method, path, body)
    local opts = { method = method, timeout = 15 }
    if body then
        opts.data = cjson.encode(body)
        opts.headers = { ["Content-Type"] = "application/json" }
    end
    local response, err = http.request(BACKEND_BASE .. path, opts)
    if not response then
        return cjson.encode({ success = false, error = tostring(err or "request failed") })
    end
    -- Millennium hands a string return to the page as parsed JSON when it parses, and as a
    -- bare string when it doesn't; every call site JSON.parse()s it, so a non-JSON body (an
    -- HTML error page, an empty 404) would throw there instead of reporting an error.
    local body = response.body or ""
    local ok = pcall(cjson.decode, body)
    if not ok then
        return cjson.encode({
            success = false,
            error = "LuaTools app returned HTTP " .. tostring(response.status or "?"),
        })
    end
    return body
end

-- ── Start a program or URL without blocking ───────────────────────────────────
-- utils.exec reads the command's stdout pipe until EOF. A program started with cmd's
-- `start` inherits that pipe's write end, so utils.exec('start "" "LuaTools.exe"') does
-- not return until LuaTools.exe exits — and the Lua host, which runs one call at a time,
-- stops answering every RPC meanwhile. PowerShell's Start-Process goes through
-- ShellExecute, which inherits no handles, so powershell exits and the pipe closes.

local function ps_quote(value)
    return "'" .. tostring(value):gsub("'", "''") .. "'"
end

local function shell_start(target, args)
    -- target and args end up inside a double-quoted cmd argument: refuse anything cmd
    -- would read as the end of the quotes or as a %variable%.
    if tostring(target):find('["%%\r\n]') or (args and tostring(args):find('["%%\r\n]')) then
        logger.warn("Refusing to start " .. tostring(target) .. ": unsupported characters")
        return false
    end
    local ps = "Start-Process -FilePath " .. ps_quote(target)
    if args and args ~= "" then
        ps = ps .. " -ArgumentList " .. ps_quote(args)
    end
    local _, err = m_utils.exec(
        'powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Command "'
        .. ps .. '"'
    )
    if err then
        logger.warn("Failed to start " .. tostring(target) .. ": " .. tostring(err))
        return false
    end
    return true
end

-- ── Ensure the app is running ──────────────────────────────────────────────────
-- Mirrors what the non-Millennium DLL hijack does (launch_luatools() in
-- steampluginback/src/lib.rs) — that code never runs under Millennium (Millennium owns
-- wsock32.dll instead), so nothing else brings the backend up in this mode.

local function ensure_backend_running()
    local response = http.get(BACKEND_BASE .. "/has/0", { timeout = 2 })
    if response then return end -- already up

    local local_appdata = m_utils.getenv("LOCALAPPDATA")
    if not local_appdata or local_appdata == "" then
        logger.warn("LOCALAPPDATA not available, cannot launch LuaTools backend")
        return
    end

    local exe_path = local_appdata .. "\\LuaTools\\current\\LuaTools.exe"
    if not fs.exists(exe_path) then
        logger.warn("LuaTools.exe not found at " .. exe_path .. " (not installed?)")
        return
    end

    if shell_start(exe_path, "--minimized") then
        logger.log("Launched LuaTools backend: " .. exe_path)
    end
end

-- ── RPC handlers (must be GLOBAL functions — Millennium looks these up by name) ─

function HasLuaToolsForApp(appid)
    return backend_request("GET", "/has/" .. tostring(appid))
end

function DeleteLuaToolsForApp(appid)
    return backend_request("POST", "/remove/" .. tostring(appid))
end

function CheckApisForApp(appid)
    return backend_request("POST", "/check-sources/" .. tostring(appid))
end

function StartAddViaLuaToolsFromUrl(appid, source)
    return backend_request("POST", "/download/" .. tostring(appid), { source = source })
end

function GetAddViaLuaToolsStatus(appid)
    return backend_request("GET", "/download-status/" .. tostring(appid))
end

function CancelAddViaLuaTools(appid)
    return backend_request("POST", "/cancel/" .. tostring(appid))
end

function RestartSteam()
    return backend_request("POST", "/restart-steam")
end

function StartLuaToolsAdd(appid)
    return backend_request("POST", "/add/" .. tostring(appid))
end

function GetLuaToolsAddStatus(appid)
    return backend_request("GET", "/add-status/" .. tostring(appid))
end

function PickLuaToolsAddSource(appid, source)
    return backend_request("POST", "/add-source/" .. tostring(appid), { source = source })
end

function OpenSettings()
    return backend_request("POST", "/open/settings")
end

function OpenFix(appid)
    return backend_request("POST", "/open/fix/" .. tostring(appid))
end

-- The Discord button and the SteamDB right-click in the loaded-apps list. Only plain
-- http(s) links, so a page can't hand this a local path or a command line.
function OpenExternalUrl(url)
    if type(url) == "table" then url = url.url end
    url = tostring(url or "")
    if not url:match("^https?://[%w%-%._~:/%?#%[%]@!%$&'%(%)%*%+,;=]+$") then
        return cjson.encode({ success = false, error = "Invalid URL" })
    end
    return cjson.encode({ success = shell_start(url) })
end

-- "Check for updates" in the LuaTools menu. Updates are the LuaTools app's job, so open
-- its settings page, where it checks for them, and tell the user that is where to look.
function CheckForUpdatesNow()
    local result = backend_request("POST", "/open/settings")
    local ok, decoded = pcall(cjson.decode, result)
    if ok and type(decoded) == "table" and decoded.success == false then
        return cjson.encode({
            success = false,
            message = "Could not reach the LuaTools app. Start it to check for updates.",
        })
    end
    return cjson.encode({
        success = true,
        message = "Updates are handled by the LuaTools app. It has been opened so you can check there.",
    })
end

-- "Games added since last Steam restart" popup: read the list, then dismiss it.
function ReadLoadedApps()
    return backend_request("GET", "/loaded-apps")
end

function DismissLoadedApps()
    return backend_request("POST", "/loaded-apps")
end

-- ── Webkit file management (lifted verbatim from the old backend) ─────────────

local function copy_webkit_files()
    local steam_dir = steam_utils.detect_steam_install_path()
    if not steam_dir or steam_dir == "" then return end

    local target_webkit_dir = fs.join(steam_dir, "steamui", "webkit")
    if not fs.exists(target_webkit_dir) then
        fs.create_directories(target_webkit_dir)
    end

    local public_dir = fs.join(paths.get_plugin_dir(), "public")

    local src_js = fs.join(public_dir, "luatools.js")
    local dst_js = fs.join(target_webkit_dir, "luatools.js")
    if fs.exists(src_js) then
        local content = m_utils.read_file(src_js)
        if content then m_utils.write_file(dst_js, content) end
    end

    local src_css = fs.join(public_dir, "steamdb-webkit.css")
    local dst_css = fs.join(target_webkit_dir, "steamdb-webkit.css")
    if fs.exists(src_css) then
        local content = m_utils.read_file(src_css)
        if content then m_utils.write_file(dst_css, content) end
    end
end

local function inject_webkit_files()
    millennium.add_browser_css("webkit/steamdb-webkit.css")
    millennium.add_browser_js("webkit/luatools.js")
end

-- ── Lifecycle ────────────────────────────────────────────────────────────────

local function on_load()
    logger.log("LuaTools injector stub loading (millennium " .. tostring(millennium.version()) .. ")")
    copy_webkit_files()
    inject_webkit_files()
    -- Report ready before probing for the app: the probe can take its full 2 s timeout
    -- when the app isn't running, and Steam shouldn't wait on that.
    millennium.ready()
    ensure_backend_running()
end

local function on_unload()
    logger.log("LuaTools injector stub unloading")
end

local function on_frontend_loaded()
    -- Re-copy so an updated luatools.js is picked up without a manual step.
    copy_webkit_files()
end

return {
    on_load            = on_load,
    on_unload          = on_unload,
    on_frontend_loaded = on_frontend_loaded,
}
