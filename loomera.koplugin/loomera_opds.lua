--[[
Loomera — the Library browser (your Calibre library via Loomera's OPDS feed).

  Home         Search first, then Currently reading / Want to read / Read /
               Recently added / All books (with counts), then browse by
               Authors / Series / Tags / Languages.
  Book list    Covers, title, author, year, series, your status (Read /
               Reading / Want to read) and "On device". Swipe or ◀ ▶ to page;
               the ☰ button sorts (title, author, recently added, published,
               series order), searches within the list, or switches to a plain
               text list. Tap a book for its details → Read / Open.

Covers are small thumbnails made by the server (a few KB each), cached on the
device, and fetched after the page is on screen so paging stays quick. If the
cover view can't be built on this KOReader, the plain text list is used instead.

The server feeds are unauthenticated with a known, controlled shape (opds.py), so
small pattern parsers are enough — no XML library. Everything is pcall-guarded
and degrades to a clear message; this must never crash KOReader.

Entry point:  require("loomera_opds").browse(self)   (self = the Loomera plugin)
]]--

local UIManager = require("ui/uimanager")
local Menu = require("ui/widget/menu")
local ConfirmBox = require("ui/widget/confirmbox")
local InputDialog = require("ui/widget/inputdialog")
local NetworkMgr = require("ui/network/manager")
local DataStorage = require("datastorage")
local Device = require("device")
local Screen = Device.screen
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local OPDS = {}

local FMT_PREF = { EPUB = 1, AZW3 = 2, MOBI = 3, AZW = 4, FB2 = 5,
                   PDF = 6, CBZ = 7, CBR = 8, DJVU = 9, TXT = 10, RTF = 11 }

local SORTS = {
    { key = "title",     text = _("Title") },
    { key = "author",    text = _("Author") },
    { key = "added",     text = _("Recently added") },
    { key = "published", text = _("Newest published") },
    { key = "series",    text = _("Series order") },
}
local function sort_label(key)
    for _i, s in ipairs(SORTS) do if s.key == key then return s.text end end
    return _("Title")
end

local STATUS_TEXT = { read = _("Read"), reading = _("Reading"), want = _("Want to read") }

------------------------------------------------------------------------------
-- Small helpers
------------------------------------------------------------------------------

local _ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }
local function unescape(s)
    if type(s) ~= "string" then return "" end
    s = s:gsub("&#(%d+);", function(n)
        local c = tonumber(n)
        if not c then return "" end
        if c < 128 then return string.char(c) end
        -- encode as UTF-8
        if c < 0x800 then
            return string.char(0xC0 + math.floor(c / 64), 0x80 + c % 64)
        elseif c < 0x10000 then
            return string.char(0xE0 + math.floor(c / 4096), 0x80 + math.floor(c / 64) % 64, 0x80 + c % 64)
        end
        return string.char(0xF0 + math.floor(c / 262144), 0x80 + math.floor(c / 4096) % 64,
                           0x80 + math.floor(c / 64) % 64, 0x80 + c % 64)
    end)
    s = s:gsub("&(%a+);", function(name) return _ENTITIES[name] or ("&" .. name .. ";") end)
    return s
end

local function urlencode(s)
    return (tostring(s or ""):gsub("[^%w%-_%.~]", function(ch)
        return string.format("%%%02X", string.byte(ch)) end))
end

local function decode_json(str)
    if type(str) ~= "string" or str == "" then return nil end
    for _i, name in ipairs({ "rapidjson", "json" }) do
        local ok, mod = pcall(require, name)
        if ok and mod and mod.decode then
            local ok2, res = pcall(mod.decode, str)
            if ok2 and type(res) == "table" then return res end
        end
    end
    return nil
end

local function lfs_mod()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok or not lfs then ok, lfs = pcall(require, "lfs") end
    return ok and lfs or nil
end

local function file_exists(path)
    local lfs = lfs_mod()
    if lfs and lfs.attributes then
        local ok, mode = pcall(lfs.attributes, path, "mode")
        return ok and mode == "file"
    end
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end

local function http_ok(code, body)
    local n = tonumber(code)
    return n and n >= 200 and n < 300 and type(body) == "string" and #body > 0
end

local function abs_url(base, href)
    if type(href) ~= "string" then return base end
    if href:match("^https?://") then return href end
    return base .. href
end

------------------------------------------------------------------------------
-- Parsing (targeted at our own controlled OPDS output)
------------------------------------------------------------------------------

-- Acquisition feed → entries(list), next_href(string|nil), total(number|nil), title.
local function parse_feed(xml)
    local entries, next_href = {}, nil
    if type(xml) ~= "string" then return entries, nil end
    next_href = xml:match('<link[^>]-rel="next"[^>]-href="([^"]*)"')
    if next_href then next_href = unescape(next_href) end
    local total = tonumber(xml:match("<opensearch:totalResults>(%d+)</opensearch:totalResults>") or "")
    local head = xml:match("^(.-)<entry>") or xml
    local feed_title = unescape(head:match("<title>(.-)</title>") or "")
    for block in xml:gmatch("<entry>(.-)</entry>") do
        local e = { acq = {} }
        e.id = tonumber(block:match("<id>opds:book:(%d+)</id>") or "")
        e.title = unescape(block:match("<title>(.-)</title>") or "")
        e.author = unescape(block:match("<author>.-<name>(.-)</name>") or "")
        e.year = block:match("<dcterms:issued>(%d%d%d%d)")
        e.lang = block:match("<dcterms:language>(.-)</dcterms:language>")
        local idx, ser = block:match('<loomera:series index="([^"]*)">(.-)</loomera:series>')
        if ser then e.series = unescape(ser); e.series_index = idx ~= "" and idx or nil end
        e.status = block:match("<loomera:status>(%a+)</loomera:status>")
        e.summary = unescape(block:match("<summary[^>]*>(.-)</summary>") or "")
        for href, mime in block:gmatch(
            '<link[^>]-rel="http://opds%-spec%.org/acquisition"[^>]-href="([^"]*)"[^>]-type="([^"]*)"') do
            local fmt = href:match("/download/%d+/([^/]+)") or "FILE"
            e.acq[#e.acq + 1] = { href = unescape(href), fmt = fmt:upper(), mime = mime }
        end
        e.thumb = block:match('<link[^>]-rel="http://opds%-spec%.org/image/thumbnail"[^>]-href="([^"]*)"')
        e.cover = block:match('<link[^>]-rel="http://opds%-spec%.org/image"[^>]-href="([^"]*)"')
        e.thumb = e.thumb and unescape(e.thumb) or nil
        e.cover = e.cover and unescape(e.cover) or e.thumb
        if e.title ~= "" and #e.acq > 0 then
            entries[#entries + 1] = e
        end
    end
    return entries, next_href, total, feed_title
end

-- Navigation feed → { {title, count, href}, … }. "Name (12)" titles are split
-- into name + count so the count can sit right-aligned in the menu.
local function parse_nav_feed(xml)
    local out = {}
    if type(xml) ~= "string" then return out end
    for block in xml:gmatch("<entry>(.-)</entry>") do
        local title = unescape(block:match("<title>(.-)</title>") or "")
        local href = block:match('<link[^>]-rel="subsection"[^>]-href="([^"]*)"')
        if title ~= "" and href then
            local name, n = title:match("^(.-)%s+%((%d+)%)$")
            out[#out + 1] = { title = name or title, count = n, href = unescape(href) }
        end
    end
    return out
end

local function best_acq(acq)
    local best, best_rank = acq[1], 9999
    for _i, a in ipairs(acq) do
        local r = FMT_PREF[a.fmt] or 500
        if r < best_rank then best, best_rank = a, r end
    end
    return best
end

------------------------------------------------------------------------------
-- Download / on-device
------------------------------------------------------------------------------

local function safe_name(title)
    local s = (title or "book"):gsub('[/\\:%*%?"<>|%c]', "_")
    s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then s = "book" end
    return s:sub(1, 120)
end

-- Downloads go straight into the user's library root (home_dir) so a book is
-- immediately visible in their main library; the data dir if none is set.
local function download_dir()
    local home
    if G_reader_settings then home = G_reader_settings:readSetting("home_dir") end
    return home or DataStorage:getDataDir()
end

-- Path of this book if it's already been downloaded (any of its formats).
local function local_copy(entry)
    local dir = download_dir()
    for _i, a in ipairs(entry.acq) do
        local p = dir .. "/" .. safe_name(entry.title) .. "." .. a.fmt:lower()
        if file_exists(p) then return p end
    end
    return nil
end

local function open_file(plugin, path)
    local opened = pcall(function() require("apps/reader/readerui"):showReader(path) end)
    if not opened then plugin:notify(T(_("Saved to:\n%1"), path), 5) end
end

local function download_and_open(plugin, entry, on_done)
    local a = best_acq(entry.acq)
    if not a then return end
    plugin:notify(T(_("Loomera: downloading\n%1…"), entry.title), 2)
    local ok, code, body = plugin.httpGet(abs_url(plugin:baseUrl(), a.href), 60)
    if not ok or not http_ok(code, body) then
        plugin:notify(T(_("Loomera: download failed (%1)"), tostring(code)), 5)
        return
    end
    local path = download_dir() .. "/" .. safe_name(entry.title) .. "." .. a.fmt:lower()
    local f, err = io.open(path, "wb")
    if not f then
        plugin:notify(T(_("Loomera: cannot save file\n%1"), tostring(err)), 5)
        return
    end
    f:write(body); f:close()
    if on_done then pcall(on_done) end
    UIManager:show(ConfirmBox:new{
        text = T(_("Downloaded:\n%1\n\nOpen it now?"), entry.title),
        ok_text = _("Read"), cancel_text = _("Later"),
        ok_callback = function() open_file(plugin, path) end,
    })
end

------------------------------------------------------------------------------
-- Cover cache (thumbnails on disk; rendered per page, freed on page change)
------------------------------------------------------------------------------

local function cover_dir()
    local d = DataStorage:getDataDir() .. "/cache/loomera-covers"
    local lfs = lfs_mod()
    if lfs and lfs.mkdir then
        pcall(lfs.mkdir, DataStorage:getDataDir() .. "/cache")
        pcall(lfs.mkdir, d)
    end
    return d
end

local function cover_path(entry)
    if not entry.id then return nil end
    return cover_dir() .. "/" .. entry.id .. ".jpg"
end

local function render_bb(data, w, h)
    local ok_ri, RenderImage = pcall(require, "ui/renderimage")
    if not ok_ri or not RenderImage or type(data) ~= "string" or #data == 0 then return nil end
    local ok, bb = pcall(function() return RenderImage:renderImageData(data, #data, false, w, h) end)
    if ok and bb then return bb end
    return nil
end

local function read_bytes(path)
    local f = path and io.open(path, "rb")
    if not f then return nil end
    local d = f:read("*a"); f:close()
    return d
end

------------------------------------------------------------------------------
-- Book details (tap a book)
------------------------------------------------------------------------------

local function meta_line(e, with_status)
    local parts = {}
    if e.series then
        parts[#parts + 1] = e.series_index and (e.series .. " #" .. e.series_index) or e.series
    end
    if e.year then parts[#parts + 1] = e.year end
    if with_status and e.status and STATUS_TEXT[e.status] then
        parts[#parts + 1] = (e.status == "read" and "✓ " or "") .. STATUS_TEXT[e.status]
    end
    if with_status and e.on_device then parts[#parts + 1] = _("On device") end
    return table.concat(parts, "  ·  ")
end

local function show_cover(plugin, entry)
    local ok_iv, ImageViewer = pcall(require, "ui/widget/imageviewer")
    if not ok_iv or not ImageViewer or not entry.cover then return end
    local ok, code, body = plugin.httpGet(abs_url(plugin:baseUrl(), entry.cover), 20)
    if not ok or not http_ok(code, body) then
        plugin:notify(_("Loomera: no cover for this book."), 3)
        return
    end
    local bb = render_bb(body)
    if not bb then return end
    local shown = pcall(function()
        UIManager:show(ImageViewer:new{
            image = bb, image_disposable = true, with_title_bar = true,
            title_text = entry.title, fullscreen = true,
        })
    end)
    if not shown then pcall(function() bb:free() end) end
end

local function show_details(plugin, entry, on_change)
    local ok_bd, ButtonDialog = pcall(require, "ui/widget/buttondialog")
    if not ok_bd or not ButtonDialog then
        return download_and_open(plugin, entry, on_change)
    end
    entry.on_device = local_copy(entry) ~= nil
    local lines = { entry.title }
    if entry.author ~= "" then lines[#lines + 1] = entry.author end
    local m = meta_line(entry, true)
    if m ~= "" then lines[#lines + 1] = m end
    local fmts = {}
    for _i, a in ipairs(entry.acq) do fmts[#fmts + 1] = a.fmt end
    lines[#lines + 1] = table.concat(fmts, " / ")
    if entry.summary and entry.summary ~= "" then
        local s = entry.summary
        if #s > 420 then s = s:sub(1, 420):gsub("[\128-\191]*$", ""):gsub("%s+%S*$", "") .. "…" end
        lines[#lines + 1] = ""
        lines[#lines + 1] = s
    end
    local dialog
    local path = local_copy(entry)
    local row1 = {
        { text = path and _("Open") or _("Download & read"),
          callback = function()
              UIManager:close(dialog)
              if path then open_file(plugin, path) else download_and_open(plugin, entry, on_change) end
          end },
    }
    if entry.cover then
        row1[#row1 + 1] = { text = _("Cover"),
                            callback = function() UIManager:close(dialog); show_cover(plugin, entry) end }
    end
    dialog = ButtonDialog:new{
        title = table.concat(lines, "\n"),
        title_align = "left",
        buttons = { row1, { { text = _("Close"), callback = function() UIManager:close(dialog) end } } },
    }
    UIManager:show(dialog)
end

------------------------------------------------------------------------------
-- List state (one filtered, sorted book list, loaded a server page at a time)
------------------------------------------------------------------------------

local function list_url(plugin, st)
    local q = {}
    for _i, k in ipairs({ "status", "tag", "author", "series", "lang", "q" }) do
        if st.filters[k] and st.filters[k] ~= "" then q[#q + 1] = k .. "=" .. urlencode(st.filters[k]) end
    end
    if st.sort and st.sort ~= "" and st.sort ~= "title" then q[#q + 1] = "sort=" .. urlencode(st.sort) end
    return plugin:baseUrl() .. "/opds/books" .. (#q > 0 and ("?" .. table.concat(q, "&")) or "")
end

-- Fetch the first page. Returns true on success.
local function load_list(plugin, st)
    local ok, code, body = plugin.httpGet(list_url(plugin, st), 25)
    if not ok or not http_ok(code, body) then
        plugin:notify(T(_("Loomera: could not load books (%1)"), tostring(code)), 5)
        return false
    end
    local entries, next_href, total, title = parse_feed(body)
    st.entries, st.next_href, st.total = entries, next_href, total
    st.title = (title ~= "" and title) or st.title or _("Loomera Library")
    st.title = st.title:gsub("%s*%(%d+%)$", "")
    return true
end

local function load_more(plugin, st)
    if not st.next_href then return false end
    local ok, code, body = plugin.httpGet(abs_url(plugin:baseUrl(), st.next_href), 25)
    if not ok or not http_ok(code, body) then
        plugin:notify(T(_("Loomera: could not load more (%1)"), tostring(code)), 4)
        return false
    end
    local more, nh = parse_feed(body)
    for _i, e in ipairs(more) do st.entries[#st.entries + 1] = e end
    st.next_href = nh
    return #more > 0
end

local function covers_enabled(plugin)
    return plugin.store:readSetting("library_covers") ~= false
end

------------------------------------------------------------------------------
-- Plain text list (fallback, and the "no covers" option)
------------------------------------------------------------------------------

function OPDS._text_list(plugin, st)
    local menu
    local function build_items()
        local items = {}
        for _i, e in ipairs(st.entries) do
            local right = e.year or ""
            if e.status == "read" then right = "✓ " .. right end
            items[#items + 1] = {
                text = (e.author ~= "" and (e.title .. "  —  " .. e.author)) or e.title,
                mandatory = right, _entry = e,
            }
        end
        if st.next_href then
            items[#items + 1] = { text = _("Load more…"), _loadmore = true }
        end
        return items
    end
    menu = Menu:new{
        title = st.title .. (st.total and (" (" .. st.total .. ")") or ""),
        item_table = build_items(),
        is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        onMenuSelect = function(_m, item)
            if item._loadmore then
                if load_more(plugin, st) then
                    menu:switchItemTable(menu.title, build_items(), #st.entries)
                end
            elseif item._entry then
                show_details(plugin, item._entry)
            end
        end,
        close_callback = function() UIManager:close(menu) end,
    }
    UIManager:show(menu)
end

------------------------------------------------------------------------------
-- Cover list
------------------------------------------------------------------------------

local CoverList  -- built lazily so a missing widget module only disables covers

local function build_cover_list_class()
    local Blitbuffer = require("ffi/blitbuffer")
    local BD = require("ui/bidi")
    local Button = require("ui/widget/button")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local Font = require("ui/font")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local Geom = require("ui/geometry")
    local GestureRange = require("ui/gesturerange")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local ImageWidget = require("ui/widget/imagewidget")
    local InputContainer = require("ui/widget/container/inputcontainer")
    local LeftContainer = require("ui/widget/container/leftcontainer")
    local LineWidget = require("ui/widget/linewidget")
    local Size = require("ui/size")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local TextWidget = require("ui/widget/textwidget")
    local TitleBar = require("ui/widget/titlebar")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")

    local C = InputContainer:extend{ plugin = nil, st = nil, page = 1 }

    function C:init()
        self.W, self.H = Screen:getWidth(), Screen:getHeight()
        self.dimen = Geom:new{ x = 0, y = 0, w = self.W, h = self.H }
        self.ges_events = {
            Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
            Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
        }
        if Device:hasKeys() then
            local Input = Device.input
            self.key_events = {
                Close = { { Input.group.Back } },
                NextPage = { { Input.group.PgFwd } },
                PrevPage = { { Input.group.PgBack } },
            }
        end
        self.pad = Size.padding.default
        self.cover_h = Screen:scaleBySize(96)
        self.cover_w = math.floor(self.cover_h * 2 / 3)
        self.row_h = self.cover_h + 2 * self.pad
        self.face_title = Font:getFace("cfont", 17)
        self.face_author = Font:getFace("cfont", 15)
        self.face_meta = Font:getFace("cfont", 13)
        self.failed = {}
        self:_layout()
    end

    function C:_titlebar()
        local sub = sort_label(self.st.sort or "title")
        if self.st.total then sub = sub .. "  ·  " .. T(_("%1 books"), self.st.total) end
        return TitleBar:new{
            width = self.W, fullscreen = true, align = "center", with_bottom_line = true,
            title = self.st.title, subtitle = sub,
            left_icon = "appbar.menu",
            left_icon_tap_callback = function() self:_options() end,
            close_callback = function() self:onClose() end,
            show_parent = self,
        }
    end

    function C:_layout()
        -- Measure once: rows fill the space between the title bar and the footer.
        local tb = self:_titlebar()
        self.tb_h = tb:getSize().h
        tb:free()
        self.footer_h = Screen:scaleBySize(48)
        local avail = self.H - self.tb_h - self.footer_h
        self.per_page = math.max(1, math.floor(avail / (self.row_h + Size.line.thin)))
        self:_render()
    end

    function C:_pages()
        -- The server's total, unless everything is loaded (then what we have).
        local n = self.st.next_href and (self.st.total or #self.st.entries) or #self.st.entries
        return math.max(1, math.ceil(n / self.per_page))
    end

    function C:_cover(e)
        local bb
        local p = cover_path(e)
        if p and file_exists(p) then bb = render_bb(read_bytes(p)) end
        local inner
        if bb then
            inner = ImageWidget:new{ image = bb, image_disposable = true,
                                     width = self.cover_w - 2 * Size.border.thin,
                                     height = self.cover_h - 2 * Size.border.thin, scale_factor = 0 }
        else
            local initial = (e.title or "?"):match("^[%z\1-\127\194-\244][\128-\191]*") or "?"
            inner = TextWidget:new{ text = initial:upper(), face = Font:getFace("tfont", 26),
                                    fgcolor = Blitbuffer.COLOR_DARK_GRAY }
        end
        return FrameContainer:new{
            padding = 0, bordersize = Size.border.thin,
            color = Blitbuffer.COLOR_DARK_GRAY,
            background = (not bb) and Blitbuffer.COLOR_LIGHT_GRAY or nil,
            CenterContainer:new{ dimen = Geom:new{ w = self.cover_w - 2 * Size.border.thin,
                                                   h = self.cover_h - 2 * Size.border.thin }, inner },
        }
    end

    function C:_row(e)
        local info_w = self.W - self.cover_w - 4 * self.pad
        local line_h = math.floor(1.3 * self.face_title.size)
        local author = e.author ~= "" and e.author or _("Unknown author")
        local info = VerticalGroup:new{
            align = "left",
            TextBoxWidget:new{ text = e.title, face = self.face_title, bold = true, width = info_w,
                               height = 2 * line_h, height_adjust = true,
                               height_overflow_show_ellipsis = true },
            VerticalSpan:new{ width = Size.span.vertical_default },
            TextWidget:new{ text = author, face = self.face_author, max_width = info_w },
        }
        local m = meta_line(e, true)
        if m ~= "" then
            info[#info + 1] = VerticalSpan:new{ width = Size.span.vertical_default }
            info[#info + 1] = TextWidget:new{ text = m, face = self.face_meta, max_width = info_w,
                                              fgcolor = Blitbuffer.COLOR_DARK_GRAY }
        end
        -- FrameContainer reports its CONTENT size, so pin the row's size with a
        -- fixed-dimension container (every row exactly row_h, pages line up).
        return FrameContainer:new{
            padding = self.pad, bordersize = 0,
            LeftContainer:new{
                dimen = Geom:new{ w = self.W - 2 * self.pad, h = self.row_h - 2 * self.pad },
                HorizontalGroup:new{ align = "top", self:_cover(e),
                                     HorizontalSpan:new{ width = 2 * self.pad }, info },
            },
        }
    end

    function C:_footer()
        local pages = self:_pages()
        local more = (not self.st.total) and self.st.next_href and "+" or ""
        local prev = Button:new{ icon = "chevron.left", bordersize = 0, enabled = self.page > 1,
                                 callback = function() self:onPrevPage() end, show_parent = self }
        local nxt = Button:new{ icon = "chevron.right", bordersize = 0,
                                enabled = self.page < pages or (self.st.next_href ~= nil),
                                callback = function() self:onNextPage() end, show_parent = self }
        local label = TextWidget:new{ text = T(_("Page %1 of %2"), self.page, pages .. more),
                                      face = self.face_author }
        return CenterContainer:new{
            dimen = Geom:new{ w = self.W, h = self.footer_h },
            HorizontalGroup:new{ align = "center", prev, HorizontalSpan:new{ width = 4 * self.pad },
                                 label, HorizontalSpan:new{ width = 4 * self.pad }, nxt },
        }
    end

    function C:_render()
        local first = (self.page - 1) * self.per_page + 1
        local last = first + self.per_page - 1
        while #self.st.entries < last and self.st.next_href do
            if not load_more(self.plugin, self.st) then break end
        end
        local rows = VerticalGroup:new{ align = "left" }
        self.rows = {}
        local used = 0
        for i = first, math.min(#self.st.entries, last) do
            local e = self.st.entries[i]
            e.on_device = local_copy(e) ~= nil
            local r = self:_row(e)
            rows[#rows + 1] = r
            rows[#rows + 1] = LineWidget:new{ dimen = Geom:new{ w = self.W, h = Size.line.thin },
                                              background = Blitbuffer.COLOR_LIGHT_GRAY }
            self.rows[#self.rows + 1] = { w = r, entry = e }
            used = used + self.row_h + Size.line.thin
        end
        local fill = math.max(0, self.H - self.tb_h - self.footer_h - used)
        local old = self[1]
        self[1] = FrameContainer:new{
            padding = 0, bordersize = 0, width = self.W, height = self.H,
            background = Blitbuffer.COLOR_WHITE,
            VerticalGroup:new{ align = "left", self:_titlebar(), rows,
                               VerticalSpan:new{ width = fill }, self:_footer() },
        }
        if old then pcall(function() old:free() end) end
        self:_fetch_covers()
    end

    -- Download the thumbnails this page is missing, one per tick (so the page
    -- shows first), then redraw the page once with all of them.
    function C:_fetch_covers()
        local todo = {}
        for _i, r in ipairs(self.rows) do
            local e = r.entry
            local p = cover_path(e)
            if (e.thumb or e.cover) and p and not file_exists(p) and not self.failed[e.id] then
                todo[#todo + 1] = e
            end
        end
        if #todo == 0 then return end
        local page, base = self.page, self.plugin:baseUrl()
        local got = 0
        local function step(i)
            if self.closed or self.page ~= page then return end
            if i > #todo then
                if got > 0 then
                    self:_render()
                    UIManager:setDirty(self, "ui")
                end
                return
            end
            local e = todo[i]
            local ok, code, body = self.plugin.httpGet(abs_url(base, e.thumb or e.cover), 10)
            if ok and http_ok(code, body) then
                local f = io.open(cover_path(e), "wb")
                if f then f:write(body); f:close(); got = got + 1 end
            else
                self.failed[e.id] = true
            end
            UIManager:nextTick(function() step(i + 1) end)
        end
        UIManager:nextTick(function() step(1) end)
    end

    function C:_goto(page)
        if page < 1 then return end
        -- Only move to a page that actually has books (load the next server page
        -- if needed); never onto an empty page.
        local first = (page - 1) * self.per_page + 1
        while #self.st.entries < first and self.st.next_href do
            if not load_more(self.plugin, self.st) then break end
        end
        if #self.st.entries < first then return end
        self.page = page
        self:_render()
        UIManager:setDirty(self, "partial")
    end

    function C:onNextPage() self:_goto(self.page + 1); return true end
    function C:onPrevPage() self:_goto(self.page - 1); return true end

    function C:onSwipe(_arg, ges)
        local dir = BD.flipDirectionIfMirroredUILayout(ges.direction)
        if dir == "west" then return self:onNextPage()
        elseif dir == "east" then return self:onPrevPage()
        elseif dir == "south" then return self:onClose() end
        return true
    end

    function C:onTap(_arg, ges)
        for _i, r in ipairs(self.rows or {}) do
            if r.w.dimen and ges.pos:intersectWith(r.w.dimen) then
                show_details(self.plugin, r.entry, function()
                    if not self.closed then self:_render(); UIManager:setDirty(self, "ui") end
                end)
                return true
            end
        end
        return true
    end

    function C:onClose()
        self.closed = true
        UIManager:close(self)
        return true
    end

    function C:onCloseWidget()
        self.closed = true
        if self[1] then pcall(function() self[1]:free() end) end
    end

    function C:_reload()
        self.page = 1
        if load_list(self.plugin, self.st) then
            self:_render()
            UIManager:setDirty(self, "ui")
        end
    end

    function C:_options()
        local ButtonDialog = require("ui/widget/buttondialog")
        local dialog
        local buttons = {
            { { text = _("Search in this list…"), callback = function()
                UIManager:close(dialog)
                OPDS._search_prompt(self.plugin, self.st.filters)
            end } },
        }
        for _i, s in ipairs(SORTS) do
            buttons[#buttons + 1] = { {
                text = ((self.st.sort or "title") == s.key and "✓  " or "") .. T(_("Sort: %1"), s.text),
                callback = function()
                    UIManager:close(dialog)
                    self.st.sort = s.key
                    self.plugin.store:saveSetting("library_sort", s.key)
                    self:_reload()
                end } }
        end
        buttons[#buttons + 1] = { { text = _("Show as plain list (no covers)"), callback = function()
            UIManager:close(dialog)
            self.plugin.store:saveSetting("library_covers", false)
            pcall(function() self.plugin.store:flush() end)
            self:onClose()
            OPDS._text_list(self.plugin, self.st)
        end } }
        dialog = ButtonDialog:new{ title = _("Library"), title_align = "center", buttons = buttons }
        UIManager:show(dialog)
    end

    return C
end

-- Open a book list for `filters` (+ sort): covers when possible, else text.
function OPDS.open_list(plugin, filters, title)
    local f = {}
    for k, v in pairs(filters or {}) do f[k] = v end
    local sort = f.sort or plugin.store:readSetting("library_sort") or "title"
    f.sort = nil
    local st = { filters = f, title = title, sort = sort }
    if not load_list(plugin, st) then return end
    if #st.entries == 0 then
        plugin:notify(_("Loomera: no books here."), 3)
        return
    end
    if covers_enabled(plugin) then
        local ok, err = pcall(function()
            CoverList = CoverList or build_cover_list_class()
            UIManager:show(CoverList:new{ plugin = plugin, st = st })
        end)
        if ok then return end
        logger.warn("Loomera library: cover view unavailable, using text list:", err)
    end
    OPDS._text_list(plugin, st)
end

------------------------------------------------------------------------------
-- Home + browse menus
------------------------------------------------------------------------------

function OPDS._search_prompt(plugin, base_filters)
    local dialog
    dialog = InputDialog:new{
        title = base_filters and _("Search in this list") or _("Search the library"),
        input = "",
        input_hint = _("title, author or series"),
        buttons = {{
            { text = _("Cancel"), id = "close",
              callback = function() UIManager:close(dialog) end },
            { text = _("Search"), is_enter_default = true,
              callback = function()
                  local q = dialog:getInputText()
                  UIManager:close(dialog)
                  q = (q or ""):gsub("^%s+", ""):gsub("%s+$", "")
                  if q ~= "" then
                      local f = {}
                      for k, v in pairs(base_filters or {}) do f[k] = v end
                      f.q = q
                      OPDS.open_list(plugin, f)
                  end
              end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- A browse list (authors / series / tags / languages): name … count.
function OPDS._open_nav(plugin, path, title)
    local ok, code, body = plugin.httpGet(plugin:baseUrl() .. path, 20)
    local navs = (ok and http_ok(code, body)) and parse_nav_feed(body) or {}
    if #navs == 0 then
        plugin:notify(T(_("Loomera: nothing to browse here (%1)"), tostring(code)), 4)
        return
    end
    local items = {}
    for _i, n in ipairs(navs) do
        -- (the tags feed leads with an "All books" shortcut — already on Home)
        if n.href ~= "/opds/books" then
            items[#items + 1] = { text = n.title, mandatory = n.count, _nav = n }
        end
    end
    local menu
    menu = Menu:new{
        title = title, item_table = items,
        is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        onMenuSelect = function(_m, item)
            if not item._nav then return end
            local f = {}
            local qs = item._nav.href:match("%?(.*)$") or ""
            for k, v in qs:gmatch("([^&=]+)=([^&]*)") do
                local val = v:gsub("%+", " ")
                val = val:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
                f[k] = val
            end
            OPDS.open_list(plugin, f, item._nav.title)
        end,
        close_callback = function() UIManager:close(menu) end,
    }
    UIManager:show(menu)
end

function OPDS._open_home(plugin)
    local counts = {}
    local ok, code, body = plugin.httpGet(plugin:baseUrl() .. "/opds/counts", 10)
    if ok and tonumber(code) == 200 then counts = decode_json(body) or {} end
    local function n(k) local v = tonumber(counts[k]); return (v and v > 0) and tostring(v) or "" end
    local items = {
        { text = _("Search the library…"), mandatory = "", _search = true },
        { text = _("Currently reading"), mandatory = n("reading"), _filters = { status = "reading" } },
        { text = _("Want to read"), mandatory = n("want"), _filters = { status = "want" } },
        { text = _("Read"), mandatory = n("read"), _filters = { status = "read" } },
        { text = _("Recently added"), mandatory = n("recent") ~= "" and T(_("%1 new"), n("recent")) or "",
          _filters = { sort = "added" } },
        { text = _("All books"), mandatory = n("all"), _filters = {} },
        { text = _("Authors"), mandatory = "›", _nav = { "/opds/authors", _("Authors") } },
        { text = _("Series"), mandatory = "›", _nav = { "/opds/series", _("Series") } },
        { text = _("Tags"), mandatory = "›", _nav = { "/opds/tags", _("Tags") } },
        { text = _("Languages"), mandatory = "›", _nav = { "/opds/languages", _("Languages") } },
        { text = _("Show covers"), mandatory = covers_enabled(plugin) and _("On") or _("Off"), _covers = true },
    }
    local menu
    menu = Menu:new{
        title = _("Loomera Library"),
        item_table = items,
        is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        onMenuSelect = function(_m, item)
            if item._covers then
                plugin.store:saveSetting("library_covers", not covers_enabled(plugin))
                pcall(function() plugin.store:flush() end)
                item.mandatory = covers_enabled(plugin) and _("On") or _("Off")
                menu:updateItems()
            elseif item._search then OPDS._search_prompt(plugin)
            elseif item._nav then OPDS._open_nav(plugin, item._nav[1], item._nav[2])
            elseif item._filters then OPDS.open_list(plugin, item._filters, item.text) end
        end,
        close_callback = function() UIManager:close(menu) end,
    }
    UIManager:show(menu)
end

-- Public entry point. Brings Wi-Fi up, then opens the Library home. Never throws.
function OPDS.browse(plugin)
    if not plugin:isConfigured() then return plugin:promptConfigure() end
    local function run()
        local ok, err = pcall(function() OPDS._open_home(plugin) end)
        if not ok then
            logger.warn("Loomera OPDS: open failed:", err)
            plugin:notify(_("Loomera: could not open the library browser."), 5)
        end
    end
    if not pcall(function() NetworkMgr:goOnlineToRun(run) end) then
        plugin:notify(_("Loomera: could not connect to Wi-Fi."), 5)
    end
end

-- Exposed for tests.
OPDS._parse_feed = parse_feed
OPDS._parse_nav_feed = parse_nav_feed
OPDS._meta_line = meta_line

return OPDS
