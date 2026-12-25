--[[
Loomera — KOReader plugin.

Syncs reading sessions, highlights and finished books (+ your star rating) to a
self-hosted Loomera server, and browses its OPDS library.
Designed to REPLACE Syncthing: every network call is pcall-guarded and surfaces a
clear InfoMessage on failure so it can never crash KOReader.

When it syncs (never forcing Wi-Fi on except when you tap Sync / Check for updates):
  * as soon as Wi-Fi connects, on sleep, on power-off and when a book closes;
  * right after you mark a book finished (or rate it) — if the server is reachable.
New magazine issues your server publishes are downloaded into Periodicals/ when
Wi-Fi comes up (at most every 3 hours) or via Tools → Loomera → Download periodicals
& feeds — and so are articles from your own RSS feeds (Periodicals/Feeds/<Feed>/,
newest unread few per feed; finished ones are cleared after their highlights sync).
Before each push it asks KOReader to write the open book's progress + stats to
disk, and checkpoints the SQLite WAL, so the server never gets a stale copy.

Server contract (all POSTs/GETs except /opds carry  Authorization: Bearer <token>):
  POST /nightly/reading_rows   JSON {rows:[...]}   new reading sessions only (with
                               the book's MD5 fingerprint); weekly + manual syncs
  POST /nightly/reading        multipart statistics.sqlite3 — the full reconcile
  POST /nightly/highlights     multipart metadata.epub.lua + book=<base name>
  POST /nightly/koreader_event JSON {events:[...]}  finished / reading / rating
  GET  /nightly/koreader-plugin/manifest|file/<name>   self-update
  GET  /nightly/koreader/periodicals/manifest|file    magazine issues → Periodicals/
  GET  /nightly/koreader/feeds/manifest|file?id=      your feeds → Periodicals/Feeds/
  POST /nightly/koreader/feeds/read  JSON {ids:[...]} articles finished/deleted here
  GET  /opds                   OPDS catalog (no auth)
Older servers without the newer endpoints are detected (404) and the plugin falls
back to the full upload, so a new plugin is safe against an old server.

Per-install add-ons: if the server ships an optional loomera_local.lua (a file a
server's own extension adds to its self-update manifest), it's loaded at the end
of this file and may add sync steps via Loomera.sync_hooks. Stock servers ship none.
]]--

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local MultiInputDialog = require("ui/widget/multiinputdialog")
-- ltn12 (part of the luasocket stack) is required lazily inside
-- httpPostMultipart so that on a stripped build lacking the socket stack the
-- plugin still LOADS (menus + OPDS browse keep working; only network sync degrades).
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

-- Public plugin repo. "Check for updates" reads the version from this repo's
-- _meta.lua (raw) and compares it to this install's _meta.lua version. The raw
-- file is fetched as plain text and pattern-matched — never executed.
local REPO_URL = "https://github.com/apartri/Loomera-Koreader"
local UPDATE_META_URL =
    "https://raw.githubusercontent.com/apartri/Loomera-Koreader/main/loomera.koplugin/_meta.lua"

local Loomera = WidgetContainer:extend{
    name = "loomera",
    -- Minimum gap (seconds) between sync-on-sleep pushes, to debounce rapid
    -- suspend/close cycles from hammering the server.
    AUTOSYNC_DEBOUNCE = 60,
    -- Short timeout (seconds) for the reachability probe so the sleep-sync
    -- never blocks the UI when the server is down / out of range.
    PROBE_TIMEOUT = 4,
    -- Extra sync steps added by an optional per-install loomera_local.lua.
    sync_hooks = {},
    -- Seconds to wait after Wi-Fi connects before syncing (DNS/DHCP settle).
    WIFI_SYNC_DELAY = 5,
    -- Full stats reconcile at least this often (the rest are delta pushes).
    FULL_SYNC_EVERY = 7 * 86400,
    -- Check the server for new periodical issues at most this often (on Wi-Fi up).
    PERIODICALS_EVERY = 3 * 3600,
    -- Delta pushes re-send this much history: KOReader inserts a page's row when
    -- you LEAVE the page, so a row can land with a start_time a bit older than
    -- the newest one already sent. The server upserts, so overlap is harmless.
    DELTA_OVERLAP = 6 * 3600,
    -- Above this many new rows, send the whole DB instead of a JSON delta.
    MAX_DELTA_ROWS = 20000,
    -- Check the server for a plugin update at most this often (on Wi-Fi syncs).
    UPDATE_CHECK_EVERY = 86400,
}

-- Shared by every Loomera instance (the reader and the file browser each get
-- one), so a close→file-browser hop doesn't sync twice.
local _last_autosync = 0

------------------------------------------------------------------------------
-- Config loading
------------------------------------------------------------------------------

-- On-device fallback settings file (used when loomera_config.lua is empty, i.e.
-- the plugin was installed without the wizard baking in a URL/token).
local function settings_path()
    return DataStorage:getSettingsDir() .. "/loomera.lua"
end

-- Defensive JSON decode. KOReader ships rapidjson; older builds ship dkjson as
-- "json". Try both; return nil on any failure so callers degrade gracefully.
local function decode_json(str)
    if type(str) ~= "string" or str == "" then return nil end
    local ok, mod = pcall(require, "rapidjson")
    if ok and mod and mod.decode then
        local ok2, res = pcall(mod.decode, str)
        if ok2 and type(res) == "table" then return res end
    end
    local ok3, mod3 = pcall(require, "json")
    if ok3 and mod3 and mod3.decode then
        local ok4, res4 = pcall(mod3.decode, str)
        if ok4 and type(res4) == "table" then return res4 end
    end
    return nil
end

-- JSON encode with the same rapidjson → json fallback. nil on failure (e.g. a
-- title with invalid UTF-8) — callers then fall back to a file upload.
local function encode_json(tbl)
    local ok, mod = pcall(require, "rapidjson")
    if ok and mod and mod.encode then
        local ok2, res = pcall(mod.encode, tbl)
        if ok2 and type(res) == "string" then return res end
    end
    local ok3, mod3 = pcall(require, "json")
    if ok3 and mod3 and mod3.encode then
        local ok4, res4 = pcall(mod3.encode, tbl)
        if ok4 and type(res4) == "string" then return res4 end
    end
    return nil
end

function Loomera:init()
    -- 1) wizard-baked config (shipped template returns empty strings).
    local cfg = {}
    local ok, loaded = pcall(require, "loomera_config")
    if ok and type(loaded) == "table" then cfg = loaded end
    self.server_url = (cfg.server_url or ""):gsub("%s+", "")
    self.sync_token = (cfg.sync_token or ""):gsub("%s+", "")
    self.from_wizard = (self.server_url ~= "" and self.sync_token ~= "")

    -- 2) on-device fallback (any URL/token the user typed in the on-device
    --    Settings dialog when the wizard didn't bake them in).
    self.store = LuaSettings:open(settings_path())
    if not self.from_wizard then
        self.server_url = (self.store:readSetting("server_url") or self.server_url or ""):gsub("%s+", "")
        self.sync_token = (self.store:readSetting("sync_token") or self.sync_token or ""):gsub("%s+", "")
    end

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    -- Seamless library: auto-register our OPDS feed into KOReader's native OPDS
    -- browser list the moment the plugin loads, so "Loomera Library" simply
    -- appears in Search -> OPDS catalog with no manual add. Guarded so a failure
    -- here can never block plugin init.
    pcall(function() self:registerCatalog() end)
end

function Loomera:isConfigured()
    return self.server_url ~= "" and self.sync_token ~= ""
end

-- Trim any trailing slashes so we can safely append "/nightly/..." etc.
function Loomera:baseUrl()
    return (self.server_url or ""):gsub("/+$", "")
end

------------------------------------------------------------------------------
-- HTTP: multipart/form-data POST helper
------------------------------------------------------------------------------

-- parts: list of { name=, filename=(optional), content_type=(optional), data= }
-- Returns ok(boolean), code(number|string), body(string).
-- Picks ssl.https for https:// URLs, socket.http otherwise. Built manually so
-- we control the boundary, Content-Length, and Authorization header exactly.
function Loomera.httpPostMultipart(url, parts, token)
    local is_https = url:lower():match("^https://") ~= nil
    -- Require lazily and guarded: a stripped build might lack ssl.https / ltn12.
    local httpmod, ltn12
    do
        local mod_name = is_https and "ssl.https" or "socket.http"
        local ok, mod = pcall(require, mod_name)
        if not ok or not mod then
            return false, "no-http", "HTTP module unavailable: " .. mod_name
        end
        httpmod = mod
        local ok2, l = pcall(require, "ltn12")
        if not ok2 or not l then
            return false, "no-ltn12", "ltn12 module unavailable"
        end
        ltn12 = l
    end

    local boundary = "----LoomeraBoundary" .. tostring(os.time()) .. tostring(math.random(100000, 999999))
    local CRLF = "\r\n"
    local chunks = {}
    for _i, p in ipairs(parts) do
        local header = "--" .. boundary .. CRLF
            .. 'Content-Disposition: form-data; name="' .. p.name .. '"'
        if p.filename then
            header = header .. '; filename="' .. p.filename .. '"'
        end
        header = header .. CRLF
        if p.content_type then
            header = header .. "Content-Type: " .. p.content_type .. CRLF
        end
        header = header .. CRLF
        chunks[#chunks + 1] = header
        chunks[#chunks + 1] = p.data or ""
        chunks[#chunks + 1] = CRLF
    end
    chunks[#chunks + 1] = "--" .. boundary .. "--" .. CRLF
    local body = table.concat(chunks)

    local resp = {}
    local headers = {
        ["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
        ["Content-Length"] = tostring(#body),
    }
    if token and token ~= "" then
        headers["Authorization"] = "Bearer " .. token
    end

    -- socket.http / ssl.https request returns: r (1 or nil), code, headers,
    -- status. We pcall it and bundle BOTH r and code into a table so neither is
    -- lost (pcall keeps all return values: ok, r, code, ...).
    local ok, r, code = pcall(httpmod.request, {
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(resp),
    })
    if not ok then
        -- The request threw (e.g. TLS handshake / DNS failure). `r` holds the
        -- error object in this case.
        return false, "exception", tostring(r)
    end
    if r == nil then
        -- request returned nil; `code` is the error string (e.g. "connection
        -- refused", "timeout", "host not found").
        return false, "request-failed", tostring(code)
    end
    -- Success path: `code` is the numeric HTTP status; resp holds the body.
    return true, code, table.concat(resp)
end

-- Generic request: o = { url=, method=, body=, content_type=, token=, timeout= }.
-- Mirrors the lazy/guarded module loading of httpPostMultipart. Returns
-- ok(boolean), code(number|string), body(string). `timeout` (seconds) is applied
-- to the socket layer so a dead server fails fast instead of blocking the UI.
function Loomera.httpRequest(o)
    local url = o.url
    local is_https = url:lower():match("^https://") ~= nil
    local mod_name = is_https and "ssl.https" or "socket.http"
    local ok, httpmod = pcall(require, mod_name)
    if not ok or not httpmod then
        return false, "no-http", "HTTP module unavailable: " .. mod_name
    end
    local ok2, ltn12 = pcall(require, "ltn12")
    if not ok2 or not ltn12 then
        return false, "no-ltn12", "ltn12 module unavailable"
    end
    local headers = {}
    if o.body then
        headers["Content-Type"] = o.content_type or "application/octet-stream"
        headers["Content-Length"] = tostring(#o.body)
    end
    if o.token and o.token ~= "" then
        headers["Authorization"] = "Bearer " .. o.token
    end
    -- socket.http / ssl.https honour the module's TIMEOUT field; set it
    -- best-effort and restore it so other callers aren't perturbed.
    local prev_timeout = httpmod.TIMEOUT
    if o.timeout then httpmod.TIMEOUT = o.timeout end
    local resp = {}
    local okr, r, code = pcall(httpmod.request, {
        url = url,
        method = o.method or (o.body and "POST" or "GET"),
        headers = headers,
        source = o.body and ltn12.source.string(o.body) or nil,
        sink = ltn12.sink.table(resp),
    })
    httpmod.TIMEOUT = prev_timeout
    if not okr then
        return false, "exception", tostring(r)
    end
    if r == nil then
        return false, "request-failed", tostring(code)
    end
    return true, code, table.concat(resp)
end

-- GET (optionally Bearer-authenticated).
function Loomera.httpGet(url, timeout, token)
    return Loomera.httpRequest{ url = url, timeout = timeout, token = token }
end

-- POST a Lua table as JSON. ok=false, code="encode" if it can't be encoded.
function Loomera.httpPostJson(url, tbl, token, timeout)
    local body = encode_json(tbl)
    if not body then return false, "encode", "could not encode JSON" end
    return Loomera.httpRequest{ url = url, body = body, content_type = "application/json",
                                token = token, timeout = timeout or 60 }
end

------------------------------------------------------------------------------
-- File reading
------------------------------------------------------------------------------

local function read_file_bytes(path)
    if not path then return nil, "no path" end
    local f, err = io.open(path, "rb")
    if not f then return nil, err or ("cannot open " .. path) end
    local data = f:read("*a")
    f:close()
    if not data then return nil, "empty read: " .. path end
    return data
end

local function basename(path)
    if not path then return nil end
    return path:gsub("[/\\]+$", ""):match("([^/\\]+)$") or path
end

-- Return a file's last-modification time (epoch seconds), or nil if unknown.
-- Uses lfs (LuaFileSystem, always present in KOReader) and guards everything so
-- a missing path / odd FS just yields nil (treated as "needs push" by callers).
local function file_mtime(path)
    if not path then return nil end
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok or not lfs then
        ok, lfs = pcall(require, "lfs")
    end
    if not ok or not lfs or not lfs.attributes then return nil end
    local ok2, attr = pcall(lfs.attributes, path, "modification")
    if ok2 and type(attr) == "number" then return attr end
    return nil
end

-- Strip the file extension from a basename, e.g. "Dune.epub" -> "Dune".
local function strip_ext(name)
    if not name then return nil end
    return (name:gsub("%.[%w]+$", ""))
end

------------------------------------------------------------------------------
-- Status helpers
------------------------------------------------------------------------------

function Loomera:notify(msg, timeout)
    UIManager:show(InfoMessage:new{ text = msg, timeout = timeout or 3 })
end

-- Turn an httpPostMultipart result into a user-facing message. On HTTP 2xx with
-- a JSON body, surface {status,count}/{written}; otherwise a clear error.
local function format_result(ok, code, body)
    if not ok then
        return false, T(_("Loomera: network error\n%1"), tostring(body or code))
    end
    local numeric = tonumber(code)
    if numeric and numeric >= 200 and numeric < 300 then
        local j = decode_json(body)
        if j then
            if j.count ~= nil then
                return true, T(_("Loomera: synced (%1 rows)"), tostring(j.count))
            elseif j.written ~= nil then
                return true, T(_("Loomera: highlights saved (%1)"), tostring(j.written))
            elseif j.status ~= nil then
                return true, T(_("Loomera: %1"), tostring(j.status))
            end
        end
        return true, _("Loomera: sync complete")
    end
    -- Non-2xx: try to show the server's message.
    local j = decode_json(body)
    local detail = j and (j.message or j.status) or tostring(code)
    return false, T(_("Loomera: server error (%1)\n%2"), tostring(code), tostring(detail))
end

------------------------------------------------------------------------------
-- Sync: reading stats
------------------------------------------------------------------------------

-- Locate the reading-statistics DB. Always written by the Statistics plugin to
-- the settings dir.
function Loomera:statsDbPath()
    return DataStorage:getSettingsDir() .. "/statistics.sqlite3"
end

local function sqlite_mod()
    local ok, SQ3 = pcall(require, "lua-ljsqlite3/init")
    if ok and SQ3 and SQ3.open then return SQ3 end
    return nil
end

-- Fold the SQLite write-ahead log into the main file before uploading its
-- bytes. KOReader keeps statistics + vocabulary in WAL mode where the device
-- supports it, and the newest rows can sit in the -wal file for a long time — a
-- raw upload would silently miss them. Best-effort; harmless if not in WAL mode.
local function checkpoint(path)
    local SQ3 = sqlite_mod()
    if not SQ3 or not file_mtime(path) then return end
    pcall(function()
        local conn = SQ3.open(path)
        conn:exec("PRAGMA wal_checkpoint(TRUNCATE);")
        conn:close()
    end)
end

-- Reading sessions newer than `since` (unix seconds), straight from KOReader's
-- statistics DB (SQLite sees WAL rows, unlike a raw file copy). Each row carries
-- the book's partial MD5 — KOReader's own file fingerprint — so the server
-- matches sessions to the FILE, not to a title that may differ or be "Book".
-- nil = can't read the DB here (or too many rows) → caller does a full upload.
function Loomera:_statsRowsSince(since)
    local SQ3 = sqlite_mod()
    if not SQ3 or not file_mtime(self:statsDbPath()) then return nil end
    local okc, conn = pcall(SQ3.open, self:statsDbPath(), "ro")
    if not okc or not conn then return nil end
    local rows, too_many = {}, false
    local ok = pcall(function()
        local res = conn:exec(string.format(
            "SELECT b.title, b.authors, b.md5, p.page, p.start_time, p.duration "
            .. "FROM page_stat_data p JOIN book b ON p.id_book = b.id "
            .. "WHERE p.start_time > %d ORDER BY p.start_time LIMIT %d",
            math.floor(since), self.MAX_DELTA_ROWS + 1))
        if not res or not res[1] then return end
        local n = #res[1]
        if n > self.MAX_DELTA_ROWS then too_many = true; return end
        for i = 1, n do
            rows[#rows + 1] = {
                title = tostring(res[1][i] or ""),
                authors = tostring(res[2][i] or ""),
                md5 = tostring(res[3][i] or ""),
                page = tonumber(res[4][i]) or 0,
                start_time = tonumber(res[5][i]) or 0,
                duration = tonumber(res[6][i]) or 0,
            }
        end
    end)
    pcall(function() conn:close() end)
    if not ok or too_many then return nil end
    return rows
end

-- Newest session start in the stats DB (the delta watermark after a full push).
function Loomera:_statsMaxStart()
    local SQ3 = sqlite_mod()
    if not SQ3 then return nil end
    local okc, conn = pcall(SQ3.open, self:statsDbPath(), "ro")
    if not okc or not conn then return nil end
    local v
    pcall(function() v = tonumber(conn:rowexec("SELECT MAX(start_time) FROM page_stat_data;")) end)
    pcall(function() conn:close() end)
    return v
end

-- Full upload of the statistics DB (authoritative: the server replaces its
-- KOReader rows with exactly what's in it, so deleted books/sessions go too).
function Loomera:_pushStatsFull()
    local path = self:statsDbPath()
    checkpoint(path)
    local data, err = read_file_bytes(path)
    if not data then
        return nil, T(_("no statistics DB\n%1"), tostring(err))
    end
    local url = self:baseUrl() .. "/nightly/reading"
    local ok, code, body = self.httpPostMultipart(url, {
        { name = "file", filename = "statistics.sqlite3",
          content_type = "application/octet-stream", data = data },
    }, self.sync_token)
    local good, msg = format_result(ok, code, body)
    if good then
        self.store:saveSetting("last_full_stats", os.time())
        self.store:saveSetting("stats_watermark", self:_statsMaxStart() or os.time())
    else
        logger.warn("Loomera: stats sync failed:", msg)
    end
    return good, msg
end

-- Reading stats: a small JSON delta of the new sessions normally; the full DB
-- on manual Sync, weekly, first run, when the delta can't be built, or when the
-- server predates the delta endpoint. Returns ok (true / false / nil = skipped,
-- e.g. Statistics plugin off), message.
function Loomera:_pushStats(opts)
    opts = opts or {}
    if not file_mtime(self:statsDbPath()) then
        return nil, _("Statistics plugin has no data yet")
    end
    local now = os.time()
    local last_full = tonumber(self.store:readSetting("last_full_stats")) or 0
    local wm = tonumber(self.store:readSetting("stats_watermark")) or 0
    if not opts.full and wm > 0 and (now - last_full) < self.FULL_SYNC_EVERY then
        local rows = self:_statsRowsSince(math.max(0, wm - self.DELTA_OVERLAP))
        local newest = 0
        for _i, r in ipairs(rows or {}) do
            if r.start_time > newest then newest = r.start_time end
        end
        -- The overlap re-reads rows already sent; only push when something is NEW.
        if rows and newest <= wm then
            return true, _("reading up to date")
        elseif rows then
            local ok, code, body = self.httpPostJson(self:baseUrl() .. "/nightly/reading_rows",
                { rows = rows }, self.sync_token)
            local n = tonumber(code)
            if ok and n and n >= 200 and n < 300 then
                self.store:saveSetting("stats_watermark", newest)
                return true, T(_("%1 reading sessions"), #rows)
            end
            -- Anything but "endpoint missing" (old server) / "couldn't encode" is a
            -- real failure: report it and retry next time.
            if not ((ok and (n == 404 or n == 405)) or code == "encode") then
                local _, msg = format_result(ok, code, body)
                return false, msg
            end
        end
    end
    return self:_pushStatsFull()
end

------------------------------------------------------------------------------
-- Finished books + ratings (events, queued until they reach the server)
------------------------------------------------------------------------------

-- Queue a status/rating event. A newer status event for the same book replaces
-- an older one (finished → "mark as reading" → finished keeps just the last);
-- ratings collapse the same way. Persisted, so nothing is lost offline.
function Loomera:queueEvent(ev)
    local q = self.store:readSetting("pending_events") or {}
    local is_rating = ev.type == "rating"
    for i = #q, 1, -1 do
        if q[i].md5 == ev.md5 and ((q[i].type == "rating") == is_rating) then
            table.remove(q, i)
        end
    end
    q[#q + 1] = ev
    while #q > 200 do table.remove(q, 1) end
    self.store:saveSetting("pending_events", q)
    pcall(function() self.store:flush() end)
end

function Loomera:pendingCount()
    local q = self.store:readSetting("pending_events") or {}
    return #q
end

-- Send queued events. Returns ok, sent-count.
function Loomera:_flushEvents()
    local q = self.store:readSetting("pending_events") or {}
    if #q == 0 then return true, 0 end
    local ok, code = self.httpPostJson(self:baseUrl() .. "/nightly/koreader_event",
        { events = q }, self.sync_token, 30)
    local n = tonumber(code)
    if ok and n and n >= 200 and n < 300 then
        self.store:saveSetting("pending_events", {})
        return true, #q
    end
    -- Older server: the sidecar push still carries the status; keep the queue.
    if ok and n == 404 then return true, 0 end
    return false, 0
end

------------------------------------------------------------------------------
-- Sync: highlights for the current book
------------------------------------------------------------------------------

-- Generalized: resolve the sidecar metadata.<ext>.lua path for ANY book file
-- path (not just the open document). Returns lua_path, book_base or nil, reason.
--
-- Strategy (version-robust; respects collocated-vs-centralized sidecar setting):
--   1) Ask DocSettings for the sidecar dir, then probe metadata.epub.lua and the
--      generic metadata.<ext>.lua naming inside it.
--   2) Fall back to a collocated "<file>.sdr/" next to the book.
function Loomera:sidecarForFile(file)
    if not file then return nil, _("No book file") end
    local book_base = strip_ext(basename(file)) or basename(file)
    local ext = file:match("%.([%w]+)$")

    -- Build the ordered list of candidate metadata filenames to probe in a dir.
    local function candidates_in(dir)
        local names = { "metadata.epub.lua" }
        if ext then names[#names + 1] = "metadata." .. ext:lower() .. ".lua" end
        for _i, n in ipairs(names) do
            local candidate = dir .. "/" .. n
            local f = io.open(candidate, "rb")
            if f then f:close(); return candidate end
        end
        return nil
    end

    local ok, DocSettings = pcall(require, "docsettings")
    -- 0) Where KOReader actually keeps it: the book folder, the central
    --    docsettings folder or the hash folder (findSidecarFile checks all,
    --    so a book whose metadata isn't beside the file is still found).
    if ok and DocSettings and DocSettings.findSidecarFile then
        local okf, found = pcall(function() return DocSettings:findSidecarFile(file) end)
        if okf and type(found) == "string" and found ~= "" then
            local f = io.open(found, "rb")
            if f then f:close(); return found, book_base end
        end
    end

    -- 1) Ask DocSettings for the sidecar directory.
    if ok and DocSettings and DocSettings.getSidecarDir then
        local okd, dir = pcall(function() return DocSettings:getSidecarDir(file) end)
        if okd and dir then
            local hit = candidates_in(dir)
            if hit then return hit, book_base end
        end
    end

    -- 2) Last resort: collocated "<file>.sdr/" next to the book.
    local sdr = file:gsub("(%.%w+)$", "") .. ".sdr"
    local hit = candidates_in(sdr)
    if hit then return hit, book_base end

    return nil, _("Sidecar metadata not found")
end

-- Resolve the CURRENTLY-OPEN document's sidecar. Thin wrapper over
-- sidecarForFile for the open-book case.
function Loomera:currentSidecar()
    local doc = self.ui and self.ui.document
    local file = doc and doc.file
    if not file then return nil, _("No book is open") end
    return self:sidecarForFile(file)
end

-- Push a single sidecar's bytes to /nightly/highlights. The server overwrites
-- <book>.sdr/metadata.epub.lua atomically, so re-pushing the same book is
-- idempotent — no duplicate highlights are created. Returns ok(boolean).
function Loomera:_pushOneSidecar(lua_path, book_base)
    local data = read_file_bytes(lua_path)
    if not data then return false end
    local url = self:baseUrl() .. "/nightly/highlights"
    local ok, code, body = self.httpPostMultipart(url, {
        { name = "file", filename = "metadata.epub.lua",
          content_type = "application/octet-stream", data = data },
        { name = "book", data = tostring(book_base) },
    }, self.sync_token)
    local good = format_result(ok, code, body)
    if not good then logger.warn("Loomera: highlight push failed for", tostring(book_base)) end
    return good
end

-- Enumerate every known book file via ReadHistory. Returns a list of file paths.
function Loomera:knownBookFiles()
    local files = {}
    local ok, ReadHistory = pcall(require, "readhistory")
    if not ok or not ReadHistory then return files end
    local hist = ReadHistory.hist
    if type(hist) ~= "table" then return files end
    for _i, item in ipairs(hist) do
        local f = item and item.file
        if f and f ~= "" then files[#files + 1] = f end
    end
    return files
end

------------------------------------------------------------------------------
-- Full sync: reading progress + ALL highlights, idempotent.
------------------------------------------------------------------------------

-- fullSync(opts): opts = { silent=bool, force_all=bool }.
-- Assumes the caller has already established connectivity (manual path uses
-- goOnlineToRun; automatic paths probe reachability first).
--
--   1) Queued finish/rating events.
--   2) Reading stats — delta normally, the full DB when force_all (manual Sync).
--   3) Highlight sidecars from ReadHistory: only those modified since the last
--      successful sync, or every one when force_all.
--   4) Any per-install add-on steps (Loomera.sync_hooks; empty in a stock plugin).
--   On overall success stores last_sync = the time this sync started. Always records the result
--   for the menu's status line.
--
-- Returns { reading_ok, reading_msg, highlight_files, extras, events, errors }.
function Loomera:fullSync(opts)
    opts = opts or {}
    local summary = { reading_ok = false, reading_msg = "", highlight_files = 0,
                      extras = {}, events = 0, errors = 0 }
    if not self:isConfigured() then
        summary.errors = summary.errors + 1
        return summary
    end

    local last_sync = tonumber(self.store:readSetting("last_sync")) or 0
    -- Watermark = when this sync STARTED (minus a second), so a sidecar saved
    -- while it runs is still newer than the watermark and goes next time.
    local started = os.time() - 1

    -- 1) Finish / rating events first (they're what you just did).
    pcall(function()
        local ok, n = self:_flushEvents()
        if ok then summary.events = n else summary.errors = summary.errors + 1 end
    end)

    -- 2) Reading stats.
    local stats_ok = pcall(function()
        local good, msg = self:_pushStats{ full = opts.force_all }
        summary.reading_msg = msg or ""
        summary.reading_ok = good and true or false
        if good == false then summary.errors = summary.errors + 1 end
    end)
    if not stats_ok then summary.errors = summary.errors + 1 end

    -- 3) Highlights for each known book.
    for _i, file in ipairs(self:knownBookFiles()) do
        pcall(function()
            local lua_path, book_base = self:sidecarForFile(file)
            if not lua_path then return end -- no sidecar for this book; skip.
            if not opts.force_all then
                -- Incremental: skip sidecars not modified since last_sync.
                local mt = file_mtime(lua_path)
                if mt and mt <= last_sync then return end
            end
            local good = self:_pushOneSidecar(lua_path, book_base)
            if good then
                summary.highlight_files = summary.highlight_files + 1
            else
                summary.errors = summary.errors + 1
            end
        end)
    end

    -- 4) Per-install add-on steps (loomera_local.lua); none in a stock plugin.
    -- Each hook(self, opts) returns ok[, short label for the sync message].
    for _i, hook in ipairs(Loomera.sync_hooks) do
        pcall(function()
            local ok, label = hook(self, opts)
            if not ok then summary.errors = summary.errors + 1
            elseif label and label ~= "" then summary.extras[#summary.extras + 1] = label end
        end)
    end

    local now = os.time()
    -- On overall success, advance the incremental watermark.
    if summary.errors == 0 then
        self.store:saveSetting("last_sync", started)
    end
    self.store:saveSetting("last_result", {
        at = now, errors = summary.errors, reading = summary.reading_msg,
        highlights = summary.highlight_files, extras = summary.extras, events = summary.events,
    })
    pcall(function() self.store:flush() end)
    _last_autosync = now

    if not opts.silent then
        logger.dbg("Loomera: fullSync", summary.reading_ok, summary.highlight_files, summary.errors)
    end
    return summary
end

-- Menu entry: "Sync". User-initiated full reconcile — OK to bring Wi-Fi up.
-- Shows exactly one InfoMessage summarizing the result. Never crashes.
function Loomera:manualSync()
    if not self:isConfigured() then return self:promptConfigure() end
    local function run()
        local ok, summary = pcall(function()
            self:_flushOpenBook()
            return self:fullSync{ silent = false, force_all = true }
        end)
        if not ok or not summary then
            self:notify(_("Loomera: unexpected error during sync"), 5)
            return
        end
        local reading = summary.reading_ok and _("reading ✓") or _("reading ✗")
        local extra = ""
        for _i, label in ipairs(summary.extras) do extra = extra .. ", " .. label end
        if summary.events > 0 then extra = extra .. T(_(", %1 status updates"), tostring(summary.events)) end
        if summary.errors == 0 then
            self:notify(T(_("Loomera: synced — %1, %2 highlight files%3"),
                reading, tostring(summary.highlight_files), extra))
        else
            self:notify(T(_("Loomera: synced with errors — %1, %2 highlight files%3, %4 error(s)"),
                reading, tostring(summary.highlight_files), extra, tostring(summary.errors)), 6)
        end
    end
    if not pcall(function() NetworkMgr:goOnlineToRun(run) end) then
        -- goOnlineToRun can throw if Wi-Fi can't be brought up; degrade.
        self:notify(_("Loomera: could not connect to Wi-Fi"), 5)
    end
end

------------------------------------------------------------------------------
-- OPDS catalog browsing
------------------------------------------------------------------------------

-- Auto-register our OPDS feed into KOReader's NATIVE OPDS browser list so that
-- "Loomera Library" simply APPEARS in Search -> OPDS catalog with no manual add.
--
-- The native OPDS plugin (plugins/opds.koplugin) persists its catalog list in a
-- LuaSettings file at  DataStorage:getSettingsDir() .. "/opds.lua"  under the
-- key "servers" — an ARRAY of { title=, url=, username=, password= } tables.
-- OPDSBrowser re-reads "servers" each time the catalog is opened, so an appended
-- entry shows up with NO restart (just close/reopen the OPDS browser).
--
-- Idempotent & dup-safe by URL: we never insert a second entry for the same feed
-- URL. If a prior "Loomera Library"-titled entry exists with a stale URL (e.g.
-- the user changed the server in Settings), we update it in place to the current
-- feed. Fully pcall-guarded — any failure returns false and never crashes KO.
function Loomera:registerCatalog()
    if not self:isConfigured() then return false end
    local ok = pcall(function()
        local feed_url = self:baseUrl() .. "/opds"
        local opds = LuaSettings:open(DataStorage:getSettingsDir() .. "/opds.lua")
        local servers = opds:readSetting("servers", {})
        if type(servers) ~= "table" then servers = {} end

        -- 1) Already present by URL? Nothing to do — keep it dup-safe.
        for _i, srv in ipairs(servers) do
            if type(srv) == "table" and srv.url == feed_url then
                return true
            end
        end

        -- 2) An existing "Loomera Library" entry with a stale URL? Update it in
        --    place rather than leaving a dead catalog around.
        for _i, srv in ipairs(servers) do
            if type(srv) == "table" and srv.title == "Loomera Library" then
                srv.url = feed_url
                opds:saveSetting("servers", servers)
                opds:flush() -- saveSetting only buffers; flush() persists it.
                return true
            end
        end

        -- 3) Fresh install / first run: append our entry. /opds is unauthenticated
        --    so username/password stay nil.
        table.insert(servers, { title = "Loomera Library", url = feed_url })
        opds:saveSetting("servers", servers)
        opds:flush() -- MUST flush; saveSetting alone only buffers.
    end)
    return ok
end

-- "Browse my library" — opens the plugin's OWN OPDS browser (loomera_opds),
-- which fetches + displays the Life Calendar catalog itself rather than relying
-- on KOReader's native OPDS plugin. The native-catalog open is kept ONLY as a
-- last-resort fallback for any build where the bundled browser fails to load.
function Loomera:openOPDS()
    if self.server_url == "" then return self:promptConfigure() end
    local ok = pcall(function()
        require("loomera_opds").browse(self)
    end)
    if not ok then self:openOPDSNative() end
end

-- Fallback only: register our feed into KOReader's native OPDS browser list and
-- open it (the pre-bundled-browser behaviour). Every step is pcall-guarded.
function Loomera:openOPDSNative()
    if self.server_url == "" then return self:promptConfigure() end
    local url = self:baseUrl() .. "/opds"

    -- a) Make sure our entry exists in the native OPDS list (idempotent).
    pcall(function() self:registerCatalog() end)

    -- b) Preferred: ask the NATIVE OPDS plugin to open its catalog list via an
    --    event (plugins/opds.koplugin handles onShowOPDSCatalog). This lands the
    --    user on the catalog list where "Loomera Library" is now registered —
    --    the seamless path. (Event name needs on-device confirmation per build.)
    local opened = pcall(function()
        if self.ui and self.ui.handleEvent then
            local Event = require("ui/event")
            local handled = self.ui:handleEvent(Event:new("ShowOPDSCatalog"))
            -- handleEvent returns true only if a handler consumed the event.
            if handled then return true end
        end
        error("ShowOPDSCatalog event not handled")
    end)

    -- c) Fallback: try to open KOReader's built-in OPDS catalog browser directly,
    --    pointed at our feed. Current KOReader (2023+) exposes
    --    OPDSCatalog:showCatalog{ catalog = {...} }; older builds expose the
    --    OPDSBrowser widget. We try each in turn.
    if not opened then
        opened = pcall(function()
            local OPDSCatalog = require("apps/opdscatalog/opdscatalog")
            if OPDSCatalog and OPDSCatalog.showCatalog then
                OPDSCatalog:showCatalog{
                    title = "Loomera",
                    url = url,             -- some versions key on `url`
                    catalog = { title = "Loomera", url = url },
                }
                return true
            end
            error("showCatalog unavailable")
        end)
    end

    if not opened then
        opened = pcall(function()
            local OPDSBrowser = require("apps/opds/opdsbrowser")
            if OPDSBrowser then
                local browser = OPDSBrowser:new{ root_catalog_title = "Loomera" }
                if browser.showCatalog then
                    browser:showCatalog{ title = "Loomera", url = url }
                elseif browser.genItemTableFromURL then
                    browser:showCatalog(url, "Loomera")
                else
                    error("no OPDSBrowser entry point")
                end
                return true
            end
            error("OPDSBrowser unavailable")
        end)
    end

    -- d) Final fallback: the catalog IS registered, so guide the user to it via
    --    the top menu and show the feed URL.
    if not opened then
        self:notify(T(_("Loomera Library is registered.\nOpen it via: Search -> OPDS catalog -> Loomera Library\n\n%1"), url), 8)
    end
end

------------------------------------------------------------------------------
-- Settings dialog (on-device server URL + token)
------------------------------------------------------------------------------

function Loomera:promptConfigure()
    self:showSettingsDialog()
end

function Loomera:showSettingsDialog()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Loomera server settings"),
        fields = {
            {
                description = _("Server URL (https://host)"),
                text = self.server_url or "",
                hint = "https://loomera.example.com",
            },
            {
                description = _("Sync token (Bearer)"),
                text = self.sync_token or "",
                hint = _("paste your SYNC_TOKEN"),
                text_type = "password",
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local f = dialog:getFields()
                        local url = (f[1] or ""):gsub("%s+", "")
                        local tok = (f[2] or ""):gsub("%s+", "")
                        self.server_url = url
                        self.sync_token = tok
                        -- Persist to the on-device fallback file so they survive
                        -- restarts even without the wizard config.
                        self.store:saveSetting("server_url", url)
                        self.store:saveSetting("sync_token", tok)
                        self.store:flush()
                        UIManager:close(dialog)
                        self:notify(_("Loomera: settings saved"))
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

------------------------------------------------------------------------------
-- Update check (against the public repo)
------------------------------------------------------------------------------

-- Pull a `version = "x.y.z"` field out of a _meta.lua source string. A plain
-- pattern match (NOT loadstring), so remote text is never executed. nil if absent.
local function parse_meta_version(src)
    if type(src) ~= "string" then return nil end
    return src:match('version%s*=%s*["\']([%w%.%-]+)["\']')
end

-- True if dotted-numeric version `a` is strictly newer than `b`
-- (e.g. "1.2.0" > "1.1.9"). Non-numeric parts count as 0, so a weird value
-- degrades to "not newer" rather than throwing.
local function version_gt(a, b)
    local function parts(v)
        local t = {}
        for n in tostring(v or ""):gmatch("%d+") do t[#t + 1] = tonumber(n) end
        return t
    end
    local pa, pb = parts(a), parts(b)
    for i = 1, math.max(#pa, #pb) do
        local x, y = pa[i] or 0, pb[i] or 0
        if x ~= y then return x > y end
    end
    return false
end

-- This install's version, read from the plugin's own _meta.lua (the single
-- source of truth — sibling require, same as loomera_config). "?" if unreadable.
function Loomera:localVersion()
    local ok, meta = pcall(require, "_meta")
    if ok and type(meta) == "table" and meta.version then
        return tostring(meta.version)
    end
    return "?"
end

-- The plugin your own server ships (it updates with Loomera itself). nil when
-- the server is unreachable or predates self-update.
function Loomera:_serverManifest(timeout)
    if not self:isConfigured() then return nil end
    local ok, code, body = Loomera.httpGet(self:baseUrl() .. "/nightly/koreader-plugin/manifest",
        timeout or 10, self.sync_token)
    if ok and tonumber(code) == 200 then
        local j = decode_json(body)
        if j and j.version and j.version ~= "" and type(j.files) == "table" and #j.files > 0 then
            return j
        end
    end
    return nil
end

local function sha256_hex(data)
    local ok, sha2 = pcall(require, "ffi/sha2")
    if ok and type(sha2) == "table" and sha2.sha256 then
        local ok2, h = pcall(sha2.sha256, data)
        if ok2 and type(h) == "string" then return h:lower() end
    end
    return nil
end

-- Download every file in the manifest, verify size + SHA-256 + that it compiles,
-- and only then swap them into the plugin folder. loomera_config.lua (your URL
-- + token) is never touched. Returns ok, error.
function Loomera:installUpdate(manifest)
    local dir = self.path
    if not dir or dir == "" then return false, _("plugin folder unknown") end
    local got = {}
    for _i, f in ipairs(manifest.files) do
        local name = tostring(f.name or "")
        if not name:match("^[%w_]+%.lua$") or name == "loomera_config.lua" then
            return false, T(_("unexpected file %1"), name)
        end
        local ok, code, body = Loomera.httpGet(
            self:baseUrl() .. "/nightly/koreader-plugin/file/" .. name, 30, self.sync_token)
        if not ok or tonumber(code) ~= 200 or type(body) ~= "string" then
            return false, T(_("download failed: %1"), name)
        end
        if f.size and #body ~= tonumber(f.size) then
            return false, T(_("incomplete download: %1"), name)
        end
        local h = sha256_hex(body)
        if h and f.sha256 and h ~= tostring(f.sha256):lower() then
            return false, T(_("checksum mismatch: %1"), name)
        end
        -- Compile (NOT run) as a last sanity check before anything is replaced.
        local compile = loadstring or load
        if not compile(body, "=" .. name) then
            return false, T(_("invalid file: %1"), name)
        end
        got[#got + 1] = { name = name, data = body }
    end
    for _i, g in ipairs(got) do
        local fh = io.open(dir .. "/" .. g.name .. ".new", "wb")
        if not fh then return false, _("can't write to the plugin folder") end
        fh:write(g.data)
        fh:close()
    end
    for _i, g in ipairs(got) do
        local target = dir .. "/" .. g.name
        local okr, err = os.rename(target .. ".new", target)
        if not okr then
            os.remove(target)
            okr, err = os.rename(target .. ".new", target)
            if not okr then return false, tostring(err) end
        end
    end
    return true
end

function Loomera:_offerUpdate(manifest, localv)
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("Loomera v%1 is available from your server (you have v%2).\n\n" ..
            "Install it now? Your server address and token are kept."), manifest.version, localv),
        ok_text = _("Install"),
        ok_callback = function()
            local ok, err = self:installUpdate(manifest)
            if ok then
                self.store:saveSetting("installed_version", manifest.version)
                pcall(function() self.store:flush() end)
            end
            if not ok then
                self:notify(T(_("Loomera: update failed — nothing was changed.\n%1"), tostring(err)), 8)
            elseif UIManager.askForRestart then
                UIManager:askForRestart(T(_("Loomera updated to v%1. Restart KOReader now to finish?"),
                    manifest.version))
            else
                self:notify(T(_("Loomera updated to v%1 — restart KOReader to finish."), manifest.version), 8)
            end
        end,
    })
end

-- Menu entry: "Check for updates". User-initiated, so OK to bring Wi-Fi up.
-- Asks your own server first (one tap installs it); otherwise compares with the
-- public repo and tells you what's newer. Never crashes.
function Loomera:checkForUpdates()
    local function run()
        local localv = self:localVersion()
        local m = self:_serverManifest()
        if m and version_gt(m.version, localv) then
            return self:_offerUpdate(m, localv)
        end
        local ok, code, body = Loomera.httpGet(UPDATE_META_URL, 10)
        local remote = ok and tonumber(code) == 200 and parse_meta_version(body) or nil
        if remote and version_gt(remote, localv) then
            self:notify(T(_("Loomera: v%1 is out (you have v%2).\n" ..
                "Update Loomera on your server, then check again here to install it in one tap — " ..
                "or get it from %3"), remote, localv, REPO_URL), 12)
        elseif remote or m then
            self:notify(T(_("Loomera: up to date (v%1)."), localv), 4)
        else
            self:notify(T(_("Loomera: couldn't check for updates\n%1"), tostring(code)), 5)
        end
    end
    if not pcall(function() NetworkMgr:goOnlineToRun(run) end) then
        self:notify(_("Loomera: could not connect to Wi-Fi"), 5)
    end
end

function Loomera:autoUpdateEnabled()
    return self.store:readSetting("auto_update") ~= false      -- on unless turned off
end

-- Once a day on an automatic sync: if your server has a newer plugin, install it
-- in the background (same verified download as "Check for updates"; the running
-- copy is already in memory, so the new one simply takes over at the next
-- KOReader restart). With auto-update off — or if the install fails — just say
-- an update is available (once per version).
function Loomera:_maybeAutoUpdate()
    local now = os.time()
    local last = tonumber(self.store:readSetting("last_update_check")) or 0
    if now - last < self.UPDATE_CHECK_EVERY then return end
    self.store:saveSetting("last_update_check", now)
    pcall(function() self.store:flush() end)
    local m = self:_serverManifest(8)
    if not m or not version_gt(m.version, self:localVersion()) then return end
    -- Already installed, waiting for a restart (the old code is what's running).
    if self.store:readSetting("installed_version") == m.version then return end
    if self:autoUpdateEnabled() then
        local ok = self:installUpdate(m)
        if ok then
            self.store:saveSetting("installed_version", m.version)
            pcall(function() self.store:flush() end)
            self:notify(T(_("Loomera updated to v%1 — it takes effect the next time KOReader restarts."),
                m.version), 6)
            return
        end
    end
    if self.store:readSetting("notified_version") ~= m.version then
        self.store:saveSetting("notified_version", m.version)
        pcall(function() self.store:flush() end)
        self:notify(T(_("Loomera v%1 is available — Tools → Loomera → Check for updates."), m.version), 6)
    end
end

------------------------------------------------------------------------------
-- Periodicals: magazine issues your server publishes (one EPUB per article) are
-- mirrored into <home folder>/Periodicals/<Publication>/<Issue>/. An issue that
-- leaves the server's list is removed from the device after its highlights are
-- pushed. A server without the endpoint (404) simply has the feature off.
--   GET /nightly/koreader/periodicals/manifest → {issues:[{path, files:[{name,size}]}]}
--   GET /nightly/koreader/periodicals/file?p=<path>/<name>
------------------------------------------------------------------------------

local PERIODICALS_DIR = "Periodicals"

local function lfs_mod()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok or not lfs then ok, lfs = pcall(require, "lfs") end
    return ok and lfs or nil
end

local function url_escape(s)
    return (tostring(s):gsub("[^%w%-%._~/]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

-- A manifest path/name must stay inside Periodicals/: no "..", no absolute paths.
local function safe_rel(s)
    return type(s) == "string" and s ~= "" and not s:find("%.%.") and s:sub(1, 1) ~= "/"
        and not s:find("\\", 1, true)
end

local function mkdir_p(lfs, path)
    local acc = ""
    for part in path:gmatch("[^/]+") do
        acc = acc .. "/" .. part
        if lfs.attributes(acc, "mode") ~= "directory" then lfs.mkdir(acc) end
    end
    return lfs.attributes(path, "mode") == "directory"
end

local function rm_rf(lfs, path)
    if lfs.attributes(path, "mode") == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then rm_rf(lfs, path .. "/" .. entry) end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

function Loomera:periodicalsRoot()
    local home
    pcall(function() home = G_reader_settings:readSetting("home_dir") end)
    if not home or home == "" then
        pcall(function() home = require("apps/filemanager/filemanagerutil").getDefaultDir() end)
    end
    if not home or home == "" then return nil end
    return (home:gsub("/+$", "")) .. "/" .. PERIODICALS_DIR
end

-- Stream a GET straight to a file (articles can be a few MB; never buffer them).
function Loomera.httpDownload(url, dest, token, timeout)
    local is_https = url:lower():match("^https://") ~= nil
    local ok, httpmod = pcall(require, is_https and "ssl.https" or "socket.http")
    local ok2, ltn12 = pcall(require, "ltn12")
    if not ok or not httpmod or not ok2 or not ltn12 then return false, "no-http" end
    local fh = io.open(dest, "wb")
    if not fh then return false, "open" end
    local prev = httpmod.TIMEOUT
    httpmod.TIMEOUT = timeout or 60
    local okr, r, code = pcall(httpmod.request, {
        url = url, method = "GET",
        headers = (token and token ~= "") and { Authorization = "Bearer " .. token } or {},
        sink = ltn12.sink.file(fh),          -- closes fh when done
    })
    httpmod.TIMEOUT = prev
    if not okr or r == nil then pcall(function() fh:close() end); return false, tostring(code or r) end
    return tonumber(code) == 200, code
end

-- Push the highlights of every article in an issue folder before it is deleted.
-- Returns false if any push failed (then the issue is kept for the next run).
function Loomera:_pushIssueSidecars(lfs, dir)
    local all_ok = true
    for entry in lfs.dir(dir) do
        if entry:lower():match("%.epub$") then
            local lua_path, book_base = self:sidecarForFile(dir .. "/" .. entry)
            if lua_path and not self:_pushOneSidecar(lua_path, book_base) then all_ok = false end
        end
    end
    return all_ok
end

-- Returns { new_issues, files, removed, errors } or nil, reason.
function Loomera:syncPeriodicals()
    local lfs = lfs_mod()
    local root = self:periodicalsRoot()
    if not lfs or not root then return nil, _("no home folder set") end
    local ok, code, body = self.httpGet(self:baseUrl() .. "/nightly/koreader/periodicals/manifest",
        15, self.sync_token)
    if not ok then return nil, tostring(body or code) end
    if tonumber(code) == 404 then return nil, "off" end
    local j = tonumber(code) == 200 and decode_json(body)
    if type(j) ~= "table" or type(j.issues) ~= "table" then return nil, T(_("server error (%1)"), tostring(code)) end

    local res = { new_issues = 0, files = 0, articles = 0, removed = 0, errors = 0,
                  root = root, issues = 0, on_device = 0 }
    local wanted, pubs = {}, {}
    local open_file = self.ui and self.ui.document and self.ui.document.file

    for _i, issue in ipairs(j.issues) do
        if safe_rel(issue.path) and type(issue.files) == "table" then
            wanted[issue.path] = true
            pubs[issue.path:match("^[^/]+")] = true
            local dir = root .. "/" .. issue.path
            local fresh = lfs.attributes(dir, "mode") ~= "directory"
            res.issues = res.issues + 1
            local got = 0
            if mkdir_p(lfs, dir) then
                for _k, f in ipairs(issue.files) do
                    if safe_rel(f.name) and not f.name:find("/", 1, true) then
                        -- the issue cover becomes a hidden .cover.jpg: KOReader uses it as the
                        -- folder's cover without listing it as a document
                        local dest = dir .. "/" .. (f.name:match("^cover%.") and ("." .. f.name) or f.name)
                        if lfs.attributes(dest, "size") ~= tonumber(f.size) then
                            local tmp = dest .. ".part"
                            local good, dl_code = self.httpDownload(self:baseUrl()
                                .. "/nightly/koreader/periodicals/file?p="
                                .. url_escape(issue.path .. "/" .. f.name), tmp, self.sync_token, 120)
                            if good and lfs.attributes(tmp, "size") == tonumber(f.size) then
                                os.rename(tmp, dest)
                                got = got + 1
                                if dest:lower():match("%.epub$") then res.articles = res.articles + 1 end
                            else
                                os.remove(tmp)
                                res.errors = res.errors + 1
                                res.why = res.why or T(_("download of %1 failed (%2)"), f.name, tostring(dl_code))
                            end
                        end
                    end
                end
            else
                res.errors = res.errors + 1
                res.why = res.why or T(_("couldn't create folder %1"), dir)
            end
            res.files = res.files + got
            pcall(function()
                for entry in lfs.dir(dir) do
                    if entry:lower():match("%.epub$") then res.on_device = res.on_device + 1 end
                end
            end)
            if fresh and got > 0 then res.new_issues = res.new_issues + 1 end
        end
    end

    -- Remove issues the server no longer lists — only for publications it still
    -- lists, never when the list is empty, never the one that's open, and only
    -- once its highlights are safely on the server.
    if next(wanted) and lfs.attributes(root, "mode") == "directory" then
        for pub in pairs(pubs) do
            local pdir = root .. "/" .. pub
            if lfs.attributes(pdir, "mode") == "directory" then
                for issue in lfs.dir(pdir) do
                    local rel = pub .. "/" .. issue
                    local idir = pdir .. "/" .. issue
                    if issue ~= "." and issue ~= ".." and not wanted[rel]
                            and lfs.attributes(idir, "mode") == "directory"
                            and not (open_file and open_file:sub(1, #idir + 1) == idir .. "/") then
                        if self:_pushIssueSidecars(lfs, idir) then
                            rm_rf(lfs, idir)
                            res.removed = res.removed + 1
                        end
                    end
                end
            end
        end
    end

    if res.files > 0 or res.removed > 0 then
        pcall(function()
            local FileManager = require("apps/filemanager/filemanager")
            if FileManager.instance then FileManager.instance:onRefresh() end
        end)
    end
    return res
end

------------------------------------------------------------------------------
-- Your own feeds (RSS/Atom you added in Loomera → Periodicals → Your feeds).
-- One EPUB per article in <home>/Periodicals/Feeds/<Feed>/. Policy:
--   * each feed keeps its newest N UNREAD articles here (N set per feed on the
--     server, default 5; 0 = none) — the server's manifest is that list;
--   * an article you finish (KOReader "complete", or read to >= 98%) or delete
--     here is removed after its highlights are pushed, and reported read — the
--     next-newest unread one arrives on the next sync;
--   * one that drops out of the newest N is removed (highlights pushed first);
--   * the article you have open is never touched, and only files this plugin
--     downloaded are ever removed.
--   GET  /nightly/koreader/feeds/manifest → {feeds:[{dir, articles:[{id,name,size}]}]}
--   GET  /nightly/koreader/feeds/file?id=<id>
--   POST /nightly/koreader/feeds/read {ids:[…]}
------------------------------------------------------------------------------

local FEEDS_DIR = "Feeds"

local function article_finished(path)
    local ok, DocSettings = pcall(require, "docsettings")
    if not ok or not DocSettings then return false end
    local done = false
    pcall(function()
        if DocSettings.hasSidecarFile and not DocSettings:hasSidecarFile(path) then return end
        local ds = DocSettings:open(path)
        local s = ds:readSetting("summary")
        local pf = tonumber(ds:readSetting("percent_finished")) or 0
        done = (type(s) == "table" and s.status == "complete") or pf >= 0.98
    end)
    return done
end

-- Push the article's highlights, then delete it with its sidecar + history entry.
function Loomera:_removeArticle(path)
    local lua_path, book_base = self:sidecarForFile(path)
    if lua_path and not self:_pushOneSidecar(lua_path, book_base) then return false end
    os.remove(path)
    pcall(function() require("docsettings"):open(path):purge() end)
    pcall(function() require("readhistory"):removeItemByPath(path) end)
    return true
end

-- Returns { new, finished, removed, errors, feeds, on_device, root } or nil, reason.
function Loomera:syncFeeds()
    local lfs = lfs_mod()
    local root = self:periodicalsRoot()
    if not lfs or not root then return nil, _("no home folder set") end
    local idx = self.store:readSetting("feed_files") or {}          -- rel path → article id
    local pending = self.store:readSetting("feed_read_pending") or {}
    local open_file = self.ui and self.ui.document and self.ui.document.file
    local res = { new = 0, finished = 0, removed = 0, errors = 0, feeds = 0, on_device = 0,
                  root = root .. "/" .. FEEDS_DIR }
    local function save()
        self.store:saveSetting("feed_files", idx)
        self.store:saveSetting("feed_read_pending", pending)
        pcall(function() self.store:flush() end)
    end

    -- 1) Finished here, or deleted by you → read.
    for rel, id in pairs(idx) do
        local path = root .. "/" .. rel
        if lfs.attributes(path, "mode") ~= "file" then
            table.insert(pending, id)
            idx[rel] = nil
        elseif path ~= open_file and article_finished(path) then
            if self:_removeArticle(path) then
                table.insert(pending, id)
                idx[rel] = nil
                res.finished = res.finished + 1
            end
        end
    end
    -- 2) Tell the server (kept and retried next time if this fails).
    if #pending > 0 then
        local ok, code = self.httpPostJson(self:baseUrl() .. "/nightly/koreader/feeds/read",
            { ids = pending }, self.sync_token, 20)
        if ok and tonumber(code) == 200 then pending = {} end
    end

    -- 3) What the server wants here now.
    local ok, code, body = self.httpGet(self:baseUrl() .. "/nightly/koreader/feeds/manifest",
        15, self.sync_token)
    if not ok then save(); return nil, tostring(body or code) end
    if tonumber(code) == 404 then save(); return nil, "off" end
    local j = tonumber(code) == 200 and decode_json(body)
    if type(j) ~= "table" or type(j.feeds) ~= "table" then
        save(); return nil, T(_("server error (%1)"), tostring(code))
    end

    local wanted = {}
    for _i, feed in ipairs(j.feeds) do
        if safe_rel(feed.dir) and not feed.dir:find("/", 1, true) and type(feed.articles) == "table" then
            res.feeds = res.feeds + 1
            local dir = root .. "/" .. FEEDS_DIR .. "/" .. feed.dir
            if #feed.articles > 0 and not mkdir_p(lfs, dir) then
                res.errors = res.errors + 1
                res.why = res.why or T(_("couldn't create folder %1"), dir)
            else
                for _k, a in ipairs(feed.articles) do
                    if safe_rel(a.name) and not a.name:find("/", 1, true) and tonumber(a.id) then
                        local rel = FEEDS_DIR .. "/" .. feed.dir .. "/" .. a.name
                        local dest = root .. "/" .. rel
                        wanted[rel] = true
                        if lfs.attributes(dest, "size") == tonumber(a.size) then
                            idx[rel] = tonumber(a.id)
                        else
                            local tmp = dest .. ".part"
                            local good, dl_code = self.httpDownload(self:baseUrl()
                                .. "/nightly/koreader/feeds/file?id=" .. tostring(a.id), tmp, self.sync_token, 120)
                            if good and lfs.attributes(tmp, "size") == tonumber(a.size) then
                                os.rename(tmp, dest)
                                idx[rel] = tonumber(a.id)
                                res.new = res.new + 1
                            else
                                os.remove(tmp)
                                res.errors = res.errors + 1
                                res.why = res.why or T(_("download of %1 failed (%2)"), a.name, tostring(dl_code))
                            end
                        end
                    end
                end
            end
        end
    end

    -- 4) Articles that left the newest-N (not read — just superseded or the feed
    --    was removed): highlights first, never the open one.
    for rel, _id in pairs(idx) do
        if not wanted[rel] then
            local path = root .. "/" .. rel
            if path ~= open_file and self:_removeArticle(path) then
                idx[rel] = nil
                res.removed = res.removed + 1
            end
        end
    end
    -- 5) Empty feed folders go (rmdir only removes empty ones).
    local froot = root .. "/" .. FEEDS_DIR
    if lfs.attributes(froot, "mode") == "directory" then
        for entry in lfs.dir(froot) do
            if entry ~= "." and entry ~= ".." then pcall(lfs.rmdir, froot .. "/" .. entry) end
        end
        pcall(lfs.rmdir, froot)
    end
    for _rel in pairs(idx) do res.on_device = res.on_device + 1 end
    save()

    if res.new > 0 or res.removed > 0 or res.finished > 0 then
        pcall(function()
            local FileManager = require("apps/filemanager/filemanager")
            if FileManager.instance then FileManager.instance:onRefresh() end
        end)
    end
    return res
end

local function feeds_message(res)
    if not res or res.new == 0 then return nil end
    return T(_("Feeds: %1 new article(s) in Periodicals/Feeds/"), res.new)
end

local function periodicals_message(res)
    if res.new_issues > 0 then
        return T(_("Periodicals: %1 new issue(s) in Periodicals/ (%2 articles)"), res.new_issues, res.articles)
    elseif res.articles > 0 then
        return T(_("Periodicals: %1 article(s) downloaded"), res.articles)
    end
    return nil
end

-- Automatic (Wi-Fi came up): at most every PERIODICALS_EVERY seconds; only says
-- something when a new issue arrived.
function Loomera:_maybePeriodicals()
    local now = os.time()
    local last = tonumber(self.store:readSetting("last_periodicals")) or 0
    if now - last < self.PERIODICALS_EVERY then return end
    local res = self:syncPeriodicals()
    local fres = self:syncFeeds()
    if (res and res.errors == 0) or (fres and fres.errors == 0) then
        self.store:saveSetting("last_periodicals", now)
        pcall(function() self.store:flush() end)
    end
    local msgs = {}
    if res then table.insert(msgs, periodicals_message(res)) end
    if fres then table.insert(msgs, feeds_message(fres)) end
    if #msgs > 0 then self:notify(table.concat(msgs, "\n"), 5) end
end

-- Menu entry: "Download periodicals". OK to bring Wi-Fi up.
function Loomera:manualPeriodicals()
    if not self:isConfigured() then return self:promptConfigure() end
    NetworkMgr:goOnlineToRun(function()
        local msg = _("Loomera: downloading periodicals…")
        local busy = InfoMessage:new{ text = msg }
        UIManager:show(busy)
        UIManager:forceRePaint()
        local okc, res, why = pcall(function() return self:syncPeriodicals() end)
        local okf, fres, fwhy = pcall(function() return self:syncFeeds() end)
        UIManager:close(busy)
        local lines = {}
        if not okc then
            table.insert(lines, T(_("Periodicals failed:\n%1"), tostring(res)))
        elseif not res then
            if why ~= "off" then table.insert(lines, T(_("Periodicals failed:\n%1"), tostring(why))) end
        else
            table.insert(lines, periodicals_message(res) or _("Periodicals are up to date."))
            table.insert(lines, T(_("%1 issue(s), %2 articles in:\n%3"), res.issues, res.on_device, res.root))
            if res.removed > 0 then table.insert(lines, T(_("Removed %1 old issue(s)."), res.removed)) end
            if res.errors > 0 then
                table.insert(lines, T(_("%1 problem(s): %2"), res.errors, tostring(res.why or "?")))
            end
        end
        if not okf then
            table.insert(lines, T(_("Feeds failed:\n%1"), tostring(fres)))
        elseif fres then
            if fres.feeds > 0 or fres.on_device > 0 then
                table.insert(lines, T(_("Feeds: %1 new, %2 on this device"), fres.new, fres.on_device))
                if fres.finished > 0 then
                    table.insert(lines, T(_("Cleared %1 finished article(s)."), fres.finished))
                end
                if fres.errors > 0 then
                    table.insert(lines, T(_("%1 feed problem(s): %2"), fres.errors, tostring(fres.why or "?")))
                end
            end
        elseif fwhy ~= "off" then
            table.insert(lines, T(_("Feeds failed:\n%1"), tostring(fwhy)))
        end
        if (res or fres) then
            self.store:saveSetting("last_periodicals", os.time())
            pcall(function() self.store:flush() end)
        end
        if #lines == 0 then
            return self:notify(_("Your server doesn't publish any periodicals or feeds."), 5)
        end
        self:notify(table.concat(lines, "\n"), 6)
    end)
end

------------------------------------------------------------------------------
-- Status line (menu)
------------------------------------------------------------------------------

local function fmt_when(t)
    if not t or t == 0 then return "" end
    if os.date("%Y-%m-%d", t) == os.date("%Y-%m-%d") then return os.date("%H:%M", t) end
    return os.date("%d %b %H:%M", t)
end

function Loomera:statusLine()
    local r = self.store:readSetting("last_result")
    local pending = self:pendingCount()
    local tail = pending > 0 and T(_(" · %1 waiting"), pending) or ""
    if type(r) ~= "table" or not r.at then
        return _("Not synced yet") .. tail
    end
    if (tonumber(r.errors) or 0) > 0 then
        return T(_("Last sync %1 · %2 error(s)"), fmt_when(r.at), r.errors) .. tail
    end
    return T(_("Last sync %1 ✓"), fmt_when(r.at)) .. tail
end

function Loomera:showStatus()
    local r = self.store:readSetting("last_result") or {}
    local lines = { self:statusLine(), "" }
    if r.at then
        lines[#lines + 1] = T(_("Reading: %1"), r.reading ~= "" and r.reading or "—")
        lines[#lines + 1] = T(_("Highlight files: %1"), r.highlights or 0)
        for _i, label in ipairs(type(r.extras) == "table" and r.extras or {}) do
            lines[#lines + 1] = label
        end
        lines[#lines + 1] = T(_("Status updates: %1"), r.events or 0)
    end
    local lf = tonumber(self.store:readSetting("last_full_stats")) or 0
    if lf > 0 then lines[#lines + 1] = T(_("Last full reconcile: %1"), fmt_when(lf)) end
    lines[#lines + 1] = ""
    lines[#lines + 1] = _("Syncs automatically when Wi-Fi connects, on sleep and when you close a book.")
    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
end

------------------------------------------------------------------------------
-- Main menu registration
------------------------------------------------------------------------------

function Loomera:addToMainMenu(menu_items)
    menu_items.loomera = {
        text = _("Loomera"),
        sub_item_table = {
            {
                text_func = function() return self:statusLine() end,
                keep_menu_open = true,
                callback = function() self:showStatus() end,
                separator = true,
            },
            {
                text = _("Sync"),
                callback = function() self:manualSync() end,
            },
            {
                text = _("Browse my library"),
                callback = function() self:openOPDS() end,
            },
            {
                text = _("Download periodicals & feeds"),
                callback = function() self:manualPeriodicals() end,
            },
            {
                text = _("Display mode"),
                help_text = _("Show last week and this week from your Life Calendar on the screen, in landscape. Refreshes daily at noon. Tap, press Back or sleep the device to leave."),
                callback = function() self:enterDisplay() end,
            },
            {
                text = _("Check for updates"),
                keep_menu_open = true,
                callback = function() self:checkForUpdates() end,
            },
            {
                text = _("Settings"),
                sub_item_table = {
                    {
                        text = _("Install updates automatically"),
                        help_text = _("When the device is on Wi-Fi, install new plugin versions from your Loomera server without asking."),
                        checked_func = function() return self:autoUpdateEnabled() end,
                        keep_menu_open = true,
                        callback = function()
                            self.store:saveSetting("auto_update", not self:autoUpdateEnabled())
                            pcall(function() self.store:flush() end)
                        end,
                        separator = true,
                    },
                    {
                        text = _("Server address and sync token"),
                        keep_menu_open = true,
                        callback = function() self:showSettingsDialog() end,
                    },
                    {
                        text = _("About"),
                        keep_menu_open = true,
                        callback = function()
                            local where = self.from_wizard and _("from wizard config")
                                or _("on-device settings")
                            local server = self.server_url ~= "" and self.server_url
                                or _("(not set)")
                            UIManager:show(InfoMessage:new{
                                text = table.concat({
                                    _("Loomera syncs your reading, highlights, finished"),
                                    _("books + ratings to your own server."),
                                    "",
                                    T(_("Version: %1"), self:localVersion()),
                                    T(_("Server: %1"), server),
                                    T(_("Config source: %1"), where),
                                    T(_("Token: %1"), self.sync_token ~= "" and _("set") or _("(not set)")),
                                    T(_("Automatic updates: %1"), self:autoUpdateEnabled() and _("on") or _("off")),
                                }, "\n"),
                            })
                        end,
                    },
                },
            },
        },
    }
end

------------------------------------------------------------------------------
-- Reachability probe (NEVER forces Wi-Fi)
------------------------------------------------------------------------------

-- Best-effort check that the server is reachable RIGHT NOW without bringing up
-- Wi-Fi. Two gates, both guarded:
--   1) The radio/network is already up (NetworkMgr — whichever predicate the
--      installed build exposes; if none exist we optimistically pass this gate
--      and let the probe GET be the real arbiter).
--   2) A quick GET to {server}/opds with a short timeout returns a response.
-- Returns true only if both gates pass. Safe to call from the UI thread: the
-- GET is bounded by PROBE_TIMEOUT seconds.
function Loomera:isServerReachable()
    if not self:isConfigured() then return false end

    -- Gate 1: only consider Wi-Fi/network predicates that actually exist on this
    -- build. If a predicate exists and says "off", bail (don't force Wi-Fi). If
    -- NONE exist, we can't tell — fall through to the probe.
    local any_pred, network_up = false, false
    local function check(name)
        if type(NetworkMgr[name]) == "function" then
            any_pred = true
            local ok, up = pcall(function() return NetworkMgr[name](NetworkMgr) end)
            if ok and up then network_up = true end
        end
    end
    check("isWifiOn")
    check("isConnected")
    check("isOnline")
    if any_pred and not network_up then return false end

    -- Gate 2: short-timeout probe to the OPDS endpoint (no auth needed).
    local url = self:baseUrl() .. "/opds"
    local ok, code = self.httpGet(url, self.PROBE_TIMEOUT)
    if not ok then return false end
    -- Any HTTP response (even 401/404) proves the host is up and answering.
    return tonumber(code) ~= nil
end

------------------------------------------------------------------------------
-- Sync on sleep / power-off (debounced, opportunistic — never forces Wi-Fi)
------------------------------------------------------------------------------

-- Ask KOReader to write the open book's state to disk: the sidecar (position,
-- status, highlights) and — via the SaveSettings event — the Statistics plugin's
-- in-memory page times. Without this a sync while reading sends stale data.
function Loomera:_flushOpenBook()
    local ui = self.ui
    if ui and ui.document and type(ui.saveSettings) == "function" then
        pcall(function() ui:saveSettings() end)
    end
end

-- Best-effort automatic push (Wi-Fi up, sleep, power-off, book closed, book
-- finished). Debounced across instances and fully guarded; only syncs when the
-- server is ALREADY reachable, so it never brings Wi-Fi up or blocks for long.
-- opts = { force = bypass the debounce, flush = false to skip the book flush }.
-- Also checks (daily) for a plugin update from your server.
function Loomera:_autoSync(opts)
    opts = opts or {}
    if not self:isConfigured() then return end
    local now = os.time()
    if not opts.force and now - _last_autosync < self.AUTOSYNC_DEBOUNCE then return end
    _last_autosync = now
    pcall(function()
        if self:isServerReachable() then
            if opts.flush ~= false then self:_flushOpenBook() end
            self:fullSync{ silent = true, force_all = false }
            self:_maybeAutoUpdate()          -- throttled to once a day
            if opts.periodicals then self:_maybePeriodicals() end
        end
    end)
end

-- Soon after an action worth syncing right away (finished / rated a book).
function Loomera:_syncSoon()
    UIManager:scheduleIn(1, function() self:_autoSync{ force = true } end)
end

------------------------------------------------------------------------------
-- Finished books: catch "Mark as finished" (end-of-book pop-up, auto-mark, the
-- Book status screen) and ask for a star rating.
------------------------------------------------------------------------------

function Loomera:_bookSummary()
    local ds = self.ui and self.ui.doc_settings
    if not ds then return nil end
    return ds:readSetting("summary") or {}
end

function Loomera:_bookIdentity()
    local ds = self.ui.doc_settings
    local props = self.ui.doc_props or ds:readSetting("doc_props") or {}
    local title = props.display_title or props.title or ""
    if title == "" and self.ui.document and self.ui.document.file then
        title = strip_ext(basename(self.ui.document.file)) or ""
    end
    return { md5 = ds:readSetting("partial_md5_checksum") or "", title = title,
             authors = props.authors or "" }
end

function Loomera:_installStatusHooks()
    local rs = self.ui and self.ui.status
    if not rs or rs._loomera_hooked then return end
    rs._loomera_hooked = true
    local s0 = self:_bookSummary() or {}
    self._seen_status, self._seen_rating = s0.status, s0.rating
    local plugin = self
    -- Instance-level wrappers (this ReaderStatus only; KOReader's code is untouched).
    if type(rs.markBook) == "function" then
        local orig = rs.markBook
        rs.markBook = function(this, ...)
            local r = orig(this, ...)
            pcall(function() plugin:_onStatusMaybeChanged() end)
            return r
        end
    end
    if type(rs.onShowBookStatus) == "function" then
        local orig2 = rs.onShowBookStatus
        rs.onShowBookStatus = function(this, close_callback, ...)
            return orig2(this, function(...)
                if close_callback then close_callback(...) end
                pcall(function() plugin:_onStatusMaybeChanged() end)
            end, ...)
        end
    end
end

function Loomera:_onStatusMaybeChanged()
    -- Magazine articles (Periodicals/) aren't books: no finish events, no star prompt.
    local file = self.ui and self.ui.document and self.ui.document.file
    if file and file:find("/" .. PERIODICALS_DIR .. "/", 1, true) then return end
    local s = self:_bookSummary()
    if not s then return end
    local id = self:_bookIdentity()
    if id.md5 == "" then return end
    local now = os.time()
    local finished = s.status == "complete" and self._seen_status ~= "complete"
    local unfinished = self._seen_status == "complete" and s.status ~= "complete"
    local rated = s.rating and s.rating ~= self._seen_rating
    self._seen_status, self._seen_rating = s.status, s.rating
    if finished then
        -- Queue it right away (dated now) so it's never lost, then ask for stars.
        self:queueEvent{ type = "finished", md5 = id.md5, title = id.title,
                         authors = id.authors, at = now, rating = s.rating }
        if s.rating then
            self:_syncSoon()
        else
            UIManager:scheduleIn(0.5, function() self:_askRating(id, now) end)
        end
    elseif unfinished then
        self:queueEvent{ type = "reading", md5 = id.md5, title = id.title,
                         authors = id.authors, at = now }
        self:_syncSoon()
    elseif rated then
        self:queueEvent{ type = "rating", md5 = id.md5, at = now, rating = s.rating }
        self:_syncSoon()
    end
end

function Loomera:_askRating(id, at)
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local function done(n)
        if dialog then UIManager:close(dialog); dialog = nil end
        if n then
            local s = self:_bookSummary()
            if s then
                s.rating = n
                self._seen_rating = n
                pcall(function()
                    self.ui.doc_settings:saveSetting("summary", s)
                    self.ui.doc_settings:flush()
                end)
                pcall(function()
                    require("ui/widget/booklist").setBookInfoCacheProperty(self.ui.document.file, "rating", n)
                end)
            end
            self:queueEvent{ type = "finished", md5 = id.md5, title = id.title,
                             authors = id.authors, at = at, rating = n }
        end
        self:_syncSoon()
    end
    local function star(n)
        return { text = string.rep("★", n), callback = function() done(n) end }
    end
    dialog = ButtonDialog:new{
        title = T(_("Finished %1!\nHow would you rate it?"),
            id.title ~= "" and ("“" .. id.title .. "”") or _("this book")),
        title_align = "center",
        buttons = {
            { star(1), star(2), star(3) },
            { star(4), star(5) },
            { { text = _("Not now"), callback = function() done(nil) end } },
        },
        tap_close_callback = function() dialog = nil; done(nil) end,
    }
    UIManager:show(dialog)
end

------------------------------------------------------------------------------
-- Events
------------------------------------------------------------------------------

function Loomera:onReaderReady()
    pcall(function() self:_installStatusHooks() end)
end

-- Wi-Fi just came up (for any reason): sync shortly after, once. Doesn't return
-- true, so other plugins still see the event.
function Loomera:onNetworkConnected()
    if not self:isConfigured() or self._wifi_sync_scheduled then return end
    self._wifi_sync_scheduled = true
    UIManager:scheduleIn(self.WIFI_SYNC_DELAY, function()
        self._wifi_sync_scheduled = false
        self:_autoSync{ periodicals = true }
    end)
end

function Loomera:onCloseDocument()
    -- ReaderUI has already saved the book's state before this event.
    self:_autoSync{ flush = false }
end

function Loomera:onSuspend()
    -- Attempt a push before the device sleeps (opportunistic; never forces Wi-Fi).
    self:_autoSync()
end

function Loomera:onPowerOff()
    -- And when the device is turned off.
    self:_autoSync()
end

-- Per-install add-on (loomera_local.lua): only present when this device's server
-- ships one. Guarded like display mode — it can never stop the plugin loading.
pcall(function()
    local okr, mod = pcall(require, "loomera_local")
    if okr and type(mod) == "table" and mod.install then
        mod.install(Loomera, {
            decode_json = decode_json, read_file_bytes = read_file_bytes,
            file_mtime = file_mtime, checkpoint = checkpoint, logger = logger,
        })
    end
end)

-- Display mode (loomera_display.lua). Guarded: a missing/broken file must never
-- stop the plugin loading.
pcall(function() require("loomera_display").install(Loomera, decode_json) end)
if not Loomera.enterDisplay then
    function Loomera:enterDisplay()
        UIManager:show(InfoMessage:new{ text = _("Display mode isn't available in this plugin build.") })
    end
end

return Loomera
