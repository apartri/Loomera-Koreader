--[[
Loomera Display mode — turns the e-reader into a simple Life Calendar display.

Landscape, two halves split by a vertical line: LAST WEEK (Mon–Sun) on the left,
THIS WEEK (so far) on the right, each with its dates and:
  avg sleep per night · total reading time · top music genre ·
  distance (running / swimming / cycling — whichever you did most recently) ·
  avg steps · avg resting heart rate.

Data: GET {server}/nightly/koreader/display (Bearer). Refreshes when opened and
every day at noon; the last good data is cached so it shows instantly/offline.
While shown, auto-suspend is paused so the display stays up. Tapping it, the
Back key, or sleeping the device leaves display mode — waking is then a normal
wake; the display only comes back when chosen from the menu again.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local NetworkMgr = require("ui/network/manager")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local _ = require("gettext")
local Screen = Device.screen

local ok_ps, PluginShare = pcall(require, "pluginshare")
if not ok_ps then PluginShare = {} end

local M = {}

------------------------------------------------------------------------------
-- formatting
------------------------------------------------------------------------------

local function hm(minutes)
    if not minutes then return "—" end
    minutes = math.floor(minutes + 0.5)
    local h, m = math.floor(minutes / 60), minutes % 60
    if h == 0 then return string.format("%d min", m) end
    return string.format("%dh %02dm", h, m)
end

local function thousands(n)
    if not n then return "—" end
    local s = tostring(math.floor(n + 0.5))
    local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    return (out:gsub("^,", ""))
end

local function titlecase(s)
    if not s or s == "" then return "—" end
    return (s:gsub("(%a)([%w']*)", function(a, b) return a:upper() .. b end))
end

local SPORT = { running = _("Running"), swimming = _("Swimming"), cycling = _("Cycling") }

local function distance(km, sport)
    if not sport or sport == "" then return "—" end
    if km == nil then return "—" end
    if sport == "swimming" then return string.format("%s m", thousands(km * 1000)) end
    return string.format("%.1f km", km)
end

-- Rows shown for each week: label, value-from-week.
local function rows(sport)
    return {
        { _("Avg sleep / night"), function(w)
            return w.sleep_min and string.format("%d min  (%s)", w.sleep_min, hm(w.sleep_min)) or "—" end },
        { _("Reading time"), function(w) return hm(w.reading_min) end },
        { _("Top genre"), function(w) return titlecase(w.top_genre) end },
        { (SPORT[sport] or _("Distance")) .. " " .. _("distance"), function(w) return distance(w.distance_km, sport) end },
        { _("Avg steps"), function(w) return thousands(w.avg_steps) end },
        { _("Avg resting HR"), function(w) return w.resting_hr and (w.resting_hr .. " bpm") or "—" end },
    }
end

------------------------------------------------------------------------------
-- the full-screen view
------------------------------------------------------------------------------

local DisplayView = InputContainer:extend{
    data = nil,      -- server payload
    owner = nil,     -- the Loomera plugin instance
    note = nil,      -- small status text ("Updating…", "Offline — showing …")
}

function DisplayView:init()
    local W, H = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
    if Device:isTouchDevice() then
        self.ges_events = { TapClose = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    end
    if Device:hasKeys() then
        local back = (Device.input and Device.input.group and Device.input.group.Back) or "Back"
        self.key_events = { Close = { { back } } }
    end
    self[1] = self:build(W, H)
end

function DisplayView:column(title, week, col_w, sizes, sport)
    local vg = VerticalGroup:new{ align = "left" }
    table.insert(vg, TextWidget:new{ text = title, face = Font:getFace("tfont", sizes.head),
                                    bold = true, max_width = col_w })
    table.insert(vg, TextWidget:new{ text = week and week.label or "—", face = Font:getFace("cfont", sizes.date),
                                    fgcolor = Blitbuffer.COLOR_DARK_GRAY, max_width = col_w })
    table.insert(vg, VerticalSpan:new{ width = sizes.gap * 2 })
    for _, r in ipairs(rows(sport)) do
        local value = week and r[2](week) or "—"
        table.insert(vg, TextWidget:new{ text = r[1], face = Font:getFace("cfont", sizes.label),
                                        fgcolor = Blitbuffer.COLOR_DARK_GRAY, max_width = col_w })
        table.insert(vg, TextWidget:new{ text = value, face = Font:getFace("tfont", sizes.value),
                                        bold = true, max_width = col_w })
        table.insert(vg, VerticalSpan:new{ width = sizes.gap })
    end
    return LeftContainer:new{ dimen = Geom:new{ w = col_w, h = vg:getSize().h }, vg }
end

function DisplayView:build(W, H)
    local short = math.min(W, H)
    -- Font sizes scale with the panel (TextWidget sizes are in pt-ish units).
    local base = math.max(10, math.floor(short / 46))
    local sizes = { title = math.floor(base * 0.95), head = math.floor(base * 1.5), date = base,
                    label = math.floor(base * 0.85), value = math.floor(base * 1.35),
                    gap = math.floor(short / 60), foot = math.floor(base * 0.75) }
    local margin = math.floor(short / 22)
    local line_w = math.max(2, math.floor(short / 400))
    local col_w = math.floor((W - margin * 4 - line_w) / 2)
    local d = self.data or {}
    local sport = d.sport

    local left = self:column(_("Last week"), d.last_week, col_w, sizes, sport)
    local right = self:column(_("This week"), d.this_week, col_w, sizes, sport)
    local body_h = math.max(left:getSize().h, right:getSize().h)

    local body = HorizontalGroup:new{
        align = "top",
        left,
        HorizontalSpan:new{ width = margin },
        LineWidget:new{ background = Blitbuffer.COLOR_BLACK, dimen = Geom:new{ w = line_w, h = body_h } },
        HorizontalSpan:new{ width = margin },
        right,
    }
    local foot = self.note
    if not foot and d.generated then
        foot = string.format(_("Updated %s · refreshes daily at noon · tap to exit"),
                             d.generated:sub(1, 16):gsub("T", " "))
    end
    local page = VerticalGroup:new{
        align = "center",
        TextWidget:new{ text = _("LIFE CALENDAR"), face = Font:getFace("cfont", sizes.title),
                        fgcolor = Blitbuffer.COLOR_DARK_GRAY },
        VerticalSpan:new{ width = sizes.gap * 2 },
        body,
        VerticalSpan:new{ width = sizes.gap * 2 },
        TextWidget:new{ text = foot or _("Tap to exit"), face = Font:getFace("cfont", sizes.foot),
                        fgcolor = Blitbuffer.COLOR_DARK_GRAY, max_width = W - margin * 2 },
    }
    return FrameContainer:new{
        width = W, height = H, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{ dimen = Geom:new{ w = W, h = H }, page },
    }
end

function DisplayView:refreshView()
    self[1] = self:build(Screen:getWidth(), Screen:getHeight())
    UIManager:setDirty(self, "full")
end

function DisplayView:onTapClose() self.owner:exitDisplay(); return true end
function DisplayView:onClose() self.owner:exitDisplay(); return true end
-- Sleeping leaves display mode, so waking is a normal wake.
function DisplayView:onSuspend() self.owner:exitDisplay() end
function DisplayView:onShow() UIManager:setDirty(self, "full") end

------------------------------------------------------------------------------
-- plugin methods (mixed into the Loomera plugin by M.install)
------------------------------------------------------------------------------

-- Rotate the way KOReader itself does: a SetRotationMode event, which the file
-- browser (FileManager:onSetRotationMode → reinit) and the reader
-- (ReaderView:onSetRotationMode → SetDimensions/onScreenResize) handle by
-- re-laying themselves out. Rotating the Screen directly skips that and leaves
-- them laid out for the wrong orientation after we rotate back.
local function set_rotation(mode)
    if mode == nil or type(Screen.getRotationMode) ~= "function" then return end
    if Screen:getRotationMode() == mode then return end
    UIManager:broadcastEvent(Event:new("SetRotationMode", mode))
    if Screen:getRotationMode() ~= mode and type(Screen.setRotationMode) == "function" then
        -- Nothing handled it (unexpected): rotate and force a full repaint.
        Screen:setRotationMode(mode)
        UIManager:onRotation()
    end
end

local function seconds_to_noon()
    local now = os.time()
    local t = os.date("*t", now)
    t.hour, t.min, t.sec = 12, 0, 0
    local noon = os.time(t)
    if noon <= now + 30 then noon = noon + 86400 end
    return noon - now
end

-- Keep only plain values: rapidjson decodes JSON null to a sentinel (not nil),
-- which would break formatting and can't be saved to settings.
local function clean(data)
    local function num(v) return type(v) == "number" and v or nil end
    local function str(v) return type(v) == "string" and v or nil end
    local function week(w)
        if type(w) ~= "table" then return nil end
        return { label = str(w.label), start = str(w.start), ["end"] = str(w["end"]),
                 sleep_min = num(w.sleep_min), reading_min = num(w.reading_min),
                 top_genre = str(w.top_genre), distance_km = num(w.distance_km),
                 avg_steps = num(w.avg_steps), resting_hr = num(w.resting_hr) }
    end
    if type(data) ~= "table" then return nil end
    local out = { generated = str(data.generated), sport = str(data.sport) or "",
                  last_week = week(data.last_week), this_week = week(data.this_week) }
    if not out.this_week then return nil end
    return out
end

function M.install(Loomera, decode_json)

    -- Fetch the display payload. cb(data_or_nil, err)
    function Loomera:_fetchDisplay(cb)
        local url = self:baseUrl() .. "/nightly/koreader/display"
        local ok, code, body = Loomera.httpGet(url, 20, self.sync_token)
        if ok and code == 200 then
            local data = clean(decode_json(body))
            if data then
                self.store:saveSetting("display_cache", data)
                pcall(function() self.store:flush() end)
                return cb(data)
            end
        end
        cb(nil, tostring(code or body))
    end

    -- Refresh with Wi-Fi: use it if it's up; otherwise bring it up just for
    -- this fetch and switch it off again afterwards.
    function Loomera:_refreshDisplay()
        if not self._display then return end
        local function done(data, err)
            if not self._display then return end
            if data then
                self._display.data, self._display.note = data, nil
            else
                logger.warn("Loomera display: refresh failed", err)
                local cached = self._display.data
                self._display.note = cached and cached.generated
                    and string.format(_("Offline — showing data from %s · tap to exit"),
                                      cached.generated:sub(1, 16):gsub("T", " "))
                    or _("Couldn't reach your Loomera server · tap to exit")
            end
            self._display:refreshView()
        end
        local online = false
        pcall(function() online = NetworkMgr:isOnline() end)
        if online or type(NetworkMgr.runWhenOnline) ~= "function" then
            return self:_fetchDisplay(done)
        end
        local was_wifi = false
        pcall(function() was_wifi = NetworkMgr:isWifiOn() end)
        NetworkMgr:runWhenOnline(function()
            self:_fetchDisplay(function(data, err)
                done(data, err)
                if not was_wifi and type(NetworkMgr.turnOffWifi) == "function" then
                    pcall(function() NetworkMgr:turnOffWifi() end)
                end
            end)
        end)
    end

    function Loomera:_scheduleNoon()
        if self._noon_task then UIManager:unschedule(self._noon_task) end
        self._noon_task = function()
            self._noon_task = nil
            if not self._display then return end
            self:_refreshDisplay()
            self:_scheduleNoon()
        end
        UIManager:scheduleIn(seconds_to_noon(), self._noon_task)
    end

    function Loomera:enterDisplay()
        if self._display then return end
        if not self:isConfigured() then return self:promptConfigure() end
        -- Landscape: rotate a quarter turn if the screen is upright now.
        self._display_rot = nil
        if Screen:getWidth() < Screen:getHeight() and type(Screen.getRotationMode) == "function" then
            self._display_rot = Screen:getRotationMode()
            set_rotation((self._display_rot + 1) % 4)
        end
        -- Stay up while displaying (auto-suspend / standby paused).
        self._display_prev_pause = PluginShare.pause_auto_suspend
        PluginShare.pause_auto_suspend = true
        if type(UIManager.preventStandby) == "function" then UIManager:preventStandby(); self._display_standby = true end

        local cached = clean(self.store:readSetting("display_cache"))
        self._display = DisplayView:new{ owner = self, data = cached,
                                         note = _("Updating…") }
        UIManager:show(self._display, "full")
        UIManager:nextTick(function() self:_refreshDisplay() end)
        self:_scheduleNoon()
    end

    function Loomera:exitDisplay()
        local view = self._display
        if not view then return end
        self._display = nil
        if self._noon_task then UIManager:unschedule(self._noon_task); self._noon_task = nil end
        PluginShare.pause_auto_suspend = self._display_prev_pause
        if self._display_standby and type(UIManager.allowStandby) == "function" then UIManager:allowStandby() end
        self._display_standby = nil
        UIManager:close(view)
        local rot = self._display_rot
        self._display_rot = nil
        if rot ~= nil then set_rotation(rot) end
        UIManager:setDirty("all", "full")
    end
end

return M
