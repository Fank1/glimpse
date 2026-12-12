--[[--
Glimpse: peek at maps, family trees and other reference images from anywhere
in the book, without losing your reading position.

EPUB-only (crengine): the book's HTML is parsed directly (see
glimpse_scanner.lua), which gives real pixel dimensions plus captions/alt
text for filtering out ornaments and icons.
]]

local BD = require("ui/bidi")
local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local DocSettings = require("docsettings")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local CheckButton = require("ui/widget/checkbutton")
local FocusManager = require("ui/widget/focusmanager")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageViewer = require("ui/widget/imageviewer")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local LuaSettings = require("luasettings")
local MovableContainer = require("ui/widget/container/movablecontainer")
local Notification = require("ui/widget/notification")
local OverlapGroup = require("ui/widget/overlapgroup")
local RadioButtonTable = require("ui/widget/radiobuttontable")
local RenderImage = require("ui/renderimage")
local Size = require("ui/size")
local TitleBar = require("ui/widget/titlebar")
local TileCacheItem = require("document/tilecacheitem")
local TextWidget = require("ui/widget/textwidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local time = require("ui/time")
local md5 = require("ffi/sha2").md5
local _ = require("gettext")
local T = require("ffi/util").template
local Screen = Device.screen

-- Plugin-local module (package.path for plugins is not guaranteed while our
-- own plugin is being loaded, and "scanner" would be a collision-prone name).
local _PLUGIN_DIR = (debug.getinfo(1, "S").source or ""):match("@?(.*)/[^/]*$") or "."

-- Out-of-tree plugins are not part of KOReader's own l10n project (the core
-- gettext textdomain is hardcoded to "koreader", one .mo per language), so
-- Glimpse ships its own compiled translations and merges them into the SAME
-- lookup table gettext() reads from. loadMO() only ADDS entries, it does not
-- clear what is already loaded (only changeLang() does that), so this is safe
-- to run after core's own translations are in place. It must happen before any
-- module-level table literal below calls _(), so it runs here rather than in
-- Glimpse:init() (which only runs once a book is opened). The .mo is absent
-- until the Crowdin round trip produces translations, so a missing file is not
-- an error — see l10n/README.md.
do
    local mo = _PLUGIN_DIR .. "/l10n/" .. tostring(_.current_lang) .. "/glimpse.mo"
    pcall(function() _.loadMO(mo) end)
end

local scanner
do
    local ok, mod = pcall(dofile, _PLUGIN_DIR .. "/glimpse_scanner.lua")
    if ok then scanner = mod end
end

local SCOPE_KEY = "glimpse_scope"    -- "read_so_far" | "whole_book"
-- "all" = filtering off; anything else = the built-in "balanced" scanner
-- level. (The scanner still knows strict/relaxed internally, but they are
-- not exposed: corpus analysis showed strict silently drops real figures
-- and the level choice mostly created confusion.)
local FILTER_KEY = "glimpse_filter"
-- Invert images while night mode is on (global setting).
local ENABLED_KEY = "glimpse_enabled"          -- master on/off for the gesture + Open Glimpse, ON by default (nilOrTrue)
local INVERT_KEY = "glimpse_invert_night"
local NAV_BUTTONS_KEY = "glimpse_nav_buttons" -- prev/next buttons, off by default
local NAV_LOOP_KEY = "glimpse_nav_loop"        -- prev/next (and gallery pages) wrap around at the ends, off by default
local ZOOMCTL_KEY = "glimpse_zoom_control"     -- overlay −/fit/+ zoom pill, off by default
local MINIMAP_KEY = "glimpse_minimap"          -- overview map, shown only while zoomed; off by default
local CAPTIONS_KEY = "glimpse_captions"        -- caption overlay, ON by default (nilOrTrue)
local BOOKMARK_LABEL_KEY = "glimpse_bookmark_label" -- top-left "Page N" pill on bookmarked pages, ON by default (nilOrTrue)
local NUMERIC_PILL_KEY = "glimpse_numeric_pill" -- always show the "n / N" counter instead of dots, OFF by default
local TOP_MENU_KEY = "glimpse_top_menu_zone"   -- tap top strip → KOReader top menu, ON by default (nilOrTrue)
local SHADOW_KEY = "glimpse_disable_shadow"    -- drop the drawer's gradient shadow, OFF by default (e-ink ghost source)
local FAST_SWITCH_KEY = "glimpse_fast_image_switch" -- image switch uses a flashless partial refresh (may ghost); ON by default (nilOrTrue)
local SUPPRESS_UNSUPPORTED_KEY = "glimpse_suppress_unsupported" -- silence the "EPUB only" notice on unsupported files, OFF by default
local BOOKMARKS_KEY = "glimpse_include_bookmarks" -- include the user's dogear-bookmarked pages (rendered thumbnails) in the Gallery, OFF by default
local LAYOUT_RIGHT_KEY = "glimpse_layout_right" -- LEGACY (pre-1.3.4): drawer anchored to the RIGHT edge. Now only a migration fallback for PREF_ALIGN_KEY.
local PREF_ALIGN_KEY = "glimpse_pref_align"    -- "left"/"right": the side used in landscape always, and in portrait when position=side. Default "left".
local PORTRAIT_POS_KEY = "glimpse_portrait_pos" -- "side"/"bottom"/"top": where the drawer sits in PORTRAIT. Default "side".
local MINI_MODE_KEY = "glimpse_mini_mode"      -- drawer shrinks to a small free-floating card the user can drag, OFF by default
local MINI_POS_KEY = "glimpse_mini_pos"        -- {x=,y=}: where that card sits, as 0..1 ratios of the free travel
local MAX_ZOOM_KEY = "glimpse_max_zoom"        -- zoom ceiling as a multiple of native resolution (double-tap target + pinch clamp)
local GESTURE_TIP_KEY = "glimpse_gesture_tip_shown" -- one-time menu-open nudge to bind a gesture
-- viewer gesture toggles (Settings → Gestures), all ON by default (nilOrTrue)
local GESTURE_DOUBLETAP_KEY = "glimpse_gesture_doubletap" -- double-tap → maximum zoom
local GESTURE_SWIPE_KEY = "glimpse_gesture_swipe"         -- swipe ‹/› → prev/next image
local GESTURE_PINCH_KEY = "glimpse_gesture_pinch"         -- pinch/spread → zoom out/in

-- Layout settings readers (shared by the plugin and the viewer).
-- Preferred alignment (left/right): new key first, falling back to the legacy
-- boolean so users who set "Right" before 1.3.4 keep their side.
local function _prefAlign()
    local v = G_reader_settings:readSetting(PREF_ALIGN_KEY)
    if v == "left" or v == "right" then return v end
    return G_reader_settings:isTrue(LAYOUT_RIGHT_KEY) and "right" or "left"
end
-- Portrait position (side/bottom/top); anything unset means "side".
local function _portraitPos()
    local v = G_reader_settings:readSetting(PORTRAIT_POS_KEY)
    if v == "bottom" or v == "top" then return v end
    return "side"
end
-- Effective placement for the CURRENT screen orientation: landscape always uses
-- a side panel on the preferred side; portrait honors the portrait position, and
-- position=side falls back to the preferred side. Returns left/right/top/bottom.
local function _resolvePlacement()
    local pref = _prefAlign()
    if Screen:getWidth() > Screen:getHeight() then return pref end -- landscape
    local pos = _portraitPos()
    if pos == "top" or pos == "bottom" then return pos end
    return pref
end

-- Mini Mode (⋯ → Mini Mode): the drawer shrinks to a small free-floating card
-- the user drags around by its top-right grip. The placement settings above
-- still decide where the drawer goes when Mini Mode is OFF.
local function _miniMode()
    return G_reader_settings:isTrue(MINI_MODE_KEY)
end
-- Where that card sits, as two 0..1 ratios of the FREE TRAVEL (screen size
-- minus card size) rather than pixels: a ratio still lands on-screen after a
-- rotation or a DPI change, the same reasoning as the saved cx/cy pan centre.
-- 0.5/0.5 (centred) until the user drags it somewhere.
local function _miniPos()
    local v = G_reader_settings:readSetting(MINI_POS_KEY)
    local x, y = 0.5, 0.5
    if type(v) == "table" then
        local vx, vy = tonumber(v.x), tonumber(v.y)
        if vx then x = math.min(1, math.max(0, vx)) end
        if vy then y = math.min(1, math.max(0, vy)) end
    end
    return x, y
end

-- Zoom ceiling (multiple of the image's native resolution), user-configurable
-- under Advanced → Maximum zoom. Double-tap jumps here and pinch stops here.
-- 2.0 (200%) by default; the menu offers 150%–400% presets plus a custom value.
local DEFAULT_MAX_ZOOM = 2.0
local MAX_ZOOM_CHOICES = { 1.5, 2.0, 2.5, 3.0, 4.0 }
-- Floor and hard cap for the custom value. Below native (1.0) makes no sense as
-- a ceiling; above 10.0 only enlarges the pixels further and costs memory.
local MIN_MAX_ZOOM = 1.0
local MAX_MAX_ZOOM = 10.0
local function _maxZoomMult()
    local v = tonumber(G_reader_settings:readSetting(MAX_ZOOM_KEY))
    if not v then return DEFAULT_MAX_ZOOM end
    return math.min(MAX_MAX_ZOOM, math.max(MIN_MAX_ZOOM, v))
end
local function _isPresetZoom(mult)
    for _, m in ipairs(MAX_ZOOM_CHOICES) do
        if m == mult then return true end
    end
    return false
end
-- Which actions appear in the viewer's ⋯ popup ("Quick Actions", configured
-- from the plugin menu). Table order = popup order; `default` = shown unless
-- the user has toggled it. The six that were always in the popup default ON;
-- the two promoted from the plugin menu (prevnext/captions) default OFF, so
-- out of the box the popup is exactly what it was before. (Restoring ignored
-- images lives in the Gallery's Ignored tab and the plugin menu, so it is no
-- longer a ⋯ Quick Action.)
local QUICK_ACTIONS_KEY = "glimpse_quick_actions"
local QUICK_ACTIONS = {
    { key = "hide",       default = true  },
    { key = "mode",       default = true  },
    { key = "rotate",     default = true  },
    { key = "showinbook", default = true  },
    { key = "prevnext",   default = false },
    { key = "zoomctl",    default = false },
    { key = "minimap",    default = false },
    { key = "captions",   default = false },
    { key = "bookmarks",  default = false },
    { key = "invert",     default = true  },
    { key = "layout",     default = false },
    { key = "minimode",   default = true  },
}
local function _quick_enabled(key)
    local cfg = G_reader_settings:readSetting(QUICK_ACTIONS_KEY)
    if type(cfg) == "table" and cfg[key] ~= nil then return cfg[key] end
    for _, d in ipairs(QUICK_ACTIONS) do
        if d.key == key then return d.default end
    end
    return false
end
-- True if at least one Quick Action is on. When none are, the ⋯ popup would
-- hold only "Gallery", so the button jumps straight there instead (see
-- _buildMoreButton / onTap).
local function _any_quick_enabled()
    for _, d in ipairs(QUICK_ACTIONS) do
        if _quick_enabled(d.key) then return true end
    end
    return false
end
local function _quick_label(key)
    return ({
        hide       = _("Ignore Image"),
        mode       = _("Mode switch"),
        rotate     = _("Rotate image"),
        showinbook = _("Show in Book"),
        prevnext   = _("Nav Buttons Toggle"),
        zoomctl    = _("Zoom Controls Toggle"),
        minimap    = _("Mini Map Toggle"),
        captions   = _("Image Captions Toggle"),
        bookmarks  = _("Include Bookmarks Toggle"),
        invert     = _("Invert in Night Mode Toggle"),
        layout     = _("Layout"),
        minimode   = _("Panel Size Switch"),
    })[key] or key
end

-- ── overlay chrome: dot pill and ⋯ button (from the Figma design) ──────────

-- 8x8 Bayer ordered-dither matrix (values 0..63): turns a continuous
-- darkness level into a binary black/white DOT PATTERN. e-ink panels have
-- few native gray levels and crush a true alpha gradient into visible
-- bands no matter what dither hint accompanies the refresh; a pattern
-- that's only ever fully opaque or fully transparent (dot DENSITY
-- encoding the darkness) leaves nothing for the hardware to quantize.
-- Used by the drawer shadow (_paintPanel) and the caption scrim.
local SHADOW_BAYER8 = {
    { 0, 32,  8, 40,  2, 34, 10, 42},
    {48, 16, 56, 24, 50, 18, 58, 26},
    {12, 44,  4, 36, 14, 46,  6, 38},
    {60, 28, 52, 20, 62, 30, 54, 22},
    { 3, 35, 11, 43,  1, 33,  9, 41},
    {51, 19, 59, 27, 49, 17, 57, 25},
    {15, 47,  7, 39, 13, 45,  5, 37},
    {63, 31, 55, 23, 61, 29, 53, 21},
}

-- Anti-aliased filled circle blending fg over bg by edge coverage
-- (paintCircle is hard-edged and looks jagged at dot sizes). All chrome is
-- drawn black-on-white; night mode inverts the framebuffer for free, which
-- yields the design's dark variant (outlined pill, white dialog ring).
local function paint_dot(bb, cx, cy, r, fg, bg)
    for dy = -r - 1, r + 1 do
        for dx = -r - 1, r + 1 do
            local cov = r - math.sqrt(dx * dx + dy * dy) + 0.5
            if cov > 0 then
                if cov > 1 then cov = 1 end
                local v = math.floor(bg + cov * (fg - bg) + 0.5)
                bb:paintRect(cx + dx, cy + dy, 1, 1, Blitbuffer.Color8(v))
            end
        end
    end
end

-- A bookmark item shows a tiny bookmark glyph (assets/dot-bookmark.svg) in
-- place of its dot. The SVG is a black fill on transparent; we render it once
-- per (size, gray) and re-tint it to the dot's gray so it reads on the black
-- pill exactly like a dot (current = white, others = dimmed). Cached; nil on a
-- render failure so the caller falls back to a plain dot.
local _bm_dot_cache = {}
local function bookmark_dot_stencil(box_w, box_h, v)
    local key = box_w .. "x" .. box_h .. ":" .. v
    local st = _bm_dot_cache[key]
    if st ~= nil then return st or nil end
    local ok, src = pcall(RenderImage.renderSVGImageFile, RenderImage,
        _PLUGIN_DIR .. "/assets/dot-bookmark.svg", box_w, box_h)
    if not (ok and src) then
        _bm_dot_cache[key] = false
        return nil
    end
    local w, h = src:getWidth(), src:getHeight()
    local dst = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
    -- Shift the ink down half a pixel: a true half-pixel blit is impossible at
    -- integer coordinates, so anti-alias it instead — each output row's alpha is
    -- the mean of the source row and the one above it, a 0.5px downward filter.
    -- The glyph's foot is empty, so the discarded bottom half-row loses nothing.
    for yy = 0, h - 1 do
        for xx = 0, w - 1 do
            local a = src:getPixel(xx, yy):getAlpha()
            local a_above = yy > 0 and src:getPixel(xx, yy - 1):getAlpha() or 0
            a = math.floor((a + a_above) / 2 + 0.5)
            dst:setPixel(xx, yy, Blitbuffer.ColorRGB32(v, v, v, a))
        end
    end
    src:free()
    _bm_dot_cache[key] = dst
    return dst
end

-- One dot per image, drawn on the pill's black background: current one
-- white, the others 40% white (per the design SVG — same size, dimmed).
-- A bookmark item (is_bookmark[i]) shows the bookmark glyph instead.
-- `pitch` is set by the caller from the space actually available between
-- the chrome buttons (so more images stay dots before the "n / N"
-- fallback kicks in).
local GlimpseDots = Widget:extend{
    nb = 1,
    cur = 1,
    is_bookmark = nil,     -- optional { [i] = true } for bookmark positions
    dot_r = Screen:scaleBySize(3),
    pitch = Screen:scaleBySize(11),
    height = Screen:scaleBySize(10),
}

function GlimpseDots:getSize()
    return Geom:new{
        w = (self.nb - 1) * self.pitch + 2 * self.dot_r,
        h = self.height,
    }
end

function GlimpseDots:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self:getSize().w, h = self.height }
    local cy = y + math.floor(self.height / 2)
    local x0 = x + self.dot_r
    -- bookmark glyph box: dot-width wide, taller by the icon's 7:6 aspect
    local box_w = 2 * self.dot_r
    local box_h = math.ceil(box_w * 7 / 6)
    for i = 1, self.nb do
        local cx = x0 + (i - 1) * self.pitch
        local v = i == self.cur and 0xFF or 0x66
        local glyph = self.is_bookmark and self.is_bookmark[i]
            and bookmark_dot_stencil(box_w, box_h, v)
        if glyph then
            local gw, gh = glyph:getWidth(), glyph:getHeight()
            -- the glyph's ink sits high (the notched foot is empty space), so
            -- nudge it down a touch to sit on the dots' centre line
            local nudge = Screen:scaleBySize(1) - 1
            bb:alphablitFrom(glyph, cx - math.floor(gw / 2),
                cy - math.floor(gh / 2) + nudge, 0, 0, gw, gh)
        else
            paint_dot(bb, cx, cy, self.dot_r, v, 0x00)
        end
    end
end

-- The ⋯ icon for the more button, drawn as three dots (font-independent).
local GlimpseEllipsis = Widget:extend{
    size = Screen:scaleBySize(18),
}

function GlimpseEllipsis:getSize()
    return Geom:new{ w = self.size, h = self.size }
end

function GlimpseEllipsis:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.size, h = self.size }
    local r = math.max(2, math.floor(self.size / 9))
    local cx = x + math.floor(self.size / 2)
    local cy = y + math.floor(self.size / 2)
    paint_dot(bb, cx - 3 * r, cy, r, 0x00, 0xFF)
    paint_dot(bb, cx, cy, r, 0x00, 0xFF)
    paint_dot(bb, cx + 3 * r, cy, r, 0x00, 0xFF)
end

-- Per-pixel-alpha BBRGB32 stencil of a rounded rectangle with an
-- anti-aliased `stroke`-wide outline; `fill` and `outline` are 0–255
-- grays. Alpha-blitting this paints smooth rounded shapes over any
-- background — FrameContainer radii are hard-edged and look jagged at
-- chrome sizes. r = h/2 gives a stadium. Pass fill = nil for a border-ONLY
-- stencil (transparent interior): just the outline ring, so whatever is
-- behind shows through the middle.
local function make_rounded_stencil(w, h, r, stroke, fill, outline)
    local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
    local no_fill = fill == nil
    -- The inner rectangle [r, w-r) x [r, h-r) is a constant: fully-covered
    -- interior (opaque `fill`) or, for a border-only ring, empty. Only the
    -- edge/corner band actually needs the per-pixel sqrt+coverage. Fast-fill
    -- the interior with one C rect and compute just the band — pixel-identical,
    -- but a big surface (the ⋯ menu card) no longer costs a full w*h build.
    local iL, iR, iT, iB = r, w - r, r, h - r
    local has_interior = iR > iL and iB > iT
    if has_interior and not no_fill then
        bb:paintRect(iL, iT, iR - iL, iB - iT,
            Blitbuffer.ColorRGB32(fill, fill, fill, 0xFF))
    end
    local function emit(px, py)
        local sx = math.min(math.max(px + 0.5, r), w - r)
        local sy = math.min(math.max(py + 0.5, r), h - r)
        local dx, dy = px + 0.5 - sx, py + 0.5 - sy
        local d = math.sqrt(dx * dx + dy * dy)
        local cov = math.min(math.max(r - d + 0.5, 0), 1)
        if cov > 0 then
            local t_in = math.min(math.max((r - stroke) - d + 0.5, 0), 1)
            if no_fill then
                -- keep only the ring: full alpha in the stroke band,
                -- fading to transparent as t_in rises into the interior
                local a = cov * (1 - t_in)
                if a > 0 then
                    bb:setPixel(px, py, Blitbuffer.ColorRGB32(
                        outline, outline, outline,
                        math.floor(a * 255 + 0.5)))
                end
            else
                local g = math.floor(outline + t_in * (fill - outline) + 0.5)
                bb:setPixel(px, py, Blitbuffer.ColorRGB32(
                    g, g, g, math.floor(cov * 255 + 0.5)))
            end
        end
    end
    for py = 0, h - 1 do
        if has_interior and py >= iT and py < iB then   -- rim rows: L/R edges only
            for px = 0, iL - 1 do emit(px, py) end
            for px = iR, w - 1 do emit(px, py) end
        else                                            -- full rows (top/bottom)
            for px = 0, w - 1 do emit(px, py) end
        end
    end
    return bb
end

-- A rounded-rectangle alpha stencil where only SELECTED corners are rounded.
-- fill nil → a border-only ring (like make_rounded_stencil); otherwise the
-- interior is filled and the edge carries a `stroke`-wide `outline` band. A
-- square corner runs the edges straight into it (no arc). Used by the mini map
-- and by the zoom control when a mini map docks to it (squared seam corners).
local function make_corner_stencil(w, h, r, corners, stroke, fill, outline, sides)
    local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
    local no_fill = fill == nil
    -- `sides` names the edges that carry the border (default all four). An edge
    -- left out is filled to the very edge, so a widget that MERGES with its
    -- neighbour draws no second black line in the seam.
    -- any falsy value (nil or false) means "all four edges"
    local side_t = (not sides) or sides.t
    local side_b = (not sides) or sides.b
    local side_l = (not sides) or sides.l
    local side_r = (not sides) or sides.r
    -- nearest rounded-corner arc centre for (px,py), or nil when the pixel is
    -- not inside any rounded corner's quadrant (so it belongs to a straight
    -- edge and is treated as fully covered up to the border).
    local function arc_center(px, py)
        local cx, cy, on
        if px < r and py < r then cx, cy, on = r, r, corners.tl
        elseif px >= w - r and py < r then cx, cy, on = w - r, r, corners.tr
        elseif px < r and py >= h - r then cx, cy, on = r, h - r, corners.bl
        elseif px >= w - r and py >= h - r then cx, cy, on = w - r, h - r, corners.br
        end
        if on then return cx, cy end
    end
    for py = 0, h - 1 do
        for px = 0, w - 1 do
            local cov, dist_edge
            local ccx, ccy = arc_center(px, py)
            if ccx then
                local dx, dy = px + 0.5 - ccx, py + 0.5 - ccy
                local d = math.sqrt(dx * dx + dy * dy)
                cov = math.min(math.max(r - d + 0.5, 0), 1)
                dist_edge = r - d           -- distance inward from the outer edge
            else
                cov = 1
                -- straight edge: inward distance = min gap to any BORDERED side
                dist_edge = math.huge
                if side_l then dist_edge = math.min(dist_edge, px + 0.5) end
                if side_r then dist_edge = math.min(dist_edge, w - 0.5 - px) end
                if side_t then dist_edge = math.min(dist_edge, py + 0.5) end
                if side_b then dist_edge = math.min(dist_edge, h - 0.5 - py) end
            end
            if cov > 0 then
                local t_in = math.min(math.max(dist_edge - stroke + 0.5, 0), 1)
                if no_fill then
                    local a = cov * (1 - t_in)
                    if a > 0 then
                        bb:setPixel(px, py, Blitbuffer.ColorRGB32(
                            outline, outline, outline,
                            math.floor(a * 255 + 0.5)))
                    end
                else
                    local g = math.floor(outline + t_in * (fill - outline) + 0.5)
                    bb:setPixel(px, py, Blitbuffer.ColorRGB32(
                        g, g, g, math.floor(cov * 255 + 0.5)))
                end
            end
        end
    end
    return bb
end

-- Press-flash invert, clipped to a stencil's INTERIOR.
--
-- The stencils above encode the shape twice: the alpha channel marks the
-- silhouette, and the gray value separates the `fill` interior (0xFF) from the
-- `outline` border band (0x00, or the disabled gray). Inverting on alpha alone
-- flips the border with the fill, so a pressed button loses its outline — most
-- visible on the Compact card, where that border is the only edge the button
-- has against the image behind it. Test the gray as well and the border keeps
-- its color through the press.
--
-- `y0`/`y1` bound the rows to invert, for a control that flashes one zone (the
-- zoom control) rather than its whole body. Pass nil for the whole height.
local INVERT_FILL_MIN = 0xF0    -- below this the pixel is border, or its AA
local function invert_stencil_fill(bb, stencil, x, y, w, h, y0, y1)
    for yy = y0 or 0, (y1 or h) - 1 do
        for xx = 0, w - 1 do
            local s = stencil:getPixel(xx, yy):getColorRGB32()
            if s.alpha > 127 and s.r >= INVERT_FILL_MIN then
                bb:setPixel(x + xx, y + yy,
                    bb:getPixel(x + xx, y + yy):getColorRGB32():invert())
            end
        end
    end
end

-- Soft drop shadow for the ACTIVE chrome (⋯, nav arrows, zoom control,
-- Back/Reset). Disabled/inactive buttons get none. A rounded-rect silhouette
-- that fades out over `blur` px on ALL sides (so the edges are soft, never a
-- hard cut) and is nudged down `dy` px so the weight sits below the button.
-- Kept SMALL and FAINT on purpose — a big or dark halo reads as grey fringe
-- on the bright day page, which is what we're avoiding, not the soft edge
-- itself. Painted in DAY polarity (black); night mode wants a shadow that
-- still reads as dark, so it stores WHITE, which the framebuffer inversion
-- flips back to dark — exactly what the drawer's own shadow does (see
-- _paintPanel). Cached module-wide (few sizes, tiny buffers).
local _shadow_cache = {}
local function drop_shadow_bb(w, h, r, blur, dy, opacity, night, dither)
    local value = night and 0xFF or 0x00
    local key = table.concat({ w, h, r, blur, dy, opacity, value,
        dither and 1 or 0 }, ":")
    if _shadow_cache[key] then return _shadow_cache[key] end
    local sw, sh = w + 2 * blur, h + 2 * blur + dy
    local bb = Blitbuffer.new(sw, sh, Blitbuffer.TYPE_BBRGB32)
    -- The widget paints an opaque rounded rect exactly over the silhouette, so
    -- the shadow's centre is never seen — only the soft rim is. Skip building
    -- the guaranteed-covered inner rectangle (paint_drop_shadow blits only the
    -- same rim), so a large surface like the ⋯ menu card costs a thin frame,
    -- not a full w*h per-pixel build+blit. inL/inR/inT/inB MUST match the band
    -- geometry in paint_drop_shadow.
    local inL, inR = blur + r, blur + w - r
    local inT, inB = blur + r, blur + h - r
    local function emit(px, py)
        -- distance to the silhouette (rounded rect inset by `blur`)
        local sx = math.min(math.max(px + 0.5, blur + r), blur + w - r)
        local sy = math.min(math.max(py + 0.5, blur + r), blur + h - r)
        local ddx, ddy = px + 0.5 - sx, py + 0.5 - sy
        local dist = math.sqrt(ddx * ddx + ddy * ddy) - r
        local cov = dist <= 0 and 1 or math.max(0, 1 - dist / blur)
        if cov > 0 then
            -- smoothstep the falloff — reads softer than a linear ramp
            cov = cov * cov * (3 - 2 * cov)
            if dither then
                -- Binary dot pattern (same SHADOW_BAYER8 the drawer shadow
                -- uses) instead of a per-pixel alpha: on e-ink a soft alpha
                -- gradient gets crushed into a dark flash on the partial
                -- refresh, but a black-or-transparent DOT pattern (density
                -- encodes darkness) has no gray for the panel to quantize, so
                -- it settles without the "drawn full-black first" flash. Only
                -- worthwhile on a wide rim (the ⋯-menu card) — a few scattered
                -- dots on a tiny button shadow would just look like noise.
                local level = opacity * cov * 255
                local threshold = (SHADOW_BAYER8[(px % 8) + 1][(py % 8) + 1] + 0.5) * 4
                if level > threshold then
                    bb:setPixel(px, py,
                        Blitbuffer.ColorRGB32(value, value, value, 255))
                end
            else
                local a = math.floor(opacity * cov * 255 + 0.5)
                if a > 0 then
                    bb:setPixel(px, py,
                        Blitbuffer.ColorRGB32(value, value, value, a))
                end
            end
        end
    end
    for py = 0, sh - 1 do
        if py >= inT and py < inB then      -- rim rows: only the left/right edges
            for px = 0, inL - 1 do emit(px, py) end
            for px = inR, sw - 1 do emit(px, py) end
        else                                -- rows above/below the centre: full
            for px = 0, sw - 1 do emit(px, py) end
        end
    end
    _shadow_cache[key] = bb
    return bb
end

-- Blit the drop shadow for a rounded widget of (w,h,r) at (x,y): expanded
-- `blur` px on each side (soft edges), offset down `dy`. Lighter on the bright
-- day page than at night (where a stronger shadow still reads fine).
local function paint_drop_shadow(bb, x, y, w, h, r, blur, dy, day_op, night_op, dither)
    -- "Disable shadows" (Advanced) drops the drawer's gradient shadow AND
    -- these small button shadows together, for e-ink ghosting or taste
    if G_reader_settings:isTrue(SHADOW_KEY) then return end
    local night = Screen.night_mode
    local s = drop_shadow_bb(w, h, r, blur, dy,
        night and night_op or day_op, night, dither)
    local sw, sh = s:getWidth(), s:getHeight()
    local ox, oy = x - blur, y - blur + dy
    -- blit only the rim (the opaque widget covers the centre); 4 bands cover
    -- the whole buffer MINUS the inner rectangle that drop_shadow_bb skipped
    local inL, inR = blur + r, blur + w - r
    local inT, inB = blur + r, blur + h - r
    if inR <= inL or inB <= inT then    -- too small to split: one plain blit
        bb:alphablitFrom(s, ox, oy, 0, 0, sw, sh)
        return
    end
    bb:alphablitFrom(s, ox, oy, 0, 0, sw, inT)                       -- top
    bb:alphablitFrom(s, ox, oy + inB, 0, inB, sw, sh - inB)          -- bottom
    bb:alphablitFrom(s, ox, oy + inT, 0, inT, inL, inB - inT)        -- left
    bb:alphablitFrom(s, ox + inR, oy + inT, inR, inT, sw - inR, inB - inT) -- right
end

-- Mini Mode chrome sits directly on the image inside a small card, where the
-- soft drop shadow above reads as grime rather than lift. The design gives each
-- control a crisp white ring instead (Figma: shadow-[0_0_0_2px_white]). Painted
-- as a solid white rounded silhouette one ring wider than the widget, which
-- then paints its own body on top — so only the ring shows.
--
-- `sides` says which edges to grow on (default all). A control that MERGES with
-- its neighbour suppresses the shared edge, so no white band appears in the
-- seam. Logical/day polarity like the controls themselves, so night mode
-- inverts ring and body together. Cached: a handful of sizes, tiny buffers.
local CHROME_OUTLINE = Screen:scaleBySize(2)
local _outline_cache = {}
local function paint_chrome_outline(bb, x, y, w, h, r, corners, sides)
    local ow = CHROME_OUTLINE
    local c = corners or { tl = true, tr = true, bl = true, br = true }
    local s = sides or { t = true, b = true, l = true, r = true }
    local gl, gr = s.l and ow or 0, s.r and ow or 0
    local gt, gb = s.t and ow or 0, s.b and ow or 0
    local ow_w, ow_h = w + gl + gr, h + gt + gb
    if ow_w <= 0 or ow_h <= 0 then return end
    local key = table.concat({ ow_w, ow_h, r + ow,
        c.tl and 1 or 0, c.tr and 1 or 0, c.bl and 1 or 0, c.br and 1 or 0 }, ":")
    local sbb = _outline_cache[key]
    if not sbb then
        -- fill == outline == white: a solid silhouette, not a ring
        sbb = make_corner_stencil(ow_w, ow_h, r + ow, c, 1, 0xFF, 0xFF)
        _outline_cache[key] = sbb
    end
    bb:alphablitFrom(sbb, x - gl, y - gt, 0, 0, ow_w, ow_h)
end

-- The pill behind the dots / "n / N" counter. Default is
-- the design's black fill + 2px white stroke (keeps the dots legible over
-- dark images). `inverted` flips it to a white fill + black stroke: used
-- for the "n / N" text fallback, which as a solid black block with white
-- text drew far more attention than the light dots pill it replaces.
local GlimpsePill = WidgetContainer:extend{
    inner = nil, -- content, centered
    padding_h = Screen:scaleBySize(9),
    height = Screen:scaleBySize(21),
    radius = Screen:scaleBySize(8), -- Figma "less rounding" (was a full stadium)
    stroke = Screen:scaleBySize(2),
    inverted = nil,
    -- Mini Mode docks the pill on the card's bottom border, so the two corners
    -- that meet it are square (see _buildPill).
    square_bottom = false,
    -- Nudge the content off centre. The docked pill's bottom rows are covered by
    -- the card's border, so the dots read as sitting high; a small downward
    -- offset puts them back on the pill's optical centre.
    inner_dy = 0,
    -- Take `height` as final instead of growing to the content. A text line box
    -- is taller than its ink, so the "n / N" counter would otherwise stand 5px
    -- prouder than the dots pill it stands in for; on the card, where both dock
    -- on the bottom border, that reads as two different components.
    fixed_height = false,
}

function GlimpsePill:init()
    self[1] = self.inner
end

function GlimpsePill:getSize()
    local inner = self.inner:getSize()
    return Geom:new{
        w = inner.w + 2 * self.padding_h,
        h = self.fixed_height and self.height
            or math.max(self.height, inner.h),
    }
end

function GlimpsePill:paintTo(bb, x, y)
    local size = self:getSize()
    local w, h = size.w, size.h
    self.dimen = Geom:new{ x = x, y = y, w = w, h = h }
    if not self._bg_bb or self._bg_w ~= w or self._bg_h ~= h then
        if self._bg_bb then self._bg_bb:free() end
        local fill = self.inverted and 0xFF or 0x00
        local outline = self.inverted and 0x00 or 0xFF
        if self.square_bottom then
            self._bg_bb = make_corner_stencil(w, h, self.radius,
                { tl = true, tr = true, bl = false, br = false },
                self.stroke, fill, outline)
        else
            self._bg_bb = make_rounded_stencil(w, h, self.radius, self.stroke,
                fill, outline)
        end
        self._bg_w, self._bg_h = w, h
    end
    bb:alphablitFrom(self._bg_bb, x, y, 0, 0, w, h)
    local inner_size = self.inner:getSize()
    self.inner:paintTo(bb,
        x + math.floor((w - inner_size.w) / 2),
        y + math.floor((h - inner_size.h) / 2) + self.inner_dy)
end

function GlimpsePill:free(...)
    if self._bg_bb then
        self._bg_bb:free()
        self._bg_bb = nil
    end
    WidgetContainer.free(self, ...)
end

-- A small numbered badge for a gallery thumbnail's corner: white rounded
-- square, thin black border, bold black number — so the reading order is
-- explicit and a specific image is findable, without disturbing the
-- masonry layout. Day polarity (night's fb inversion → dark badge, light
-- number), same as the rest of the chrome. Widens for 2+ digit numbers.
local GlimpseBadge = Widget:extend{
    num = 1,
    glyph = nil, -- when set, drawn instead of the number (e.g. "+" on Ignored)
    icon = nil,  -- SVG path; when set, drawn (square badge) instead of text
    height = Screen:scaleBySize(17),
    radius = Screen:scaleBySize(4),
    stroke = Screen:scaleBySize(1),
    pad_h = Screen:scaleBySize(4),
}

function GlimpseBadge:init()
    if self.icon then
        local sz = Screen:scaleBySize(11)
        local ok, ibb = pcall(RenderImage.renderSVGImageFile, RenderImage,
            self.icon, sz, sz)
        if ok and ibb then self._icon_bb = ibb end
        self._w = self.height -- square
    else
        self._txt = TextWidget:new{
            text = self.glyph or tostring(self.num),
            face = Font:getFace("cfont", 11),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
        }
        self._w = math.max(self.height, self._txt:getSize().w + 2 * self.pad_h)
    end
end

function GlimpseBadge:getSize()
    return Geom:new{ w = self._w, h = self.height }
end

function GlimpseBadge:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self._w, h = self.height }
    if not self._bg_bb then
        self._bg_bb = make_rounded_stencil(self._w, self.height,
            self.radius, self.stroke, 0xFF, 0x00)
    end
    bb:alphablitFrom(self._bg_bb, x, y, 0, 0, self._w, self.height)
    if self._icon_bb then
        local iw, ih = self._icon_bb:getWidth(), self._icon_bb:getHeight()
        bb:alphablitFrom(self._icon_bb,
            x + math.floor((self._w - iw) / 2),
            y + math.floor((self.height - ih) / 2),
            0, 0, iw, ih)
    elseif self._txt then
        local ts = self._txt:getSize()
        self._txt:paintTo(bb, x + math.floor((self._w - ts.w) / 2),
            y + math.floor((self.height - ts.h) / 2))
    end
end

function GlimpseBadge:free()
    if self._bg_bb then self._bg_bb:free(); self._bg_bb = nil end
    if self._icon_bb then self._icon_bb:free(); self._icon_bb = nil end
    if self._txt then self._txt:free() end
end

-- A veil the gallery drops over every thumbnail EXCEPT the long-pressed one,
-- to spotlight the cell whose action tooltip is open. Blends white over each
-- other cell at `dim` opacity (day polarity — night's framebuffer inversion
-- turns it into a matching dark veil), so the dimmed thumbs read at ~1-dim.
-- Added LAST to the grid so it paints over the thumbnails and their badges.
local GlimpseDimVeil = Widget:extend{
    cells = nil,   -- { {x,y,w,h,idx}, ... } in the grid's paint space
    except = nil,  -- idx kept at full opacity
    dim = 0.6,     -- white overlay opacity (thumb shows through at ~40%)
}

function GlimpseDimVeil:getSize()
    return Geom:new{ w = 0, h = 0 }
end

function GlimpseDimVeil:paintTo(bb, x, y)
    for _, c in ipairs(self.cells or {}) do
        if c.idx ~= self.except then
            bb:lightenRect(x + c.x, y + c.y, c.w, c.h, self.dim)
        end
    end
end

-- The ⋯ button: solid white rounded square with an anti-aliased 2px black
-- border, so it stays visible over any image. `disabled` grays the border
-- and icon (used by prev/next at the ends of the image list); `inverted`
-- is the pressed state.
local GlimpseMoreButton = Widget:extend{
    size = Screen:scaleBySize(42),       -- 2px larger than the old 40 (icon/border unchanged)
    radius = Screen:scaleBySize(8),
    stroke = Screen:scaleBySize(2),
    icon = nil,                          -- SVG path; nil draws the ⋯ glyph
    icon_size = Screen:scaleBySize(18),
    disabled = nil,
    disabled_gray = 0xB4,                -- border/icon gray when disabled
    -- Mini Mode: a white ring instead of the drop shadow, and a squared TOP
    -- edge when the zoom control sits directly above (the two read as one
    -- vertical stack, sharing a single border line — see update()).
    outline = false,
    outline_sides = nil,                 -- which edges get the ring (default all)
    square_top = false,
    corners = nil,                       -- explicit {tl,tr,bl,br}; wins over
                                         -- square_top (Mini Mode packs the
                                         -- button into the card's corner)
}

function GlimpseMoreButton:getSize()
    return Geom:new{ w = self.size, h = self.size }
end

function GlimpseMoreButton:_corners()
    if self.corners then return self.corners end
    if not self.square_top then
        return { tl = true, tr = true, bl = true, br = true }
    end
    return { tl = false, tr = false, bl = true, br = true }
end

function GlimpseMoreButton:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.size, h = self.size }
    local cc = self:_corners()
    -- active buttons cast a soft downward drop shadow; a disabled dead-end
    -- prev/next stays flat, reinforcing that it's inert
    if self.outline then
        -- outline_sides (set by update()) drops the ring on edges that sit
        -- flush against the card, and on the edge shared with the zoom control
        paint_chrome_outline(bb, x, y, self.size, self.size, self.radius,
            cc, self.outline_sides)
    elseif not self.disabled then
        paint_drop_shadow(bb, x, y, self.size, self.size, self.radius,
            Screen:scaleBySize(2), Screen:scaleBySize(2), 0.3, 0.5)
    end
    -- the stencil bakes in the corner set and the disabled gray, so rebuild it
    -- whenever either changes (entering or leaving Mini Mode does both)
    local bgkey = table.concat({
        cc.tl and 1 or 0, cc.tr and 1 or 0, cc.bl and 1 or 0, cc.br and 1 or 0,
        tostring(self.disabled) }, ":")
    if self._bg_bb and self._bg_key ~= bgkey then
        self._bg_bb:free()
        self._bg_bb = nil
    end
    if not self._bg_bb then
        -- disabled (dead-end prev/next): keep the white fill for consistency
        -- with the enabled buttons — just dim the outline ring and the icon
        -- (lifted to the same gray below) so it still reads as inactive.
        self._bg_key = bgkey
        self._bg_bb = make_corner_stencil(self.size, self.size,
            self.radius, cc, self.stroke, 0xFF,
            self.disabled and self.disabled_gray or 0x00)
    end
    bb:alphablitFrom(self._bg_bb, x, y, 0, 0, self.size, self.size)
    -- icon: an SVG (chevrons for prev/next) or the default ⋯ glyph
    if self.icon and not self._icon_bb then
        local ok, ibb = pcall(RenderImage.renderSVGImageFile, RenderImage,
            self.icon, self.icon_size, self.icon_size)
        if ok and ibb then
            if self.disabled then
                -- lift the black strokes to gray, keeping the AA alpha
                local g = self.disabled_gray
                for yy = 0, ibb:getHeight() - 1 do
                    for xx = 0, ibb:getWidth() - 1 do
                        local c = ibb:getPixel(xx, yy):getColorRGB32()
                        if c.alpha > 0 then
                            ibb:setPixel(xx, yy,
                                Blitbuffer.ColorRGB32(g, g, g, c.alpha))
                        end
                    end
                end
            end
            self._icon_bb = ibb
        end
    end
    if self._icon_bb then
        bb:alphablitFrom(self._icon_bb,
            x + math.floor((self.size - self.icon_size) / 2),
            y + math.floor((self.size - self.icon_size) / 2),
            0, 0, self._icon_bb:getWidth(), self._icon_bb:getHeight())
    else
        if not self._icon then
            self._icon = GlimpseEllipsis:new{}
        end
        local isz = self._icon:getSize()
        self._icon:paintTo(bb,
            x + math.floor((self.size - isz.w) / 2),
            y + math.floor((self.size - isz.h) / 2))
    end
    if self.inverted then
        -- pressed state: invert the button's INTERIOR only, inside its rounded
        -- silhouette. A square invertRect would flip the image corners outside
        -- the radius, and inverting the border with it would drop the button's
        -- outline for as long as the press lasts.
        invert_stencil_fill(bb, self._bg_bb, x, y, self.size, self.size)
    end
end

function GlimpseMoreButton:free()
    if self._bg_bb then
        self._bg_bb:free()
        self._bg_bb = nil
    end
    if self._icon_bb then
        self._icon_bb:free()
        self._icon_bb = nil
    end
end

-- Vertical zoom control (Figma "Zoom Control", node 125:357): a white rounded
-- pill the width of the chrome buttons, three equal zones split by two light
-- hairlines — plus (top), fit-to-screen (middle), minus (bottom). Same
-- white-fill/black-2px-border/day-polarity styling as the buttons, so it
-- night-inverts identically. `fit_disabled` dims the middle icon to ~20%
-- (the "image is already fitted" variant), leaving − and + active. Painting
-- only; the parent hit-tests the three zones (see onTap) and positions it.
local GlimpseZoomControl = Widget:extend{
    width = GlimpseMoreButton.size,       -- align with the Next/⋯ column
    -- three SQUARE zones stacked: each zone is as tall as the pill is wide,
    -- matching the button proportions beside it
    height = GlimpseMoreButton.size * 3,
    radius = Screen:scaleBySize(7),
    stroke = Screen:scaleBySize(2),
    inset = Screen:scaleBySize(2),        -- divider clearance from the border
    divider_gray = 0xDB,                  -- #DBDBDB, the Figma hairline
    -- painted in day polarity, so night mode inverts 0xDB → a near-black line
    -- on the black pill, which reads as too faint; a lower value inverts to a
    -- lighter (higher-contrast) line at night
    divider_gray_night = 0xC4,            -- inverts to ~0x3B on black
    disabled_gray = 0xCC,                 -- dimmed icon at a zoom limit (~0.2)
    fit_disabled = false,                 -- middle icon: image already fitted
    minus_disabled = false,               -- at fit / minimum zoom
    plus_disabled = false,                -- at maximum zoom
    inverted_zone = nil,                  -- zone flashed while pressed (0-based,
                                          -- top to bottom: +, [fit], −)
    -- Mini Mode drops the middle "fit" zone: the card hides the reset affordance
    -- entirely, so the control is just + and −, two zones tall (see update()).
    no_fit = false,
    -- Mini Mode: white ring instead of the drop shadow, and a squared BOTTOM
    -- edge so the control merges into the ⋯ button directly below it.
    outline = false,
    outline_sides = nil,                  -- which edges get the ring (default all)
    square_bottom = false,
    square_right = false,                 -- Mini Mode: the stack runs flush into
                                          -- the card's right border
    merge_bottom = false,                 -- Mini Mode: the ⋯ button sits directly
                                          -- below, so drop the bottom border and
                                          -- draw the same faint hairline the zone
                                          -- boundaries use
    square_side = nil,                    -- "left"/"right": squared corners where
                                          -- a mini map docks (so the pair merges)
    group_shadow = nil,                   -- {x_off,w,h}: when a map is docked, one
                                          -- shadow for the whole group instead
}

function GlimpseZoomControl:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function GlimpseZoomControl:_ensureIcons()
    if self._icons_done then return end
    self._icons_done = true
    local function render(name, sz)
        local ok, ibb = pcall(RenderImage.renderSVGImageFile, RenderImage,
            _PLUGIN_DIR .. "/assets/" .. name, sz, sz)
        if ok and ibb then return ibb end
    end
    -- dimmed copy for a disabled state: lift the black strokes to a light
    -- gray (keeps the anti-aliased alpha), matching the 20%-opacity look
    local function dim(ibb)
        if not ibb then return end
        local g = self.disabled_gray
        for yy = 0, ibb:getHeight() - 1 do
            for xx = 0, ibb:getWidth() - 1 do
                local c = ibb:getPixel(xx, yy):getColorRGB32()
                if c.alpha > 0 then
                    ibb:setPixel(xx, yy, Blitbuffer.ColorRGB32(g, g, g, c.alpha))
                end
            end
        end
        return ibb
    end
    local s16, s18 = Screen:scaleBySize(16), Screen:scaleBySize(18)
    self._minus_bb = render("zoom-minus.svg", s16)
    self._plus_bb  = render("zoom-plus.svg", s16)
    self._fit_bb   = render("zoom-fit.svg", s18)
    self._minus_dim_bb = dim(render("zoom-minus.svg", s16))
    self._plus_dim_bb  = dim(render("zoom-plus.svg", s16))
    self._fit_dim_bb   = dim(render("zoom-fit.svg", s18))
end

function GlimpseZoomControl:paintTo(bb, x, y)
    local w, h = self.width, self.height
    self.dimen = Geom:new{ x = x, y = y, w = w, h = h }
    -- Rebuild the background when the docked side changes: a docked mini map
    -- squares the two corners on the seam so the pair reads as one merged group.
    local bgkey = tostring(self.square_side) .. tostring(self.square_bottom)
        .. tostring(self.square_right) .. tostring(self.merge_bottom)
    if self._bg_side ~= bgkey then
        if self._bg_bb then self._bg_bb:free() end
        self._bg_bb = nil
        self._bg_side = bgkey
    end
    local c = { tl = true, tr = true, bl = true, br = true }
    if self.square_side == "left" then c.tl, c.bl = false, false
    elseif self.square_side == "right" then c.tr, c.br = false, false end
    if self.square_bottom then c.bl, c.br = false, false end
    if self.square_right then c.tr, c.br = false, false end
    if not self._bg_bb then
        -- merged with the ⋯ below: no bottom border, so the seam carries the
        -- faint hairline drawn below instead of two stacked black lines
        self._bg_bb = make_corner_stencil(w, h, self.radius, c, self.stroke,
            0xFF, 0x00,
            self.merge_bottom
                and { t = true, b = false, l = true, r = true } or nil)
    end
    -- active control: same soft drop shadow as the buttons. When a mini map is
    -- docked, paint ONE shadow for the merged group's outer box instead of two.
    local s2 = Screen:scaleBySize(2)
    if self.outline then
        -- Mini Mode: white ring, minus the edges named by outline_sides (flush
        -- against the card, or shared with the ⋯ button below)
        paint_chrome_outline(bb, x, y, w, h, self.radius, c, self.outline_sides)
    elseif self.group_shadow then
        local g = self.group_shadow
        paint_drop_shadow(bb, x + g.x_off, y, g.w, g.h, self.radius, s2, s2, 0.3, 0.5)
    else
        paint_drop_shadow(bb, x, y, w, h, self.radius, s2, s2, 0.3, 0.5)
    end
    bb:alphablitFrom(self._bg_bb, x, y, 0, 0, w, h)
    -- hairline dividers at each zone boundary (two zones in Mini Mode, else three)
    local nz = self.no_fit and 2 or 3
    local zone = h / nz
    local dth = math.max(1, Screen:scaleBySize(1))
    local dx = x + self.inset
    local dw = w - 2 * self.inset
    local dg = Screen.night_mode and self.divider_gray_night
        or self.divider_gray
    local dcol = Blitbuffer.ColorRGB32(dg, dg, dg, 0xFF)
    for i = 1, nz - 1 do
        bb:paintRect(dx, y + math.floor(i * zone - dth / 2), dw, dth, dcol)
    end
    if self.merge_bottom then
        -- the seam with the ⋯ button reads as one more zone boundary
        bb:paintRect(dx, y + h - dth, dw, dth, dcol)
    end
    -- icons, centered in each zone
    self:_ensureIcons()
    local function icon(ibb, cy)
        if not ibb then return end
        bb:alphablitFrom(ibb,
            x + math.floor((w - ibb:getWidth()) / 2),
            y + math.floor(cy - ibb:getHeight() / 2),
            0, 0, ibb:getWidth(), ibb:getHeight())
    end
    icon(self.plus_disabled and self._plus_dim_bb or self._plus_bb,
        zone / 2)
    if not self.no_fit then
        icon(self.fit_disabled and self._fit_dim_bb or self._fit_bb, h / 2)
    end
    icon(self.minus_disabled and self._minus_dim_bb or self._minus_bb,
        h - zone / 2)
    -- pressed feedback: invert just the tapped zone, clipped to the pill's
    -- rounded silhouette via the bg stencil's alpha (like GlimpseMoreButton)
    if self.inverted_zone then
        local z0 = math.floor(self.inverted_zone * zone)
        local z1 = math.floor((self.inverted_zone + 1) * zone)
        invert_stencil_fill(bb, self._bg_bb, x, y, w, h, z0, z1)
    end
end

function GlimpseZoomControl:free()
    for _, k in ipairs({ "_bg_bb", "_minus_bb", "_plus_bb", "_fit_bb",
            "_minus_dim_bb", "_plus_dim_bb", "_fit_dim_bb" }) do
        if self[k] then self[k]:free(); self[k] = nil end
    end
    self._icons_done = nil
end

-- ── Mini Mode drag grip ─────────────────────────────────────────────────────
-- The dot-grid handle in the floating card's top-right corner (Figma 270:278).
-- Hold it and drag to move the whole card; see onHold/onHoldRelease. It paints
-- directly onto the image with no button background behind it, so the asset
-- carries a white outline to stay legible over any picture.
local GlimpseDragGrip = Widget:extend{
    size = Screen:scaleBySize(24),
    -- the asset's own proportions (assets/drag.svg is 19x13)
    art_w = 19,
    art_h = 13,
}

function GlimpseDragGrip:getSize()
    return Geom:new{ w = self.size, h = self.size }
end

function GlimpseDragGrip:paintTo(bb, x, y)
    local s = self.size
    self.dimen = Geom:new{ x = x, y = y, w = s, h = s }
    if not self._icon_bb then
        local iw = math.floor(s * self.art_w / 24 + 0.5)
        local ih = math.floor(iw * self.art_h / self.art_w + 0.5)
        local ok, ibb = pcall(RenderImage.renderSVGImageFile, RenderImage,
            _PLUGIN_DIR .. "/assets/drag.svg", iw, ih)
        if ok and ibb then self._icon_bb = ibb end
    end
    local ibb = self._icon_bb
    if not ibb then return end
    bb:alphablitFrom(ibb,
        x + math.floor((s - ibb:getWidth()) / 2),
        y + math.floor((s - ibb:getHeight()) / 2),
        0, 0, ibb:getWidth(), ibb:getHeight())
end

function GlimpseDragGrip:free()
    if self._icon_bb then self._icon_bb:free(); self._icon_bb = nil end
end

-- ── mini map ────────────────────────────────────────────────────────────────
-- A small overview of the current image, shown only while zoomed in. The whole
-- image is fitted (letterboxed) inside a box whose aspect matches the drawer's
-- image area (portrait in a side panel, landscape in a top/bottom band). The
-- rest of the image is dimmed; a "current position" rectangle marks the visible
-- viewport and shrinks as you zoom. Tapping the map recenters there (an
-- alternative to panning). When the zoom control is on, the map docks to it
-- (their touching corners are square); on its own, all corners are rounded.

-- Rotate a BBRGB32 by a multiple of 90° (clockwise on screen), returning a new
-- buffer the caller owns. deg 0 returns a copy. Small (thumbnail-sized) inputs.
local function rotate_bb_quadrant(src, deg)
    deg = deg % 360
    if deg == 0 then return src:copy() end
    local w, h = src:getWidth(), src:getHeight()
    local dst
    if deg == 180 then
        dst = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
        for y = 0, h - 1 do
            for x = 0, w - 1 do
                dst:setPixel(w - 1 - x, h - 1 - y, src:getPixel(x, y))
            end
        end
    else -- 90 or 270
        dst = Blitbuffer.new(h, w, Blitbuffer.TYPE_BBRGB32)
        for y = 0, h - 1 do
            for x = 0, w - 1 do
                if deg == 90 then
                    dst:setPixel(h - 1 - y, x, src:getPixel(x, y))
                else -- 270
                    dst:setPixel(y, w - 1 - x, src:getPixel(x, y))
                end
            end
        end
    end
    return dst
end

local GlimpseMiniMap = Widget:extend{
    radius = Screen:scaleBySize(8),       -- match the buttons' corner radius
    border = Screen:scaleBySize(2),
    rect_border = Screen:scaleBySize(2),
    rect_radius = Screen:scaleBySize(3),  -- slight rounding on the position rect
    fade = 0.68,                          -- how far the non-visible area dims
    max_aspect = 1.0,                     -- cap width at 1× height (square); a
                                          -- wider (landscape) image letterboxes
                                          -- inside with white above and below, so
                                          -- the box stays zoom-control height
    -- set by the viewer each build:
    box_w = nil, box_h = nil,
    corners = nil,                        -- {tl,tr,bl,br} booleans (rounded?)
    thumb = nil,                          -- image thumbnail (display-oriented)
    off_x = nil, off_y = nil,             -- letterbox origin of thumb in the box
    disp_w = nil, disp_h = nil,           -- drawn thumbnail size
    viewer = nil,                         -- for the live viewport rectangle
    outline = false,                      -- Mini Mode: white ring, no shadow
    outline_sides = nil,                  -- which edges get the ring (default all)
    no_shadow = false,                    -- docked: the zoom control paints one
                                          -- shadow for the merged group instead
}

function GlimpseMiniMap:getSize()
    return Geom:new{ w = self.box_w, h = self.box_h }
end

-- The current-position rectangle in box-local coordinates (over the thumbnail),
-- recomputed live so it tracks panning without a full rebuild. nil if unknown.
function GlimpseMiniMap:_viewportRect()
    local v = self.viewer
    local wg = v and v._image_wg
    if not (wg and wg._bb_w and wg._bb_h and wg.width and wg.height) then return end
    local fx = math.min(1, wg.width / wg._bb_w)
    local fy = math.min(1, wg.height / wg._bb_h)
    local cx = wg.center_x_ratio or v._center_x_ratio or 0.5
    local cy = wg.center_y_ratio or v._center_y_ratio or 0.5
    local rw = fx * self.disp_w
    local rh = fy * self.disp_h
    local rx = self.off_x + cx * self.disp_w - rw / 2
    local ry = self.off_y + cy * self.disp_h - rh / 2
    rx = math.min(math.max(rx, self.off_x), self.off_x + self.disp_w - rw)
    ry = math.min(math.max(ry, self.off_y), self.off_y + self.disp_h - rh)
    return math.floor(rx + 0.5), math.floor(ry + 0.5),
        math.floor(rw + 0.5), math.floor(rh + 0.5)
end

function GlimpseMiniMap:paintTo(bb, x, y)
    local w, h = self.box_w, self.box_h
    self.dimen = Geom:new{ x = x, y = y, w = w, h = h }
    -- Painted in day polarity like the zoom control: KOReader's night mode does
    -- its own compositing, and the thumbnail is already night-baked, so the
    -- widget does not flip its own colours.
    local paper = 0xFF
    local ink = 0x00
    -- cached stencils (base paper fill + border ring), keyed by shape
    local skey = w .. "x" .. h .. ":" ..
        (self.corners.tl and "1" or "0") .. (self.corners.tr and "1" or "0") ..
        (self.corners.bl and "1" or "0") .. (self.corners.br and "1" or "0")
    if self._skey ~= skey then
        if self._base then self._base:free() end
        if self._ring then self._ring:free() end
        if self._ibright then self._ibright:free() end
        if self._idim then self._idim:free() end
        self._base = make_corner_stencil(w, h, self.radius, self.corners,
            self.border, paper, paper)
        self._ring = make_corner_stencil(w, h, self.radius, self.corners,
            self.border, nil, ink)
        -- Two cached interiors, built once per thumbnail/shape: a BRIGHT one
        -- (paper base + thumbnail) and a fully DIMMED one (bright washed toward
        -- paper by `fade`). Each paint copies the dim interior and blits the
        -- bright viewport-rect region back, so the two per-pixel Lua loops run
        -- only here (on a zoom step that rebuilds the map), NOT on every pan
        -- repaint. Both keep the base's rounded-corner alpha.
        local bright = self._base:copy()
        if self.thumb then
            bright:blitFrom(self.thumb, self.off_x, self.off_y,
                0, 0, self.disp_w, self.disp_h)
        end
        local dim = bright:copy()
        local fade = self.fade
        for py = 0, h - 1 do
            for px = 0, w - 1 do
                local ba = self._base:getPixel(px, py):getColorRGB32().alpha
                if ba < 0xFF then
                    -- rounded corner: restore the base's (partial) alpha on both
                    local cb = bright:getPixel(px, py):getColorRGB32()
                    bright:setPixel(px, py,
                        Blitbuffer.ColorRGB32(cb.r, cb.g, cb.b, ba))
                    local cd = dim:getPixel(px, py):getColorRGB32()
                    dim:setPixel(px, py,
                        Blitbuffer.ColorRGB32(cd.r, cd.g, cd.b, ba))
                elseif fade > 0 then
                    -- opaque interior: wash toward paper by `fade`
                    local c = dim:getPixel(px, py):getColorRGB32()
                    dim:setPixel(px, py, Blitbuffer.ColorRGB32(
                        math.floor(c.r * (1 - fade) + paper * fade + 0.5),
                        math.floor(c.g * (1 - fade) + paper * fade + 0.5),
                        math.floor(c.b * (1 - fade) + paper * fade + 0.5),
                        c.alpha))
                end
            end
        end
        self._ibright = bright
        self._idim = dim
        self._skey = skey
    end
    -- soft drop shadow, same as the zoom control / buttons — but when docked the
    -- zoom control paints one shadow for the whole merged group, so skip ours
    if self.outline then
        -- Mini Mode: a white ring, matching the rest of the card's chrome. The
        -- map sits in the card's corner, so outline_sides drops the two edges
        -- that would otherwise paint over the card's own border.
        paint_chrome_outline(bb, x, y, w, h, self.radius, self.corners,
            self.outline_sides)
    elseif not self.no_shadow then
        paint_drop_shadow(bb, x, y, w, h, self.radius,
            Screen:scaleBySize(2), Screen:scaleBySize(2), 0.3, 0.5)
    end
    -- Per paint: copy the cached dimmed interior, then blit the bright thumbnail
    -- back inside the current viewport rectangle. The dim wash and corner-alpha
    -- fix-up are already baked into the cached buffers (built above), so this
    -- path is all C-side copies/blits — no per-pixel Lua loop.
    local temp = self._idim:copy()
    local rx, ry, rw, rh = self:_viewportRect()
    if rx then
        -- clip the rect to the interior so the blit stays in bounds
        local cx, cy = math.max(0, rx), math.max(0, ry)
        local cw = math.min(rx + rw, w) - cx
        local ch = math.min(ry + rh, h) - cy
        local t = self.rect_border
        -- Slightly rounded corners. The rect only changes size on a ZOOM step
        -- (pans move it), so the ring and the corner mask are cached by size and
        -- the per-pixel Lua work below touches four r x r corners, not the rect.
        local r = math.min(self.rect_radius,
            math.floor(rw / 2), math.floor(rh / 2))
        if cw == rw and ch == rh and r >= 1 then
            local vkey = rw .. "x" .. rh .. ":" .. r
            if self._vkey ~= vkey then
                if self._vp_ring then self._vp_ring:free() end
                if self._vp_mask then self._vp_mask:free() end
                if self._vp_piece then self._vp_piece:free() end
                self._vp_ring = make_rounded_stencil(rw, rh, r, t, nil, ink)
                self._vp_mask = make_rounded_stencil(rw, rh, r, 0, 0xFF, 0xFF)
                self._vp_piece = Blitbuffer.new(rw, rh, Blitbuffer.TYPE_BBRGB32)
                self._vkey = vkey
            end
            local piece = self._vp_piece
            piece:blitFrom(self._ibright, 0, 0, rx, ry, rw, rh)
            -- carry the mask's corner alpha over, so the bright region does not
            -- poke out square behind the rounded ring
            for _, corner in ipairs({ { 0, 0 }, { rw - r, 0 },
                                      { 0, rh - r }, { rw - r, rh - r } }) do
                for py = corner[2], corner[2] + r - 1 do
                    for px = corner[1], corner[1] + r - 1 do
                        local a = self._vp_mask:getPixel(px, py)
                            :getColorRGB32().alpha
                        if a < 0xFF then
                            local c = piece:getPixel(px, py):getColorRGB32()
                            piece:setPixel(px, py,
                                Blitbuffer.ColorRGB32(c.r, c.g, c.b, a))
                        end
                    end
                end
            end
            temp:alphablitFrom(piece, rx, ry, 0, 0, rw, rh)
            temp:alphablitFrom(self._vp_ring, rx, ry, 0, 0, rw, rh)
        else
            -- degenerate rect (too small to round, or clipped): square corners
            if cw > 0 and ch > 0 then
                temp:blitFrom(self._ibright, cx, cy, cx, cy, cw, ch)
            end
            local rcol = Blitbuffer.ColorRGB32(ink, ink, ink, 0xFF)
            temp:paintRect(rx, ry, rw, t, rcol)
            temp:paintRect(rx, ry + rh - t, rw, t, rcol)
            temp:paintRect(rx, ry, t, rh, rcol)
            temp:paintRect(rx + rw - t, ry, t, rh, rcol)
        end
    end
    bb:alphablitFrom(temp, x, y, 0, 0, w, h)
    temp:free()
    bb:alphablitFrom(self._ring, x, y, 0, 0, w, h)
end

function GlimpseMiniMap:free()
    for _, k in ipairs({ "_base", "_ring", "_ibright", "_idim", "thumb",
                         "_vp_ring", "_vp_mask", "_vp_piece" }) do
        if self[k] and self[k].free then self[k]:free() end
        self[k] = nil
    end
    self._skey = nil
    self._vkey = nil
end

-- Caption overlay: the image's caption shown as a floating pill in the same
-- style as the bookmark identity pill — white fill, 2px #cbcbcb border, all
-- four corners rounded — but with the caption's small wrapping text. Painted
-- in DAY polarity, so night mode's framebuffer inversion flips it to a dark
-- pill with light text automatically, with no per-mode branching. Wraps to
-- max_width and grows downward.
local GlimpseCaption = Widget:extend{
    text = "",
    max_width = 0,
    radius = Screen:scaleBySize(8),
    stroke = Screen:scaleBySize(2),
    pad_h = Screen:scaleBySize(8),     -- horizontal text inset inside the pill
    pad_v = Screen:scaleBySize(4),     -- vertical text inset inside the pill
    border_gray = 0xCB,                -- #cbcbcb (matches the bookmark pill)
}

function GlimpseCaption:init()
    local face = Font:getFace("cfont", 12)
    -- Measure the caption's natural single-line width so a short caption keeps
    -- a snug pill, and only wrap (grow downward) when it would exceed the
    -- text budget (max_width minus the border padding on both sides).
    local text_cap = self.max_width - 2 * self.pad_h
    if text_cap < 1 then text_cap = 1 end
    local probe = TextWidget:new{ text = self.text, face = face, bold = true }
    local natural = probe:getSize().w
    probe:free()
    local box_w = math.min(natural + Screen:scaleBySize(1), text_cap)
    if box_w < 1 then box_w = 1 end
    self._text = TextBoxWidget:new{
        text = self.text,
        face = face,
        bold = true,
        fgcolor = Blitbuffer.COLOR_BLACK,
        width = box_w,
        alignment = "left",
        -- height omitted -> auto, grows with the number of wrapped lines
    }
end

function GlimpseCaption:getSize()
    local s = self._text:getSize()
    return Geom:new{
        w = s.w + 2 * self.pad_h,
        h = s.h + 2 * self.pad_v,
    }
end

-- White rounded pill with a 2px #cbcbcb border and the caption text baked in.
-- The bordered rounded stencil is built first, then the wrapped text is
-- composited inside the padding (well clear of the corner radius). Inverts to
-- a dark pill with light text at night via the framebuffer flip.
function GlimpseCaption:_buildBg(w, h)
    self._bg_bb = make_rounded_stencil(w, h, self.radius, self.stroke,
        0xFF, self.border_gray)
    self._text:paintTo(self._bg_bb, self.pad_h, self.pad_v)
end

function GlimpseCaption:paintTo(bb, x, y)
    self.dimen = self:getSize()
    self.dimen.x, self.dimen.y = x, y
    local w, h = self.dimen.w, self.dimen.h
    if not self._bg_bb then self:_buildBg(w, h) end
    bb:alphablitFrom(self._bg_bb, x, y, 0, 0, w, h)
end

function GlimpseCaption:free()
    if self._text then self._text:free() end
    if self._bg_bb then self._bg_bb:free(); self._bg_bb = nil end
end

-- Bookmark identity pill: shown in the viewer's top-left while a bookmarked
-- page is displayed full-size (Figma node 156:5). White rounded rectangle,
-- 2px #cbcbcb border, a bookmark glyph + "Page N (Chapter)" label. Painted in
-- day polarity like the caption tab, so night mode's framebuffer inversion
-- flips it to a dark pill with a light glyph and text automatically.
local GlimpseBookmarkPill = Widget:extend{
    text = "",
    icon = nil,                          -- bookmark SVG path
    max_width = 0,
    radius = Screen:scaleBySize(8),
    stroke = Screen:scaleBySize(2),
    pad_h = Screen:scaleBySize(8),
    pad_v = Screen:scaleBySize(4),
    gap = Screen:scaleBySize(4),         -- glyph→text spacing
    icon_size = Screen:scaleBySize(16),
    border_gray = 0xCB,                  -- #cbcbcb (Figma)
}

function GlimpseBookmarkPill:init()
    if self.icon then
        local ok, ibb = pcall(RenderImage.renderSVGImageFile, RenderImage,
            self.icon, self.icon_size, self.icon_size)
        if ok and ibb then self._icon_bb = ibb end
    end
    local iw = self._icon_bb and self._icon_bb:getWidth() or 0
    local gap = iw > 0 and self.gap or 0
    -- cap the text to what's left after border padding, glyph and gap, so a
    -- long chapter title truncates with an ellipsis instead of overflowing
    local text_cap = self.max_width - 2 * self.pad_h - iw - gap
    if text_cap < 1 then text_cap = nil end
    self._txt = TextWidget:new{
        text = self.text,
        face = Font:getFace("cfont", 12),
        bold = true,
        fgcolor = Blitbuffer.COLOR_BLACK,
        max_width = text_cap,
    }
    local ts = self._txt:getSize()
    self._w = 2 * self.pad_h + iw + gap + ts.w
    self._h = 2 * self.pad_v + math.max(self.icon_size, ts.h)
end

function GlimpseBookmarkPill:getSize()
    return Geom:new{ w = self._w, h = self._h }
end

function GlimpseBookmarkPill:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self._w, h = self._h }
    if not self._bg_bb then
        self._bg_bb = make_rounded_stencil(self._w, self._h,
            self.radius, self.stroke, 0xFF, self.border_gray)
    end
    bb:alphablitFrom(self._bg_bb, x, y, 0, 0, self._w, self._h)
    local cx = x + self.pad_h
    if self._icon_bb then
        local iw, ih = self._icon_bb:getWidth(), self._icon_bb:getHeight()
        bb:alphablitFrom(self._icon_bb, cx,
            y + math.floor((self._h - ih) / 2), 0, 0, iw, ih)
        cx = cx + iw + self.gap
    end
    local ts = self._txt:getSize()
    self._txt:paintTo(bb, cx, y + math.floor((self._h - ts.h) / 2))
end

function GlimpseBookmarkPill:free()
    if self._bg_bb then self._bg_bb:free(); self._bg_bb = nil end
    if self._icon_bb then self._icon_bb:free(); self._icon_bb = nil end
    if self._txt then self._txt:free() end
end

-- A pill-shaped text button in the SAME style as the ⋯ button: solid white
-- rounded rectangle, anti-aliased 2px black border, black text — and the
-- same height, so the two read as one control set. An optional black-line
-- SVG icon sits to the left of the text. Width fits its contents.
local GlimpseTextButton = Widget:extend{
    text = "",
    bold = false,
    icon = nil,                          -- absolute path to an SVG, or nil
    icon_size = Screen:scaleBySize(16),
    icon_gap = Screen:scaleBySize(7),
    height = Screen:scaleBySize(42),     -- 2px larger than the old 40 (icon/border unchanged)
    radius = Screen:scaleBySize(8),
    stroke = Screen:scaleBySize(2),
    padding_h = Screen:scaleBySize(14),
    inverted = nil,                      -- pressed state, see paintTo
}

function GlimpseTextButton:init()
    self._text_wg = TextWidget:new{
        text = self.text,
        face = Font:getFace("cfont", 15),
        bold = self.bold,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }
    local content_w = self._text_wg:getSize().w
    if self.icon then
        -- render once; a black-line SVG on transparent, alpha-blitted so
        -- it inherits the white button (and night-mode inversion) like text
        local ok, ibb = pcall(RenderImage.renderSVGImageFile, RenderImage,
            self.icon, self.icon_size, self.icon_size)
        if ok and ibb then
            self._icon_bb = ibb
            content_w = content_w + self.icon_size + self.icon_gap
        end
    end
    self._w = content_w + 2 * self.padding_h
end

function GlimpseTextButton:getSize()
    return Geom:new{ w = self._w, h = self.height }
end

-- Stretch (or shrink) to an explicit width; the label stays centred (see
-- paintTo). Used to make the gallery Shown/Ignored toggle fill the bottom bar.
function GlimpseTextButton:setWidth(w)
    if w and w > 0 and w ~= self._w then
        self._w = w
        if self._bg_bb then self._bg_bb:free(); self._bg_bb = nil end
    end
end

function GlimpseTextButton:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self._w, h = self.height }
    if not self._bg_bb then
        self._bg_bb = make_rounded_stencil(self._w, self.height,
            self.radius, self.stroke, 0xFF, 0x00)
    end
    -- active button: same soft drop shadow as the ⋯ button
    paint_drop_shadow(bb, x, y, self._w, self.height, self.radius,
        Screen:scaleBySize(2), Screen:scaleBySize(2), 0.3, 0.5)
    bb:alphablitFrom(self._bg_bb, x, y, 0, 0, self._w, self.height)
    local tsz = self._text_wg:getSize()
    local icon_w = self._icon_bb and (self.icon_size + self.icon_gap) or 0
    local cx = x + math.floor((self._w - icon_w - tsz.w) / 2)
    if self._icon_bb then
        bb:alphablitFrom(self._icon_bb, cx,
            y + math.floor((self.height - self.icon_size) / 2),
            0, 0, self._icon_bb:getWidth(), self._icon_bb:getHeight())
        cx = cx + self.icon_size + self.icon_gap
    end
    self._text_wg:paintTo(bb, cx, y + math.floor((self.height - tsz.h) / 2))
    if self.inverted then
        -- pressed state: interior only, inside the rounded silhouette — same
        -- trick as GlimpseMoreButton, so the border survives the press
        invert_stencil_fill(bb, self._bg_bb, x, y, self._w, self.height)
    end
end

function GlimpseTextButton:free()
    if self._bg_bb then
        self._bg_bb:free()
        self._bg_bb = nil
    end
    if self._icon_bb then
        self._icon_bb:free()
        self._icon_bb = nil
    end
    if self._text_wg then
        self._text_wg:free()
    end
end

-- Gallery tab switcher (Figma "New Switcher", node 161:193): a segmented
-- control showing BOTH pools at once — "Gallery [n]" and "Ignored [n]" — with
-- the current pool on a black pill. White wrapper with a 2px black border; the
-- active segment's label and count are white, the inactive segment's black.
-- The count is a small bordered chip (subtle #565656 border on the black pill,
-- #898989 on white). Day polarity like the rest of the chrome — night mode's
-- framebuffer inversion yields the dark variant. The parent hit-tests the two
-- segments via :hitSegment (self._seg_dimens is filled in at paint time).
local GlimpseTabSwitcher = Widget:extend{
    segments = nil,   -- { {label=, count=}, {label=, count=} }
    active = 1,       -- 1-based index of the active segment
    height = Screen:scaleBySize(42),    -- match the buttons so tops line up
    radius = Screen:scaleBySize(8),
    active_radius = Screen:scaleBySize(4),
    stroke = Screen:scaleBySize(2),
    pad = Screen:scaleBySize(5),        -- wrapper border → segment inset
    seg_pad = Screen:scaleBySize(12),   -- content inset within a segment
    label_gap = Screen:scaleBySize(6),  -- label ↔ count chip
    -- count chip: a bit taller than before, and square for a single digit
    -- (badge_min_w == badge_h), widening only when the number needs it
    badge_h = Screen:scaleBySize(17),
    badge_min_w = Screen:scaleBySize(17),
    badge_pad = Screen:scaleBySize(3),
    badge_radius = Screen:scaleBySize(4),
    badge_stroke = math.max(1, Screen:scaleBySize(1)),
    border_active = 0x56,               -- #565656 chip border on the black pill
    border_inactive = 0x89,             -- #898989 chip border on white
}

function GlimpseTabSwitcher:init()
    local face = Font:getFace("cfont", 15)
    local cface = Font:getFace("cfont", 11)
    self._lbl, self._cnt, self._badge_w = {}, {}, {}
    local seg_content = 0
    for i, seg in ipairs(self.segments) do
        local fg = (i == self.active) and Blitbuffer.COLOR_WHITE
            or Blitbuffer.COLOR_BLACK
        self._lbl[i] = TextWidget:new{
            text = seg.label, face = face, bold = true, fgcolor = fg }
        self._cnt[i] = TextWidget:new{
            text = tostring(seg.count), face = cface, bold = true, fgcolor = fg }
        local bw = math.max(self.badge_min_w,
            self._cnt[i]:getSize().w + 2 * self.badge_pad)
        self._badge_w[i] = bw
        local cw = self._lbl[i]:getSize().w + self.label_gap + bw
        if cw > seg_content then seg_content = cw end
    end
    self._seg_w = seg_content + 2 * self.seg_pad
    self._w = 2 * self._seg_w + 2 * self.pad
    self._nat_w = self._w   -- content width; setWidth only grows past this
    self._seg_dimens = {}
end

-- Stretch the switcher to a target total width, splitting it evenly between
-- the two segments so it fills the span the layout hands it (never shrinks
-- below the natural content width). Called before the first paintTo, so the
-- lazily-built stencils pick up the final size.
function GlimpseTabSwitcher:setWidth(w)
    w = math.max(w or 0, self._nat_w)
    self._seg_w = math.floor((w - 2 * self.pad) / 2)
    self._w = 2 * self._seg_w + 2 * self.pad
end

function GlimpseTabSwitcher:getSize()
    return Geom:new{ w = self._w, h = self.height }
end

function GlimpseTabSwitcher:paintTo(bb, x, y)
    local w, h = self._w, self.height
    self.dimen = Geom:new{ x = x, y = y, w = w, h = h }
    -- same soft downward shadow as the active buttons, so it lifts off the grid
    paint_drop_shadow(bb, x, y, w, h, self.radius,
        Screen:scaleBySize(2), Screen:scaleBySize(2), 0.3, 0.5)
    if not self._wrap_bb then
        self._wrap_bb = make_rounded_stencil(w, h, self.radius,
            self.stroke, 0xFF, 0x00)
    end
    bb:alphablitFrom(self._wrap_bb, x, y, 0, 0, w, h)
    -- active-segment pill: a solid black rounded rect, inset by `pad`
    local seg_h = h - 2 * self.pad
    if not self._active_bb then
        self._active_bb = make_rounded_stencil(self._seg_w, seg_h,
            self.active_radius, self.stroke, 0x00, 0x00)
    end
    bb:alphablitFrom(self._active_bb,
        x + self.pad + (self.active - 1) * self._seg_w, y + self.pad,
        0, 0, self._seg_w, seg_h)
    -- segments: label + count chip, centered in each half
    self._badge_bb = self._badge_bb or {}
    for i = 1, #self.segments do
        local seg_x = x + self.pad + (i - 1) * self._seg_w
        self._seg_dimens[i] = Geom:new{ x = seg_x, y = y, w = self._seg_w, h = h }
        local lbl, cnt = self._lbl[i], self._cnt[i]
        local lsz, csz = lbl:getSize(), cnt:getSize()
        local bw = self._badge_w[i]
        local cx = seg_x + math.floor(
            (self._seg_w - (lsz.w + self.label_gap + bw)) / 2)
        lbl:paintTo(bb, cx, y + math.floor((h - lsz.h) / 2))
        local bx = cx + lsz.w + self.label_gap
        local by = y + math.floor((h - self.badge_h) / 2)
        if not self._badge_bb[i] then
            local col = (i == self.active) and self.border_active
                or self.border_inactive
            self._badge_bb[i] = make_rounded_stencil(bw, self.badge_h,
                self.badge_radius, self.badge_stroke, nil, col)
        end
        bb:alphablitFrom(self._badge_bb[i], bx, by, 0, 0, bw, self.badge_h)
        cnt:paintTo(bb, bx + math.floor((bw - csz.w) / 2),
            by + math.floor((self.badge_h - csz.h) / 2))
    end
end

function GlimpseTabSwitcher:hitSegment(pos)
    for i, d in ipairs(self._seg_dimens or {}) do
        if d and pos:intersectWith(d) then return i end
    end
end

function GlimpseTabSwitcher:free()
    if self._wrap_bb then self._wrap_bb:free(); self._wrap_bb = nil end
    if self._active_bb then self._active_bb:free(); self._active_bb = nil end
    if self._badge_bb then
        for _, b in pairs(self._badge_bb) do if b then b:free() end end
        self._badge_bb = nil
    end
    for _, t in ipairs(self._lbl or {}) do t:free() end
    for _, t in ipairs(self._cnt or {}) do t:free() end
end

-- One row of the ⋯ popup: an optional left icon (black-line SVG on
-- transparent, alpha-blitted so it inherits the white row and night-mode
-- inversion like the text) then the label, both left-aligned. The icon
-- column is reserved for every row when ANY row has an icon, so labels
-- line up whether or not their row carries one. Painting-only; the parent
-- menu does hit-testing off self.dimen.
local GlimpseMenuRow = Widget:extend{
    text = "",
    icon_bb = nil,      -- pre-rendered icon blitbuffer, or nil
    lead_wg = nil,      -- widget drawn in the icon column instead (checkbox)
    width = 0,          -- shared row width (set by the menu)
    height = Screen:scaleBySize(44),
    icon_col = 0,       -- reserved icon+gap width (0 if no row has an icon)
    icon_size = Screen:scaleBySize(18),
    pad_left = Screen:scaleBySize(16),
    -- A row for a setting that cannot apply in the current mode (Nav Buttons
    -- and Image Captions while Mini Mode is on): drawn gray and inert, so the
    -- user can see the action exists but not toggle something with no effect.
    -- A dimmed row with an SVG icon gets a gray copy of it, cached under its
    -- own key (menu_icon's `dimmed` flag) — the shared black bb is never
    -- mutated. A dimmed row with a checkbox grays the glyph instead.
    dimmed = false,
}

function GlimpseMenuRow:init()
    self._text_wg = TextWidget:new{
        text = self.text,
        face = Font:getFace("cfont", 15),
        bold = true,
        fgcolor = self.dimmed and Blitbuffer.COLOR_GRAY
            or Blitbuffer.COLOR_BLACK,
    }
end

function GlimpseMenuRow:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function GlimpseMenuRow:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    -- icon column: an SVG icon, or a lead widget (checkbox glyph), centred
    if self.icon_bb then
        bb:alphablitFrom(self.icon_bb,
            x + self.pad_left + math.floor((self.icon_size - self.icon_bb:getWidth()) / 2),
            y + math.floor((self.height - self.icon_bb:getHeight()) / 2),
            0, 0, self.icon_bb:getWidth(), self.icon_bb:getHeight())
    elseif self.lead_wg then
        local lsz = self.lead_wg:getSize()
        self.lead_wg:paintTo(bb,
            x + self.pad_left + math.floor((self.icon_size - lsz.w) / 2),
            y + math.floor((self.height - lsz.h) / 2))
    end
    local tsz = self._text_wg:getSize()
    self._text_wg:paintTo(bb,
        x + self.pad_left + self.icon_col,
        y + math.floor((self.height - tsz.h) / 2))
end

function GlimpseMenuRow:free()
    if self._text_wg then self._text_wg:free() end
    if self.lead_wg then self.lead_wg:free() end
end

-- White rounded card with an anti-aliased border, sized to its single
-- child. Drawn from the shared stencil rather than a FrameContainer radius,
-- whose hard-edged rounding leaves grit in the corners at these sizes.
-- Painted in three passes: a solid white rounded fill, then the child, then
-- the border ring ON TOP — so full-width content (the gray row dividers)
-- tucks under the outline instead of drawing over it (FrameContainer paints
-- its border last for the same reason).
local GlimpseCard = WidgetContainer:extend{
    radius = Screen:scaleBySize(9),
    stroke = Screen:scaleBySize(2),
    outline = 0x00,     -- black border, matching the old FrameContainer
    -- a soft drop shadow lifts the floating menu off the page/drawer; a
    -- touch larger than the button shadow since it's a bigger surface
    shadow_blur = Screen:scaleBySize(4),
    shadow_dy = Screen:scaleBySize(3),
}

function GlimpseCard:getSize()
    return self[1]:getSize()
end

function GlimpseCard:paintTo(bb, x, y)
    local sz = self[1]:getSize()
    self.dimen = Geom:new{ x = x, y = y, w = sz.w, h = sz.h }
    if not self._fill_bb or self._bg_w ~= sz.w or self._bg_h ~= sz.h then
        if self._fill_bb then self._fill_bb:free() end
        if self._ring_bb then self._ring_bb:free() end
        self._bg_w, self._bg_h = sz.w, sz.h
        -- solid white rounded rect (outline == fill, so no visible edge yet)
        self._fill_bb = make_rounded_stencil(sz.w, sz.h,
            self.radius, self.stroke, 0xFF, 0xFF)
        -- border-only ring, laid over the content afterwards
        self._ring_bb = make_rounded_stencil(sz.w, sz.h,
            self.radius, self.stroke, nil, self.outline)
    end
    -- shadow first, under the opaque card fill (skipped when "Disable
    -- shadows" is on, via paint_drop_shadow's own guard). DITHERED (last arg):
    -- this wide card rim is where the e-ink "flash black then settle" was
    -- annoying, and it's big enough for the dot pattern to read as a shadow.
    paint_drop_shadow(bb, x, y, sz.w, sz.h, self.radius,
        self.shadow_blur, self.shadow_dy, 0.3, 0.5, true)
    bb:alphablitFrom(self._fill_bb, x, y, 0, 0, sz.w, sz.h)
    self[1]:paintTo(bb, x, y)
    bb:alphablitFrom(self._ring_bb, x, y, 0, 0, sz.w, sz.h)
end

function GlimpseCard:free(full)
    if self._fill_bb then self._fill_bb:free(); self._fill_bb = nil end
    if self._ring_bb then self._ring_bb:free(); self._ring_bb = nil end
    WidgetContainer.free(self, full)
end

-- Rendered menu-row icons, cached module-wide by path+size. The ⋯ menu is
-- rebuilt on every open; rasterising the same handful of SVGs each time was
-- pure waste (noticeable on e-ink, and worse in night mode where every blit
-- is slower). The set is tiny and immutable, so these live for the session.
local _menu_icon_cache = {}
local function menu_icon(path, size, dimmed)
    local key = path .. ":" .. size .. (dimmed and ":dim" or "")
    local ibb = _menu_icon_cache[key]
    if ibb == nil then
        local ok, r = pcall(RenderImage.renderSVGImageFile, RenderImage,
            path, size, size)
        ibb = (ok and r) or false   -- cache the failure too, don't retry each open
        if ibb and dimmed then
            -- lift the black strokes to the same gray the dimmed label uses,
            -- keeping the anti-aliased alpha. Cached under its own key so the
            -- shared (black) bb is never mutated.
            local gray = Blitbuffer.COLOR_GRAY:getColorRGB32()
            for yy = 0, ibb:getHeight() - 1 do
                for xx = 0, ibb:getWidth() - 1 do
                    local c = ibb:getPixel(xx, yy):getColorRGB32()
                    if c.alpha > 0 then
                        ibb:setPixel(xx, yy, Blitbuffer.ColorRGB32(
                            gray.r, gray.g, gray.b, c.alpha))
                    end
                end
            end
        end
        _menu_icon_cache[key] = ibb
    end
    return ibb or nil
end

-- A small popup menu of icon+text rows, anchored to a widget (the ⋯
-- button). White rounded card with a thin border, gray separators between
-- rows; tap a row to fire its callback, tap outside to dismiss. Built in
-- our own style instead of ButtonDialog because a ButtonDialog button
-- shows an icon OR text, never both.
local GlimpsePopupMenu = InputContainer:extend{
    items = nil,    -- { {text=, icon=<svg path or nil>, callback=}, ... }
    footer_item = nil, -- optional {text=, icon=, callback=}: a SEPARATE card
                       -- floating below the main one, for an always-present
                       -- common action (Gallery) set apart from the rest
    footer_gap = Screen:scaleBySize(8), -- gap between the main card and footer
    anchor = nil,   -- function -> Geom (like MovableContainer's anchor)
    pad_left = Screen:scaleBySize(16),
    pad_right = Screen:scaleBySize(16),
    icon_size = Screen:scaleBySize(18),
    icon_gap = Screen:scaleBySize(12),
    row_h = Screen:scaleBySize(44),
}

function GlimpsePopupMenu:init()
    -- the footer item shares the icon column and row width with the main
    -- rows so the two cards line up, so measure it alongside them
    local all_items = {}
    for _, it in ipairs(self.items) do all_items[#all_items + 1] = it end
    if self.footer_item then all_items[#all_items + 1] = self.footer_item end
    local any_lead = false
    for _, it in ipairs(all_items) do
        if it.icon or it.check ~= nil then any_lead = true break end
    end
    local icon_col = any_lead and (self.icon_size + self.icon_gap) or 0

    -- widest label decides the shared row width
    local max_text_w = 0
    local probes = {}
    for i, it in ipairs(all_items) do
        local wg = TextWidget:new{
            text = it.text, face = Font:getFace("cfont", 15), bold = true,
        }
        probes[i] = wg
        max_text_w = math.max(max_text_w, wg:getSize().w)
    end
    for _, wg in ipairs(probes) do wg:free() end
    local row_w = self.pad_left + icon_col + max_text_w + self.pad_right

    self._rows = {}
    -- build a card holding `list`, appending each row to self._rows for the
    -- shared tap hit-test; icons/checkboxes/dividers exactly as before
    local function build_card(list)
        local vg = VerticalGroup:new{ align = "left" }
        for i, it in ipairs(list) do
            local icon_bb, lead_wg
            if it.icon then
                -- shared, cached bb (do NOT free on close — see _menu_icon_cache)
                icon_bb = menu_icon(it.icon, self.icon_size, it.dimmed)
            elseif it.check ~= nil then
                -- checkbox glyph, a bit larger than the label, drawn in the
                -- icon column so it aligns with the other rows' icons
                lead_wg = TextWidget:new{
                    text = it.check and "☑" or "☐",
                    face = Font:getFace("cfont", 22),
                    fgcolor = it.dimmed and Blitbuffer.COLOR_GRAY
                        or Blitbuffer.COLOR_BLACK,
                }
            end
            local row = GlimpseMenuRow:new{
                text = it.text, icon_bb = icon_bb, lead_wg = lead_wg,
                width = row_w, height = self.row_h, icon_col = icon_col,
                icon_size = self.icon_size, pad_left = self.pad_left,
                dimmed = it.dimmed,
            }
            row._dimmed = it.dimmed
            row._callback = it.callback
            -- a dimmed row can still SAY why it is dimmed (see onTap)
            row._dimmed_cb = it.dimmed_callback
            -- toggle rows (a checkbox that flips a setting live) carry a getter
            -- so onTap can refresh the glyph in place and keep the menu open
            row._check_get = it.check_get
            row._lead_wg = lead_wg
            self._rows[#self._rows + 1] = row
            table.insert(vg, row)
            if i < #list then
                table.insert(vg, LineWidget:new{
                    background = Blitbuffer.COLOR_GRAY,
                    dimen = Geom:new{ w = row_w, h = Screen:scaleBySize(1) },
                })
            end
        end
        return GlimpseCard:new{ vg }
    end

    local content
    if self.footer_item then
        -- main card, a gap, then the footer as its OWN detached card so it
        -- reads as a separate, always-present action
        content = VerticalGroup:new{ align = "left",
            build_card(self.items),
            VerticalSpan:new{ width = self.footer_gap },
            build_card({ self.footer_item }),
        }
    else
        content = build_card(self.items)
    end

    self.movable = MovableContainer:new{
        anchor = self.anchor,
        content,
    }
    self[1] = CenterContainer:new{
        dimen = Screen:getSize(),
        self.movable,
    }
    if Device:isTouchDevice() then
        self.ges_events.Tap = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0,
                    w = Screen:getWidth(), h = Screen:getHeight() },
            },
        }
    end
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
    end
end

-- The widget's own dimen is the full screen (CenterContainer), so default
-- show/close refreshes would flash the whole drawer; refresh only the
-- anchored menu rectangle instead (known after MovableContainer paints).
-- The rectangle is padded to also cover the cards' drop shadow, otherwise
-- the shadow's outer feather is painted but never flushed (invisible on
-- show, then a ghost left behind on close).
GlimpsePopupMenu.shadow_pad = GlimpseCard.shadow_blur + GlimpseCard.shadow_dy

function GlimpsePopupMenu:refreshRegion()
    local d = self.movable and self.movable.dimen
    if not d then return nil end
    local p = self.shadow_pad
    return Geom:new{ x = d.x - p, y = d.y - p, w = d.w + 2 * p, h = d.h + 2 * p }
end

function GlimpsePopupMenu:dismiss()
    local region = self:refreshRegion()
    -- _restore_region may be a Geom or a getter resolved now (a live toggle can
    -- move the anchored button after the menu opened, see _showMoreMenu).
    local restore = self._restore_region
    if type(restore) == "function" then restore = restore() end
    if region and restore then
        region = region:combine(restore)
    end
    UIManager:close(self, "ui", region)
end

function GlimpsePopupMenu:onTap(_, ges)
    for _, row in ipairs(self._rows) do
        if row.dimen and ges.pos:intersectWith(row.dimen) then
            -- a dimmed row is inert: swallow the tap and leave the menu open,
            -- so the setting it names cannot be flipped where it has no effect.
            -- A row with dimmed_callback still explains itself.
            if row._dimmed then
                if row._dimmed_cb then row._dimmed_cb() end
                return true
            end
            if row._check_get then
                -- a live toggle (checkbox): apply the change immediately (the
                -- callback flips the setting and re-lays-out the drawer beneath
                -- us) but KEEP THE MENU OPEN, and refresh the checkbox glyph in
                -- place so its new state shows. Lets the user flip several
                -- settings in one visit instead of reopening the menu each time.
                if row._callback then row._callback() end
                if row._lead_wg and row._lead_wg.setText then
                    row._lead_wg:setText(row._check_get() and "☑" or "☐")
                end
                -- repaint the menu on top of the just-updated drawer
                UIManager:setDirty(self, "ui", self:refreshRegion())
                return true
            end
            -- an action row: dismiss, then run it
            local cb = row._callback
            self:dismiss()
            if cb then cb() end
            return true
        end
    end
    -- tapped a separator or outside: dismiss
    self:dismiss()
    return true
end

function GlimpsePopupMenu:onClose()
    self:dismiss()
    return true
end

-- The G-sensor's SetRotationMode is delivered to the topmost widget only, so
-- with this popup open the viewer beneath it never rotates. Dismiss and hand
-- the rotation to the viewer (via on_rotate) so auto-rotation still works.
function GlimpsePopupMenu:onSetRotationMode(rotation)
    if self.on_rotate and rotation ~= nil
            and rotation ~= Screen:getRotationMode() then
        self:dismiss()
        self.on_rotate(rotation)
        return true
    end
end

function GlimpsePopupMenu:onCloseWidget()
    -- row icons are shared from _menu_icon_cache now, so we must NOT free them
    -- here (that would blank them for the next open); they live for the session
    if self.on_dismiss then self.on_dismiss() end
end

-- ── zoomed image ────────────────────────────────────────────────────────────
-- Upstream ImageWidget scales the WHOLE source by the zoom factor and then
-- paints a panel-sized window out of the result, so the buffer it builds grows
-- with the SQUARE of the zoom while the visible area stays the same. Measured
-- on a 2376x3438 image in a 956x1406 panel: at 4.5x the widget rasterised
-- 8677x12555 = 108.9 megapixels (475 ms) to show 1.34 of them. Every zoom step
-- cost more than the one before, and the memory guard in
-- getScaleFactorExtrema had to step in and cap the zoom short of the setting.
--
-- This subclass scales only the part of the source that the window actually
-- shows. The output is window-sized at every zoom level, so a step costs the
-- same few milliseconds however far in you are.
--
-- Everything outside stays in FULL-image coordinates: _bb_w/_bb_h, _offset_x/y
-- and _max_off_center_*_ratio all describe the whole scaled image exactly as
-- upstream sets them, because panBy, the mini map and getPanByCenterRatio read
-- them. Only _bb is smaller, and _crop_x/_crop_y say where it sits, which
-- paintTo subtracts before it blits.
local GlimpseZoomImage = ImageWidget:extend{
    _crop_x = nil,   -- offset of _bb inside the full scaled image
    _crop_y = nil,
    _src_bb = nil,   -- loaded and rotated source, kept across re-renders
    _src_disposable = nil,
}

-- Denominator the crop grid is quantised to. A crop scaled on its own samples
-- the source on its OWN grid, which lands between the full image's pixels
-- unless the crop's origin maps to a whole output pixel. Rounding the scale to
-- p/GRID and starting every crop on a multiple of GRID source pixels makes
-- origin * scale a whole number by construction, so the crop's pixels line up
-- with the full image's exactly and a pan can never shift the picture by one.
-- The scale moves by at most 1/(2*GRID), which is invisible.
local ZOOM_GRID = 64

function GlimpseZoomImage:_render()
    if self._bb then return end
    local want = self.scale_factor        -- may be 0, meaning "fit the box"
    local w, h = self.width, self.height
    local src = self._src_bb
    if not src then
        -- Let upstream do the load and the rotation, but NOT the scaling: hand
        -- it scale 1 and no box, so it stops after producing the source
        -- bitmap. Keep that source: a pan re-renders, and reloading and
        -- re-rotating it every time would undo the saving.
        self.scale_factor = 1
        self.width, self.height = nil, nil
        ImageWidget._render(self)
        self.scale_factor, self.width, self.height = want, w, h
        src = self._bb
        self._src_bb, self._src_disposable = src, self._bb_disposable
    end
    self._initial_scale_factor = want   -- free() restores scale_factor from it

    local src_w, src_h = src:getWidth(), src:getHeight()
    -- Resolve the two scales upstream understands but our own path does not:
    -- 0 means best fit in the box, nil means no scaling.
    local scale = want
    if scale == 0 then
        scale = math.min(w / src_w, h / src_h)
    elseif scale == nil then
        scale = 1
    end
    -- Will the scaled image spill past the window? Then it is rendered as a
    -- crop, and the crop grid has to be quantised before any geometry is
    -- computed from it.
    local p
    if src_w * scale > w or src_h * scale > h then
        p = math.max(1, math.floor(scale * ZOOM_GRID + 0.5))
        scale = p / ZOOM_GRID
    end
    self.scale_factor = scale
    local full_w = math.max(1, math.floor(src_w * scale))
    local full_h = math.max(1, math.floor(src_h * scale))

    -- virtual geometry, identical to what upstream would have computed
    self._bb_w, self._bb_h = full_w, full_h
    self._max_off_center_x_ratio = 0
    self._max_off_center_y_ratio = 0
    if full_w > w then self._max_off_center_x_ratio = 0.5 - w / 2 / full_w end
    if full_h > h then self._max_off_center_y_ratio = 0.5 - h / 2 / full_h end
    local function clamp(v, lim)
        if v < 0.5 - lim then return 0.5 - lim end
        if v > 0.5 + lim then return 0.5 + lim end
        return v
    end
    self.center_x_ratio = clamp(self.center_x_ratio,
        self._max_off_center_x_ratio)
    self.center_y_ratio = clamp(self.center_y_ratio,
        self._max_off_center_y_ratio)
    self._offset_x = math.floor(self.center_x_ratio * full_w - w / 2)
    self._offset_y = math.floor(self.center_y_ratio * full_h - h / 2)

    -- _src_bb owns the source from here on, so nothing below ever frees it
    if not p then
        -- the whole scaled image fits the window: nothing to crop, and the
        -- scale is a shrink, so it is cheap
        if scale ~= 1 then
            self._bb = RenderImage:scaleBlitBuffer(src, full_w, full_h, false)
            self._bb_disposable = true
        else
            self._bb = src
            self._bb_disposable = false
        end
        self._crop_x, self._crop_y = 0, 0
    else
        -- window in full-image coordinates, clipped to the image
        local vx0 = math.max(0, math.min(self._offset_x, full_w))
        local vy0 = math.max(0, math.min(self._offset_y, full_h))
        local vx1 = math.max(vx0, math.min(full_w, self._offset_x + w))
        local vy1 = math.max(vy0, math.min(full_h, self._offset_y + h))
        -- the source rectangle it comes from, snapped out to the grid
        local function snap_lo(v)
            return ZOOM_GRID * math.floor(v / scale / ZOOM_GRID)
        end
        local function snap_hi(v, lim)
            local s = ZOOM_GRID * math.ceil(v / scale / ZOOM_GRID)
            return math.min(lim, s)
        end
        local sx0 = math.max(0, snap_lo(vx0))
        local sy0 = math.max(0, snap_lo(vy0))
        local sw = math.max(ZOOM_GRID, snap_hi(vx1, src_w) - sx0)
        local sh = math.max(ZOOM_GRID, snap_hi(vy1, src_h) - sy0)
        sw = math.min(sw, src_w - sx0)
        sh = math.min(sh, src_h - sy0)
        -- viewport shares the source's memory and keeps its stride, which
        -- mupdf.scaleBlitBuffer reads, so the crop costs no copy. It owns no
        -- memory, so it is never freed; _src_bb owns the pixels.
        local sub = src:viewport(sx0, sy0, sw, sh)
        self._bb = RenderImage:scaleBlitBuffer(sub,
            math.max(1, math.floor(sw * scale)),
            math.max(1, math.floor(sh * scale)), false)
        self._bb_disposable = true
        -- exact, because sx0 is a multiple of ZOOM_GRID and scale is p/ZOOM_GRID
        self._crop_x = sx0 / ZOOM_GRID * p
        self._crop_y = sy0 / ZOOM_GRID * p
    end
end

-- Does the rendered crop still cover the window? A pan moves _offset_x/y
-- without re-rendering (that is the point of the light pan path), so once the
-- window leaves the crop the buffer has to be rebuilt around the new position.
function GlimpseZoomImage:_cropCovers()
    if not (self._bb and self._crop_x) then return false end
    local cw, ch = self._bb:getWidth(), self._bb:getHeight()
    local x0 = math.max(0, self._offset_x)
    local y0 = math.max(0, self._offset_y)
    local x1 = math.min(self._bb_w, self._offset_x + self.width)
    local y1 = math.min(self._bb_h, self._offset_y + self.height)
    return x0 >= self._crop_x and y0 >= self._crop_y
        and x1 <= self._crop_x + cw and y1 <= self._crop_y + ch
end

-- Throw away the rendered crop but keep the source, so the next _render only
-- re-scales. Used when a pan leaves the crop; free() is the disposal path and
-- drops both.
function GlimpseZoomImage:_dropRender()
    if self._bb and self._bb_disposable and self._bb.free then
        self._bb:free()
    end
    self._bb, self._bb_disposable = nil, nil
    self.scale_factor = self._initial_scale_factor or self.scale_factor
end

function GlimpseZoomImage:free()
    ImageWidget.free(self)
    if self._src_bb and self._src_disposable and self._src_bb.free then
        self._src_bb:free()
    end
    self._src_bb, self._src_disposable = nil, nil
    self._crop_x, self._crop_y = nil, nil
end

function GlimpseZoomImage:paintTo(bb, x, y)
    if self.hide then return end
    self:getSize()                      -- render if needed
    if not self:_cropCovers() then
        -- the pan left the crop: rebuild it around where the window is now.
        -- _render reads center_*_ratio, which every pan path keeps in step
        -- with _offset_x/y.
        self:_dropRender()
        self:getSize()
    end
    -- upstream blits from (_offset_x, _offset_y) of _bb; ours holds only the
    -- crop, so shift into it
    local ox, oy = self._offset_x, self._offset_y
    self._offset_x = ox - self._crop_x
    self._offset_y = oy - self._crop_y
    ImageWidget.paintTo(self, bb, x, y)
    self._offset_x, self._offset_y = ox, oy
end

-- Upstream caps the zoom so the rasterised image cannot eat the RAM. That cap
-- assumed the WHOLE image was rasterised; the crop above makes the buffer
-- window-sized whatever the zoom, so only the user's own Maximum zoom setting
-- limits it now. The minimum is unchanged.
function GlimpseZoomImage:getScaleFactorExtrema()
    local minf = ImageWidget.getScaleFactorExtrema(self)
    return minf, math.huge
end

-- ── viewer ──────────────────────────────────────────────────────────────────
-- ImageViewer already provides pan/zoom/rotate, multi-image lists with lazy
-- per-image render functions, captions and resource cleanup. We add:
--   * horizontal swipe switches images while in fit-to-screen mode
--     (when zoomed in, swipe keeps panning, as upstream)
--   * a dot indicator instead of the progress bar (as many dots as fit
--     between the chrome buttons; an "n / N" counter beyond that)
--   * a ⋯ overlay button with remove/rotate/invert actions
-- Layout (Figma "New Design", drawn at 630×730): a full-height drawer
-- anchored to the LEFT screen edge, ~80% of the screen wide, with a strip
-- of the page visible on the right. Square on the left (flush with the
-- edge), rounded on the right, 2px black border, and a soft black gradient
-- shadow cast to the right. The drawer is painted from a stencil in
-- _paintPanel (FrameContainer can't do per-corner radii).

local GlimpseViewer = ImageViewer:extend{
    image_metas = nil,     -- parallel to the image list: scanner records
    gallery_hidden_count = 0, -- images the chapter scope holds back (heading)
    on_image_shown = nil,  -- function(meta, index)
    on_hide = nil,         -- function(meta)
    on_show_in_book = nil, -- function(meta): jump the reader to the image
    on_add_image = nil,    -- function(): pick an image and reopen the viewer
    on_rotate = nil,       -- function(rotation): re-layout + reopen
    on_show_menu = nil,    -- function(): open KOReader's top menu (only)
    scope = nil,           -- effective scope: "read_so_far" | "whole_book"
    on_toggle_scope = nil, -- function(): flip the scope setting and reopen
    -- set for a book whose format cannot carry the spoiler scope (MOBI): the
    -- ⋯ menu's Mode row is dimmed and says why instead of flipping
    scope_locked = false,
    scope_lock_reason = nil,
    on_toggle_bookmarks = nil, -- function(): flip "include bookmarks" and reopen
    on_choose_layout = nil, -- function(): open the Left/Right side chooser
    get_pref = nil,        -- function(meta) -> per-image prefs {rotation=}
    set_pref = nil,        -- function(meta, key, value)
    -- Gallery tabs. The single-image view uses image/image_metas (= the
    -- primary pool); the Gallery shows shown_* or ignored_* per active tab.
    shown_metas = nil,     -- scanner records for the shown collection
    shown_list = nil,      -- parallel render closures for shown_metas
    ignored_metas = nil,   -- scanner records the filter dropped / user hid
    ignored_list = nil,    -- parallel render closures for ignored_metas
    primary_tab = "shown", -- which pool the single-image view is showing
    on_ignore = nil,       -- function(meta, tab, page): move to Ignored
    on_unignore = nil,     -- function(meta, tab, page): add back to Shown
    on_remove_bookmark = nil, -- function(meta, from_gallery, tab, page): drop
                           -- the KOReader dogear (and this item from Glimpse)
    -- gallery masonry (⋯ → Gallery): fixed-width columns, variable heights
    gallery_cols = 3,
    -- No title bar and no button row: everything is image. Position comes
    -- from the dot pill, actions from the ⋯ button, closing from
    -- tap-outside, multiswipe or Back.
    with_title_bar = false,
    -- Zoom ceiling as a multiple of the image's native resolution: pinch may
    -- push past 100% (actual pixel size) for readability. User-configurable
    -- under Advanced → Maximum zoom, and read live by _maxScale, so a change
    -- made while the panel is open takes effect at once. There is deliberately
    -- no field holding it: a copy taken at construction went stale.
    -- Drawer metrics from the design (design px == px at the reference DPI)
    panel_ratio = 505 / 630,               -- side panel: of screen width
    band_ratio = 0.5,                      -- top/bottom band: of screen height
    panel_vgap = 0,                        -- full height, border included
    panel_border = Screen:scaleBySize(2),
    panel_radius = Screen:scaleBySize(24), -- right corners only
    -- gradient shadow: 50% black at its (covered) start, fading rightwards;
    -- the visible part beyond the panel edge starts around 25%
    shadow_width = Screen:scaleBySize(131),
    shadow_overlap = Screen:scaleBySize(66), -- part hidden under the panel
    -- gap between the image area and the panel's rounded right edge
    image_right_gap = Screen:scaleBySize(12),
    image_padding = Screen:scaleBySize(2),
    -- Mini Mode card (Figma 270:81): a square whose side is half the SHORTER
    -- screen edge, so it stays a small window in either orientation. Unlike the
    -- drawer it floats free: border and rounded corners on all four edges, and
    -- a soft drop shadow all round instead of the directional gradient.
    mini_ratio = 0.5,
    mini_radius = Screen:scaleBySize(12),
    -- 10 in the design, widened by 25% on user request (2026-09-07)
    -- Card shadow: mini_shadow is the MEAN reach, mini_shadow_bias how far down
    -- the field shifts. The two bands are mini_shadow -/+ the offset, so tuning
    -- the pair moves one edge without moving the other (the bottom was trimmed
    -- while the top stayed at 27 device px).
    mini_shadow = math.floor(Screen:scaleBySize(10) * 1.55 + 0.5),
    mini_shadow_bias = 0.13,
    -- Night reach multiplier. On a dark page a shadow can only darken what is
    -- already dark, so the same reach that lifts the card off a white page
    -- barely registers. Night gets a wider field to carry the same weight.
    mini_shadow_night = 1.6,
    mini_grip_inset = Screen:scaleBySize(6),
    mini_map_max_w = Screen:scaleBySize(61),  -- widest the card's map ever gets
    -- Numeric alpha in (0,1) makes UIManager:setDirty flag every window
    -- below us dirty too, so the translucent shadow always blends against a
    -- freshly painted page instead of accumulating over its own output.
    alpha = 0.25,
    -- Double-tap (toggle fit ↔ 2×) is detected manually from plain Tap
    -- events (see onTap/_checkDoubleTap): enabling the input layer's
    -- double-tap would delay EVERY tap ~300ms for disambiguation, making
    -- tap-outside-to-close and image switching feel sluggish — and it
    -- zoomed on double-taps outside the drawer. Must be an explicit true,
    -- not nil: UIManager restores the flag from the topmost widget with a
    -- non-nil field whenever a window above us closes, and if the user
    -- has double tap enabled reader-wide, ReaderUI's false would win and
    -- silently swallow our tap pairs into unhandled double_tap gestures.
    disable_double_tap = true,
}

function GlimpseViewer:init()
    self._cur_rotation = self:_prefFor(1).rotation or 0
    ImageViewer.init(self)
    self:_buildMoreButton()
    self:update()
end

-- Upstream ImageViewer:onShow() unconditionally queues its OWN "full"
-- flashing refresh of the whole widget — UIManager:show() fires the
-- Show event (which reaches this) immediately after enqueuing whatever
-- refresh WE explicitly asked for, so every open queued both: our
-- careful "ui" refresh (see showViewer) AND upstream's forced "full"
-- one, and the queue promotes the merged region to the more aggressive
-- "full" — flashing on every single open regardless of what we asked
-- for (2026-07-21, reported worst in Night Mode). No-op this instead;
-- showViewer already enqueues the one refresh we actually want.
function GlimpseViewer:onShow()
    return true
end

function GlimpseViewer:_prefFor(i)
    local meta = self.image_metas and self.image_metas[i]
    if meta and self.get_pref then
        return self.get_pref(meta) or {}
    end
    return {}
end

-- Forked from ImageViewer:update() (verified against current upstream):
-- same lifecycle, but the widget is a left-anchored drawer sized from
-- panel_ratio, and the dot pill and ⋯ button are OVERLAID on the image
-- instead of stacked below it.
-- Resolve the drawer's placement and size into self._place/_horizontal/
-- _on_right/_inner/_mini and self._panel_w/_panel_h/width/height.
--
-- Split out of update() because the Gallery has to know the drawer's FINAL
-- width before it lays out: _enterGallery builds the masonry (which is cached
-- and measured against self.width) before update() runs, and in Mini Mode the
-- two differ — the card is small, the Gallery drawer is full size — so the grid
-- was laid out against the card and drawn shifted off the panel.
function GlimpseViewer:_resolveGeometry()
    -- Layout (Settings → Layout): the drawer resolves to one of four placements
    -- from the two settings + the current orientation (see _resolvePlacement):
    -- a vertical SIDE panel on the left/right edge, or a horizontal BAND across
    -- the top/bottom in portrait. Either way the outer (screen) edge is the
    -- flush/borderless one and the inner (page-facing) edge carries the border,
    -- rounded corners and gradient shadow. Derived flags the rest of the code
    -- reads: _horizontal (band vs side), _on_right (right side panel), and
    -- _inner (which edge is the inner one: right/left/bottom/top).
    self._place = _resolvePlacement()
    self._horizontal = self._place == "top" or self._place == "bottom"
    self._on_right = self._place == "right"
    self._inner = ({ left = "right", right = "left",
                     top = "bottom", bottom = "top" })[self._place]

    -- Mini Mode: a small free-floating card instead of an edge drawer. It is
    -- SUSPENDED in the Gallery, which needs the full panel for its thumbnail
    -- grid — leaving the Gallery brings the card back. The card has no flush
    -- screen edge, so clear the two side-derived flags: _horizontal drives the
    -- band layout and _on_right drives the mirror pass, and neither applies.
    self._mini = _miniMode() and not self._gallery_mode
    if self._mini then
        self._horizontal = false
        self._on_right = false
    end

    if self._mini then
        local side = math.floor(
            math.min(Screen:getWidth(), Screen:getHeight()) * self.mini_ratio)
        self._panel_w, self._panel_h = side, side
        -- border on all four edges (nothing is flush against a screen edge)
        self.width = self._panel_w - 2 * self.panel_border
        self.height = self._panel_h - 2 * self.panel_border
    elseif self._horizontal then
        -- horizontal band: full screen width, half screen height
        self._panel_w = Screen:getWidth()
        self._panel_h = math.floor(Screen:getHeight() * self.band_ratio)
        -- border on the two side edges + the single inner edge; flush outer edge
        self.width = self._panel_w - 2 * self.panel_border
        self.height = self._panel_h - self.panel_border
    else
        self._panel_w = math.floor(Screen:getWidth() * self.panel_ratio)
        self._panel_h = Screen:getHeight() - 2 * self.panel_vgap
        -- content area inside the drawer's border (the outer/screen edge is
        -- borderless and flush; the inner edge facing the page carries the border
        -- and rounded corners); self.width/height are what the inherited zoom/pan
        -- code sizes the image against
        self.width = self._panel_w - self.panel_border
        self.height = self._panel_h - 2 * self.panel_border
    end
end

function GlimpseViewer:update()
    -- Zoom steps (pinch, +/− buttons, double-tap) only change the image and
    -- the zoom control's dim state — never the rest of the chrome. When a full
    -- build already exists, take the light path that rebuilds just the image
    -- instead of tearing down and reconstructing every widget each step.
    if self._zooming and not self._gallery_mode
            and self._overlay and self._image_layer and self._image_layer.dimen then
        return self:_updateImageOnly()
    end
    self:_clean_image_wg()
    -- Quick Actions can be switched on or off in Settings WHILE the panel is
    -- open, and they decide both what the ⋯ button does and which icon it
    -- carries. Re-decide on every full update instead of once at init, so the
    -- button matches the setting without a close and reopen.
    if self._more_frame and self._more_is_gallery == _any_quick_enabled() then
        self._more_frame:free()
        self:_buildMoreButton()
    end
    -- COPY, not a reference: FrameContainer:paintTo mutates self.dimen.x/y in
    -- place on every repaint, so a bare reference would silently become the NEW
    -- position by the time the refresh-region callback runs — collapsing
    -- main_frame.dimen:combine(orig_dimen) to just the new rect. That breaks a
    -- Layout side-flip, where the region must span BOTH the old and new drawer
    -- positions to clear the old side (the old ink otherwise lingers on e-ink).
    local orig_dimen = self.main_frame.dimen and self.main_frame.dimen:copy()

    self:_resolveGeometry()

    -- Both FrameContainer:paintTo and WidgetContainer:paintTo fill their dimen
    -- in ONCE and afterwards reuse the cached w/h. Every placement so far kept
    -- the drawer the same size, so that never mattered; Mini Mode is the first
    -- thing that RESIZES it, and the stale boxes bit twice: main_frame kept
    -- painting and refreshing at the old size, and the viewer's own dimen — used
    -- to CENTRE its child — offset the whole drawer by half the size difference
    -- (a 599-wide card left behind put a 1198-wide gallery at x = -300).
    -- Drop both whenever the panel size changes; orig_dimen above already holds
    -- the old rect for the refresh union.
    local mfd = self.main_frame.dimen
    if mfd and (mfd.w ~= self._panel_w or mfd.h ~= self._panel_h) then
        self.main_frame.dimen = nil
        self.dimen = nil
    end

    while table.remove(self.frame_elements) do end
    self.frame_elements:resetLayout()

    self.img_container_h = self.height
    if self._gallery_mode then
        self:_buildGallery()
    else
        self._gallery_cells = nil
        self:_new_image_wg()
    end
    self:_buildPill()

    -- Explicit day-white backing behind the image area. KOReader's night mode
    -- inverts the framebuffer when compositing, so this shows black in dark
    -- mode (issue #9) rather than leaving a light gap around the image; in day
    -- mode it just matches the white card. Logical/day polarity, flag 0.
    local image_layer = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = 0,
        margin = 0,
        self.image_container,
    }
    local overlay = OverlapGroup:new{
        dimen = Geom:new{ w = self.width, h = self.height },
        image_layer,
    }
    -- kept for the light zoom repaint (_updateImageOnly): the overlay holds the
    -- image AND all chrome (nav, ⋯, pill, zoom control, caption) in z-order, so
    -- repainting it alone redraws everything the viewer shows without re-running
    -- the drawer's panel/shadow paint.
    self._overlay = overlay
    self._image_layer = image_layer
    -- chrome is centered/aligned on the image area (content minus the gap
    -- that keeps it clear of the rounded right edge), like the design
    -- Mini Mode packs the card's corners: the chrome runs flush to the content
    -- edges (no right gap, no bottom inset) and the zoom control sits directly
    -- on top of the ⋯ button so the two read as one stack, like the design.
    local image_area_w = self._mini and self.width
        or (self.width - self.image_right_gap)
    -- 14, not 16: the bottom row sits 2px closer to the drawer's bottom
    -- edge than before (the buttons also grew 2px, see GlimpseMoreButton).
    -- Top band: the rounded corners are on the BOTTOM (inner) edge, so lift the
    -- whole bottom row by the corner radius to clear the corner arcs (every
    -- bottom-row element keys off btn_inset, so they lift together).
    local btn_inset = self._mini and 0
        or (self._place == "top" and self.panel_radius
            or Screen:scaleBySize(14))
    local btn_gap = self._mini and 0 or Screen:scaleBySize(10)
    -- the −/fit/+ zoom control (Quick Action, off by default): only in the
    -- single-image view. When on it occupies the slot above the bottom-right
    -- button, so ⋯ shifts to Next's LEFT (below) and the Reset pill is
    -- suppressed (its middle button resets to fit instead — see _buildPill).
    local show_zc = (not self._gallery_mode)
        and G_reader_settings:isTrue(ZOOMCTL_KEY)
    -- optional prev/next buttons: always shown while the toggle is on
    -- (zoomed too — switching lands the next image at fit); at the ends
    -- of the list the dead-end button stays visible but grayed out, so
    -- the layout never jumps. Next sits at the right edge; ⋯ moves left
    -- of it whenever the buttons are enabled.
    if self._nav_prev_frame then self._nav_prev_frame:free() end
    if self._nav_next_frame then self._nav_next_frame:free() end
    self._nav_prev_frame, self._nav_next_frame = nil, nil
    -- Mini Mode hides the arrows entirely (the card is too small for them);
    -- swipe still switches images and the dot pill still shows the position.
    local nav = G_reader_settings:isTrue(NAV_BUTTONS_KEY) and not self._mini
        and self._images_list and (self._images_list_nb or 1) > 1
    local cur = self._images_list_cur or 1
    local nb = self._images_list_nb or 1
    if self._gallery_mode then
        -- gallery: the arrows page the grid and are its primary
        -- affordance, so they ALWAYS show here (regardless of the setting or
        -- page count) — greyed out at a single page, so the bottom bar's
        -- layout stays put instead of the toggle/close jumping around
        nav = true
        cur = self._gallery_page or 1
        nb = self:_galleryPages()
    end
    if self._close_frame then
        self._close_frame:free()
        self._close_frame = nil
    end
    -- "Navigation loops around": with more than one item, the ends wrap, so
    -- neither arrow is ever a dead end — keep both enabled.
    local loop = G_reader_settings:isTrue(NAV_LOOP_KEY) and nb > 1
    if nav then
        self._nav_prev_frame = GlimpseMoreButton:new{
            icon = _PLUGIN_DIR .. "/assets/prev.svg",
            disabled = (not loop) and cur <= 1 or nil,
        }
        self._nav_prev_frame.overlap_offset = {
            Screen:scaleBySize(16),
            self.height - self._nav_prev_frame.size - btn_inset,
        }
        table.insert(overlay, self._nav_prev_frame)
        self._nav_next_frame = GlimpseMoreButton:new{
            icon = _PLUGIN_DIR .. "/assets/next.svg",
            disabled = (not loop) and cur >= nb or nil,
        }
        self._nav_next_frame.overlap_offset = {
            image_area_w - self._nav_next_frame.size,
            self.height - self._nav_next_frame.size - btn_inset,
        }
        table.insert(overlay, self._nav_next_frame)
    end
    -- ⋯ (single-image) / Back (gallery) both live at the BOTTOM row, just
    -- left of the next/page-forward button (or in that same slot when
    -- nav buttons are off) — kept out of the top strip entirely so it
    -- never competes with KOReader's own top-of-screen menu gesture.
    if self._gallery_mode then
        -- icon-only Back (square, like the nav arrows) STACKED directly above
        -- the Next arrow — the same slot ⋯ uses in single-image mode. Off the
        -- bottom row, so the switcher can span the full width Prev→Next.
        self._close_frame = GlimpseMoreButton:new{
            icon = _PLUGIN_DIR .. "/assets/back.svg",
        }
        local size = self._close_frame.size
        self._close_frame.overlap_offset = {
            self._nav_next_frame.overlap_offset[1],
            self._nav_next_frame.overlap_offset[2] - btn_gap - size,
        }
        table.insert(overlay, self._close_frame)
    elseif self._more_frame and self:_hasQuickActions() then
        local more_size = self._more_frame:getSize()
        local more_x, more_y
        if self._nav_next_frame then
            -- ⋯ always sits to Next's LEFT on the same bottom row (never stacked
            -- above it); the pill reserves this slot too (see _pillAvailWidth)
            more_x = self._nav_next_frame.overlap_offset[1]
                - btn_gap - more_size.w
            more_y = self._nav_next_frame.overlap_offset[2]
        else
            -- nav off: ⋯ takes the bottom-right slot Next would have used
            more_x = image_area_w - more_size.w
            more_y = self.height - more_size.h - btn_inset
            if self._mini then
                -- MERGE with the card: the overlay sits inside the card's
                -- border (main_frame pads by panel_border on every edge), so
                -- push the button out by that border. Its own right and bottom
                -- borders then land ON the card's, and the pair reads as one
                -- line instead of two. Same move the mini map makes, mirrored.
                more_x = more_x + self.panel_border
                more_y = more_y + self.panel_border
            end
        end
        -- Mini Mode: white ring instead of a shadow, and only the corner that
        -- faces the image interior stays rounded. The top-right and bottom-left
        -- run into the card's right and bottom borders, and the bottom-right is
        -- the card's own corner, which _restoreCorners paints back on top.
        self._more_frame.outline = self._mini or false
        self._more_frame.square_top = (self._mini and show_zc) or false
        self._more_frame.corners = self._mini
            and { tl = not show_zc, tr = false, bl = false, br = false } or nil
        -- flush to the card's right and bottom borders, so no ring there
        self._more_frame.outline_sides = self._mini and
            { t = not show_zc, b = false, l = true, r = false } or nil
        self._more_frame.overlap_offset = { more_x, more_y }
        table.insert(overlay, self._more_frame)
    elseif self._more_frame then
        -- every Quick Action turned off: hide the ⋯ button entirely. Clear
        -- its geometry so the pill reclaims the space (the right-bound loop
        -- skips a nil overlap_offset) and a tap where it used to be can't hit
        -- a stale dimen (see onTap).
        self._more_frame.overlap_offset = nil
        self._more_frame.dimen = nil
    end
    if self._pill_frame then
        -- the Reset button and the gallery Shown/Ignored toggle are the
        -- same height as the ⋯ button, so share its bottom inset to sit on
        -- the same baseline; the shorter dots pill uses a larger inset so
        -- its CENTRE lines up with the buttons flanking it — derived from the
        -- actual heights (not a fixed guess) so it stays centred at any DPI.
        -- NB: over-fit only swaps in the tall Reset button when the −/fit/+
        -- zoom control is OFF (see _buildPill); with it on the dots stay, so
        -- key off "is the pill a button", not _isOverFit — otherwise zooming
        -- past fit would drop the still-shown dots to the bottom baseline.
        -- Mini Mode never swaps in a button: it has no Reset (see _buildPill),
        -- so its pill is always the shorter dots strip.
        local pill_is_button = self._gallery_mode
            or (self:_isOverFit() and not self._mini
                and not G_reader_settings:isTrue(ZOOMCTL_KEY))
        local bottom_inset
        if self._mini then
            -- DOCK to the card's bottom edge, like the mini map and the ⋯
            -- stack: the overlay sits inside the border, so a negative inset
            -- puts the pill's bottom line on the card's own border.
            bottom_inset = -self.panel_border
        elseif pill_is_button then
            bottom_inset = btn_inset
        else
            local pill_h = self._pill_frame:getSize().h
            bottom_inset = btn_inset
                + math.floor((GlimpseMoreButton.size - pill_h) / 2)
        end
        -- span between whatever sits on its left (the Prev button, or the
        -- left inset) and the nearest right-side chrome (⋯ / Back / Next)
        local left_bound = Screen:scaleBySize(16)
        if self._nav_prev_frame and self._nav_prev_frame.overlap_offset then
            left_bound = self._nav_prev_frame.overlap_offset[1]
                + self._nav_prev_frame.size
        end
        local right_bound = image_area_w
        for _, f in ipairs({ self._more_frame, self._close_frame,
                self._nav_next_frame }) do
            if f and f.overlap_offset then
                right_bound = math.min(right_bound, f.overlap_offset[1])
            end
        end
        -- the gallery tab switcher FILLS the span between the Prev and Next
        -- arrows (Back now stacks above Next, so nothing else shares the row);
        -- the dot pill just centres within the span
        if self._gallery_mode then
            local pill_left = self._nav_prev_frame
                and (left_bound + btn_gap) or left_bound
            -- the segmented switcher stretches to fill the span; the plain
            -- "Page X of Y" pill (books with no Ignored pile) has no setWidth
            -- and just stays left-aligned at the same spot
            if self._pill_frame.setWidth then
                -- Next always exists in the gallery (nav is forced on); leave
                -- it the same gap the other buttons keep between each other
                local switcher_right = self._nav_next_frame.overlap_offset[1] - btn_gap
                self._pill_frame:setWidth(switcher_right - pill_left)
            end
            self._pill_frame.overlap_offset = {
                pill_left, self.height - self._pill_frame:getSize().h - bottom_inset,
            }
        else
            local pill_size = self._pill_frame:getSize()
            local pill_x =
                math.floor(left_bound + (right_bound - left_bound - pill_size.w) / 2)
            if self._mini then
                -- The card docks the pill on its bottom edge, and the design
                -- centres it on the CARD, not on the span left over between the
                -- chrome. Centre it there and only slide it left when a wide
                -- pill would otherwise run under the ⋯ / zoom column.
                pill_x = math.floor((self.width - pill_size.w) / 2)
                pill_x = math.min(pill_x, right_bound - pill_size.w)
                pill_x = math.max(pill_x, 0)
            end
            self._pill_frame.overlap_offset = {
                pill_x,
                self.height - pill_size.h - bottom_inset,
            }
        end
        table.insert(overlay, self._pill_frame)
    end
    -- zoom control (−/fit/+): built once, repositioned each update; freed when
    -- turned off or in the gallery. Sits above the bottom-right button (Next
    -- when nav is on, else ⋯); its middle "fit" icon greys out at fit.
    if self._zoomctl_frame and not show_zc then
        self._zoomctl_frame:free()
        self._zoomctl_frame = nil
    end
    -- Mini Mode drops the middle "fit" zone, so the control has to be rebuilt
    -- when the mode changes (its height and zone count both differ).
    if self._zoomctl_frame and self._zoomctl_frame.no_fit ~= (self._mini or false) then
        self._zoomctl_frame:free()
        self._zoomctl_frame = nil
    end
    if show_zc then
        if not self._zoomctl_frame then
            self._zoomctl_frame = GlimpseZoomControl:new{
                no_fit = self._mini or false,
                height = GlimpseMoreButton.size * (self._mini and 2 or 3),
            }
        end
        local zc = self._zoomctl_frame
        local over_fit = self:_isOverFit()
        zc.fit_disabled = not over_fit
        zc.minus_disabled = not over_fit      -- at fit / minimum zoom
        zc.plus_disabled = self:_isAtMax()    -- can't zoom in further
        zc.inverted_zone = nil                -- clear any press flash
        local zsz = zc:getSize()
        local anchor = self._nav_next_frame
            or (self._more_frame and self._more_frame.overlap_offset
                and self._more_frame)
        local zx, zy
        if anchor and anchor.overlap_offset then
            local asz = anchor:getSize()
            zx = anchor.overlap_offset[1] + (asz.w - zsz.w) -- right-align
            zy = anchor.overlap_offset[2] - btn_gap - zsz.h
        else
            zx = image_area_w - zsz.w
            zy = self.height - zsz.h - btn_inset
            if self._mini then
                -- no ⋯ to anchor on (every Quick Action off): merge with the
                -- card's own right and bottom borders instead
                zx = zx + self.panel_border
                zy = zy + self.panel_border
            end
        end
        -- Mini Mode: white ring instead of a shadow, and merge downward into
        -- the ⋯ button — overlap by one border so the two share a single line
        -- rather than stacking two, and square the corners on that seam.
        zc.outline = self._mini or false
        -- the stack runs flush into the card's right border, so square the two
        -- corners on that edge as well (the ⋯ below does the same). The bottom
        -- is always squared in Mini Mode: it meets either the ⋯ or, with no ⋯,
        -- the card's bottom border.
        zc.square_right = self._mini or false
        zc.square_bottom = self._mini or false
        zc.merge_bottom = false
        if self._mini and self._more_frame and self._more_frame.overlap_offset then
            zy = zy + self.panel_border
            -- the control paints AFTER the ⋯ (later in the overlay), and the
            -- overlap is exactly one border, so it covers the ⋯'s top border.
            -- Drop its own bottom border and draw the faint hairline instead.
            zc.merge_bottom = true
        end
        -- flush to the card's right and bottom borders; no ring on the ⋯ seam
        zc.outline_sides = self._mini and
            { t = true, b = false, l = true, r = false } or nil
        zc.overlap_offset = { zx, zy }
        table.insert(overlay, zc)
    end
    -- bookmark identity pill, top-left, when the current item is a bookmark.
    -- Built BEFORE the caption so the caption can sit below it (both otherwise
    -- anchor top-left and the pill would fully cover the caption).
    if self._bookmark_pill_wg then
        self._bookmark_pill_wg:free()
        self._bookmark_pill_wg = nil
    end
    local inset = Screen:scaleBySize(12)
    -- Mini Mode shows no bookmark label and no caption: the card is mostly
    -- image, and a text pill over it would cover most of what it shows.
    if not self._gallery_mode and not self._mini then
        local meta = self.image_metas
            and self.image_metas[self._images_list_cur or 1]
        if meta and meta.is_bookmark
                and G_reader_settings:nilOrTrue(BOOKMARK_LABEL_KEY) then
            local label
            if meta.chapter and meta.chapter ~= "" then
                label = T(_("Page %1 (%2)"), meta.page or "?", meta.chapter)
            else
                label = T(_("Page %1"), meta.page or "?")
            end
            self._bookmark_pill_wg = GlimpseBookmarkPill:new{
                text = label,
                icon = _PLUGIN_DIR .. "/assets/bookmark.svg",
                max_width = image_area_w - 2 * inset,
            }
            self._bookmark_pill_wg.overlap_offset = { inset, inset }
            table.insert(overlay, self._bookmark_pill_wg)
        end
    end
    -- caption overlay, top-left on the image (toggleable, on by default). When a
    -- bookmark pill is also shown, the caption sits just below it so the two do
    -- not overlap (the mirror pass only flips x, so this stays below on any side).
    if self._caption_wg then
        self._caption_wg:free()
        self._caption_wg = nil
    end
    if G_reader_settings:nilOrTrue(CAPTIONS_KEY) and not self._gallery_mode
            and not self._mini then
        local meta = self.image_metas
            and self.image_metas[self._images_list_cur or 1]
        local caption = meta and meta.caption
        if caption and caption ~= "" then
            self._caption_wg = GlimpseCaption:new{
                text = caption,
                max_width = image_area_w - 2 * inset,
            }
            local cap_y = inset
            if self._bookmark_pill_wg then
                cap_y = inset + self._bookmark_pill_wg:getSize().h
                    + Screen:scaleBySize(6)
            end
            self._caption_wg.overlap_offset = { inset, cap_y }
            table.insert(overlay, self._caption_wg)
        end
    end
    -- Right-side layout: the whole chrome is positioned above as if the drawer
    -- were on the left (prev arrow at the left inset, next/⋯ at the right edge,
    -- caption top-left, the image_right_gap keeping chrome clear of the rounded
    -- edge). Mirror every overlaid element's x within the content width in one
    -- pass, so the flush-edge chrome lands on the (now-right) screen edge and
    -- the rounded-edge chrome keeps its gap on the (now-left) inner edge. The
    -- image layer itself is symmetric (centred fit) and needs no mirroring.
    if self._on_right then
        for _, wdg in ipairs(overlay) do
            local off = wdg.overlap_offset
            -- The bookmark pill always sits at the top-left, on either side (like
            -- the design), so it is NOT mirrored. Everything else mirrors.
            if off and wdg ~= self._bookmark_pill_wg then
                local ok, sz = pcall(wdg.getSize, wdg)
                local ww = (ok and sz and sz.w) or 0
                off[1] = self.width - off[1] - ww
            end
        end
        -- The prev/next arrows are chevrons (‹ back, › forward): their DIRECTION
        -- is universal, so keep ‹ on the left and › on the right. The mirror
        -- above put ‹ at the (now-right) flush edge and › at the inner edge —
        -- swap their positions back so the arrows read correctly. ⋯ (stacked
        -- above the inner-edge arrow) and the pill stay mirrored.
        local pf, nf = self._nav_prev_frame, self._nav_next_frame
        if pf and pf.overlap_offset and nf and nf.overlap_offset then
            pf.overlap_offset, nf.overlap_offset = nf.overlap_offset, pf.overlap_offset
        end
    end
    -- mini map (Quick Action, off by default): built AFTER the right-side mirror
    -- pass so it works in final coordinates — it docks against the zoom control's
    -- resolved position and squares the shared corners (see _buildMiniMap). Also
    -- refreshed on the zoom light path, since it appears and disappears as the
    -- zoom crosses the fitted view.
    -- Mini Mode drag grip: top-right corner of the card, inset a few pixels off
    -- both edges. Added after the mirror pass (which never runs in Mini Mode) so
    -- its rect is already final for the hit test in onHold.
    if self._grip_frame then
        self._grip_frame:free()
        self._grip_frame = nil
    end
    if self._mini then
        self._grip_frame = GlimpseDragGrip:new{}
        local gs = self._grip_frame:getSize()
        self._grip_frame.overlap_offset = {
            self.width - gs.w - self.mini_grip_inset,
            self.mini_grip_inset,
        }
        table.insert(overlay, self._grip_frame)
    end
    self:_buildMiniMap()
    table.insert(self.frame_elements, overlay)
    self.frame_elements:resetLayout()

    -- main_frame is a transparent full-height column pinned to one screen edge;
    -- the drawer body (white, black border, rounded corners on the inner edge)
    -- and its gradient shadow are painted by the _paintPanel hook, since
    -- FrameContainer supports neither per-corner radii nor translucency. The
    -- border padding is on the INNER edge (right for a left drawer, left for a
    -- right drawer); the outer edge is flush.
    self.main_frame.background = nil
    self.main_frame.radius = nil
    self.main_frame.bordersize = 0
    self.main_frame.padding = 0
    -- Border padding on the three non-flush edges; the outer (screen) edge —
    -- named by self._place — is flush and borderless. Side panels also carry the
    -- optional vgap on their top/bottom (currently 0).
    local b = self.panel_border
    if self._mini then
        -- floating card: border on every edge
        self.main_frame.padding_left = b
        self.main_frame.padding_right = b
        self.main_frame.padding_top = b
        self.main_frame.padding_bottom = b
    elseif self._horizontal then
        self.main_frame.padding_left = b
        self.main_frame.padding_right = b
        self.main_frame.padding_top = self._place == "top" and 0 or b
        self.main_frame.padding_bottom = self._place == "bottom" and 0 or b
    else
        self.main_frame.padding_left = self._on_right and b or 0
        self.main_frame.padding_right = self._on_right and 0 or b
        self.main_frame.padding_top = self.panel_vgap + b
        self.main_frame.padding_bottom = self.panel_vgap + b
    end
    -- anchor the drawer to the chosen screen edge (every update, since the
    -- placement can change): a WidgetContainer with align=nil paints its child at
    -- its dimen origin, so offset that origin to the far edge for a right panel or
    -- a bottom band.
    self[1].align = nil
    local SW, SH = Screen:getWidth(), Screen:getHeight()
    if self._mini then
        -- Free-floating card: the saved ratios name a point in the free travel
        -- (screen minus card), so the card always lands fully on-screen even
        -- after a rotation. Keep the resolved pixel origin for the drag math.
        local rx, ry = _miniPos()
        local mx = math.floor((SW - self._panel_w) * rx + 0.5)
        local my = math.floor((SH - self._panel_h) * ry + 0.5)
        self._mini_x, self._mini_y = mx, my
        self[1].dimen = Geom:new{ x = mx, y = my,
            w = self._panel_w, h = self._panel_h }
    elseif self._place == "right" then
        self[1].dimen = Geom:new{ x = SW - self._panel_w, y = 0,
            w = self._panel_w, h = SH }
    elseif self._place == "top" then
        self[1].dimen = Geom:new{ x = 0, y = 0, w = SW, h = self._panel_h }
    elseif self._place == "bottom" then
        self[1].dimen = Geom:new{ x = 0, y = SH - self._panel_h,
            w = SW, h = self._panel_h }
    else -- left
        self[1].dimen = Geom:new{ x = 0, y = 0, w = SW, h = SH }
    end
    if not self._panel_paint_hooked then
        self._panel_paint_hooked = true
        local orig_paintTo = self.main_frame.paintTo
        local viewer = self
        self.main_frame.paintTo = function(frame, bb, x, y)
            viewer:_paintPanel(bb, x, y)
            orig_paintTo(frame, bb, x, y)
            viewer:_paintMiniBorder(bb, x, y)
            viewer:_restoreCorners(bb, x, y)
        end
    end

    -- Refresh policy (e-ink speed): the gradient shadow right of the panel
    -- only changes on open/close — and those paths refresh the full band
    -- themselves (showViewer/onCloseWidget) — so updates only refresh the
    -- drawer itself. Zoom/pan steps additionally skip dithering: dithered
    -- refreshes are slow and mid-gesture frames don't need the quality;
    -- stable content (open, image switch, back-to-fit) stays dithered.
    local wfm_mode = Device:hasKaleidoWfm() and "partial" or "ui"
    local fast = self._fast_refresh
    self._fast_refresh = nil
    -- Image switch: hard-clear this (panel-only) region so the previous
    -- image's ink doesn't ghost through the new one. The plain "ui"/"partial"
    -- waveforms skip the black→white→black clear cycle, so the old image
    -- lingers. We use "full" (not "flashui") on purpose: on Kobo "flashui"
    -- resolves to the AUTO waveform (the driver picks a light/fast flash that
    -- leaves residue, worst on the big fills — the black Night-Mode card),
    -- whereas "full" is true GC16, the full 16-level clearing waveform, and
    -- is the mode the EPDC waits to *settle* between consecutive updates so
    -- rapid switches don't accumulate ghosts. It stays region-limited (a Geom
    -- is always passed below), so only the drawer clears, never the whole
    -- screen; zoom/pan steps (fast) stay flashless. Consumed before the
    -- suppress return so an open-time switch never leaves the flag dangling.
    local flash_switch = self._flash_switch
    self._flash_switch = nil
    -- "Fast image switching" (Advanced, ON by default): flashless partial
    -- refresh on switch. Turning it OFF restores the clean full (GC16) clear,
    -- which scrubs the previous image so detailed maps can't ghost through.
    if flash_switch and not fast
            and not G_reader_settings:nilOrTrue(FAST_SWITCH_KEY) then
        wfm_mode = "full"
    end
    self.dithered = not fast
    -- Light image switch (default on via "Fast image switching"): the chrome is
    -- freshly rebuilt above (pill, nav state, caption, bookmark pill all
    -- correct) and the neighbour bitmap is already decoded (see
    -- _prefetchNeighbors), so skip the slow dithered whole-drawer refresh and
    -- repaint just the content overlay with a non-dithered, image-region
    -- refresh — the same fast path zoom uses. Turning the setting OFF falls
    -- through to the clean dithered clear below (wfm_mode already "full" then).
    local switching = self._switching
    self._switching = nil
    if switching and not self._gallery_mode and not self._suppress_refresh
            and not self._full_band_refresh
            and self._overlay and self._image_layer
            and G_reader_settings:nilOrTrue(FAST_SWITCH_KEY) then
        self:_repaintOverlayFast(wfm_mode)
        return
    end
    if self._suppress_refresh then
        -- showViewer builds the full initial state (remembered image,
        -- restored zoom) before showing, then refreshes once
        return
    end
    -- Content-changing transitions (gallery enter/exit, tab switch) repaint the
    -- shadow and refresh its WHOLE band, like open/close — otherwise the band,
    -- which an interior update deliberately leaves alone, can be left half-wiped
    -- by a later promoted e-ink refresh (very visible on the right layout, where
    -- the shadow falls toward screen-centre rather than off the far edge). The
    -- numeric alpha repaints the page under the band first, so the shadow
    -- re-blend stays accumulation-free (same contract as open).
    local full_band = self._full_band_refresh
    self._full_band_refresh = nil
    if full_band then
        -- Gallery enter/exit/tab switch: same drawer footprint, so only the drawer
        -- needs repainting; its numeric alpha repaints the page beneath, and the
        -- region is the drawer + its shadow band. (A Layout change that MOVES the
        -- drawer to a new placement does NOT come through here — it close+reopens,
        -- see _showLayoutDialog, because an in-place refresh can't reliably clear
        -- the strip the old drawer vacated.)
        UIManager:setDirty(self, function()
            if not self.main_frame.dimen then return end
            local d = self:_growForShadow(self.main_frame.dimen:combine(orig_dimen))
            return wfm_mode, d, not fast
        end)
        return
    end
    -- Interior update: neither the shadow nor the page below changes, so
    -- skip both the below-repaint (the numeric alpha makes setDirty flag
    -- every window under us dirty — repainting the whole book page for a
    -- zoom step) and the shadow re-blend (blending over its own previous
    -- output would accumulate darkness). The two must always travel
    -- together: whenever the shadow DOES re-blend, the page below must
    -- have been repainted first.
    self._skip_shadow_paint = true
    local alpha = self.alpha
    -- false, not nil: alpha is a CLASS field, and nil'ing the instance
    -- slot would just fall back to the class default via the metatable
    self.alpha = false
    UIManager:setDirty(self, function()
        -- Guard a teardown race: a swipe's refresh is deferred to the next
        -- paint tick, so an immediate close can clear main_frame.dimen before
        -- this runs. Nil mode makes UIManager drop the (now meaningless)
        -- refresh instead of indexing a nil dimen.
        if not self.main_frame.dimen then return end
        return wfm_mode, self.main_frame.dimen:combine(orig_dimen), not fast
    end)
    self.alpha = alpha
end

-- Paints the drawer at (x, y): first the dithered dot-pattern shadow
-- (pure black stipple fading rightwards, blended over the live page),
-- then the panel body from a cached stencil — opaque white with a
-- black border, anti-aliased rounded corners on the right side only,
-- transparent corner notches. Blending is safe against accumulation
-- because self.alpha makes UIManager repaint the windows below us
-- first (see the class comment).
-- Corner radius in play. The floating Mini Mode card rounds all FOUR corners
-- with its own smaller radius; the edge drawer rounds only the two at the ends
-- of its inner edge. Everything that walks corners reads this.
function GlimpseViewer:_cornerRadius()
    return self._mini and self.mini_radius or self.panel_radius
end

-- How far the Mini Mode card's shadow reaches beyond the card on EVERY side.
-- The shadow is biased DOWNWARD by soff (the distance field is centred on a card
-- shifted down), so its longest reach is mini_shadow + soff, below the card. The
-- stencil and the refresh region both size off this.
-- Shadow reach for the CURRENT mode. Every caller goes through this: the
-- stencil, the padding around it and the refresh region must agree, or the
-- shadow is clipped or leaves a dirty band behind when the card moves.
function GlimpseViewer:_miniShadowReach()
    if Screen.night_mode then
        return math.floor(self.mini_shadow * self.mini_shadow_night + 0.5)
    end
    return self.mini_shadow
end

function GlimpseViewer:_miniShadowPad()
    return self:_miniShadowReach() + self:_miniShadowOffset()
end

-- How far DOWN the shadow's distance field is biased. Kept small: at half the
-- reach the ring above the card collapsed into a hard line against the border
-- with no gradient left. The band above is mini_shadow - this, the band below
-- mini_shadow + this.
function GlimpseViewer:_miniShadowOffset()
    return math.floor(self:_miniShadowReach() * self.mini_shadow_bias + 0.5)
end

-- Mini Mode card paint. The drawer's directional gradient assumes one inner
-- edge facing the page; a free-floating card has four, so it gets its own soft
-- drop shadow cast on all sides (biased downward like the design) and a body
-- stencil bordered and rounded on every edge. Kept separate from _paintPanel so
-- the drawer path stays exactly as it was.
function GlimpseViewer:_paintMiniCard(bb, x, y)
    local w, h = self._panel_w, self._panel_h
    -- Same night/inverse reasoning as _paintPanel: paint logical (day) colors
    -- and let the panel or KOReader invert, except on SW-invert non-Android
    -- where we flag-match so the C blitter copies the stencil raw.
    local night = Screen.night_mode
    local inv = bb.getInverse and bb:getInverse() == 1
    local render_inv = inv
        and not (night and Device.isAndroid and Device:isAndroid())
    local skey = tostring(night) .. tostring(render_inv) .. "mini"
    local shadow_disabled = G_reader_settings:isTrue(SHADOW_KEY)
    local s = self:_miniShadowReach()

    -- Soft drop shadow: a dithered ring around the card (the interior stays
    -- transparent — the card body paints over it). Density falls off
    -- quadratically with distance from the card edge. Biased down by soff, so
    -- the card reads as lifted off the page rather than outlined. The ring must
    -- TOUCH the card on every side: shifting the field the wrong way leaves a
    -- clean gap between the card's top border and the start of the shadow.
    local soff = self:_miniShadowOffset()
    local pad = self:_miniShadowPad()          -- = s + soff, room on every side
    local sw_, sh_ = w + 2 * pad, h + 2 * pad
    if not shadow_disabled and (not self._mini_shadow_bb
            or self._mini_shadow_bb:getWidth() ~= sw_
            or self._mini_shadow_bb:getHeight() ~= sh_
            or self._mini_shadow_key ~= skey) then
        if self._mini_shadow_bb then self._mini_shadow_bb:free() end
        self._mini_shadow_key = skey
        self._mini_shadow_bb = Blitbuffer.new(sw_, sh_, Blitbuffer.TYPE_BBRGB32)
        local sv = render_inv and 0x00 or (night and 0xFF or 0x00)
        local peak = night and 1.0 or 0.8
        -- Distance to the ROUNDED card, not to its bounding rectangle: the
        -- standard rounded-box distance. With half-extents (hw, hh) and radius
        -- rr, q = |p - centre| - (half-extents - rr); outside the box the
        -- distance is |max(q,0)| + min(max(qx,qy),0) - rr. Measuring from the
        -- plain rectangle instead left square shadow corners poking past the
        -- card's rounded ones.
        local hw, hh = w / 2, h / 2
        local rr = math.min(self.mini_radius, hw, hh)
        -- The card sits at (pad, pad) in the stencil. TWO distances per pixel:
        --   d0, measured from the card itself, gates the ring — so the shadow
        --        starts at the card's border on every side, with no gap;
        --   d,  measured from a copy of the card shifted DOWN by soff, sets the
        --        density — so more of the shadow falls below.
        -- Using the shifted distance for BOTH left a soff-wide clean gap under
        -- the card, exactly as wide as the border.
        local ccx, cy0 = pad + hw, pad + hh
        local ccy = cy0 + soff
        for py2 = 0, sh_ - 1 do
            local qy0 = math.abs(py2 + 0.5 - cy0) - (hh - rr)
            local qy = math.abs(py2 + 0.5 - ccy) - (hh - rr)
            for px2 = 0, sw_ - 1 do
                local qx = math.abs(px2 + 0.5 - ccx) - (hw - rr)
                local mx = math.max(qx, 0)
                local m0 = math.max(qy0, 0)
                local d0 = math.sqrt(mx * mx + m0 * m0)
                    + math.min(math.max(qx, qy0), 0) - rr
                -- inside the card: leave the pixel at the buffer's zero alpha
                if d0 > 0 then
                    local my = math.max(qy, 0)
                    local d = math.sqrt(mx * mx + my * my)
                        + math.min(math.max(qx, qy), 0) - rr
                    if d <= s then
                        local t = 1 - math.max(d, 0) / s
                        local level = peak * t * t * 255
                        local threshold =
                            (SHADOW_BAYER8[(px2 % 8) + 1][(py2 % 8) + 1] + 0.5) * 4
                        if level > threshold then
                            self._mini_shadow_bb:setPixel(px2, py2,
                                Blitbuffer.ColorRGB32(sv, sv, sv, 255))
                        end
                    end
                end
            end
        end
        self._mini_shadow_bb:setInverse(render_inv and 1 or 0)
    end
    local skip_shadow = self._skip_shadow_paint
    self._skip_shadow_paint = nil
    if not skip_shadow and not shadow_disabled then
        bb:alphablitFrom(self._mini_shadow_bb, x - pad, y - pad, 0, 0, sw_, sh_)
    end

    -- Under-corner snapshots, same contract as the drawer: the arcs carry
    -- partial alpha and are not idempotent, so keep a pristine copy of what
    -- sits under each of the four corner squares.
    local r = self:_cornerRadius()
    local geo = self:_cornerGeom(x, y)
    local n = #geo
    if self._under_corner_bbs and (self._under_corner_r ~= r
            or #self._under_corner_bbs ~= n) then
        for _, b in ipairs(self._under_corner_bbs) do b:free() end
        self._under_corner_bbs = nil
    end
    if not self._under_corner_bbs then
        self._under_corner_bbs = {}
        for k = 1, n do
            self._under_corner_bbs[k] = Blitbuffer.new(r, r, Blitbuffer.TYPE_BBRGB32)
        end
        self._under_corner_r = r
    end
    local ucb = self._under_corner_bbs
    for k = 1, n do
        if skip_shadow then
            bb:blitFrom(ucb[k], geo[k][1], geo[k][2], 0, 0, r, r)
        else
            ucb[k]:setInverse(render_inv and 1 or 0)
            ucb[k]:blitFrom(bb, 0, 0, geo[k][1], geo[k][2], r, r)
        end
    end

    -- Card body: white (logical) fill, border on all four edges, four AA arcs.
    if not self._mini_card_bb or self._mini_card_bb:getWidth() ~= w
            or self._mini_card_bb:getHeight() ~= h
            or self._mini_card_key ~= skey then
        if self._mini_card_bb then self._mini_card_bb:free() end
        self._mini_card_key = skey
        self._mini_card_bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
        local body = render_inv and 0x00 or 0xFF
        local edge = render_inv and 0xFF or 0x00
        local c_body = Blitbuffer.ColorRGB32(body, body, body, 0xFF)
        local c_edge = Blitbuffer.ColorRGB32(edge, edge, edge, 0xFF)
        local bw = self.panel_border
        self._mini_card_bb:paintRectRGB32(0, 0, w, h, c_body)
        self._mini_card_bb:paintRectRGB32(0, 0, w, bw, c_edge)
        self._mini_card_bb:paintRectRGB32(0, h - bw, w, bw, c_edge)
        self._mini_card_bb:paintRectRGB32(0, 0, bw, h, c_edge)
        self._mini_card_bb:paintRectRGB32(w - bw, 0, bw, h, c_edge)
        local corners = {
            { cx = r,     cy = r,     xd = -1, yd = -1 },
            { cx = w - r, cy = r,     xd = 1,  yd = -1 },
            { cx = r,     cy = h - r, xd = -1, yd = 1  },
            { cx = w - r, cy = h - r, xd = 1,  yd = 1  },
        }
        for _, c in ipairs(corners) do
            local sq_x = c.xd > 0 and c.cx or (c.cx - r)
            local sq_y = c.yd > 0 and c.cy or (c.cy - r)
            for px2 = sq_x, sq_x + r - 1 do
                for py2 = sq_y, sq_y + r - 1 do
                    local fx, fy = px2 + 0.5, py2 + 0.5
                    local d = math.sqrt((fx - c.cx) ^ 2 + (fy - c.cy) ^ 2)
                    local cov = math.min(math.max(r - d + 0.5, 0), 1)
                    local t_in = math.min(math.max((r - bw) - d + 0.5, 0), 1)
                    local g = math.floor(edge + t_in * (body - edge) + 0.5)
                    self._mini_card_bb:setPixel(px2, py2,
                        Blitbuffer.ColorRGB32(g, g, g,
                            math.floor(cov * 255 + 0.5)))
                end
            end
        end
        self._mini_card_bb:setInverse(render_inv and 1 or 0)
    end
    bb:alphablitFrom(self._mini_card_bb, x, y, 0, 0, w, h)
    self:_saveCorners(bb, x, y)
end

-- The card's black border, repainted AFTER the children. The corner chrome runs
-- flush into the border, and its white ring is one ring WIDER than the widget —
-- so the ring spills onto the border (above the zoom control's top-right, left
-- of the ⋯ button's bottom-left) and eats a bite out of it. Drawing the four
-- straight edges again on top restores an unbroken frame. The four corner arcs
-- are handled by _restoreCorners, which runs right after this.
function GlimpseViewer:_paintMiniBorder(bb, x, y)
    if not self._mini then return end
    local w, h = self._panel_w, self._panel_h
    local r = self:_cornerRadius()
    local night = Screen.night_mode
    local inv = bb.getInverse and bb:getInverse() == 1
    local render_inv = inv
        and not (night and Device.isAndroid and Device:isAndroid())
    local edge = render_inv and 0xFF or 0x00
    local bw = self.panel_border
    -- straight runs only: skip the corner squares, whose arcs _restoreCorners
    -- blends back with per-pixel alpha
    local mid_w, mid_h = w - 2 * r, h - 2 * r
    -- Blit flag-matched stencils instead of calling bb:paintRect. In SW-invert
    -- night mode the framebuffer carries inverse=1, and paintRect's C fast path
    -- (BB_fill_rect) writes the value RAW — it never applies the inversion the
    -- Lua path does. So the white edge reached the screen as black and the card
    -- lost its frame in night mode: only the four corner arcs stayed white,
    -- because _paintMiniCard blits THEM from a buffer whose inverse flag
    -- matches. A blit between two buffers whose flags agree is a raw copy on
    -- either path, so the colour survives. Cached: two tiny buffers per shape.
    local key = table.concat({ mid_w, mid_h, bw, edge,
        render_inv and 1 or 0 }, ":")
    if self._mini_edge_key ~= key then
        for _, k in ipairs({ "_mini_edge_h", "_mini_edge_v" }) do
            if self[k] then self[k]:free(); self[k] = nil end
        end
        local c_edge = Blitbuffer.ColorRGB32(edge, edge, edge, 0xFF)
        if mid_w > 0 and bw > 0 then
            local b = Blitbuffer.new(mid_w, bw, Blitbuffer.TYPE_BBRGB32)
            b:paintRectRGB32(0, 0, mid_w, bw, c_edge)
            b:setInverse(render_inv and 1 or 0)
            self._mini_edge_h = b
        end
        if mid_h > 0 and bw > 0 then
            local b = Blitbuffer.new(bw, mid_h, Blitbuffer.TYPE_BBRGB32)
            b:paintRectRGB32(0, 0, bw, mid_h, c_edge)
            b:setInverse(render_inv and 1 or 0)
            self._mini_edge_v = b
        end
        self._mini_edge_key = key
    end
    local eh, ev = self._mini_edge_h, self._mini_edge_v
    if eh then
        bb:blitFrom(eh, x + r, y, 0, 0, mid_w, bw)
        bb:blitFrom(eh, x + r, y + h - bw, 0, 0, mid_w, bw)
    end
    if ev then
        bb:blitFrom(ev, x, y + r, 0, 0, bw, mid_h)
        bb:blitFrom(ev, x + w - bw, y + r, 0, 0, bw, mid_h)
    end
end

function GlimpseViewer:_paintPanel(bb, x, y)
    if self._mini then return self:_paintMiniCard(bb, x, y) end
    local w, h = self._panel_w, self._panel_h
    local py = y + self.panel_vgap
    -- Right-side layout mirrors the panel horizontally: the border and rounded
    -- corners move to the LEFT (inner) edge and the shadow casts leftwards.
    local on_right = self._on_right
    -- Night mode comes in two flavors:
    --   * HW invert (real e-ink panels mostly): the fb flag stays 0 and
    --     the panel inverts its output — paint the LOGICAL (day-polarity)
    --     colors and the hardware turns them into the night look.
    --   * SW invert (emulator, some devices): the fb's inverse flag is
    --     set, which makes every mismatched-flag blit fall back to the
    --     per-pixel Lua blitter (crushingly slow for our full-height
    --     stencils) AND write pre-inverted. So in that case paint the
    --     stencils with the final night colors raw and setInverse(1) on
    --     them: with matching flags the C blitter runs and copies them
    --     as-is — same pixels on screen, at C speed.
    -- Night design in both: black card, white hairline edge, dark shadow
    -- (stronger/wider than day so it reads on black).
    local night = Screen.night_mode
    local inv = bb.getInverse and bb:getInverse() == 1
    -- SW-invert night mode (Android/Boox): KOReader inverts the framebuffer
    -- when compositing our buffers onto it. Flag-matching our stencils to that
    -- inverse flag makes the C blitter copy them RAW, BYPASSING that inversion
    -- — which left the whole drawer white in dark mode (issue #9). So in that
    -- case DON'T flag-match: keep the stencils in logical/day polarity and let
    -- KOReader invert them exactly like it does every stock widget. On HW-
    -- invert panels the fb flag is already 0, so render_inv == inv == false and
    -- nothing changes there.
    local render_inv = inv
        and not (night and Device.isAndroid and Device:isAndroid())
    -- placement is baked into the cached stencils (border/corner/gradient sides
    -- and axis), so changing Layout must rebuild them
    local skey = tostring(night) .. tostring(render_inv) .. self._place
    -- Advanced → Disable shadow: skip the gradient entirely. The dithered
    -- shadow is the main e-ink ghost source, so some users prefer it off.
    local shadow_disabled = G_reader_settings:isTrue(SHADOW_KEY)

    -- shadow: cached DOT-PATTERN stencil (ordered/Bayer dithering, not a
    -- true alpha gradient — see SHADOW_BAYER8 above), density peak → 0
    -- across shadow_width, starting shadow_overlap left of the panel edge
    -- (that part only shows through the rounded corner notches); full
    -- screen height.
    local shadow_h = h + 2 * self.panel_vgap
    -- logical shadow color is white in night (inverts to dark); with the
    -- SW-invert flag set we store the final dark value directly instead
    local sv = render_inv and 0x00 or (night and 0xFF or 0x00)
    local speak = night and 1.0 or 0.5
    -- night mode gets a wider gradient so it reaches further onto the page
    -- (user tuning 2026-07-22: 2x read as reaching too far, 1.25x as too
    -- narrow — splitting the difference)
    local swidth = night and math.floor(self.shadow_width * 1.5 + 0.5) or self.shadow_width
    -- Shadow axis: side panels cast the gradient sideways (buffer swidth wide ×
    -- full height); top/bottom bands cast it vertically (buffer full width ×
    -- swidth tall — the transpose). The peak (depth i=0) sits at the inner edge
    -- and fades toward the page; the "far" placements (right panel, bottom band)
    -- mirror the depth axis so the peak lands against the inner edge.
    local mirror_far = self._on_right or self._place == "bottom"
    local free_len = self._horizontal and w or shadow_h
    local exp_bw = self._horizontal and free_len or swidth
    local exp_bh = self._horizontal and swidth or free_len
    if not shadow_disabled and (not self._shadow_bb
            or self._shadow_bb:getWidth() ~= exp_bw
            or self._shadow_bb:getHeight() ~= exp_bh
            or self._shadow_night ~= skey) then
        if self._shadow_bb then self._shadow_bb:free() end
        self._shadow_night = skey
        self._shadow_bb = Blitbuffer.new(exp_bw, exp_bh,
            Blitbuffer.TYPE_BBRGB32)
        local function origFrac(tt)
            if night then
                -- night: hold most of the darkness through the left half
                -- (a strong contact band that reads as "above the page"),
                -- then fall off quadratically so the right half is much
                -- lighter than a straight ramp; continuous at t = 0.5
                return tt < 0.5 and (1 - 0.8 * tt)
                    or 0.6 * (1 - (tt - 0.5) * 2) ^ 2
            else
                return 1 - tt
            end
        end
        -- BOOSTED NEAR-EDGE ZONE (2026-07-22, corrected twice same day):
        -- the first `shadow_overlap` columns (t < vis0) are painted OVER
        -- by the panel body along every straight edge — only the small
        -- rounded-corner notches ever expose them — so a boost anchored
        -- to t=0 (1st attempt) was invisible for ~95% of the panel's
        -- height. Anchoring to vis0 instead (2nd attempt) fixed
        -- visibility but introduced a real seam: it jumped straight to
        -- `peak_level` AT vis0, discontinuous with whatever origFrac(t)
        -- was doing just below vis0 — invisible along a straight edge
        -- (the panel itself covers t < vis0 there) but the corner's
        -- notch exposes BOTH sides of that jump within one small curved
        -- area, so it read as a hard block breaking the curve instead of
        -- following it ("the dithering missed the rounding of the
        -- corner"). Fixed by boosting with a smooth bump added ON TOP OF
        -- the untouched curve — continuous everywhere, including t <
        -- vis0, so whatever the corner exposes always tapers smoothly,
        -- no matter how much of the buffer that turns out to be.
        local vis0 = self.shadow_overlap / swidth
        local peak_level = night and 1.0 or 0.62
        -- how far the boost tapers back to the plain curve on the VISIBLE
        -- (page) side of the panel edge
        local bump_width = 0.18
        for i = 0, swidth - 1 do
            local t = (i + 0.5) / swidth
            local orig_level = speak * origFrac(t)
            -- boost = a bump peaking at peak_level right at the panel edge
            -- (vis0). LEFT of the edge (t <= vis0) it stays FLAT at the peak:
            -- that region is hidden under the opaque panel along straight
            -- edges and only ever shows through the rounded-corner notches,
            -- where a solid dark band that runs back under the panel reads
            -- as the shadow continuing UNDER the overlay (the illusion the
            -- user wanted). RIGHT of the edge it tapers to the plain curve
            -- over bump_width via a raised cosine. Both pieces meet at vis0
            -- at exactly peak_level with slope ~0, so the whole curve is
            -- seamless — a discontinuity here is what broke the corner in
            -- v0.1.13 (the notch exposes both sides of the edge at once).
            local bump
            if t <= vis0 then
                bump = 1
            else
                local dist = (t - vis0) / bump_width
                bump = dist < 1 and 0.5 * (1 + math.cos(math.pi * dist)) or 0
            end
            -- desired LOCAL darkness at this column, 0..255 — compared
            -- against the tiled Bayer matrix per-pixel below rather than
            -- written as a per-pixel alpha, so the result is always fully
            -- opaque or fully transparent (a dot, or no dot)
            local level = (orig_level + bump * (peak_level - orig_level)) * 255
            local col = (i % 8) + 1
            -- depth i runs peak (inner edge) → fade. A "far" placement mirrors
            -- the depth so the peak lands at the buffer edge blitted against the
            -- panel's inner edge. For a band the depth is the ROW axis and the
            -- free axis is the buffer's columns (the transpose).
            local di = mirror_far and (swidth - 1 - i) or i
            for j = 0, free_len - 1 do
                local threshold = (SHADOW_BAYER8[col][(j % 8) + 1] + 0.5) * 4
                local a = level > threshold and 255 or 0
                local sc = Blitbuffer.ColorRGB32(sv, sv, sv, a)
                if self._horizontal then
                    self._shadow_bb:setPixel(j, di, sc)
                else
                    self._shadow_bb:setPixel(di, j, sc)
                end
            end
        end
        self._shadow_bb:setInverse(render_inv and 1 or 0)
    end
    -- consumed by interior updates (see update()): the page under the
    -- shadow wasn't repainted, so blending again would accumulate
    local skip_shadow = self._skip_shadow_paint
    self._skip_shadow_paint = nil
    if not skip_shadow and not shadow_disabled then
        -- blit the gradient at the inner edge, its first shadow_overlap of depth
        -- hidden under the panel and the rest cast onto the page:
        --   left panel   → right of the panel's right edge
        --   right panel  → left of the panel's left edge
        --   top band     → below the band's bottom edge
        --   bottom band  → above the band's top edge
        local ov = self.shadow_overlap
        if self._horizontal then
            local sy = (self._place == "top") and (y + h - ov)
                or (y + ov - swidth)
            bb:alphablitFrom(self._shadow_bb, x, sy, 0, 0, w, swidth)
        else
            local sx = on_right and (x + ov - swidth) or (x + w - ov)
            bb:alphablitFrom(self._shadow_bb, sx, y, 0, 0, swidth, shadow_h)
        end
    end

    -- Under-corner snapshots: the panel stencil's arc pixels carry
    -- partial alpha (anti-aliasing), so unlike the opaque body they are
    -- NOT idempotent to re-blend. On a full paint (below just painted,
    -- shadow just blended) save the pristine background under the two
    -- corner squares; on skip-paints restore it first, so every interior
    -- repaint blends the arcs over the same pixels instead of slowly
    -- eating the AA against the page.
    local cr = self.panel_radius
    local cpy = y + self.panel_vgap
    -- Leaving Mini Mode leaves four cached squares at the card's radius behind:
    -- rebuild whenever the radius or the count no longer matches this path.
    if self._under_corner_bbs and (self._under_corner_r ~= cr
            or #self._under_corner_bbs ~= 2) then
        for _, b in ipairs(self._under_corner_bbs) do b:free() end
        self._under_corner_bbs = nil
    end
    if not self._under_corner_bbs then
        self._under_corner_bbs = {
            Blitbuffer.new(cr, cr, Blitbuffer.TYPE_BBRGB32),
            Blitbuffer.new(cr, cr, Blitbuffer.TYPE_BBRGB32),
        }
        self._under_corner_r = cr
    end
    local ucb = self._under_corner_bbs
    -- the two rounded corners sit at the ends of the inner edge (see _cornerGeom)
    local ugeo = self:_cornerGeom(x, cpy)
    if skip_shadow then
        bb:blitFrom(ucb[1], ugeo[1][1], ugeo[1][2], 0, 0, cr, cr)
        bb:blitFrom(ucb[2], ugeo[2][1], ugeo[2][2], 0, 0, cr, cr)
    else
        -- match the fb's inverse flag so these copies run on the C blitter
        ucb[1]:setInverse(render_inv and 1 or 0)
        ucb[2]:setInverse(render_inv and 1 or 0)
        ucb[1]:blitFrom(bb, 0, 0, ugeo[1][1], ugeo[1][2], cr, cr)
        ucb[2]:blitFrom(bb, 0, 0, ugeo[2][1], ugeo[2][2], cr, cr)
    end

    if not self._panel_bb or self._panel_bb:getWidth() ~= w
            or self._panel_bb:getHeight() ~= h or self._panel_night ~= skey then
        if self._panel_bb then
            self._panel_bb:free()
        end
        self._panel_night = skey
        self._panel_bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
        -- Logical colors: white body, black edge — the night inversion
        -- (HW panel or SW flag) turns them into a black card with a white
        -- hairline edge. With the SW-invert flag set we store the final
        -- values raw instead (flag-matched below for the C blitter).
        -- NB: screen:shot()/getPixel un-invert reads, so night shots show
        -- LOGICAL values, not the displayed ones.
        local body = render_inv and 0x00 or 0xFF     -- card background
        local edge = render_inv and 0xFF or 0x00     -- border
        local c_body = Blitbuffer.ColorRGB32(body, body, body, 0xFF)
        local c_edge = Blitbuffer.ColorRGB32(edge, edge, edge, 0xFF)
        -- night edge is a hairline: thinner than the day border but at
        -- least 2px so it doesn't vanish on high-dpi devices; the layout
        -- keeps panel_border so the image doesn't shift
        local bw = night and math.max(2, Screen:scaleBySize(1))
            or self.panel_border
        local r = self.panel_radius
        -- border on the three non-flush edges: everything except the outer edge
        -- named by self._place, which is flush with the screen edge.
        self._panel_bb:paintRectRGB32(0, 0, w, h, c_body)
        if self._place ~= "top" then
            self._panel_bb:paintRectRGB32(0, 0, w, bw, c_edge)
        end
        if self._place ~= "bottom" then
            self._panel_bb:paintRectRGB32(0, h - bw, w, bw, c_edge)
        end
        if self._place ~= "right" then
            self._panel_bb:paintRectRGB32(w - bw, 0, bw, h, c_edge)
        end
        if self._place ~= "left" then
            self._panel_bb:paintRectRGB32(0, 0, bw, h, c_edge)
        end
        -- inner-edge corners: AA arcs — body inside, border ring, transparent
        -- outside (the page shows in the notches). The two rounded corners sit at
        -- the ends of the inner edge; each is an r×r square (its OUTER quadrant),
        -- with the disc centre r inward. c.cx/c.cy are the centre; c.xd/c.yd point
        -- from the centre toward the rounded (outer) corner.
        local corners
        if self._place == "left" then
            corners = { {cx=w-r, cy=r, xd=1, yd=-1}, {cx=w-r, cy=h-r, xd=1, yd=1} }
        elseif self._place == "right" then
            corners = { {cx=r, cy=r, xd=-1, yd=-1}, {cx=r, cy=h-r, xd=-1, yd=1} }
        elseif self._place == "top" then
            corners = { {cx=r, cy=h-r, xd=-1, yd=1}, {cx=w-r, cy=h-r, xd=1, yd=1} }
        else -- bottom
            corners = { {cx=r, cy=r, xd=-1, yd=-1}, {cx=w-r, cy=r, xd=1, yd=-1} }
        end
        for _, c in ipairs(corners) do
            local sq_x = c.xd > 0 and c.cx or (c.cx - r)
            local sq_y = c.yd > 0 and c.cy or (c.cy - r)
            for px = sq_x, sq_x + r - 1 do
                for pyy = sq_y, sq_y + r - 1 do
                    local fx, fy = px + 0.5, pyy + 0.5
                    local d = math.sqrt((fx - c.cx) ^ 2 + (fy - c.cy) ^ 2)
                    local cov = math.min(math.max(r - d + 0.5, 0), 1)
                    local t_in = math.min(math.max((r - bw) - d + 0.5, 0), 1)
                    local g = math.floor(edge + t_in * (body - edge) + 0.5)
                    self._panel_bb:setPixel(px, pyy,
                        Blitbuffer.ColorRGB32(g, g, g, math.floor(cov * 255 + 0.5)))
                end
            end
        end
        self._panel_bb:setInverse(render_inv and 1 or 0)
    end
    bb:alphablitFrom(self._panel_bb, x, py, 0, 0, w, h)
    self:_saveCorners(bb, x, py)
end

-- The two rounded corners sit at the ends of the inner (page-facing) edge, which
-- depends on the placement. Returns absolute origins + corner-local disc centres
-- for both corner squares, shared by the panel-body corner blit, _saveCorners and
-- _restoreCorners: { {ox, oy, ccx_local, ccy_local}, {...} }. Requires py, the
-- panel's top in screen coords (x + panel_vgap already folded in by callers).
function GlimpseViewer:_cornerGeom(x, py)
    local w, h, r = self._panel_w, self._panel_h, self:_cornerRadius()
    if self._mini then
        -- floating card: every corner is rounded, so all four squares are
        -- outer quadrants with the disc centre r inward on both axes
        return {
            { x,         py,         r, r },  -- top-left
            { x + w - r, py,         0, r },  -- top-right
            { x,         py + h - r, r, 0 },  -- bottom-left
            { x + w - r, py + h - r, 0, 0 },  -- bottom-right
        }
    end
    if self._horizontal then
        -- inner edge is horizontal (bottom for a top band, top for a bottom
        -- band); corners at the left and right ends of that edge
        local oy = (self._place == "top") and (py + h - r) or py
        local ccy = (self._place == "top") and 0 or r
        return {
            { x, oy, r, ccy },          -- left corner: disc centre at local x=r
            { x + w - r, oy, 0, ccy },  -- right corner: disc centre at local x=0
        }
    else
        -- inner edge is vertical (right for a left panel, left for a right
        -- panel); corners at the top and bottom ends of that edge
        local ox = self._on_right and x or (x + w - r)
        local ccx = self._on_right and r or 0
        return {
            { ox, py, ccx, r },          -- top corner: disc centre at local y=r
            { ox, py + h - r, ccx, 0 },  -- bottom corner: disc centre at local y=0
        }
    end
end

-- The image is allowed to reach the panel border, so a zoomed image would
-- paint square corners over the rounded ones. Right after the panel
-- is painted (page in the notches, border arc, white interior), the two
-- corner squares are copied aside with per-pixel alpha = "outside the
-- interior" (notch + border ring + an image_padding-wide white ring
-- opaque, interior transparent), and re-blended on top after the children
-- have painted — the image's corners end up rounded, with the same white
-- gap against the border as along the straight edges.
function GlimpseViewer:_saveCorners(bb, x, py)
    local r, bw = self:_cornerRadius(), self.panel_border
    local geo = self:_cornerGeom(x, py)
    local n = #geo
    -- entering or leaving Mini Mode changes BOTH the radius and the count
    if self._corner_bbs and (self._corner_r ~= r or #self._corner_bbs ~= n) then
        for _, b in ipairs(self._corner_bbs) do b:free() end
        self._corner_bbs = nil
    end
    if not self._corner_bbs then
        self._corner_bbs = {}
        for k = 1, n do
            self._corner_bbs[k] = Blitbuffer.new(r, r, Blitbuffer.TYPE_BBRGB32)
        end
        self._corner_r = r
    end
    -- The opaque part of a saved corner is the border arc plus an
    -- image_padding-wide white ring that keeps the image off the border.
    -- Mini Mode splits the two pairs (_cornerGeom returns tl, tr, bl, br):
    --   * TOP corners keep the ring, so the image's square corner reads as
    --     rounded and the card looks like one white rounded frame;
    --   * BOTTOM corners drop it — they are OCCUPIED by the mini map and the ⋯
    --     stack, and the ring painted a white curve across them.
    local ring = self.image_padding
    local keep_r = r - bw - ring
    for k = 1, n do
        local g = geo[k]
        local cbb = self._corner_bbs[k]
        if self._mini then
            keep_r = (k <= 2) and (r - bw - ring) or (r - bw)
        end
        cbb:blitFrom(bb, 0, 0, g[1], g[2], r, r)
        local ccx, ccy = g[3], g[4]
        for pyy = 0, r - 1 do
            for pxx = 0, r - 1 do
                local d = math.sqrt((pxx + 0.5 - ccx) ^ 2 + (pyy + 0.5 - ccy) ^ 2)
                local t_in = math.min(math.max(keep_r - d + 0.5, 0), 1)
                if t_in > 0 then
                    local c = cbb:getPixel(pxx, pyy):getColorRGB32()
                    cbb:setPixel(pxx, pyy, Blitbuffer.ColorRGB32(
                        c.r, c.g, c.b, math.floor((1 - t_in) * 255 + 0.5)))
                end
            end
        end
    end
end

function GlimpseViewer:_restoreCorners(bb, x, y)
    if not self._corner_bbs then return end
    local r = self:_cornerRadius()
    -- a stale cache (mode just changed) is skipped; the next _saveCorners
    -- rebuilds it at the new radius and count
    if self._corner_r ~= r then return end
    local py = y + (self._mini and 0 or self.panel_vgap)
    local geo = self:_cornerGeom(x, py)
    for k = 1, math.min(#geo, #self._corner_bbs) do
        bb:alphablitFrom(self._corner_bbs[k], geo[k][1], geo[k][2], 0, 0, r, r)
    end
end

-- Grow a refresh Geom to cover the gradient shadow, which casts from the inner
-- edge onto the page (toward the far edge for a right panel / bottom band). No-op
-- when the shadow is disabled — then the region stays hugging the drawer so a
-- promoted flash never reaches the untouched page. Mutates and returns d.
function GlimpseViewer:_growForShadow(d)
    if G_reader_settings:isTrue(SHADOW_KEY) then return d end
    if self._mini then
        -- the card's shadow reaches the same distance on every side
        local s = self:_miniShadowPad()
        local nx = math.max(0, d.x - s)
        local ny = math.max(0, d.y - s)
        d.w = math.min(Screen:getWidth() - nx, d.w + (d.x - nx) + s)
        d.h = math.min(Screen:getHeight() - ny, d.h + (d.y - ny) + s)
        d.x, d.y = nx, ny
        return d
    end
    local extra = 2 * self.shadow_width - self.shadow_overlap + 1
    if self._place == "right" then
        local nx = math.max(0, d.x - extra)
        d.w = d.w + (d.x - nx); d.x = nx
    elseif self._place == "top" then
        d.h = math.min(Screen:getHeight() - d.y, d.h + extra)
    elseif self._place == "bottom" then
        local ny = math.max(0, d.y - extra)
        d.h = d.h + (d.y - ny); d.y = ny
    else -- left
        d.w = math.min(Screen:getWidth() - d.x, d.w + extra)
    end
    return d
end

-- The G-sensor's SetRotationMode event is delivered to the topmost widget
-- only, so an open drawer would silently block auto-rotation. Do what
-- Menu does: close, let the reader re-layout, and reopen — zoom/pan
-- persistence makes the reopened drawer land where the user was.
function GlimpseViewer:onSetRotationMode(rotation)
    if rotation ~= nil and rotation ~= Screen:getRotationMode() then
        UIManager:close(self)
        if self.on_rotate then
            self.on_rotate(rotation)
        end
    end
    return true
end

function GlimpseViewer:onCloseWidget()
    if self._shadow_bb then
        self._shadow_bb:free()
        self._shadow_bb = nil
    end
    if self._panel_bb then
        self._panel_bb:free()
        self._panel_bb = nil
    end
    if self._corner_bbs then
        self._corner_bbs[1]:free()
        self._corner_bbs[2]:free()
        self._corner_bbs = nil
    end
    if self._under_corner_bbs then
        self._under_corner_bbs[1]:free()
        self._under_corner_bbs[2]:free()
        self._under_corner_bbs = nil
    end
    if self._more_frame then
        self._more_frame:free()
    end
    if self._nav_prev_frame then self._nav_prev_frame:free() end
    if self._nav_next_frame then self._nav_next_frame:free() end
    if self._close_frame then self._close_frame:free() end
    if self._zoomctl_frame then self._zoomctl_frame:free() end
    if self._minimap_frame then self._minimap_frame:free() end
    if self._gallery_head_wgs then
        for _, w in ipairs(self._gallery_head_wgs) do w:free() end
        self._gallery_head_wgs = nil
    end
    if self._gallery_badges then
        for _, b in ipairs(self._gallery_badges) do b:free() end
        self._gallery_badges = nil
    end
    if self._caption_wg then
        self._caption_wg:free()
        self._caption_wg = nil
    end
    if self._bookmark_pill_wg then
        self._bookmark_pill_wg:free()
        self._bookmark_pill_wg = nil
    end
    if self._thumb_bbs then
        for _, t in pairs(self._thumb_bbs) do
            if t.bb then t.bb:free() end
        end
        self._thumb_bbs = nil
    end
    self:_resetHiRes() -- free the zoomed image's full-res decode, if any
    -- ImageViewer.onCloseWidget() does necessary cleanup (frees self.image,
    -- title_bar, button_container, etc.) but ALSO unconditionally queues
    -- its OWN "flashui" refresh of main_frame.dimen at the very end (see
    -- imageviewer.lua ~886-889) — the exact same pattern as the onShow()
    -- bug fixed earlier this session, just on the close side instead:
    -- "flashui" outranks our own "ui" request (refresh_modes: flashui=7 >
    -- ui=3, see uimanager.lua ~1060), so it silently wins whenever the two
    -- deferred refresh callbacks get merged, no matter what we ask for.
    -- Confirmed via a headless refresh-queue trace (2026-07-21): closing
    -- was NOT triggering KOReader's normal partial-refresh-count flash
    -- promotion (measured zero "partial" ticks across several open/close
    -- cycles) — it's this direct, unconditional "flashui" request, every
    -- single time. Pop the just-queued upstream callback off the refresh
    -- func stack before pushing our own, keeping the cleanup but dropping
    -- the forced flash.
    ImageViewer.onCloseWidget(self)
    table.remove(UIManager._refresh_func_stack)
    -- "ui" (non-flashing): the drawer covers most of the page, but KOReader's
    -- own menus close the same way and rely on the normal partial-refresh
    -- promotion cadence to mop up any ghosting, rather than forcing a flash
    -- on every single close — matches that convention instead of "full"
    -- (2026-07-21: was flashing here on every close, worst at night; if
    -- ghosting turns out to be visible on device, "flashui" is the next
    -- step up — see uimanager.lua's refreshtype docs).
    -- Dither hint (2026-07-21): the open refresh always passed one, this
    -- one never did — the gradient shadow being erased here banded into a
    -- handful of distinct grays without it (very visible in Day mode's
    -- black-on-light shadow; the same banding was there in Night mode too,
    -- just far less visible against an already-dark background).
    UIManager:setDirty(nil, function()
        -- Same teardown-race guard as update(): if the frame is already gone
        -- by the time this deferred callback runs, drop the refresh.
        if not self.main_frame.dimen then return end
        -- cover the shadow at its widest (night mode = 2× shadow_width) — but
        -- only when the shadow is on. With it off, keep the region to the
        -- drawer so a promoted/flash refresh never reaches the book page.
        local d = self:_growForShadow(self.main_frame.dimen:copy())
        -- "full": a GC16 clearing refresh over the drawer (and its shadow)
        -- area on every close — the ghosting the drawer/shadow leaves on
        -- e-ink, worst at night, is scrubbed as it lifts away. This is the
        -- former "Full Refresh on Close" option, now baked in as the default
        -- (same reliable GC16 waveform the image-switch clear uses); it stays
        -- regional so the rest of the page is never flashed.
        return "full", d, true
    end)
    -- Refresh isolation (see showViewer): hand the reader back its own
    -- ghost-clear counter, on nextTick so the close's below-repaint runs while
    -- the count is still Glimpse's (0) and can't flash from the reader's total.
    -- Reading then continues its cadence exactly where it left off.
    if self._reader_refresh_count ~= nil then
        local saved = self._reader_refresh_count
        self._reader_refresh_count = nil
        UIManager:nextTick(function() UIManager.refresh_count = saved end)
    end
end

-- Forked from ImageViewer:_new_image_wg(): constant image inset (no
-- title-bar/buttons dependence) and per-image 0/90/180/270 rotation.
function GlimpseViewer:_new_image_wg()
    -- the image gets the whole content area (a zoomed image must reach the
    -- panel border on all sides); image_right_gap only aligns the chrome
    local avail_w = self.width
    local max_image_h = self.img_container_h - self.image_padding * 2
    local max_image_w = avail_w - self.image_padding * 2
    -- Logical fit mode (scale_factor 0) stays 0 for the viewer (dot pill,
    -- nav state, double-tap all key off it), but an image SMALLER than
    -- the content box renders at OUR capped fit (see
    -- _computeFitScaleFactor: up to 150% of native size, never more than
    -- what fits) instead of the widget's own best-fit, which would blow
    -- it up all the way to fill the box with no cap at all.
    local wg_scale = self.scale_factor
    local src = self.image
    if wg_scale == 0 then
        local fit = self:_computeFitScaleFactor()
        if fit and fit >= 1 then
            wg_scale = fit
        end
    elseif wg_scale > 1 then
        -- Zoomed past 1:1 of the capped bitmap: below this it's still
        -- downscaling the cap (sharp) and fast, but beyond it the cap would
        -- upscale, so swap in the sharp full-resolution decode (lazily
        -- created, see _getHiRes) — this is what makes approaching 100% show
        -- real detail. self.scale_factor stays expressed against the capped
        -- bitmap everywhere (fit floor, ceiling, save/restore all in those
        -- units); we only divide the WIDGET's scale by the resolution ratio
        -- here so the on-screen size is byte-identical — just crisper.
        local hi = self:_getHiRes()
        if hi then
            local r = hi:getWidth() / self.image:getWidth()
            if r > 1 then
                src = hi
                wg_scale = wg_scale / r
            end
        end
    end
    self._image_wg = GlimpseZoomImage:new{
        image = src,
        image_disposable = false, -- we may reuse self.image
        alpha = true,
        width = max_image_w,
        height = max_image_h,
        rotation_angle = self._cur_rotation or 0,
        scale_factor = wg_scale,
        center_x_ratio = self._center_x_ratio,
        center_y_ratio = self._center_y_ratio,
        -- We bake the night-mode inversion into the decoded bitmap ourselves
        -- (see the decode closure in showViewer), device-agnostically — the
        -- same pixel operation ImageWidget itself would do — so opt out of
        -- its own night handling to avoid inverting twice. (Its invertRect
        -- also spans the full widget rect, which would flip the letterbox
        -- around the image.) We deliberately do NOT flag-match the bitmap to
        -- the framebuffer's night flag: matching it once tied our night
        -- correctness to a getInverse() read that could disagree between
        -- decode and paint, which flipped the image on some devices — the
        -- "Invert in Night Mode reversed" bug. A plain flag-0 blit is the
        -- same path KOReader uses for every image, correct on HW- and
        -- SW-invert alike (only marginally slower on the rare SW-invert
        -- device, which re-inverts during the blit).
        original_in_nightmode = false,
    }
    self.image_container = CenterContainer:new{
        dimen = Geom:new{ w = avail_w, h = self.img_container_h },
        self._image_wg,
    }
end

-- Light update for zoom steps: rebuild ONLY the image widget at the new scale
-- and swap it into the existing image layer, leaving every other widget (nav,
-- ⋯, pill, caption) untouched. The zoom control is the sole chrome whose look
-- depends on zoom (its +/−/fit zones dim at the limits), so refresh its flags
-- in place. Then repaint the overlay (image + chrome, correct z-order) with a
-- flashless "ui" refresh — no chrome reconstruction, no shadow re-blend. Falls
-- back to a full update() if the layer refs aren't ready (should not happen:
-- update() only routes here once a full build exists).
function GlimpseViewer:_updateImageOnly()
    if not (self._image_layer and self._image_layer.dimen and self._overlay) then
        self._zooming = nil
        return self:update()
    end
    -- The pill (dots ↔ "Reset" ↔ nothing) and the nav arrows depend on the
    -- over-fit state in EVERY mode: past fit the indicator goes away, and with
    -- the −/fit/+ zoom control off it is replaced by a Reset button. The light
    -- path never rebuilds that chrome, so a zoom step that crosses the fit
    -- boundary falls back to a full update.
    if self:_isOverFit() ~= self._chrome_over_fit then
        self._zooming = nil
        return self:update()
    end
    self:_clean_image_wg()
    self:_new_image_wg()
    -- swap the freshly-scaled image into the existing layer; FrameContainer
    -- recomputes its size from the child at paint, so nothing else to relayout
    self._image_layer[1] = self.image_container
    local zc = self._zoomctl_frame
    if zc then
        local over_fit = self:_isOverFit()
        zc.fit_disabled = not over_fit
        zc.minus_disabled = not over_fit
        zc.plus_disabled = self:_isAtMax()
        zc.inverted_zone = nil
    end
    -- the map appears/disappears as zoom crosses the fitted view, so refresh it
    -- on the light path too (the rest of the chrome is unchanged)
    self:_buildMiniMap()
    self:_repaintOverlayFast("ui")
end

-- Full-resolution decode of the current image, for the zoomed view. Decoded
-- lazily on first zoom-in and cached for as long as this image is on screen
-- (dropped by _resetHiRes on image change / invert / rotate). Returns nil —
-- and remembers that with a `false` sentinel so it isn't retried — when there
-- is no sharper version to be had (small images the resting cap never shrank).
function GlimpseViewer:_getHiRes()
    if not self.hires_decode then return nil end
    if self._hi_bb == false then return nil end
    if self._hi_bb then return self._hi_bb end
    local hi = self.hires_decode(self._images_list_cur or 1)
    if not hi then self._hi_bb = false; return nil end
    -- only worth the extra bitmap if it's meaningfully larger than the cap
    if self.image and hi:getWidth() <= self.image:getWidth() * 1.05 then
        if hi.free then hi:free() end
        self._hi_bb = false
        return nil
    end
    self._hi_bb = hi
    return hi
end

-- Drop any cached full-res decode. Call whenever self.image is replaced or
-- re-rendered (image switch, hide, invert toggle, rotation) so the next
-- zoom-in re-decodes against the current pixels.
function GlimpseViewer:_resetHiRes()
    if self._hi_bb and self._hi_bb ~= false and self._hi_bb.free then
        self._hi_bb:free()
    end
    self._hi_bb = nil
end

-- Pill: as many dots as fit between the chrome buttons, "n / N" beyond. Rebuilt on
-- every update (position/count/text all change together).
function GlimpseViewer:_buildPill()
    -- remember the over-fit state this chrome is built for, so the light zoom
    -- path (_updateImageOnly) can tell when a step crosses the fit boundary and
    -- the pill / nav arrows need a full rebuild (see _updateImageOnly)
    self._chrome_over_fit = self:_isOverFit()
    if self._pill_frame then
        self._pill_frame:free()
        self._pill_frame = nil
    end
    self._pill_dots = nil -- only set back below when dots are actually built
    if self._gallery_mode then
        -- Gallery bottom-center is the Shown/Ignored switch (only when there
        -- IS an ignored pool). "Page X of Y" now lives top-left in the grid.
        -- The button names the destination: from the collection it offers
        -- "Show Ignored (n)", from the Ignored pool "Show Gallery (n)".
        if self:_hasIgnoredTab() then
            -- both pools shown at once as a segmented switcher; the active
            -- segment is the pool on screen. Tap a segment to switch (onTap).
            local shown_n = self.shown_metas and #self.shown_metas or 0
            self._pill_frame = GlimpseTabSwitcher:new{
                segments = {
                    { label = _("Gallery"), count = shown_n },
                    { label = _("Ignored"), count = self:_ignoredCount() },
                },
                active = (self._gallery_tab == "ignored") and 2 or 1,
            }
        end
        return
    end
    -- Zoomed past the fitted view, image switching is off, so the indicator has
    -- nothing left to indicate and the image gets its row back. One exception:
    if self:_isOverFit() then
        if not self._mini and not G_reader_settings:isTrue(ZOOMCTL_KEY) then
            -- with no zoom control on screen there is no visible way back to
            -- fit, so the indicator's slot becomes a tappable "reset to fit"
            -- button instead, styled to match the ⋯ button (see onTap). Mini
            -- Mode never gets one: the card is small, and a button in the
            -- bottom row would crowd the mini map and the ⋯ stack. A double
            -- tap resets to fit in every mode.
            self._pill_frame = GlimpseTextButton:new{
                text = _("Reset"),
                bold = true,
                icon = _PLUGIN_DIR .. "/assets/zoom.svg",
            }
        end
        return
    end
    if not (self._images_list and self._images_list_nb > 1) then return end
    local nb = self._images_list_nb
    -- Mini Mode docks the pill on the card's bottom border: the two corners that
    -- meet the border are square, and the design gives the container a 14px body
    -- (the 2px stroke sits on top of that, hence the + 2 * stroke). The dots ride
    -- 1px below centre, since the border covers the pill's last rows.
    local pill_square = self._mini or false
    local pill_h = self._mini
        and (Screen:scaleBySize(14) + 2 * GlimpsePill.stroke) or nil
    local pill_dy = self._mini and Screen:scaleBySize(1) or nil
    -- Fit as many dots as the space between the chrome buttons allows,
    -- compressing the pitch down toward the dots' own diameter before
    -- giving up. Only when even that won't fit do we fall back to "n / N".
    local dot_r = GlimpseDots.dot_r
    local natural_pitch = GlimpseDots.pitch
    local min_pitch = 2 * dot_r + Screen:scaleBySize(2)
    local budget = self:_pillAvailWidth() - 2 * GlimpsePill.padding_h
    local pitch = natural_pitch
    if nb > 1 then
        -- pitch that would exactly fill the budget; keep small counts
        -- compact by never exceeding the natural pitch
        pitch = math.min(natural_pitch, (budget - 2 * dot_r) / (nb - 1))
    end
    if pitch >= min_pitch
       and not G_reader_settings:isTrue(NUMERIC_PILL_KEY) then
        -- mark which dots stand for a bookmarked page (glyph instead of a dot)
        local bm
        if self.image_metas then
            for i = 1, nb do
                local m = self.image_metas[i]
                if m and m.is_bookmark then
                    bm = bm or {}
                    bm[i] = true
                end
            end
        end
        local inner = GlimpseDots:new{
            nb = nb,
            cur = self._images_list_cur or 1,
            pitch = math.floor(pitch),
            is_bookmark = bm,
        }
        self._pill_dots = inner
        self._pill_frame = GlimpsePill:new{
            inner = inner,
            square_bottom = pill_square,
            height = pill_h,
            inner_dy = pill_dy,
        }
    else
        -- Truly too many to fit even compressed: the "n / N" counter.
        -- In the LARGE panel it is INVERTED (light pill + dark text): as a solid
        -- black block with white text it drew far more attention than the dots
        -- pill it stands in for.
        -- The CARD keeps the dots pill's own polarity instead, so the two read
        -- as the same component docked on the bottom border — in night mode that
        -- is the white pill the design asks for. Polarity cannot be picked per
        -- mode here: the chrome is painted day-side and night mode inverts the
        -- whole framebuffer, so "white at night" IS "black by day".
        local counter_inverted = not self._mini
        self._pill_frame = GlimpsePill:new{
            inverted = counter_inverted,
            square_bottom = pill_square,
            height = pill_h,
            inner_dy = pill_dy,
            fixed_height = self._mini or false,
            inner = TextWidget:new{
                text = string.format("%d / %d", self._images_list_cur or 1, nb),
                face = Font:getFace("cfont", 12),
                bold = true,
                fgcolor = counter_inverted and Blitbuffer.COLOR_BLACK
                    or Blitbuffer.COLOR_WHITE,
            },
        }
    end
end

-- Horizontal room the dot pill has between the bottom-row chrome buttons:
-- from the Prev button's right edge (or the left inset when nav buttons
-- are off) to the ⋯/more button's left edge, less a gap on each side.
-- Mirrors the button geometry in update() so it can run before layout.
function GlimpseViewer:_pillAvailWidth()
    local image_area_w = self._mini and self.width
        or (self.width - self.image_right_gap)
    local btn_inset = self._mini and 0 or Screen:scaleBySize(16)
    local btn_gap = self._mini and 0 or Screen:scaleBySize(10)
    local btn_size = GlimpseMoreButton.size
    local nav = G_reader_settings:isTrue(NAV_BUTTONS_KEY) and not self._mini
        and self._images_list and (self._images_list_nb or 1) > 1
    local more_left
    if nav then
        more_left = image_area_w - 2 * btn_size - btn_gap
    elseif self:_hasQuickActions() then
        more_left = image_area_w - btn_size
    else
        -- ⋯ hidden (no Quick Actions) and no Next: the pill gets the full width
        more_left = image_area_w
    end
    local left_bound = nav and (btn_inset + btn_size) or btn_inset
    return more_left - left_bound - 2 * btn_gap
end

function GlimpseViewer:_buildMoreButton()
    -- With no Quick Actions enabled the ⋯ popup would contain only "Gallery",
    -- so skip the menu: the button becomes a Gallery icon that jumps straight
    -- there. Otherwise it's the ⋯ button that opens the popup. The config is
    -- fixed for the viewer's lifetime, so decide once here.
    self._more_is_gallery = not _any_quick_enabled()
    self._more_frame = GlimpseMoreButton:new{
        icon = self._more_is_gallery
            and (_PLUGIN_DIR .. "/assets/gallery.svg") or nil,
    }
end

-- ── gallery (⋯ → Gallery): a paged masonry grid in the drawer ───────────────
-- Same window, same chrome: the grid replaces the image area, the pill
-- shows "Page X of Y", the ‹ › buttons page (always shown here — they
-- are the pagination affordance — hidden on a single page), swipes and
-- physical page keys page too. Tapping a thumbnail leaves the gallery
-- and opens that image in the normal viewer. Thumbnails are laid out
-- Pinterest-style: fixed-width columns, each image at its own aspect
-- ratio, placed into the currently shortest column — a page is full
-- when the next image doesn't fit any column.

-- The list/metas/count for the active Gallery tab (shown vs ignored). The
-- single-image view always uses _images_list/image_metas (= the primary pool).
function GlimpseViewer:_tabList()
    if self._gallery_tab == "ignored" then
        return self.ignored_list, self.ignored_metas,
            self.ignored_metas and #self.ignored_metas or 0
    end
    return self.shown_list, self.shown_metas,
        self.shown_metas and #self.shown_metas or 0
end

function GlimpseViewer:_ignoredCount()
    return self.ignored_metas and #self.ignored_metas or 0
end

-- The Ignored tab (and hence the whole tab bar) only appears when there is
-- something ignored — otherwise the Gallery looks exactly as it did before.
function GlimpseViewer:_hasIgnoredTab()
    return self:_ignoredCount() > 0
end

function GlimpseViewer:_switchGalleryTab(tab)
    if tab == self._gallery_tab then return end
    self._gallery_tab = tab
    self._gallery_page = 1
    self._full_band_refresh = true
    self:update()
end

-- Entering or leaving the Gallery while Mini Mode is on swaps a small floating
-- card for a full drawer and back. That footprint change is too large for the
-- combined old+new region to clear reliably (the drawer's directional shadow
-- reaches past both rects), so refresh the whole screen once instead.
-- "all", not nil: a nil widget only QUEUES an e-ink refresh of the region, it
-- repaints nothing, so the page the old drawer covered keeps its stale ink.
-- Marking every window dirty repaints the book page underneath first.
function GlimpseViewer:_refreshWholeScreen()
    UIManager:setDirty("all", "full", Geom:new{
        x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() })
end

function GlimpseViewer:_enterGallery(page, tab)
    self._gallery_mode = true
    self._gallery_tab = tab or self.primary_tab or "shown"
    -- Size the drawer for the Gallery BEFORE laying out the grid: the masonry is
    -- measured against self.width, and in Mini Mode the card we are leaving is
    -- far narrower than the Gallery drawer we are entering.
    self:_resolveGeometry()
    local layout = self:_galleryLayout()
    if page then
        self._gallery_page = math.min(math.max(page, 1), #layout.pages)
    else
        self._gallery_page = layout.page_of[self._images_list_cur or 1] or 1
    end
    -- the gallery browses from the fit state; a zoomed view has been
    -- left behind anyway once the user goes looking for another image
    self.scale_factor = 0
    self._center_x_ratio, self._center_y_ratio = 0.5, 0.5
    self._full_band_refresh = true
    self:update()
    if _miniMode() then self:_refreshWholeScreen() end
end

function GlimpseViewer:_exitGallery(idx)
    -- Back (no idx) from a root gallery — a review-the-Ignored-pile session with
    -- no accepted images behind it — closes Glimpse rather than dropping into a
    -- single ignored image. Tapping a specific thumbnail passes an idx, opens
    -- that image, and clears the flag so a later Back returns to it.
    if not idx and self._gallery_is_root then
        self:onClose()
        return
    end
    self._gallery_mode = false
    if idx then self._gallery_is_root = false end
    -- leaving the grid is a content-changing transition like entering it:
    -- repaint the shadow band and take the full (not light-switch) refresh so
    -- the grid can't ghost through and the shadow can't be left half-wiped
    self._full_band_refresh = true
    if idx and idx ~= (self._images_list_cur or 1) then
        self:switchToImageNum(idx) -- runs update()
    else
        self:update()
    end
    if _miniMode() then self:_refreshWholeScreen() end
end

function GlimpseViewer:_galleryPages()
    return #self:_galleryLayout().pages
end

-- Drawer-content origin: gallery cell/tab rects are recorded relative to it.
function GlimpseViewer:_contentOrigin()
    local mf = self.main_frame.dimen
    -- content is inset from the frame by the border padding on each non-flush
    -- edge; the flush (outer) edge — named by self._place — has zero padding
    local b = self.panel_border
    local left_pad = self._place == "left" and 0 or b
    local top_pad = self._place == "top" and 0 or b
    return mf.x + left_pad, mf.y + self.panel_vgap + top_pad
end

-- The gallery cell {x,y,w,h,idx} at pos (drawer-content space), or nil.
function GlimpseViewer:_galleryHit(pos)
    if not self._gallery_cells then return nil end
    local ox, oy = self:_contentOrigin()
    for _, c in ipairs(self._gallery_cells) do
        if pos:intersectWith(Geom:new{
            x = ox + c.x, y = oy + c.y, w = c.w, h = c.h }) then
            return c
        end
    end
    return nil
end

-- Long-press popup: a single action anchored just above the thumbnail —
-- "Ignore this image" in the Gallery, "Add back to Gallery" in the
-- Ignored pile. Kept in its own method so the gettext `_` isn't shadowed by
-- the `_` first parameter of onHold/onTap (calling `_()` in those crashes).
function GlimpseViewer:_openMoveMenu(cell, pos)
    local metas = select(2, self:_tabList())
    local meta = metas and metas[cell.idx]
    if not meta then return end
    local ignored = self._gallery_tab == "ignored"
    local label, cb
    if meta.is_bookmark then
        -- a bookmarked page: the move action becomes "Remove bookmark", which
        -- drops it from Glimpse AND deletes the dogear in the book itself
        label = _("Remove bookmark")
        cb = function()
            if self.on_remove_bookmark then
                self.on_remove_bookmark(meta, true, self._gallery_tab,
                    self._gallery_page)
            end
        end
    elseif ignored then
        label = _("Add back to Gallery")
        cb = function()
            if self.on_unignore then
                self.on_unignore(meta, "ignored", self._gallery_page)
            end
        end
    else
        label = _("Ignore this image")
        cb = function()
            if self.on_ignore then
                self.on_ignore(meta, "shown", self._gallery_page)
            end
        end
    end
    -- spotlight the pressed cell: dim every other thumbnail while the tooltip
    -- is open (rebuild + repaint the grid with the veil, cleared on dismiss)
    self._dim_except_idx = meta and cell.idx
    self:update()
    local menu
    menu = GlimpsePopupMenu:new{
        items = { { text = label, callback = cb } },
        on_rotate = function(rot) self:onSetRotationMode(rot) end,
        -- compact: a single short action, so shrink the row from the ⋯ menu's
        row_h = Screen:scaleBySize(38),
        pad_left = Screen:scaleBySize(12),
        pad_right = Screen:scaleBySize(12),
        -- centred on the touch point, floating ABOVE it: the menu pops up so
        -- its bottom sits `lift` px clear of the finger (rises its full height
        -- upward from there), instead of resting right on the press. Still
        -- flips below when near the top of the screen.
        anchor = function()
            local w = menu.movable and menu.movable.dimen
                and menu.movable.dimen.w or 0
            local ox = self.main_frame.dimen.x
            local pad = Screen:scaleBySize(4)
            local lift = Screen:scaleBySize(28)
            local x = math.floor((pos and pos.x or 0) - w / 2)
            local maxx = ox + self.width - w - pad
            if maxx < ox + pad then maxx = ox + pad end
            x = math.max(ox + pad, math.min(x, maxx))
            local y = (pos and pos.y or 0) - lift
            return Geom:new{ x = x, y = y, w = 0, h = 0 }, false
        end,
    }
    -- clear the spotlight when the tooltip closes (tap-through action or
    -- tap-outside both route through onCloseWidget → on_dismiss)
    menu.on_dismiss = function()
        if self._dim_except_idx then
            self._dim_except_idx = nil
            self:update()
        end
    end
    UIManager:show(menu, function() return "ui", menu:refreshRegion() end)
end

-- Masonry layout for ALL images, computed once per viewer (the image
-- list and drawer size are fixed while it is open) from the scanner's
-- header-sniffed dimensions — no decoding. Returns { pages = {
-- {cell,...}, ... }, page_of = {idx -> page} }; cell = {idx,x,y,w,h}
-- relative to the drawer content origin (the onTap hit-test space).
function GlimpseViewer:_galleryLayout()
    local tab = self._gallery_tab or "shown"
    -- The cache assumed the drawer size never changed while the viewer was open.
    -- Mini Mode breaks that (the card and the Gallery drawer differ), so drop
    -- every cached layout whenever the content width moves.
    if self._gallery_layout_w ~= self.width then
        self._gallery_layouts = nil
        self._gallery_layout_w = self.width
    end
    self._gallery_layouts = self._gallery_layouts or {}
    if self._gallery_layouts[tab] then return self._gallery_layouts[tab] end
    local _, metas, nb = self:_tabList()
    local m = self:_galleryMetrics()
    -- A top/bottom band is full screen width but short, so 3 columns leave few
    -- rows visible. Use 4 columns there; side panels keep 3.
    local cols = self._horizontal and 4 or self.gallery_cols
    local col_w = math.floor(
        (m.area_w - 2 * m.pad - (cols - 1) * m.gap) / cols)
    local thumb_w = col_w - 2 * m.inset
    local layout = { pages = {}, page_of = {} }
    local page, heights = {}, {}
    for c = 1, cols do heights[c] = 0 end
    local function flush()
        if #page > 0 then
            layout.pages[#layout.pages + 1] = page
            page = {}
            for c = 1, cols do heights[c] = 0 end
        end
    end
    for i = 1, nb or 1 do
        local meta = metas and metas[i]
        local iw = meta and (meta.width or meta.attr_width)
        local ih = meta and (meta.height or meta.attr_height)
        if not (iw and ih and iw > 0 and ih > 0) then iw, ih = 1, 1 end
        -- displayed height = native scaled to the column width, but NEVER
        -- upscaled (matches _thumb, which caps at 1×). Sizing the cell to
        -- thumb_w * aspect instead gives a small image (icon, tiny ad) a
        -- full-width cell it can't fill, floating it in white space and
        -- ballooning the column so pages flush half-empty.
        local scale = math.min(thumb_w / iw, 1)
        local th = math.floor(ih * scale + 0.5)
        -- clamp: never taller than a full column, never too small to tap
        th = math.min(th, m.grid_h - 2 * m.inset)
        th = math.max(th, Screen:scaleBySize(24))
        local cell_h = th + 2 * m.inset
        -- shortest column (leftmost on ties, so pages fill left to right)
        local best = 1
        for c = 2, cols do
            if heights[c] < heights[best] then best = c end
        end
        local y = heights[best] > 0 and heights[best] + m.gap or 0
        if y + cell_h > m.grid_h and #page > 0 then
            flush()
            best, y = 1, 0
        end
        page[#page + 1] = {
            idx = i,
            x = m.pad + (best - 1) * (col_w + m.gap),
            y = m.top + y,
            w = col_w,
            h = math.min(cell_h, m.grid_h),
        }
        heights[best] = y + cell_h
        layout.page_of[i] = #layout.pages + 1
    end
    flush()
    if #layout.pages == 0 then layout.pages[1] = {} end
    self._gallery_layouts[tab] = layout
    return layout
end

-- Heading band geometry, derived from the actual rendered line heights so
-- the top breathing room scales with the font (≈ a quarter of a title line)
-- on any device. Cached for the viewer's lifetime (the faces never change).
-- Single source of truth: _buildGallery positions the two lines from
-- band_top/gap, _galleryMetrics starts the grid at content_top, so they stay
-- in lockstep.
function GlimpseViewer:_headMetrics()
    if self._head_metrics then return self._head_metrics end
    local t = TextWidget:new{
        text = "Gy", face = Font:getFace("cfont", 16), bold = true }
    local s = TextWidget:new{
        text = "Gy", face = Font:getFace("cfont", 12), bold = true }
    local th1, th2 = t:getSize().h, s:getSize().h
    t:free(); s:free()
    local band_top = Screen:scaleBySize(3) + math.floor(th1 / 4)
    local gap = 0                              -- subtitle tucked under title
    local below = Screen:scaleBySize(6)        -- band → grid
    self._head_metrics = {
        band_top = band_top, th1 = th1, gap = gap,
        content_top = band_top + th1 + gap + th2 + below,
    }
    return self._head_metrics
end

-- Shared gallery geometry: the band above the grid holds the heading and
-- the Close button, the band below holds the page pill and ‹ › buttons.
-- area_w is the FULL content width (unlike the single-image view, the
-- grid has no chrome that needs to dodge the rounded right corner — the
-- top/bottom bands already keep clear of it vertically) so the grid's
-- right margin (pad) matches its left margin exactly.
function GlimpseViewer:_galleryMetrics()
    local content_top = self:_headMetrics().content_top
    return {
        area_w = self.width,
        pad = Screen:scaleBySize(16),
        top = content_top,
        bottom = Screen:scaleBySize(60),
        gap = Screen:scaleBySize(10),
        inset = Screen:scaleBySize(4),
        grid_h = self.img_container_h - content_top - Screen:scaleBySize(60),
    }
end

function GlimpseViewer:_galleryGo(delta)
    local pages = self:_galleryPages()
    local p = (self._gallery_page or 1) + delta
    if G_reader_settings:isTrue(NAV_LOOP_KEY) and pages > 1 then
        -- "Navigation loops around": paging past either end wraps.
        p = (p - 1) % pages + 1
    else
        p = math.min(math.max(p, 1), pages)
    end
    if p ~= self._gallery_page then
        self._gallery_page = p
        self:update()
    end
end

-- Thumbnail for image i, fitted inside w×h, cached for the lifetime of
-- the drawer (revisiting a page is instant; the current image usually
-- hits the plugin's decoded-bitmap cache too). The source comes from the
-- render closure, so night baking is already in the pixels — the cache
-- can't go stale on us because night mode can't change while the drawer
-- is open; the cache is freed with the viewer.
function GlimpseViewer:_thumb(i, w, h)
    self._thumb_bbs = self._thumb_bbs or {}
    -- key by tab too: index i means different images across tabs, and we
    -- want a cached thumbnail to survive flipping tabs back and forth
    local ckey = (self._gallery_tab or "shown") .. ":" .. i
    local t = self._thumb_bbs[ckey]
    if t and t.w == w and t.h == h then
        return t.bb
    end
    if t and t.bb then
        t.bb:free()
        self._thumb_bbs[ckey] = nil
    end
    local list = (self:_tabList())
    local src = list and list[i]
    local own = false
    if type(src) == "function" then
        src = src()
        own = true -- the closure hands us a fresh bitmap: ours to free
    end
    if not src then return nil end
    local bw, bh = src:getWidth(), src:getHeight()
    local s = math.min(w / bw, h / bh, 1)
    local bb
    if s < 1 then
        bb = RenderImage:scaleBlitBuffer(src,
            math.max(1, math.floor(bw * s + 0.5)),
            math.max(1, math.floor(bh * s + 0.5)), own)
    else
        bb = own and src or src:copy()
    end
    -- No fb-flag matching here (see _new_image_wg): the source is already
    -- night-baked device-agnostically, and a plain flag-0 blit is correct on
    -- every device.
    self._thumb_bbs[ckey] = { bb = bb, w = w, h = h }
    return bb
end

-- A bookmarked page finished rendering (async): drop the placeholder
-- thumbnail(s) cached for it and repaint so the real page shows.
function GlimpseViewer:_onBookmarkThumbReady(path)
    if self._thumb_bbs and self.image_metas then
        for i, m in ipairs(self.image_metas) do
            if m.path == path then
                for _, tab in ipairs({ "shown", "ignored" }) do
                    local ck = tab .. ":" .. i
                    local t = self._thumb_bbs[ck]
                    if t then
                        if t.bb then t.bb:free() end
                        self._thumb_bbs[ck] = nil
                    end
                end
            end
        end
    end
    if self._gallery_mode then
        -- Coalesce a burst of async page renders into ONE gallery repaint.
        -- A gallery page full of bookmarks lands its rendered tiles roughly
        -- together (they're generated in subprocesses and collected in the
        -- same pass), and repainting per tile meant N full grid rebuilds +
        -- e-ink refreshes — the sluggishness when opening a bookmark-heavy
        -- Gallery. One update on the next tick redraws them all at once.
        if not self._bm_repaint_scheduled then
            self._bm_repaint_scheduled = true
            UIManager:nextTick(function()
                self._bm_repaint_scheduled = nil
                if self._gallery_mode then self:update() end
            end)
        end
    else
        local cur_idx = self._images_list_cur or 1
        local cur = self.image_metas and self.image_metas[cur_idx]
        if cur and cur.path == path then
            -- switchToImageNum no-ops on the same index, so re-pull the
            -- closure directly (it now returns the real page) and rebuild
            if self.image and self.image_disposable and self.image.free then
                self.image:free()
            end
            self.image = self._images_list[cur_idx]
            if type(self.image) == "function" then self.image = self.image() end
            self:update()
        end
    end
end

-- Builds the masonry page as self.image_container (update() slots it
-- into the overlay in place of the image). Cell rects are recorded
-- relative to the drawer content origin for onTap hit-testing.
function GlimpseViewer:_buildGallery()
    local layout = self:_galleryLayout()
    local pages = #layout.pages
    self._gallery_page = math.min(math.max(self._gallery_page or 1, 1), pages)
    local m = self:_galleryMetrics()
    local grid = OverlapGroup:new{
        dimen = Geom:new{ w = self.width, h = self.img_container_h },
    }
    -- Two-line header (top band, display-only — the Gallery/Ignored switch
    -- lives on the BOTTOM bar, since the top strip is KOReader's top-menu tap
    -- zone). Line 1: "Gallery"/"Ignored" left, "Page X of Y" right-aligned
    -- when paged. Line 2 (smaller, grey): "N images in Gallery"/"N ignored".
    if self._gallery_head_wgs then
        for _, w in ipairs(self._gallery_head_wgs) do w:free() end
    end
    self._gallery_head_wgs = {}
    local function addHead(wg)
        table.insert(grid, wg)
        table.insert(self._gallery_head_wgs, wg)
    end
    if self._gallery_badges then
        for _, b in ipairs(self._gallery_badges) do b:free() end
    end
    self._gallery_badges = {}
    local band_top = self:_headMetrics().band_top
    local on_ignored_tab = self._gallery_tab == "ignored"
    local count = select(3, self:_tabList())
    local title_wg = TextWidget:new{
        text = on_ignored_tab and _("Ignored") or _("Gallery"),
        face = Font:getFace("cfont", 16),
        bold = true,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }
    local th1 = title_wg:getSize().h
    title_wg.overlap_offset = { m.pad, band_top }
    addHead(title_wg)
    -- Count: "N images", plus ", M bookmarks" when the bookmarked-pages feature
    -- has folded any real bookmarks into this pool (don't lump them into the
    -- image count). Only the Gallery (shown) tab ever holds bookmarks.
    local _list, tab_metas = self:_tabList()
    local n_bm = 0
    if tab_metas then
        for _idx = 1, #tab_metas do
            if tab_metas[_idx].is_bookmark then n_bm = n_bm + 1 end
        end
    end
    local n_img = count - n_bm
    local parts = {}
    if n_img > 0 or n_bm == 0 then
        parts[#parts + 1] = (n_img == 1) and _("1 image")
            or T(_("%1 images"), n_img)
    end
    if n_bm > 0 then
        parts[#parts + 1] = (n_bm == 1) and _("1 bookmark")
            or T(_("%1 bookmarks"), n_bm)
    end
    -- Line 1, right: the count (grey). The page number is the more useful glance,
    -- so it takes the prominent line-2 slot below in full black.
    local count_wg = TextWidget:new{
        text = table.concat(parts, ", "),
        face = Font:getFace("cfont", 13),
        bold = true,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        max_width = m.area_w - 2 * m.pad,
    }
    local csz = count_wg:getSize()
    count_wg.overlap_offset = {
        m.area_w - m.pad - csz.w,
        band_top + math.floor((th1 - csz.h) / 2),
    }
    addHead(count_wg)
    -- Line 2, left: "Page X of Y" in full black, when paged.
    if pages > 1 then
        local page_wg = TextWidget:new{
            text = T(_("Page %1 of %2"), self._gallery_page or 1, pages),
            face = Font:getFace("cfont", 13),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            max_width = m.area_w - 2 * m.pad,
        }
        page_wg.overlap_offset = { m.pad, band_top + th1 + self:_headMetrics().gap }
        addHead(page_wg)
    end
    self._gallery_cells = {}
    for _, c in ipairs(layout.pages[self._gallery_page] or {}) do
        local bb = self:_thumb(c.idx,
            c.w - 2 * m.inset, c.h - 2 * m.inset)
        if bb then
            -- every thumbnail gets a subtle rounded outline so adjacent
            -- images (which otherwise butt edge to edge) stay visually
            -- distinct. The heavier black outline is no longer a "current
            -- image" marker (that was lost on people) — it now accentuates
            -- the cell you're long-pressing (paired with the dim veil over
            -- the others), so the selection reads clearly.
            local is_spotlight = self._dim_except_idx == c.idx
            local bsize = is_spotlight
                and Screen:scaleBySize(2) or Screen:scaleBySize(1)
            local fpad = Screen:scaleBySize(2)
            -- the thumbnail's visual box: bb plus the frame's border + padding.
            -- The badges anchor to THIS box, not the column, so they stay on the
            -- image when a tall thumbnail is narrower than its column.
            local frame_w = bb:getWidth() + 2 * bsize + 2 * fpad
            -- Left-align (not centre) the thumbnail in its column: a tall image
            -- in a short landscape band is scaled to the band height and so is
            -- narrower than the column. Centring floated it away from its number
            -- badge and out of line with the header; left-aligning keeps the
            -- image at the column's left edge, under the badge and the heading.
            local cell = LeftContainer:new{
                dimen = Geom:new{ w = c.w, h = c.h },
                FrameContainer:new{
                    bordersize = bsize,
                    color = is_spotlight and Blitbuffer.COLOR_BLACK
                        or Blitbuffer.COLOR_GRAY,
                    radius = Screen:scaleBySize(3),
                    padding = fpad,
                    ImageWidget:new{
                        image = bb,
                        image_disposable = false, -- cached in _thumb_bbs
                        alpha = true,
                        original_in_nightmode = false,
                        scale_factor = 1,
                    },
                },
            }
            cell.overlap_offset = { c.x, c.y }
            table.insert(grid, cell)
            table.insert(self._gallery_cells,
                { x = c.x, y = c.y, w = c.w, h = c.h, idx = c.idx })
            -- reading-order number badge (top-left), added AFTER the cell so
            -- it paints on top. Only in the Gallery grid — the Ignored
            -- grid has no badge (order there isn't meaningful).
            if not on_ignored_tab then
                local badge = GlimpseBadge:new{ num = c.idx }
                badge.overlap_offset = {
                    c.x + m.inset + Screen:scaleBySize(3),
                    c.y + m.inset + Screen:scaleBySize(3),
                }
                table.insert(grid, badge)
                table.insert(self._gallery_badges, badge)
                -- bookmarked pages get a bookmark badge in the opposite
                -- (top-right) corner, marking them as pages rather than images
                local meta = self.image_metas and self.image_metas[c.idx]
                if meta and meta.is_bookmark then
                    local bmk = GlimpseBadge:new{
                        icon = _PLUGIN_DIR .. "/assets/bookmark.svg",
                    }
                    local bsz = bmk:getSize()
                    bmk.overlap_offset = {
                        c.x + frame_w - m.inset - Screen:scaleBySize(3) - bsz.w,
                        c.y + m.inset + Screen:scaleBySize(3),
                    }
                    table.insert(grid, bmk)
                    table.insert(self._gallery_badges, bmk)
                end
            end
        end
    end
    -- while a long-press action tooltip is open, dim every OTHER cell so the
    -- pressed one stands out (painted last → over the thumbnails and badges)
    if self._dim_except_idx then
        table.insert(grid, GlimpseDimVeil:new{
            cells = self._gallery_cells,
            except = self._dim_except_idx,
            overlap_offset = { 0, 0 },
        })
    end
    self.image_container = grid
end

-- Would the ⋯ popup have at least one row? Always yes now: Gallery is a
-- permanent entry (the floating footer card), so the ⋯ button always shows
-- even if the user has turned off every configurable Quick Action.
function GlimpseViewer:_hasQuickActions()
    return true
end

-- The ⋯ menu (from the design): gallery, remove from collection, rotate
-- 90° (remembered per image, plus a reset once rotated), show in book,
-- invert in night mode (the global setting, also in the plugin menu).
-- The gallery has no ⋯ button (it shows a Close button instead), so this
-- only ever runs on the single-image view.
function GlimpseViewer:_showMoreMenu()
    -- Which rows appear is user-configurable ("Quick Actions" in the plugin
    -- menu, see QUICK_ACTIONS). Order here = the canonical popup order; each
    -- block is gated on its own flag. Toggle rows (prevnext/captions/invert)
    -- draw a checkbox in the icon column and flip the matching setting live.
    local items = {}
    local cur_meta = self.image_metas
        and self.image_metas[self._images_list_cur or 1]
    local cur_is_bookmark = cur_meta and cur_meta.is_bookmark
    -- the ignore slot: a normal image gets "Ignore Image"; a bookmarked page
    -- gets "Remove bookmark" instead (drops it from Glimpse and deletes the
    -- dogear in the book)
    if _quick_enabled("hide") then
        if cur_is_bookmark then
            items[#items + 1] = {
                text = _("Remove bookmark"),
                icon = _PLUGIN_DIR .. "/assets/bookmark.svg",
                callback = function() self:_removeCurrentBookmark() end,
            }
        else
            items[#items + 1] = {
                text = _("Ignore Image"),
                icon = _PLUGIN_DIR .. "/assets/hide.svg",
                callback = function() self:_hideCurrentImage() end,
            }
        end
    end
    if _quick_enabled("mode") then
        -- A MOBI cannot carry the spoiler scope, so the row is locked on
        -- "All images": dimmed, and a tap says why instead of flipping it.
        local locked = self.scope_locked or false
        items[#items + 1] = {
            -- scope switch: reflects the current view, tap flips it and reopens
            text = self.scope == "whole_book"
                and _("Mode: All images")
                or _("Mode: Spoiler-free"),
            icon = _PLUGIN_DIR .. "/assets/mode.svg",
            dimmed = locked,
            dimmed_callback = locked and function()
                UIManager:show(Notification:new{
                    text = self.scope_lock_reason
                        or _("Spoiler-free is not supported on MOBI files."),
                })
            end or nil,
            callback = function()
                if self.on_toggle_scope then self.on_toggle_scope() end
            end,
        }
    end
    -- Rotate makes no sense for a bookmarked page (it's a rendered page, not a
    -- reference image), so hide it (and Reset Rotation) while viewing one
    if _quick_enabled("rotate") and not cur_is_bookmark then
        items[#items + 1] = {
            text = _("Rotate image"),
            icon = _PLUGIN_DIR .. "/assets/rotate.svg",
            callback = function() self:_rotateCurrent() end,
        }
        -- Reset Rotation rides with Rotate, shown only while rotated
        if (self._cur_rotation or 0) ~= 0 then
            items[#items + 1] = {
                text = _("Reset Rotation"),
                icon = _PLUGIN_DIR .. "/assets/reset-rotation.svg",
                callback = function() self:_setRotation(0) end,
            }
        end
    end
    if _quick_enabled("showinbook") then
        -- an image from outside the book has no place in it to jump to, so the
        -- row would sit there doing nothing
        local cur = self.image_metas and self.image_metas[self._images_list_cur or 1]
        if not (cur and cur.is_external) then
            items[#items + 1] = {
                text = _("Show in Book"),
                icon = _PLUGIN_DIR .. "/assets/navigate.svg",
                callback = function() self:_showInBook() end,
            }
        end
    end
    -- Mini Mode shows neither the nav arrows nor captions, so both rows are
    -- dimmed and inert while it is on (the setting still stands for when the
    -- user leaves Mini Mode).
    local mini_on = self._mini or false
    if _quick_enabled("prevnext") then
        items[#items + 1] = {
            text = _("Nav Buttons"),
            check = G_reader_settings:isTrue(NAV_BUTTONS_KEY),
            check_get = function() return G_reader_settings:isTrue(NAV_BUTTONS_KEY) end,
            callback = function() self:_togglePrevNext() end,
            dimmed = mini_on,
        }
    end
    if _quick_enabled("zoomctl") then
        items[#items + 1] = {
            text = _("Zoom Controls"),
            check = G_reader_settings:isTrue(ZOOMCTL_KEY),
            check_get = function() return G_reader_settings:isTrue(ZOOMCTL_KEY) end,
            callback = function() self:_toggleZoomControl() end,
        }
    end
    if _quick_enabled("minimap") then
        items[#items + 1] = {
            text = _("Mini Map"),
            check = G_reader_settings:isTrue(MINIMAP_KEY),
            check_get = function() return G_reader_settings:isTrue(MINIMAP_KEY) end,
            callback = function() self:_toggleMiniMap() end,
        }
    end
    if _quick_enabled("captions") then
        items[#items + 1] = {
            text = _("Image Captions"),
            check = G_reader_settings:nilOrTrue(CAPTIONS_KEY),
            check_get = function() return G_reader_settings:nilOrTrue(CAPTIONS_KEY) end,
            callback = function() self:_toggleCaptions() end,
            dimmed = mini_on,
        }
    end
    if _quick_enabled("bookmarks") then
        items[#items + 1] = {
            -- shorter here than the plugin menu's "Include Bookmarks in
            -- Gallery" — the ⋯ popup context already implies the Gallery
            text = _("Include Bookmarks"),
            check = G_reader_settings:isTrue(BOOKMARKS_KEY),
            callback = function() self:_toggleBookmarks() end,
        }
    end
    if _quick_enabled("invert") then
        items[#items + 1] = {
            -- checkbox drawn in the icon column (see GlimpseMenuRow),
            -- so it lines up with the icons above it
            text = _("Invert in Night Mode"),
            check = G_reader_settings:isTrue(INVERT_KEY),
            check_get = function() return G_reader_settings:isTrue(INVERT_KEY) end,
            callback = function() self:_toggleInvert() end,
        }
    end
    if _quick_enabled("layout") then
        items[#items + 1] = {
            -- opens the Left/Right side chooser; the plugin reopens the drawer
            -- on the chosen side
            text = _("Layout"),
            icon = _PLUGIN_DIR .. "/assets/layout.svg",
            callback = function()
                if self.on_choose_layout then self.on_choose_layout() end
            end,
        }
    end
    if _quick_enabled("minimode") then
        -- An ACTION row naming the destination, not a checkbox: "Mini" read too
        -- close to "Mini Map", and a checkbox row would have to stay open while
        -- this toggle resizes the whole drawer, leaving the popup anchored where
        -- the ⋯ button no longer is. The label and the icon both flip with the
        -- current size, so the row always says where the tap goes.
        local compact = G_reader_settings:isTrue(MINI_MODE_KEY)
        items[#items + 1] = {
            text = compact and _("Switch to Large") or _("Switch to Compact"),
            icon = _PLUGIN_DIR .. "/assets/"
                .. (compact and "scale-up.svg" or "scale-down.svg"),
            callback = function() self:_toggleMiniMode() end,
        }
    end
    -- Gallery is always available, set apart at the very bottom as its own
    -- floating card (it's the most common jump). If the user has turned off
    -- every other Quick Action, it becomes the sole (main) row instead.
    local gallery_item = {
        text = _("Gallery"),
        icon = _PLUGIN_DIR .. "/assets/gallery.svg",
        callback = function() self:_enterGallery() end,
    }
    local footer_item = gallery_item
    if #items == 0 then
        items = { gallery_item }
        footer_item = nil
    end
    -- Pinned beside Gallery, not a Quick Action: adding an image is management
    -- of the book's collection, like the Gallery itself, so it is always here
    -- and needs no settings row. It opens the file browser with the map on
    -- screen in mind, which is when you notice the book's own one is poor.
    -- `self` here is the viewer, so the plugin is reached through the same
    -- `on_add_image` callback the other collection actions use.
    table.insert(items, 1, {
        text = _("Add image…"),
        icon = _PLUGIN_DIR .. "/assets/zoom-plus.svg",
        callback = function()
            if self.on_add_image then self.on_add_image() end
        end,
        separator = true,
    })
    local menu
    menu = GlimpsePopupMenu:new{
        items = items,
        footer_item = footer_item,
        on_rotate = function(rot) self:onSetRotationMode(rot) end,
        -- anchor to the ⋯ button (bottom row): right edge aligned to the
        -- button's right edge (MovableContainer left-aligns on the anchor,
        -- so shift left by our own width, known by the time ensureAnchor
        -- calls this). The button sits near the screen bottom, so the menu
        -- has no room below and pops UP — its bottom lands at the anchor's
        -- y. Lifting y by `gap` above the button top puts a real margin
        -- OUTSIDE the popup, between it and the button (an earlier attempt
        -- put padding INSIDE, under the last row, which was wrong).
        anchor = function()
            -- Top band: the ⋯ button sits mid-screen and this menu is nearly a
            -- full screen tall, so it cannot pop cleanly above or below the
            -- button (it would clamp to span the whole screen). Centre it on
            -- screen instead — a nil anchor makes MovableContainer centre it.
            if self._place == "top" then return end
            local d = self._more_frame and self._more_frame.dimen
            if not d then return end
            local mov = menu.movable
            local w = mov and mov.dimen and mov.dimen.w or 0
            local gap = Screen:scaleBySize(10)
            -- Left drawer: ⋯ sits at the bottom-right, so align the menu's RIGHT
            -- edge to the button's right (it grows left, away from the screen
            -- edge). Right drawer: ⋯ sits at the bottom-left, so align the LEFT
            -- edges instead (it grows right), keeping the menu on-screen.
            local x
            if self._mini then
                -- The card's ⋯ sits low on screen and this menu is tall, so it
                -- cannot fit above the button and clamps down ON it. Move it
                -- clear of the button's column instead: right edge against the
                -- button's left, or the other side when there is no room.
                x = d.x - gap - w
                if x < 0 then x = d.x + d.w + gap end
                x = math.max(0, math.min(x, Screen:getWidth() - w))
            else
                x = self._on_right and d.x or (d.x + d.w - w)
            end
            return Geom:new{ x = x, y = d.y - gap, w = 0, h = d.h }, true
        end,
    }
    -- when the menu closes, also repaint the ⋯ button so its pressed
    -- (inverted) state clears. A live toggle in the menu re-lays-out the drawer
    -- and can MOVE the button, so resolve its rect at dismiss time rather than
    -- copying it at open — otherwise the moved button is left painted dark.
    menu._restore_region = function()
        return self._more_frame and self._more_frame.dimen
    end
    menu.on_dismiss = function()
        if self._more_frame then self._more_frame.inverted = nil end
    end
    -- region function: the anchored rect is only known after the
    -- MovableContainer paints, and a full-screen refresh flashes the map
    UIManager:show(menu, function()
        return "ui", menu:refreshRegion()
    end)
end

-- ⋯ menu "Show in Book": close the drawer and jump the reader to the
-- chapter the current image lives in (the plugin hook does the jump and
-- pushes the previous location so Back returns to the reading position).
function GlimpseViewer:_showInBook()
    local meta = self.image_metas and self.image_metas[self._images_list_cur or 1]
    if meta and self.on_show_in_book then
        self:onClose()
        self.on_show_in_book(meta)
    end
end

-- Each press turns the image a quarter-turn CLOCKWISE on screen (matching
-- the rotate icon's arrow); ImageWidget's rotation_angle is
-- counter-clockwise, so step by -90.
function GlimpseViewer:_rotateCurrent()
    self:_setRotation(((self._cur_rotation or 0) - 90) % 360)
end

function GlimpseViewer:_setRotation(rotation)
    self._cur_rotation = rotation
    self._fit_scale_factor = nil -- rotated image, different fit
    self._scale_factor_0 = nil
    local meta = self.image_metas and self.image_metas[self._images_list_cur]
    if meta and self.set_pref then
        self.set_pref(meta, "rotation",
            self._cur_rotation ~= 0 and self._cur_rotation or nil)
    end
    self:update()
end

function GlimpseViewer:_toggleInvert()
    local cur = self._images_list_cur or 1
    G_reader_settings:saveSetting(INVERT_KEY,
        not G_reader_settings:isTrue(INVERT_KEY))
    -- cached gallery thumbnails have the OLD polarity baked into their
    -- pixels — drop them so the gallery re-renders with the new setting
    if self._thumb_bbs then
        for _, t in pairs(self._thumb_bbs) do
            if t.bb then t.bb:free() end
        end
        self._thumb_bbs = nil
    end
    -- the cached full-res decode has the OLD polarity baked in — drop it so a
    -- later zoom re-decodes with the new setting
    self:_resetHiRes()
    -- re-render so the change is visible immediately (the render closure
    -- reads prefs and night mode live)
    if self.image and self.image_disposable and self.image.free then
        self.image:free()
    end
    self.image = self._images_list[cur]
    if type(self.image) == "function" then
        self.image = self.image()
    end
    self:update()
end

-- ⋯ toggle rows for the two viewer-appearance settings (also in the plugin
-- menu): flip the global setting and re-lay-out so the change shows at once.
function GlimpseViewer:_togglePrevNext()
    G_reader_settings:saveSetting(NAV_BUTTONS_KEY,
        not G_reader_settings:isTrue(NAV_BUTTONS_KEY))
    self:update()
end

function GlimpseViewer:_toggleZoomControl()
    G_reader_settings:saveSetting(ZOOMCTL_KEY,
        not G_reader_settings:isTrue(ZOOMCTL_KEY))
    self:update()
end

function GlimpseViewer:_toggleMiniMap()
    G_reader_settings:saveSetting(MINIMAP_KEY,
        not G_reader_settings:isTrue(MINIMAP_KEY))
    self:update()
end

-- Mini Mode swaps a full edge drawer for a small floating card, so the drawer
-- stops covering most of what it covered a moment ago. Reset to the fitted view
-- (the old scale means nothing in a box of a completely different size) and
-- refresh the WHOLE screen: the vacated area is large and irregular, and a
-- flashing full refresh is the only thing that reliably clears it on e-ink.
-- The mode is rare and deliberate, so the cost is acceptable here.
function GlimpseViewer:_toggleMiniMode()
    G_reader_settings:saveSetting(MINI_MODE_KEY,
        not G_reader_settings:isTrue(MINI_MODE_KEY))
    self._fit_scale_factor = nil
    self._scale_factor_0 = nil
    self.scale_factor = 0
    self._center_x_ratio, self._center_y_ratio = 0.5, 0.5
    -- take the band path, not the interior one: the interior path assumes the
    -- drawer's footprint is unchanged and so skips repainting the page below,
    -- which would leave the old drawer's ink where the card no longer covers
    self._full_band_refresh = true
    self:update()
    self:_refreshWholeScreen()
end

-- One discrete zoom step for the +/− buttons: geometric, so ~4 taps span
-- best-fit → the maximum (Advanced → Maximum zoom). Clamped by
-- _applyNewScaleFactor, which snaps back to fit at/below the floor and caps
-- at the ceiling; a small image with no room to zoom is a no-op.
function GlimpseViewer:_zoomStep(dir)
    if self._gallery_mode then return end
    self:_refreshScaleFactor()
    local fit = self._fit_scale_factor or self:_computeFitScaleFactor()
    if not fit or fit <= 0 then return end
    local maxs = self:_maxScale() or fit
    if maxs <= fit + 1e-4 then return end
    local cur = (self.scale_factor == 0) and fit or self.scale_factor
    local mult = (maxs / fit) ^ (1 / 4)
    self:_applyNewScaleFactor(dir > 0 and cur * mult or cur / mult)
end

function GlimpseViewer:_toggleCaptions()
    G_reader_settings:saveSetting(CAPTIONS_KEY,
        not G_reader_settings:nilOrTrue(CAPTIONS_KEY))
    self:update()
end

-- Flipping "Include Bookmarks in Gallery" changes the image SET (it folds
-- the dogear pages in or out), so unlike the display toggles it can't just
-- repaint — it hands off to the plugin to flip the setting and reopen the
-- viewer, rebuilding the collection (like the scope switch does).
function GlimpseViewer:_toggleBookmarks()
    if self.on_toggle_bookmarks then self.on_toggle_bookmarks() end
end

-- Manual double-tap detection from instant Tap events: a second tap close
-- in time and position counts as a double-tap. Only consulted where the
-- single tap would do nothing (middle area at fit, anywhere while zoomed),
-- so no single-tap action ever has to be delayed or undone.
-- Is this viewer gesture available right now? Settings → Gestures governs the
-- FULL drawer only. Mini Mode hides the ‹/› arrows, the reset button and the
-- zoom control's fit zone, so swipe, pinch and double tap are the only way left
-- to switch image, zoom and reset — the card therefore keeps all three on
-- whatever the settings say. The Gallery is never Mini Mode, so it is unchanged.
function GlimpseViewer:_gestureOn(key)
    if self._mini then return true end
    return G_reader_settings:nilOrTrue(key)
end

function GlimpseViewer:_checkDoubleTap(ges)
    -- Settings → Gestures → Double-tap for maximum zoom (on by default)
    if not self:_gestureOn(GESTURE_DOUBLETAP_KEY) then return end
    local now = time.now()
    local slop = Screen:scaleBySize(50)
    local lt = self._last_tap
    self._last_tap = { time = now, x = ges.pos.x, y = ges.pos.y }
    if lt and now - lt.time < time.ms(350)
       and math.abs(ges.pos.x - lt.x) <= slop
       and math.abs(ges.pos.y - lt.y) <= slop then
        self._last_tap = nil
        self:onGlimpseDoubleTap(nil, ges)
    end
end

-- Double-tap: toggle between best-fit and the max zoom (150% of native,
-- max_zoom_of_native), centered on the tapped point. From fit it jumps
-- straight to max — the full-res decode swaps in (see _new_image_wg) so it's
-- as sharp as the source allows; from any zoomed state it snaps back to fit.
-- Pinch covers everything in between, stepless. (For small images the max is
-- at or below fit, so double-tap just stays at the fit view.)
function GlimpseViewer:onGlimpseDoubleTap(_, ges)
    local was_fit = self.scale_factor == 0
    -- re-center the zoom on the tapped point (harmless when we end up
    -- snapping back to fit — that path resets the center to the middle)
    local wg = self._image_wg
    if wg and ges and ges.pos then
        wg:getSize() -- pan math needs a rendered bb
        local d = wg.dimen
        local cx = d and (d.x + d.w / 2) or Screen:getWidth() / 2
        local cy = d and (d.y + d.h / 2) or Screen:getHeight() / 2
        self._center_x_ratio, self._center_y_ratio =
            wg:getPanByCenterRatio(ges.pos.x - cx, ges.pos.y - cy)
    end
    self:_refreshScaleFactor() -- resolve fit (scale 0) into a number
    if was_fit then
        -- jump to the max zoom (clamped to fit for small images by
        -- _applyNewScaleFactor, which also enforces the same ceiling)
        self:_applyNewScaleFactor(self:_maxScale() or self.scale_factor)
    else
        self.scale_factor = 0
        self._center_x_ratio, self._center_y_ratio = 0.5, 0.5
        self._fast_refresh = true
        self._zooming = true -- snap back to fit is a zoom step too (light path)
        self:update()
        self._zooming = nil
    end
    return true
end

-- Press feedback for the nav buttons: paint the button inverted, then —
-- like upstream Button:onTapSelectButton — DRAIN the refresh queue and
-- yield to the EPDC before running the action. Just queueing the flash
-- refresh doesn't work: the action's own refresh follows milliseconds
-- later and supersedes it before the panel ever shows the flash. The
-- rebuilt button from the switch's update() clears the pressed state.
-- Disabled buttons consume the tap without flashing or acting.
-- Repaint the Mini Mode card's own frame (straight border, then the corner
-- arcs) over whatever just painted inside it. Any partial repaint that touches
-- a control docked on the card's edge needs this: the control's border sits ON
-- the card's, so inverting it for a press flash turns that line white and
-- squares off the card's corner. No-op outside Mini Mode.
function GlimpseViewer:_reapplyCardFrame()
    if not self._mini then return end
    local mf = self.main_frame
    if not (mf and mf.dimen) then return end
    self:_paintMiniBorder(Screen.bb, mf.dimen.x, mf.dimen.y)
    if self._corner_bbs then
        self:_restoreCorners(Screen.bb, mf.dimen.x, mf.dimen.y)
    end
end

function GlimpseViewer:_flashButton(frame, action)
    if frame.disabled then return end
    local d = frame.dimen
    frame.inverted = true
    UIManager:widgetRepaint(frame, d.x, d.y)
    self:_reapplyCardFrame()
    UIManager:setDirty(nil, "fast", d)
    UIManager:forceRePaint()
    UIManager:yieldToEPDC()
    action()
end

-- Same press flash for one zone of the zoom control, then run the action
-- (which repaints the control un-inverted via update()).
function GlimpseViewer:_flashZoomZone(zone, action)
    local zc = self._zoomctl_frame
    if not zc or not zc.dimen then action(); return end
    zc.inverted_zone = zone
    UIManager:widgetRepaint(zc, zc.dimen.x, zc.dimen.y)
    self:_reapplyCardFrame()
    UIManager:setDirty(nil, "fast", zc.dimen)
    UIManager:forceRePaint()
    UIManager:yieldToEPDC()
    action()
end

-- KOReader's configurable top-menu tap zone (DTAP_ZONE_MENU, default the
-- top 1/8 of the screen, full width), as a screen rect. Falls back to the
-- default if the global defaults table isn't reachable for any reason.
function GlimpseViewer:_inTopMenuZone(pos)
    local z = { x = 0, y = 0, w = 1, h = 1 / 8 }
    if G_defaults then
        local zz = G_defaults:readSetting("DTAP_ZONE_MENU")
        if zz then z = zz end
    end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    return pos:intersectWith(Geom:new{
        x = z.x * sw, y = z.y * sh, w = z.w * sw, h = z.h * sh })
end

-- Tap: the top-menu zone opens KOReader's top menu (see onTap); a tap
-- elsewhere outside the drawer closes; on the ⋯ button opens the menu.
-- Image switching is swipe-only (or the optional buttons), which leaves
-- the rest of the image as a double-tap zoom surface.
function GlimpseViewer:onTap(_, ges)
    -- Respect KOReader's own top-of-screen menu trigger: a tap in that
    -- zone opens ONLY the top menu, over the still-open drawer (the ⋯
    -- button was moved to the bottom row precisely to keep this strip
    -- clear). We open the top menu directly rather than letting the tap
    -- fall through to ReaderMenu:onTapShowMenu, which would ALSO open the
    -- bottom config menu whenever the user's show_bottom_menu setting is
    -- on (the default) — here we never want that second menu.
    -- Two conditions gate this. "Respect KOReader top menu activation"
    -- (TOP_MENU_KEY, Advanced) must be on. And KOReader must itself open the
    -- top menu on a tap: activate_menu is "tap" or "swipe_tap" (its default,
    -- read as nil), never "swipe". If either is false, Glimpse keeps the tap.
    if self.on_show_menu and G_reader_settings:nilOrTrue(TOP_MENU_KEY)
       and G_reader_settings:readSetting("activate_menu") ~= "swipe"
       and self:_inTopMenuZone(ges.pos) then
        self.on_show_menu()
        return true
    end
    -- The drag grip's touch area reaches PAST the card's top-right corner, so
    -- test it before the close-on-tap-outside rule: a drag too short to register
    -- as a pan arrives here as a tap, and closing the viewer is the last thing
    -- the user meant by it. A tap on the grip does nothing.
    local grip = self:_gripHitRect()
    if grip and ges.pos:intersectWith(grip) then
        return true
    end
    if ges.pos:notIntersectWith(self.main_frame.dimen) then
        self:onClose()
        return true
    end
    if self._gallery_mode and self._close_frame and self._close_frame.dimen
       and ges.pos:intersectWith(self._close_frame.dimen) then
        self:_flashButton(self._close_frame, function()
            self:_exitGallery()
        end)
        return true
    end
    -- gate on not-gallery: _more_frame keeps its stale dimen (same rect
    -- the Close button now occupies) from the last single-image paint
    if not self._gallery_mode and self._more_frame and self._more_frame.dimen
       and ges.pos:intersectWith(self._more_frame.dimen) then
        if self._more_is_gallery then
            -- no Quick Actions: the button IS the Gallery, so jump straight in
            -- (flash like the other action buttons, no popup)
            self:_flashButton(self._more_frame, function() self:_enterGallery() end)
        else
            -- press feedback: repaint the button inverted (rounded, via its
            -- stencil mask); it stays inverted while the menu is open and
            -- repaints normal on dismiss, whose region covers the button
            local d = self._more_frame.dimen
            self._more_frame.inverted = true
            UIManager:widgetRepaint(self._more_frame, d.x, d.y)
            self:_reapplyCardFrame()
            UIManager:setDirty(nil, "fast", d)
            self:_showMoreMenu()
        end
        return true
    end
    if self._nav_prev_frame and self._nav_prev_frame.dimen
       and ges.pos:intersectWith(self._nav_prev_frame.dimen) then
        self:_flashButton(self._nav_prev_frame, function()
            if self._gallery_mode then self:_galleryGo(-1)
            else self:onShowPrevImage() end
        end)
        return true
    end
    if self._nav_next_frame and self._nav_next_frame.dimen
       and ges.pos:intersectWith(self._nav_next_frame.dimen) then
        self:_flashButton(self._nav_next_frame, function()
            if self._gallery_mode then self:_galleryGo(1)
            else self:onShowNextImage() end
        end)
        return true
    end
    -- zoom control: three stacked zones — plus (top), fit-reset (middle,
    -- inert when already at fit), minus (bottom). Mini Mode has no fit zone,
    -- so there the control is two zones and the bottom one is minus.
    if self._zoomctl_frame and self._zoomctl_frame.dimen
       and ges.pos:intersectWith(self._zoomctl_frame.dimen) then
        local d = self._zoomctl_frame.dimen
        local nz = self._zoomctl_frame.no_fit and 2 or 3
        local zone = math.min(nz - 1, math.max(0,
            math.floor((ges.pos.y - d.y) / (d.h / nz))))
        if nz == 2 and zone == 1 then zone = 2 end   -- bottom zone is minus
        if zone == 0 then
            if not self:_isAtMax() then
                self:_flashZoomZone(0, function() self:_zoomStep(1) end)
            end
        elseif zone == 1 then
            if self:_isOverFit() then
                self:_flashZoomZone(1, function()
                    self.scale_factor = 0
                    self._center_x_ratio, self._center_y_ratio = 0.5, 0.5
                    self:update()
                end)
            end
        else
            if self:_isOverFit() then
                -- flash the LAST visual zone, which is 1 of 2 in Mini Mode
                self:_flashZoomZone(nz - 1, function() self:_zoomStep(-1) end)
            end
        end
        return true
    end
    -- mini map: tap anywhere on the thumbnail to recenter the view there
    -- (an alternative to panning). Ignore taps in the letterbox margins.
    if self._minimap_frame and self._minimap_frame.dimen
       and ges.pos:intersectWith(self._minimap_frame.dimen) then
        local mm = self._minimap_frame
        local d = mm.dimen
        local lx = ges.pos.x - (d.x + mm.off_x)
        local ly = ges.pos.y - (d.y + mm.off_y)
        if lx >= 0 and lx < mm.disp_w and ly >= 0 and ly < mm.disp_h then
            self:_recenterTo(lx / mm.disp_w, ly / mm.disp_h)
        end
        return true
    end
    if self._gallery_mode then
        -- the tab switcher: tap a segment to show that pool (tapping the
        -- already-active segment is a no-op)
        local sw = self._pill_frame
        if sw and sw.hitSegment then
            local seg = sw:hitSegment(ges.pos)
            if seg then
                local tab = (seg == 2) and "ignored" or "shown"
                if tab ~= self._gallery_tab then
                    self:_switchGalleryTab(tab)
                end
                return true
            end
        end
        -- thumbnail: tap opens it ONLY when this pool is what the single-image
        -- view shows (the primary/Gallery tab). A tap on an Ignored
        -- thumbnail does nothing — adding it back is a long-press (see onHold).
        local cell = self:_galleryHit(ges.pos)
        if cell and self._gallery_tab == (self.primary_tab or "shown") then
            self:_exitGallery(cell.idx)
        end
        return true -- no zoom surface in the gallery
    end
    -- dot indicator: tappable as a quick "jump near here" — precisely
    -- hitting an individual dot isn't the point, so the hitbox is padded
    -- well beyond the dots' own tiny paint area
    if self._pill_dots and self._pill_frame and self._pill_frame.dimen then
        local d = self._pill_frame.dimen
        local pad = Screen:scaleBySize(20)
        local hit = Geom:new{
            x = d.x - pad, y = d.y - pad,
            w = d.w + 2 * pad, h = d.h + 2 * pad,
        }
        if ges.pos:intersectWith(hit) then
            local dots = self._pill_dots
            local dd = dots.dimen or d
            local rel = ges.pos.x - dd.x - dots.dot_r
            local idx = math.floor(rel / dots.pitch + 0.5) + 1
            idx = math.min(math.max(idx, 1), dots.nb)
            if idx ~= (self._images_list_cur or 1) then
                self:switchToImageNum(idx)
            end
            return true
        end
    end
    if self.scale_factor ~= 0 then
        -- zoomed: the pill is a "Revert to 100%" button; single taps
        -- elsewhere do nothing (no image switching while zoomed), but a
        -- double-tap goes back to fit
        if self._pill_frame and self._pill_frame.dimen
           and ges.pos:intersectWith(self._pill_frame.dimen) then
            self.scale_factor = 0
            self._center_x_ratio, self._center_y_ratio = 0.5, 0.5
            self:update()
        else
            self:_checkDoubleTap(ges)
        end
        return true
    end
    self:_checkDoubleTap(ges)
    return true
end

-- Physical page-turn keys (upstream maps PgFwd/PgBack to these when the
-- image is a list): in the gallery they flip grid pages instead.
function GlimpseViewer:onShowNextImage()
    if self._gallery_mode then
        self:_galleryGo(1)
        return true
    end
    local nb = self._images_list_nb or 1
    -- "Navigation loops around": Next on the last image goes to the first.
    if G_reader_settings:isTrue(NAV_LOOP_KEY) and nb > 1
            and (self._images_list_cur or 1) >= nb then
        self:switchToImageNum(1)
        return true
    end
    return ImageViewer.onShowNextImage(self)
end

function GlimpseViewer:onShowPrevImage()
    if self._gallery_mode then
        self:_galleryGo(-1)
        return true
    end
    local nb = self._images_list_nb or 1
    -- "Navigation loops around": Previous on the first image goes to the last.
    if G_reader_settings:isTrue(NAV_LOOP_KEY) and nb > 1
            and (self._images_list_cur or 1) <= 1 then
        self:switchToImageNum(nb)
        return true
    end
    return ImageViewer.onShowPrevImage(self)
end

function GlimpseViewer:switchToImageNum(image_num)
    if not self._images_list
       or image_num < 1 or image_num > self._images_list_nb then
        return
    end
    self._cur_rotation = self:_prefFor(image_num).rotation or 0
    self._fit_scale_factor = nil -- different image, different fit
    self._scale_factor_0 = nil
    -- new image: the outgoing image's full-res decode is no longer needed
    self:_resetHiRes()
    -- New image content: flash the panel region on the resulting refresh so
    -- the previous image doesn't ghost through (see the refresh policy in
    -- update()). switchToImageNum → ImageViewer.switchToImageNum → update().
    self._flash_switch = true
    -- take the light refresh path in update() (rebuild chrome, but repaint the
    -- content overlay with a non-dithered image-region refresh instead of a
    -- dithered whole-drawer one) — gated on "Fast image switching"
    self._switching = true
    ImageViewer.switchToImageNum(self, image_num)
    local meta = self.image_metas and self.image_metas[image_num]
    if meta and self.on_image_shown then
        self.on_image_shown(meta, image_num)
    end
    self:_prefetchNeighbors()
end

-- Warm the decode cache for the images on either side of the current one, so
-- the next arrow/swipe is a copy of an already-decoded bitmap instead of a
-- fresh decode+cap-scale. The work runs on a short delay so the just-triggered
-- switch refreshes first, and a generation counter cancels any prefetch left
-- pending when the user keeps moving — only the position they settle on warms,
-- and rapid swiping never piles up stale decodes. Calling the list closure is
-- what populates the shared cache (see the decode closure in showViewer); the
-- copy it returns is ours to free immediately.
function GlimpseViewer:_prefetchNeighbors()
    if self._gallery_mode then return end
    -- ImageViewer keeps the closure list in _images_list; self.image is the
    -- CURRENT decoded bitmap after a switch, not the list.
    local list = self._images_list
    if type(list) ~= "table" then return end
    self._prefetch_gen = (self._prefetch_gen or 0) + 1
    local gen = self._prefetch_gen
    local cur = self._images_list_cur or 1
    local nb = self._images_list_nb or 1
    local targets = {}
    if cur + 1 <= nb then targets[#targets + 1] = cur + 1 end
    if cur - 1 >= 1 then targets[#targets + 1] = cur - 1 end
    for _, idx in ipairs(targets) do
        local fn = list[idx]
        if type(fn) == "function" then
            UIManager:scheduleIn(0.15, function()
                if self._prefetch_gen ~= gen then return end
                local ok, bb = pcall(fn)
                if ok and bb and bb.free then bb:free() end
            end)
        end
    end
end

-- In fit-to-screen mode panning is a no-op, so horizontal swipes act as
-- prev/next (feels like page turns) and other directions are swallowed —
-- upstream would close the viewer on swipe-south at fit, too easy to hit
-- accidentally now that switching is swipe-only (closing stays on
-- tap-outside). Zoomed in, delegate to upstream so swipes keep panning.
function GlimpseViewer:onSwipe(arg, ges)
    -- A drag off the grip arrives as a Swipe whenever the finger never pauses
    -- ("swipe happens if we don't hold at any moment") — which is what a brisk
    -- drag looks like. Move the card here too, or the gesture does nothing at
    -- all. For a swipe, gesturedetector reports pos = the CONTACT point and
    -- end_pos = the lift point (unlike every other gesture), so the delta is
    -- end_pos - pos and the hit test uses pos directly.
    if self._mini and ges and ges.pos and self:_startCardDrag(ges.pos) then
        local ep = ges.end_pos
        if ep then
            self:_commitCardDrag(ep.x - ges.pos.x, ep.y - ges.pos.y)
        else
            self._dragging = false
        end
        return true
    end
    if self._gallery_mode then
        local d = ges.direction
        if d == "west" or d == "east" then
            local forward = d == "west"
            if BD.mirroredUILayout() then forward = not forward end
            self:_galleryGo(forward and 1 or -1)
        end
        return true
    end
    if self.scale_factor == 0 then
        -- Settings → Gestures → Swipe left/right to navigate (on by default).
        -- Only the single-image nav is gated; the Gallery's swipe-to-page is
        -- its primary affordance and stays on.
        local d = ges.direction
        if self._images_list and (d == "west" or d == "east")
                and self:_gestureOn(GESTURE_SWIPE_KEY) then
            local forward = d == "west"
            if BD.mirroredUILayout() then forward = not forward end
            if forward then
                self:onShowNextImage()
            else
                self:onShowPrevImage()
            end
        end
        return true
    end
    return ImageViewer.onSwipe(self, arg, ges)
end

-- Upstream ImageViewer closes on ANY multiswipe (a direction-changing
-- gesture). While panning a zoomed image, a curved or hooked drag is very
-- easily reclassified from a pan into a multiswipe, which would close the
-- drawer mid-pan — the "panning sometimes just closes Glimpse" bug. Glimpse
-- closes by tapping outside the panel instead, so swallow multiswipes here.
function GlimpseViewer:onMultiSwipe(_, ges)
    return true
end

-- Settings → Gestures → Pinch to zoom in/out (on by default). Spread zooms
-- in, pinch zooms out (upstream ImageViewer); swallow both when the user has
-- turned the gesture off, so a stray pinch can't change the zoom.
function GlimpseViewer:onSpread(arg, ges)
    if not self:_gestureOn(GESTURE_PINCH_KEY) then return true end
    return ImageViewer.onSpread(self, arg, ges)
end

function GlimpseViewer:onPinch(arg, ges)
    if not self:_gestureOn(GESTURE_PINCH_KEY) then return true end
    return ImageViewer.onPinch(self, arg, ges)
end

-- Long-press a Gallery thumbnail opens a small anchored menu with the one
-- move action for that pool (Ignore this image / Add back to Gallery);
-- see _openMoveMenu. Outside the gallery, defer to upstream (long-press
-- starts a pan on a zoomed image).
function GlimpseViewer:onHold(_, ges)
    if self._gallery_mode then
        local cell = self:_galleryHit(ges.pos)
        if cell then self:_openMoveMenu(cell, ges.pos) end
        return true
    end
    -- Mini Mode: a hold that starts on the drag grip moves the whole card
    -- (a press-and-drag without the hold arrives as Pan instead — see onPan).
    if self:_startCardDrag(ges.pos) then return true end
    return ImageViewer.onHold(self, _, ges)
end

-- Touch area of the drag grip, which is larger than the glyph. The grip is a
-- small mark tucked into the card's top-right corner, so a finger that lands a
-- few pixels off used to miss it: a short drag then fell through as a tap on
-- the page, and a tap outside the card CLOSES the viewer. The rect therefore
-- grows on all sides, and further up and to the right, past the card's own edge
-- (out = the grip's inset + the border + the same margin). onTap also swallows
-- taps inside it, so a miss does nothing instead of closing.
function GlimpseViewer:_gripHitRect()
    local d = self._mini and self._grip_frame and self._grip_frame.dimen
    if not d then return nil end
    local pad = Screen:scaleBySize(8)
    local out = self.mini_grip_inset + self.panel_border + pad
    return Geom:new{
        x = d.x - pad, y = d.y - out,
        w = d.w + pad + out, h = d.h + out + pad,
    }
end

-- Begin a card drag if `pos` is on the grip. Records where the card sits so
-- both gesture paths can apply their delta to the same origin. Returns true
-- when the drag was claimed, so the caller consumes the gesture and no image
-- pan starts underneath.
function GlimpseViewer:_startCardDrag(pos)
    local hit = self:_gripHitRect()
    if not hit then return false end
    if not pos or not pos.intersectWith or pos:notIntersectWith(hit) then
        return false
    end
    self._drag_org_x = self._mini_x or 0
    self._drag_org_y = self._mini_y or 0
    -- the hold path measures its delta from the press point; the pan path
    -- reads ges.relative instead and overwrites _drag_dx/_drag_dy as it goes
    self._drag_from_x, self._drag_from_y = pos.x, pos.y
    self._drag_dx, self._drag_dy = 0, 0
    self._dragging = true
    return true
end

-- Commit a Mini Mode card drag: move the card by (dx, dy), clamp it fully
-- on-screen, store the position as free-travel ratios and repaint. Like panBy
-- this lands the card in ONE step on release rather than tracking the finger —
-- e-ink has no waveform that redraws a moving window cleanly.
function GlimpseViewer:_commitCardDrag(dx, dy)
    self._dragging = false
    local SW, SH = Screen:getWidth(), Screen:getHeight()
    local w, h = self._panel_w, self._panel_h
    local nx = self._drag_org_x + (dx or 0)
    local ny = self._drag_org_y + (dy or 0)
    nx = math.min(math.max(nx, 0), math.max(0, SW - w))
    ny = math.min(math.max(ny, 0), math.max(0, SH - h))
    if nx == self._mini_x and ny == self._mini_y then return end
    local tx, ty = SW - w, SH - h
    G_reader_settings:saveSetting(MINI_POS_KEY, {
        x = tx > 0 and (nx / tx) or 0,
        y = ty > 0 and (ny / ty) or 0,
    })
    -- The card vacates its old rect, so the refresh has to span both positions
    -- (and both shadows) AND repaint the page underneath. _full_band_refresh
    -- takes the path that keeps the numeric alpha (page repainted below) and
    -- combines the old and new rects, instead of the interior path that assumes
    -- the footprint never moved.
    local old = self.main_frame.dimen and self.main_frame.dimen:copy()
    self._full_band_refresh = true
    self:update()
    if old then
        local region = self:_growForShadow(old)
        local now = self.main_frame.dimen
        if now then region = region:combine(self:_growForShadow(now:copy())) end
        UIManager:setDirty("all", "ui", region)
    end
end

-- Upstream ImageViewer:onHoldRelease turns a hold-with-no-move into a
-- full-screen refresh (self.dithered + setDirty "full"). Over the drawer that
-- flashes the whole page and re-blends the side shadow, so a stray long-press
-- on the image reads as a glitch. Drop that branch: a hold that actually
-- moved still pans a zoomed image, a stationary one is simply ignored. (In
-- the gallery the hold already opened the move menu, so nothing to release.)
function GlimpseViewer:onHoldRelease(_, ges)
    if self._gallery_mode then return true end
    if self._dragging then
        self:_commitCardDrag(ges.pos.x - (self._drag_from_x or ges.pos.x),
            ges.pos.y - (self._drag_from_y or ges.pos.y))
        return true
    end
    if self._panning then
        self._panning = false
        self._pan_relative_x = ges.pos.x - self._pan_relative_x
        self._pan_relative_y = ges.pos.y - self._pan_relative_y
        if math.abs(self._pan_relative_x) >= self.pan_threshold
                or math.abs(self._pan_relative_y) >= self.pan_threshold then
            self:panBy(-self._pan_relative_x, -self._pan_relative_y)
        end
    end
    return true
end

-- Repaint just the overlay (image + all chrome) with the given refresh mode,
-- WITHOUT re-running the drawer's panel/shadow paint (that only changes on
-- open/close and re-blending it would darken the shadow). Used by the light
-- zoom path. Non-dithered: a zoom step doesn't need it, and a lingering
-- dithered flag on self/the image would otherwise infect the regional refresh.
function GlimpseViewer:_repaintOverlayFast(mode)
    -- OverlapGroup never updates its own dimen.x/y on paint, but the image
    -- layer (a FrameContainer filling the same content area) does — so use it
    -- for the absolute origin and the refresh region.
    local ov, il = self._overlay, self._image_layer
    if not (ov and il) then return false end
    local ox, oy, region
    if il.dimen then
        ox, oy, region = il.dimen.x, il.dimen.y, il.dimen
    else
        -- fresh overlay (rebuilt this update, e.g. a light image switch): it
        -- hasn't painted yet, so derive the content origin from the persistent
        -- main_frame + its paddings. widgetRepaint sets il.dimen for next time.
        local mf = self.main_frame
        if not (mf and mf.dimen) then return false end
        ox = mf.dimen.x + (mf.padding_left or 0)
        oy = mf.dimen.y + (mf.padding_top or 0)
        region = Geom:new{ x = ox, y = oy, w = self.width, h = self.height }
    end
    self.dithered = false
    if self._image_wg then self._image_wg.dithered = false end
    UIManager:widgetRepaint(ov, ox, oy)
    -- The overlay paints the image's SQUARE corners over the panel's rounded
    -- corner notches. A full paint fixes this in main_frame.paintTo via
    -- _restoreCorners; the light path skips main_frame, so re-blend the saved
    -- rounded corners here too — otherwise the drawer reads as a full rectangle
    -- after a zoom step.
    local mf = self.main_frame
    if self._mini then
        self:_reapplyCardFrame()
    elseif self._corner_bbs and mf and mf.dimen then
        self:_restoreCorners(Screen.bb, mf.dimen.x, mf.dimen.y)
    end
    UIManager:setDirty(nil, mode, region)
    return true
end

-- On the SDL emulator, mouse wheel / two-finger trackpad scroll arrives as
-- a fake pan gesture tagged mousewheel_direction (real devices never send
-- it): treat it as zoom, so pinch can be tested without a touchscreen.
--
-- Panning otherwise falls through to the stock ImageViewer, which repositions
-- the image once on release (onPanRelease → panBy → one clean refresh). We
-- tried live finger-tracking (updating several times a second during the drag)
-- but every e-ink waveform failed on device: "ui"/REAGL black-wipes (flashes)
-- each frame, and the fast waveforms ("fast"/"a2") leave the image an
-- unreadable merged ghost. Since panning a zoomed image changes ~the whole
-- image area every frame, there's no small region to isolate and no waveform
-- that is fast, non-flashing AND ghost-free at once — so we match the native
-- viewer's jump-on-release behaviour instead. (Zoom keeps its light-update
-- speedup; that's a discrete step, not continuous motion.)
function GlimpseViewer:onPan(arg, ges)
    if ges and ges.mousewheel_direction and ges.mousewheel_direction ~= 0 then
        if ges.mousewheel_direction > 0 then
            self:onZoomIn(0.2)
        else
            self:onZoomOut(0.2)
        end
        return true
    end
    -- Mini Mode card drag. A Hold only fires when the user holds STILL at the
    -- start; a plain press-and-drag arrives here as Pan, which is what the grip
    -- has to answer or the gesture falls through and pans the image instead.
    -- ges.pos is the CURRENT point and ges.relative the delta since the press,
    -- so the press point is pos - relative — that is what must be on the grip.
    if self._mini and ges and ges.pos and ges.relative then
        if not self._dragging then
            -- gesturedetector gives the press point as start_pos; fall back to
            -- pos - relative, which is the same point, if it is ever absent
            local sp = ges.start_pos
            if not sp then
                sp = Geom:new{ x = ges.pos.x - (ges.relative.x or 0),
                               y = ges.pos.y - (ges.relative.y or 0), w = 1, h = 1 }
            end
            self:_startCardDrag(sp)
        end
        if self._dragging then
            -- keep only the latest cumulative delta; the card jumps once on
            -- release, exactly like the image pan below
            self._drag_dx = ges.relative.x or 0
            self._drag_dy = ges.relative.y or 0
            return true
        end
    end
    return ImageViewer.onPan(self, arg, ges)
end

function GlimpseViewer:onPanRelease(arg, ges)
    if self._dragging then
        self:_commitCardDrag(self._drag_dx, self._drag_dy)
        return true
    end
    return ImageViewer.onPanRelease(self, arg, ges)
end

-- Zoom-out floor: never below best-fit. The fit factor is captured while
-- we're still in fit mode (scale_factor == 0 means "fit" upstream, and
-- _refreshScaleFactor is what resolves it to a number in every zoom path);
-- reaching it snaps back to fit mode proper, which recenters the image
-- and re-enables swipe navigation.
-- True only when the image is actually spilling past its fit size —
-- scale_factor ~= 0 alone isn't enough: a restored view can carry a
-- scale_factor equal to fit. Chrome (the "Fit" pill button) should only
-- appear when there's somewhere to revert TO.
function GlimpseViewer:_isOverFit()
    if self.scale_factor == 0 then return false end
    local fit = self._fit_scale_factor or self:_computeFitScaleFactor() or 1
    return self.scale_factor > fit + 0.001
end

-- True when the image is zoomed all the way in (at the max-zoom ceiling), so
-- the + step can't do anything more. scale_factor 0 is fit, never the max.
function GlimpseViewer:_isAtMax()
    if self.scale_factor == 0 then return false end
    local maxs = self:_maxScale()
    if not maxs then return false end
    return self.scale_factor >= maxs - 0.001
end

-- Best-fit factor for the current image, computed from its dimensions the
-- same way the widget's render resolves scale 0. Used when the fit factor
-- is needed before the viewer has ever been in fit mode (e.g. a restored
-- zoomed view) or before the first render.
function GlimpseViewer:_computeFitScaleFactor()
    local iw = self.image and self.image.getWidth and self.image:getWidth()
    local ih = self.image and self.image.getHeight and self.image:getHeight()
    if iw and ih and iw > 0 and ih > 0 then
        if self._cur_rotation == 90 or self._cur_rotation == 270 then
            iw, ih = ih, iw
        end
        -- capped at 1.5: an image smaller than the content box shows a
        -- bit larger than its native pixel size instead of being blown
        -- up all the way to fill the box (the old cap of exactly 1 read
        -- as needlessly tiny for genuinely small images) — but never
        -- more than what actually fits without spilling over the edges,
        -- so an image with less than 50% headroom just fills the box
        -- instead. This is also the zoom-out floor: such an image can't
        -- be zoomed below this boosted size either.
        return math.min(1.5,
            (self.width - self.image_padding * 2) / iw,
            (self.img_container_h - self.image_padding * 2) / ih)
    end
end

-- The current image's displayed dimensions (native pixels, after rotation).
-- Used for the mini map's aspect and letterbox math.
function GlimpseViewer:_displayedImageSize()
    local iw = self.image and self.image.getWidth and self.image:getWidth()
    local ih = self.image and self.image.getHeight and self.image:getHeight()
    if not (iw and ih and iw > 0 and ih > 0) then return end
    if self._cur_rotation == 90 or self._cur_rotation == 270 then
        iw, ih = ih, iw
    end
    return iw, ih
end

-- A mini-map thumbnail of the current image, drawn at disp_w x disp_h in the
-- on-screen orientation (rotated to match _cur_rotation). Caller owns the
-- returned buffer. Cached by size + image index + rotation + night.
function GlimpseViewer:_minimapThumb(disp_w, disp_h)
    disp_w, disp_h = math.floor(disp_w + 0.5), math.floor(disp_h + 0.5)
    if disp_w < 1 or disp_h < 1 then return end
    local deg = self._cur_rotation or 0
    -- pre-rotation target size: swap for a quarter turn
    local pre_w, pre_h = disp_w, disp_h
    if deg == 90 or deg == 270 then pre_w, pre_h = disp_h, disp_w end
    local src = self._images_list and self._images_list[self._images_list_cur or 1]
    local own = false
    if type(src) == "function" then src = src(); own = true end
    if not src or not src.getWidth then return end
    local sw, sh = src:getWidth(), src:getHeight()
    local scaled = RenderImage:scaleBlitBuffer(src,
        math.max(1, pre_w), math.max(1, pre_h), own)
    -- scaleBlitBuffer frees `own` sources; a non-owned source stays untouched
    local rotated = rotate_bb_quadrant(scaled, deg)
    if rotated ~= scaled then scaled:free() end
    return rotated
end

-- (Re)build the mini map into the current overlay. Removes any existing map
-- first, then adds a fresh one when it should show (enabled, single-image,
-- zoomed in past the fitted view). Called from both the full update() and the
-- zoom light path, because the map appears/disappears as zoom crosses fit.
-- Docks to the left of the zoom control when that is on (touching corners
-- squared); otherwise stands alone in the control's slot, all corners rounded.
-- Its box aspect follows the image area — landscape in a band, portrait in a
-- side panel.
function GlimpseViewer:_buildMiniMap()
    local overlay = self._overlay
    if not overlay then return end
    -- drop any existing map from the overlay group and free it
    if self._minimap_frame then
        for i = #overlay, 1, -1 do
            if overlay[i] == self._minimap_frame then
                table.remove(overlay, i)
                break
            end
        end
        self._minimap_frame:free()
        self._minimap_frame = nil
    end
    -- Revert the zoom control's squared seam corners and group shadow whenever no
    -- map is docked (done BEFORE the early returns, so zooming back to fit rounds
    -- it again and restores its own shadow).
    if self._zoomctl_frame then
        self._zoomctl_frame.square_side = nil
        self._zoomctl_frame.group_shadow = nil
    end
    local show_mm = (not self._gallery_mode)
        and G_reader_settings:isTrue(MINIMAP_KEY)
        and self:_isOverFit()
    if not show_mm then return end
    local iw, ih = self:_displayedImageSize()
    if not (iw and ih) then return end
    local image_area_w = self._mini and self.width
        or (self.width - self.image_right_gap)
    local btn_gap = self._mini and 0 or Screen:scaleBySize(10)
    -- match the bottom-row lift used in update() (top band clears its rounded
    -- bottom corners), so the standalone-fallback map anchors on the same line
    local btn_inset = self._mini and 0
        or (self._place == "top" and self.panel_radius
            or Screen:scaleBySize(14))
    local show_zc = (not self._gallery_mode)
        and G_reader_settings:isTrue(ZOOMCTL_KEY)
    local border = GlimpseMiniMap.border
    local zc = self._zoomctl_frame
    -- The map is EXACTLY as tall as the zoom control so the two merge into one
    -- group; when docked they overlap by one border so their shared edge reads
    -- as a single seam, and the four outer corners are the only rounded ones.
    -- Mini Mode breaks the equal-height merge: the map lives in the card's
    -- bottom-LEFT corner and the zoom control on the right, so they never touch.
    -- Size it off the card instead (about a third of it, as in the design).
    local box_h = self._mini and math.floor(self.height / 3)
        or (show_zc and zc and zc:getSize().h) or GlimpseZoomControl.height
    -- Fit the WHOLE image to that height and wrap the box tightly around it (no
    -- letterbox): the box width follows the image's aspect. If that would spill
    -- across the image area, cap the width and shrink the image to fit, centring
    -- it vertically so the box height (and the merge) stays put.
    local inner_h = box_h - 2 * border
    local disp_h = math.max(1, inner_h)
    local disp_w = math.max(1, math.floor(disp_h * iw / ih + 0.5))
    local max_inner
    if self._mini then
        -- keep the card's map to a corner badge of a fixed maximum width; a
        -- wide image just shrinks to fit it (see mini_map_max_w)
        max_inner = self.mini_map_max_w - 2 * border
    else
        max_inner = image_area_w - 2 * Screen:scaleBySize(14) - 2 * border
        if show_zc and zc then
            max_inner = max_inner - zc:getSize().w - btn_gap + border
        end
    end
    -- Cap a wide (landscape/panorama) map so it can't stretch across the image.
    -- Past max_aspect the whole image letterboxes into a bounded box; box_h stays
    -- the zoom control height, so the equal-height merge still holds.
    max_inner = math.min(max_inner, math.floor(inner_h * GlimpseMiniMap.max_aspect + 0.5))
    if disp_w > max_inner and max_inner > 0 then
        disp_w = max_inner
        disp_h = math.max(1, math.floor(disp_w * ih / iw + 0.5))
    end
    local box_w = disp_w + 2 * border
    if self._mini then
        -- nothing docks to the card's map, so its height need not stay fixed:
        -- wrap the box tightly around the image instead of letterboxing it,
        -- which on a small card would only waste the corner
        inner_h = disp_h
        box_h = disp_h + 2 * border
    end
    box_h = math.floor(box_h + 0.5)
    local inner_w = box_w - 2 * border
    local off_x = border + math.floor((inner_w - disp_w) / 2 + 0.5)
    local off_y = border + math.floor((inner_h - disp_h) / 2 + 0.5)
    local mm = GlimpseMiniMap:new{
        box_w = box_w, box_h = box_h,
        off_x = off_x, off_y = off_y,
        disp_w = disp_w, disp_h = disp_h,
        thumb = self:_minimapThumb(disp_w, disp_h),
        viewer = self,
        -- The card's map is small and sits in a corner, so the design gives it
        -- a tighter arc than the docked one, which matches the zoom control.
        radius = self._mini and Screen:scaleBySize(4) or nil,
        outline = self._mini or false,   -- Mini Mode: white ring, no shadow
        -- flush into the card's bottom-left corner, so no ring on those edges
        outline_sides = self._mini and
            { t = true, b = false, l = false, r = true } or nil,
    }
    local mx, my
    if self._mini then
        -- MERGE into the card's bottom-left corner: the overlay sits inside the
        -- card's border (main_frame pads by panel_border on every edge), so push
        -- the map out by that border. Its own left and bottom borders then land
        -- ON the card's, and the pair reads as one line instead of two.
        -- Only the corner facing the image interior stays rounded; the other
        -- three follow the card's own edge (the bottom-left is the card's own
        -- corner, which _restoreCorners paints back on top).
        mx = -self.panel_border
        my = self.height - box_h + self.panel_border
        mm.corners = { tl = false, bl = false, br = false, tr = true }
    elseif show_zc and zc and zc.overlap_offset then
        -- dock against the control's RESOLVED position (post right-side mirror):
        -- overlap the seam by one border, square the two touching corners on both
        -- widgets, and keep the outer corners rounded.
        local zoff = zc.overlap_offset
        local zsz = zc:getSize()
        my = zoff[2]                             -- same top; equal height
        if self._on_right then
            mx = zoff[1] + zsz.w - border        -- map to the RIGHT of the control
            mm.corners = { tl = false, bl = false, tr = true, br = true }
            zc.square_side = "right"
        else
            mx = zoff[1] - box_w + border        -- map to the LEFT of the control
            mm.corners = { tl = true, bl = true, tr = false, br = false }
            zc.square_side = "left"
        end
        -- one shadow for the merged group; the map skips its own
        mm.no_shadow = true
        zc.group_shadow = {
            x_off = math.min(mx - zoff[1], 0),
            w = zsz.w + box_w - border,
            h = zsz.h,
        }
    else
        mm.corners = { tl = true, tr = true, bl = true, br = true }
        local anchor = self._nav_next_frame
            or (self._more_frame and self._more_frame.overlap_offset
                and self._more_frame)
        if anchor and anchor.overlap_offset then
            local asz = anchor:getSize()
            -- Align the map to the anchor so it grows toward the panel INTERIOR,
            -- not off the nearest edge. The zoom control is button-width so it can
            -- always right-align, but a wide (landscape) map right-aligned to an
            -- inner-edge button — e.g. ⋯ on a right-side panel with nav buttons
            -- off — would spill outside. Left-align when the anchor sits in the
            -- left half of the content, right-align otherwise.
            if anchor.overlap_offset[1] + asz.w / 2 < self.width / 2 then
                mx = anchor.overlap_offset[1]                     -- grow right
            else
                mx = anchor.overlap_offset[1] + (asz.w - box_w)   -- grow left
            end
            my = anchor.overlap_offset[2] - btn_gap - box_h
        else
            mx = image_area_w - box_w
            my = self.height - box_h - btn_inset
        end
        -- keep the box fully inside the content area regardless of image aspect
        mx = math.max(0, math.min(mx, self.width - box_w))
    end
    mm.overlap_offset = { mx, my }
    self._minimap_frame = mm
    table.insert(overlay, mm)
end

-- Recenter the zoomed image so (cx,cy) — image-normalized 0..1 — is centred in
-- the viewport, clamped to the pannable range. Used by a tap on the mini map,
-- as an alternative to panning. Mirrors panBy's tail (offset + refresh).
function GlimpseViewer:_recenterTo(cx, cy)
    local wg = self._image_wg
    if not wg or not wg._bb then return end
    cx = math.min(math.max(cx, 0.5 - wg._max_off_center_x_ratio),
        0.5 + wg._max_off_center_x_ratio)
    cy = math.min(math.max(cy, 0.5 - wg._max_off_center_y_ratio),
        0.5 + wg._max_off_center_y_ratio)
    local ox = math.floor(cx * wg._bb_w - wg.width / 2)
    local oy = math.floor(cy * wg._bb_h - wg.height / 2)
    if ox == wg._offset_x and oy == wg._offset_y then return end
    wg._offset_x, wg._offset_y = ox, oy
    wg.center_x_ratio, wg.center_y_ratio = cx, cy
    self._center_x_ratio, self._center_y_ratio = cx, cy
    self._skip_shadow_paint = true
    self.dithered = false
    local alpha = self.alpha
    self.alpha = false
    UIManager:setDirty(self, function()
        return "ui", wg.dimen or self.main_frame.dimen, false
    end)
    self.alpha = alpha
end

function GlimpseViewer:_refreshScaleFactor()
    if self._gallery_mode then
        -- no zoom in the gallery; also keeps upstream from resolving
        -- scale_factor 0 into a number while no image widget exists
        return
    end
    if self.scale_factor == 0 then
        if self._image_wg then
            self._image_wg:getSize() -- force a render: resolves 0 → fit
        end
        local fit = self._image_wg and self._image_wg:getScaleFactor()
        if not fit or fit <= 0 then
            -- the widget only resolves 0 → fit on its first render; when a
            -- zoom arrives before that (e.g. wheel events in one UI tick),
            -- compute best-fit the same way its render does
            fit = self:_computeFitScaleFactor()
        end
        if fit and fit > 0 then
            self._fit_scale_factor = fit
            self._scale_factor_0 = fit -- lets upstream resolve 0 pre-render
        end
    end
    ImageViewer._refreshScaleFactor(self)
end

function GlimpseViewer:_applyNewScaleFactor(new_factor)
    if self._gallery_mode then return end
    self._fast_refresh = true -- mid-gesture zoom step: skip dithering
    -- Route the update() these paths trigger (here, and inside the upstream
    -- clamp below) through the light image-only rebuild — a zoom step never
    -- changes the surrounding chrome. Covers pinch, the +/− buttons, and
    -- double-tap alike, since all of them land here.
    self._zooming = true
    if self._image_wg then
        -- upstream reads the widget's extrema, which need a rendered bb
        self._image_wg:getSize()
    end
    local fit = self._fit_scale_factor
    if not fit then
        -- a restored view opens already zoomed, never passing through fit
        -- mode where the floor is normally captured — compute it now so
        -- zooming out can't escape below best-fit
        fit = self:_computeFitScaleFactor()
        self._fit_scale_factor = fit
    end
    -- Ceiling: pinch may push a little past 100% (up to max_zoom_of_native)
    -- for readability, but no further — beyond that it's pure upscaling with
    -- no new detail. Bounds both pinch and any programmatic zoom.
    local ceil = self:_maxScale()
    if ceil and new_factor > ceil then new_factor = ceil end
    if fit and new_factor <= fit then
        if self.scale_factor ~= 0 then
            self.scale_factor = 0
            self._center_x_ratio, self._center_y_ratio = 0.5, 0.5
            self:update()
        end
        self._zooming = nil
        return
    end
    ImageViewer._applyNewScaleFactor(self, new_factor)
    self._zooming = nil
end

-- The scale_factor (in capped-bitmap units) at which the image shows at
-- exactly 100% — 1 native image pixel per screen pixel. Native dimensions
-- come from the scanner's header sniff (meta.width); when the resting bitmap
-- was never capped (small/medium images) 100% is just 1.0. Rotation doesn't
-- affect the ratio (both widths are pre-rotation). Returns nil if we can't
-- tell, leaving the memory-based extrema as the only ceiling.
function GlimpseViewer:_nativeScale()
    local lo = self.image
    if not lo or not lo.getWidth then return nil end
    local lo_w = lo:getWidth()
    if lo_w <= 0 then return nil end
    local meta = self.image_metas and self.image_metas[self._images_list_cur or 1]
    local nat_w = meta and meta.width
    if not nat_w or nat_w <= lo_w then return 1.0 end
    return nat_w / lo_w
end

-- Zoom ceiling in capped-bitmap units: native size × the readability
-- multiplier (max_zoom_of_native). Both the pinch clamp and the double-tap
-- target land here. The base ImageWidget also caps scaling by a memory/area
-- limit (getScaleFactorExtrema); when the readability ceiling is higher than
-- that limit, the widget cap is the real ceiling. Take the smaller of the two
-- so "at max" (the disabled +, the double-tap target) matches what the widget
-- will actually render — this matters most for a high custom max_zoom_of_native
-- on an already-large image, where the memory cap binds well below the setting.
function GlimpseViewer:_maxScale()
    local nat = self:_nativeScale()
    -- Read the setting HERE, not once at construction. Advanced -> Maximum zoom
    -- is reachable from KOReader's top menu while the panel is open, and a
    -- viewer that had copied the value into a field stayed on the old ceiling
    -- until it was closed and reopened.
    local ceil = nat and nat * _maxZoomMult()
    local wg = self._image_wg
    if wg and wg._bb and wg.getScaleFactorExtrema then
        local ok, _minf, wmax = pcall(wg.getScaleFactorExtrema, wg)
        if ok and wmax and (not ceil or wmax < ceil) then
            ceil = wmax
        end
    end
    return ceil
end

-- Forked from ImageWidget:panBy — the same crop-offset math on the
-- already rendered bitmap, minus its UIManager:setDirty("all", ...):
-- "all" marks every window dirty, so each pan step repainted the whole
-- book page below the drawer (a full-screen per-pixel Lua blit on
-- SW-invert night devices) and re-blended the shadow. Panning changes
-- nothing outside the image, so repaint the drawer only, undithered.
function GlimpseViewer:panBy(x, y)
    local wg = self._image_wg
    if not wg or not wg._bb then return end
    local cx = (x + wg._offset_x + wg.width / 2) / wg._bb_w
    local cy = (y + wg._offset_y + wg.height / 2) / wg._bb_h
    cx = math.min(math.max(cx, 0.5 - wg._max_off_center_x_ratio),
        0.5 + wg._max_off_center_x_ratio)
    cy = math.min(math.max(cy, 0.5 - wg._max_off_center_y_ratio),
        0.5 + wg._max_off_center_y_ratio)
    local ox = math.floor(cx * wg._bb_w - wg.width / 2)
    local oy = math.floor(cy * wg._bb_h - wg.height / 2)
    if ox == wg._offset_x and oy == wg._offset_y then return end
    wg._offset_x, wg._offset_y = ox, oy
    wg.center_x_ratio, wg.center_y_ratio = cx, cy
    -- keep the viewer's ratios in sync (zoom math and the saved view
    -- state read these, like upstream panBy does)
    self._center_x_ratio, self._center_y_ratio = cx, cy
    self._skip_shadow_paint = true
    self.dithered = false -- mid-gesture step: skip dithering
    local alpha = self.alpha
    self.alpha = false -- see update(): nil would fall back to the class 0.25
    UIManager:setDirty(self, function()
        return "ui", wg.dimen or self.main_frame.dimen, false
    end)
    self.alpha = alpha
end

function GlimpseViewer:_hideCurrentImage()
    local cur = self._images_list_cur
    local meta = self.image_metas and self.image_metas[cur]
    if meta and self.on_hide then
        self.on_hide(meta)
    end
    table.remove(self._images_list, cur)
    if self.image_metas then
        table.remove(self.image_metas, cur)
    end
    local nb = self._images_list_nb - 1
    self._images_list_nb = nb
    if nb < 1 then
        self:onClose()
        UIManager:show(Notification:new{
            text = _("Image ignored."),
        })
        return
    end
    if self.image and self.image_disposable and self.image.free then
        self.image:free()
        self.image = nil
    end
    self:_resetHiRes() -- the removed image's full-res decode is done with
    local new_cur = math.min(cur, nb)
    self._cur_rotation = self:_prefFor(new_cur).rotation or 0
    self.image = self._images_list[new_cur]
    if type(self.image) == "function" then
        self.image = self.image()
    end
    self._images_list_cur = new_cur
    self:update()
    UIManager:show(Notification:new{
        text = _("Image ignored."),
    })
    local meta2 = self.image_metas and self.image_metas[new_cur]
    if meta2 and self.on_image_shown then
        self.on_image_shown(meta2, new_cur)
    end
end

-- Single-view "Remove bookmark": delete the dogear in the book (via the
-- plugin callback) and drop this item in place, then advance to a neighbour —
-- the same in-list surgery as _hideCurrentImage. image/image_metas ARE the
-- shown pool (bookmarks only exist when "shown" is primary), so removing here
-- keeps the Gallery consistent without a reopen.
function GlimpseViewer:_removeCurrentBookmark()
    local cur = self._images_list_cur
    local meta = self.image_metas and self.image_metas[cur]
    if not (meta and meta.is_bookmark) then return end
    if self.on_remove_bookmark then
        self.on_remove_bookmark(meta, false)
    end
    table.remove(self._images_list, cur)
    if self.image_metas then
        table.remove(self.image_metas, cur)
    end
    local nb = self._images_list_nb - 1
    self._images_list_nb = nb
    if nb < 1 then
        self:onClose()
        UIManager:show(Notification:new{ text = _("Bookmark removed.") })
        return
    end
    if self.image and self.image_disposable and self.image.free then
        self.image:free()
        self.image = nil
    end
    self:_resetHiRes()
    local new_cur = math.min(cur, nb)
    self._cur_rotation = self:_prefFor(new_cur).rotation or 0
    self.image = self._images_list[new_cur]
    if type(self.image) == "function" then
        self.image = self.image()
    end
    self._images_list_cur = new_cur
    self:update()
    UIManager:show(Notification:new{ text = _("Bookmark removed.") })
    local meta2 = self.image_metas and self.image_metas[new_cur]
    if meta2 and self.on_image_shown then
        self.on_image_shown(meta2, new_cur)
    end
end

-- ── plugin ──────────────────────────────────────────────────────────────────

local Glimpse = WidgetContainer:extend{
    name = "glimpse",
    -- also load in the file manager, so the Tools menu entry (and Check
    -- for updates) is always there; book-dependent actions answer with
    -- "No book is open." via _supportedReason
    is_doc_only = false,
    -- GitHub repo the in-plugin updater checks (class field so tests can
    -- point it at a repo with known releases)
    github_repo = "Fank1/glimpse",
}

function Glimpse:onDispatcherRegisterActions()
    Dispatcher:registerAction("glimpse_show", {
        category = "none",
        event = "GlimpseShow",
        title = _("Open Glimpse"),
        reader = true,
    })
end

function Glimpse:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function Glimpse:onGlimpseShow()
    -- master switch (menu → Enable Glimpse): a disabled plugin swallows its
    -- own gesture so the bound gesture is effectively unmapped without the
    -- user having to unbind it in the gesture manager
    if not G_reader_settings:nilOrTrue(ENABLED_KEY) then return true end
    self:showViewer()
    return true
end

function Glimpse:onCloseDocument()
    -- the decoded-bitmap cache (see showViewer) is per book
    self:_bbCacheFree()
end

-- Small LRU of decoded, display-capped bitmaps keyed by path|night|invert.
-- Holds the working set around the current image (prev/cur/next) so switching
-- with the arrows or a swipe is a copy of an already-decoded bitmap instead of
-- a fresh decode+cap-scale of a multi-megapixel map. Neighbors are warmed by
-- GlimpseViewer:_prefetchNeighbors after a switch settles; the cap keeps the
-- footprint bounded on low-RAM devices (the bitmaps are already display-sized).
Glimpse.BB_CACHE_MAX = 3
function Glimpse:_bbCacheGet(key)
    local c = self._bb_cache
    local e = c and c.map[key]
    if not e then return nil end
    c.seq = c.seq + 1
    e.seq = c.seq
    return e.bb
end
function Glimpse:_bbCachePut(key, bb)
    local c = self._bb_cache
    if not c then c = { map = {}, n = 0, seq = 0 }; self._bb_cache = c end
    local prev = c.map[key]
    if prev then
        if prev.bb then prev.bb:free() end
        c.n = c.n - 1
    end
    c.seq = c.seq + 1
    c.map[key] = { bb = bb, seq = c.seq }
    c.n = c.n + 1
    while c.n > Glimpse.BB_CACHE_MAX do
        local lru_key, lru_seq
        for k, e in pairs(c.map) do
            if not lru_seq or e.seq < lru_seq then lru_seq, lru_key = e.seq, k end
        end
        if not lru_key then break end
        if c.map[lru_key].bb then c.map[lru_key].bb:free() end
        c.map[lru_key] = nil
        c.n = c.n - 1
    end
end
function Glimpse:_bbCacheFree()
    local c = self._bb_cache
    if not c then return end
    for k, e in pairs(c.map) do
        if e.bb then e.bb:free() end
        c.map[k] = nil
    end
    self._bb_cache = nil
end

-- ── settings ────────────────────────────────────────────────────────────────

-- True when this book cannot honour the spoiler scope, so Glimpse forces
-- "whole book". A MOBI holds the entire text as ONE HTML document, so every
-- image lands in the same fragment and the scanner cannot say which chapter an
-- image belongs to (see scan_mobi, which writes spine_index = 1 for all of
-- them). Clipping at the reading position would then hide either nothing or
-- everything. The stored preference is left alone, so an EPUB gets it back.
function Glimpse:isScopeLocked()
    return self:_docFormat() == "mobi"
end

-- Why the scope is locked, for the ⋯ menu and the settings screen.
function Glimpse:scopeLockReason()
    return _("Spoiler-free is not supported on MOBI files.")
end

function Glimpse:getScope()
    if self:isScopeLocked() then return "whole_book" end
    return G_reader_settings:readSetting(SCOPE_KEY) or "read_so_far"
end

function Glimpse:getFilterLevel()
    return G_reader_settings:readSetting(FILTER_KEY) == "all"
        and "all" or "balanced"
end

function Glimpse:_hiddenPaths()
    return (self.ui.doc_settings and
            self.ui.doc_settings:readSetting("glimpse_hidden")) or {}
end

-- Images the user has explicitly pulled back INTO the collection from the
-- Gallery's "Ignored" tab (the filter dropped them, or they were hidden).
-- The inverse of glimpse_hidden; a path in both means "shown" wins via the
-- partition in showViewer (add-back clears hidden and sets forced together).
function Glimpse:_forcedPaths()
    return (self.ui.doc_settings and
            self.ui.doc_settings:readSetting("glimpse_forced")) or {}
end

-- Per-image, per-book viewer preferences: { [path] = {rotation=90} }
function Glimpse:_imgPrefs()
    return (self.ui.doc_settings and
            self.ui.doc_settings:readSetting("glimpse_img_prefs")) or {}
end

function Glimpse:_setImgPref(path, key, value)
    local all = self:_imgPrefs()
    local p = all[path] or {}
    p[key] = value
    local has = false
    for _ in pairs(p) do has = true break end
    all[path] = has and p or nil
    self.ui.doc_settings:saveSetting("glimpse_img_prefs", all)
    -- Flush now so a per-image rotation survives even an unclean shutdown
    -- (sleep/battery-pull on an e-reader) rather than waiting for KOReader's
    -- next autosave or a clean book close. Cheap: rotation is a rare,
    -- user-initiated action, never a hot path.
    self.ui.doc_settings:flush()
end

function Glimpse:_hiddenCount()
    local n = 0
    for _ in pairs(self:_hiddenPaths()) do n = n + 1 end
    return n
end

-- ── images the reader supplies from outside the book ───────────────────────
-- A map too small or too rough to read can be redrawn or upscaled on a PC and
-- added to the book's Gallery: Glimpse shows it without ever opening the book
-- file for writing. The image is picked with KOReader's own file browser from
-- anywhere the reader keeps it, and Glimpse keeps a copy beside the book's
-- notes — the same storage pattern as KOReader's custom cover
-- (DocSettings:flushCustomCover). The copy is what makes the association
-- simple: no paths to keep in sync, it travels with the sidecar, and removing
-- it is one file. Like a dogear bookmark such an image is a deliberate act,
-- so it sits outside the spoiler scope.

local EXT_DIR = "/glimpse"     -- inside the book's own sidecar folder

-- The folder holding this book's added images, created on demand.
-- The folder holding this book's added images. Reading it must not create it:
-- an empty `glimpse/` left inside the book's sidecar would stop KOReader from
-- removing that sidecar (`DocSettings.removeSidecarDir` removes it iff empty),
-- leaving a directory behind for every book the viewer was ever opened on.
-- The folder is made at add time instead, with util.makePath (mkdir -p: the
-- sidecar itself may not exist yet, and the reader can be storing metadata in
-- a hash or dir location).
function Glimpse:_extDir()
    local doc = self.ui and self.ui.document
    if not (doc and doc.file) then return nil end
    return DocSettings:getSidecarDir(doc.file) .. EXT_DIR
end

local function _makeExtDir(dir)
    if not dir then return nil end
    local ok, err = require("util").makePath(dir)
    if not ok then
        logger.warn("Glimpse: could not create the external image folder", err)
        return nil
    end
    return dir
end

-- Pseudo-image records for the images added to this book, in name order. The
-- files in the sidecar ARE the association: there is nothing else to store,
-- and a file the reader deleted from a PC simply stops being listed.
function Glimpse:_externalMetas()
    local out = {}
    local dir = self:_extDir()
    if not dir or lfs.attributes(dir, "mode") ~= "directory" then return out end
    local names = {}
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then names[#names + 1] = name end
    end
    table.sort(names)
    for _, name in ipairs(names) do
        local abs = dir .. "/" .. name
        local f = io.open(abs, "rb")
        if f then
            local data = f:read("*a")
            f:close()
            local rec = scanner.external_meta(name, data)
            if rec then
                rec.external_abs = abs
                out[#out + 1] = rec
            end
        end
    end
    return out
end

-- Copy one image, from anywhere on the device, into the sidecar folder. The
-- original basename is kept: it is the caption, and copying over an existing
-- name replaces that image (re-export the map, add it again, done). Returns
-- the record, or nil when the bytes are not an image we can show.
function Glimpse:_addExternal(src)
    local dir = _makeExtDir(self:_extDir())
    if not dir or not src then return nil end
    local f = io.open(src, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    local name = src:match("[^/]+$")
    if not name then return nil end
    local rec = scanner.external_meta(name, data)
    if not rec then return nil end
    if require("ffi/util").copyFile(src, dir .. "/" .. name) ~= nil then
        return nil
    end
    -- The copy may hold different pixels under a name already decoded and
    -- cached (a map re-exported at a higher resolution replaces the old file),
    -- and the viewer would keep serving the old bitmap.
    self:_bbCacheDrop(rec.path)
    -- Adding an image is the reader asking to see it. An earlier Ignore on
    -- the same name would otherwise swallow it on reopen, which reads as "my
    -- image did not come back". Same pair of settings the Gallery's Add back
    -- writes, so both menus behave alike.
    local h = self:_hiddenPaths()
    if h[rec.path] then
        h[rec.path] = nil
        local fr = self:_forcedPaths(); fr[rec.path] = true
        self.ui.doc_settings:saveSetting("glimpse_forced", fr)
        self.ui.doc_settings:saveSetting("glimpse_hidden", next(h) and h or nil)
        self.ui.doc_settings:flush()
    end
    return rec
end

function Glimpse:_removeExternal(name)
    local dir = self:_extDir()
    if not dir then return end
    pcall(os.remove, dir .. "/" .. name)
    -- a decoded bitmap keyed by this path would otherwise keep showing the
    -- image that was just removed, until 3 other images evicted it
    self:_bbCacheDrop(scanner.EXT_PREFIX .. name)
end

-- Drop the decoded bitmaps for one image path, every night/invert variant.
-- Keys are built as `path|night|checked` where the bitmaps are handed out, so
-- the path and its separator are enough to find them all.
function Glimpse:_bbCacheDrop(path)
    local c = self._bb_cache
    if not (c and path) then return end
    local prefix = path .. "|"
    for k, e in pairs(c.map) do
        if k:sub(1, #prefix) == prefix then
            if e.bb then e.bb:free() end
            c.map[k] = nil
            c.n = c.n - 1
        end
    end
end

-- The file browser, seeded at the book's own folder so the image dropped next
-- to the book is the first thing on screen. Browsing anywhere else (and the
-- home button) comes from the widget.
function Glimpse:_showImagePicker(afterwards)
    local doc = self.ui and self.ui.document
    if not (doc and doc.file) then return end
    local PathChooser = require("ui/widget/pathchooser")
    local DocumentRegistry = require("document/documentregistry")
    local chooser = PathChooser:new{
        path = doc.file:match("^(.*)/[^/]*$"),
        select_directory = false,
        title = _("Tap an image to choose it"),
        file_filter = function(filename)
            return DocumentRegistry:isImageFile(filename)
        end,
        onConfirm = function(image_file)
            local rec = self:_addExternal(image_file)
            if rec then
                UIManager:show(Notification:new{
                    text = T(_("Added %1."), rec.caption or rec.file),
                })
                if afterwards then afterwards() end
            else
                UIManager:show(Notification:new{
                    text = _("That file could not be read as an image."),
                })
            end
        end,
    }
    -- The stock browser only chooses a file on a LONG-PRESS: a plain tap on a
    -- file greys the row and does nothing, which reads as a dead entry. Here a
    -- tap chooses it, behind the same "Choose this file?" confirmation, and
    -- the long-press still works. Folders keep the stock behaviour.
    local stock_select = chooser.onMenuSelect
    chooser.onMenuSelect = function(this, item)
        if lfs.attributes(item.path, "mode") == "file" then
            return this:onMenuHold(item)
        end
        return stock_select(this, item)
    end
    UIManager:show(chooser)
end

-- The External Images submenu: add one, and remove any already added. Adding
-- is also a pinned row in the viewer's ⋯ menu, where the map you are looking
-- at makes the intent obvious.
function Glimpse:_externalMenuItems()
    local ok, why = self:_supportedReason()
    if not ok then
        return { { text = why, enabled = false } }
    end
    local items = { {
        text = _("Add image…"),
        help_text = _("Pick an image from anywhere in the device. Glimpse keeps its own copy beside the book's notes, the way KOReader stores a custom cover: your file stays where it is, and the book is never modified."),
        -- no keep_menu_open: the list is built when this submenu opens, so
        -- leaving it on screen after adding would show it without the image
        -- that was just added
        callback = function() self:_showImagePicker() end,
        separator = true,
    } }
    -- NOTE: the loop variable must not be named `_`: that would shadow
    -- gettext() for the whole body, and every _() call below it would try to
    -- call a number.
    for i, im in ipairs(self:_externalMetas()) do
        items[#items + 1] = {
            text = im.caption or im.file,
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = T(_("Remove “%1” from this book's images?"),
                             im.caption or im.file),
                    ok_text = _("Remove"),
                    ok_callback = function()
                        self:_removeExternal(im.file)
                        UIManager:show(Notification:new{
                            text = _("Image removed."),
                        })
                        if self._viewer then
                            -- reopen so the Gallery reflects the removal at
                            -- once, the same way Ignore does
                            self._viewer:onClose()
                            self:showViewer()
                        end
                    end,
                })
            end,
        }
    end
    if #items == 1 then
        items[2] = { text = _("No images added yet"), enabled = false }
    end
    return items
end
-- ── bookmarked pages (Advanced → Include bookmarked pages) ──────────────────
-- The user's dogear-bookmarked pages, surfaced in the Gallery as page
-- thumbnails rendered by KOReader's own "Skim" service (ReaderThumbnail),
-- interleaved with the scanned images in reading order. They are a deliberate
-- flag, so they ignore the spoiler scope. Rendering is asynchronous (a
-- subprocess renders each page), so a closure hands out a placeholder until
-- the real tile arrives, then a callback refreshes the view.

-- Reading-position page number for a scanned-image meta, used only to
-- interleave bookmarks with images. Mirrors "Show in Book"'s xpointer, then
-- falls back to the chapter (spine fragment) top, then 0 (cover/unknown).
function Glimpse:_metaPageNumber(meta)
    local doc = self.ui and self.ui.document
    if not (doc and doc.getPageFromXPointer) then return 0 end
    local xp
    if meta.node_path and meta.spine_index and meta.spine_index > 0
            and doc.isXPointerInDocument then
        local cand = string.format("/body/DocFragment[%d]/body/%s",
            meta.spine_index, meta.node_path)
        local ok = pcall(function() return doc:isXPointerInDocument(cand) end)
        if ok and doc:isXPointerInDocument(cand) then xp = cand end
    end
    if not xp and meta.spine_index and meta.spine_index > 0 then
        xp = self:_chapterXPointer(meta.spine_index)
    end
    if not xp then return 0 end
    local ok, page = pcall(function() return doc:getPageFromXPointer(xp) end)
    return (ok and page) or 0
end

-- Pseudo-image records for the dogear bookmarks, already in reading order
-- (annotations are kept position-sorted). Each carries its page number (for
-- rendering + ordering) and the screen aspect (page thumbnails come out at
-- the screen ratio, so the masonry cell should match).
function Glimpse:_collectBookmarkMetas()
    local out = {}
    local ann = self.ui and self.ui.annotation
    local bm = self.ui and self.ui.bookmark
    if not (ann and bm and ann.annotations) then return out end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local toc = self.ui and self.ui.toc
    for _, a in ipairs(ann.annotations) do
        if not a.drawer then -- a plain page bookmark, not a highlight
            local page = bm:getBookmarkPageNumber(a)
            if page then
                -- chapter title for the identity pill (empty if untitled)
                local chapter
                if toc and toc.getTocTitleByPage then
                    local ok, t = pcall(function()
                        return toc:getTocTitleByPage(page)
                    end)
                    if ok then chapter = t end
                end
                out[#out + 1] = {
                    is_bookmark = true,
                    page = page,
                    _page = page,
                    chapter = chapter,
                    xpointer = a.page,
                    path = "glimpse-bm:" .. tostring(a.page),
                    width = sw,
                    height = sh,
                }
            end
        end
    end
    return out
end

-- Delete the dogear bookmark this pseudo-meta stands for, from the book's own
-- annotations. We match on the stored xpointer (meta.xpointer == annotation
-- .page) rather than a page number, so we remove exactly the right one even
-- when several bookmarks resolve to the same page. removeItem handles the
-- dogear-visibility refresh for the current page.
function Glimpse:_removeBookmark(meta)
    local ann = self.ui and self.ui.annotation
    local bm = self.ui and self.ui.bookmark
    if not (ann and bm and ann.annotations and meta and meta.xpointer) then
        return false
    end
    for i = #ann.annotations, 1, -1 do
        local a = ann.annotations[i]
        if not a.drawer and a.page == meta.xpointer then
            bm:removeItem(a, i) -- also updates dogear_visible for the current page
            -- If the removed bookmark was on the page under the drawer, the
            -- dogear fold still shows in the visible right-hand sliver because
            -- nothing has repainted it. removeItem only flips the visibility
            -- flag; repaint the fold's corner (as KOReader's own toggle does)
            -- so it disappears immediately instead of only when Glimpse closes.
            local dogear = self.ui and self.ui.view and self.ui.view.dogear
            if dogear and dogear.getRefreshRegion and dogear.icon
                    and dogear.icon.dimen then
                UIManager:setDirty(self.ui, function()
                    return "ui", dogear:getRefreshRegion()
                end)
            end
            return true
        end
    end
    return false
end

-- A fresh, disposable page-shaped placeholder shown until the real thumbnail
-- renders (the viewer/thumbnail owns and frees what closures return).
function Glimpse:_bookmarkPlaceholder(im)
    local w = math.max(2, math.floor((im.width or Screen:getWidth()) / 3))
    local h = math.max(2, math.floor((im.height or Screen:getHeight()) / 3))
    local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BB8)
    bb:fill(Blitbuffer.COLOR_WHITE)
    return bb
end

function Glimpse:_bookmarkThumb(im)
    return self._bm_cache and self._bm_cache[im.path]
end

-- The size we render/cache bookmark pages at: the drawer's display size (see
-- _requestBookmarkThumb). Shared so the disk-cache key matches the render.
function Glimpse:_bmThumbSize()
    local ratio = GlimpseViewer.panel_ratio or 1
    local w = math.max(1, math.floor(Screen:getWidth() * ratio))
    return w, Screen:getHeight()
end

-- ── on-disk bookmark-thumbnail cache ────────────────────────────────────────
-- A rendered page survives closing the book, so reopening the Gallery later
-- loads instantly from disk instead of re-forking a ~500ms subprocess render
-- per page. Lives under KOReader's cache (regenerable, disposable — never in
-- the book's sidecar). Each file is one zstd-compressed page tile, keyed by
-- book + page + render size + the document's rendering hash, so a font/margin
-- change (which reflows pages) transparently invalidates the stale renders.

function Glimpse:_bmDiskDir()
    if self._bm_disk_dir ~= nil then return self._bm_disk_dir or nil end
    local dir = DataStorage:getDataDir() .. "/cache/glimpse-thumbs/"
    lfs.mkdir(dir) -- no-op if it already exists
    self._bm_disk_dir = dir
    return dir
end

function Glimpse:_bmDiskPath(im, w, h)
    local dir = self:_bmDiskDir()
    if not dir then return nil end
    local doc = self.ui and self.ui.document
    local file = (doc and doc.file) or "?"
    local nm = ""
    if Screen.night_mode and doc and doc.configurable
            and doc.configurable.nightmode_images == 1 then
        nm = "_nm" -- getPageThumbnail bakes night pages differently; key apart
    end
    local rhash = 0
    if doc and doc.getDocumentRenderingHash then
        local ok, r = pcall(function() return doc:getDocumentRenderingHash(false) end)
        if ok and r then rhash = r end
    end
    local key = string.format("%s|p%d|w%d|h%d|r%s%s",
        file, im.page, w, h, tostring(rhash), nm)
    return dir .. md5(key) .. ".tile"
end

-- Load a previously-saved page tile synchronously (nil if absent/unreadable).
-- The returned bb is ours to own; _freeBookmarkThumbs frees it like a rendered
-- copy. Touch the file's mtime on a hit so the size cap evicts truly-cold ones.
function Glimpse:_loadBookmarkThumbFromDisk(im)
    local w, h = self:_bmThumbSize()
    local path = self:_bmDiskPath(im, w, h)
    if not path or not lfs.attributes(path, "mode") then return nil end
    local item = TileCacheItem:new{}
    local ok = pcall(function() item:load(path) end)
    if ok and item.bb then
        pcall(function() lfs.touch(path) end)
        return item.bb
    end
    return nil
end

-- Persist a freshly-rendered page tile. Reads the bb (does not free it), so the
-- caller keeps ownership of ReaderThumbnail's original.
function Glimpse:_saveBookmarkThumbToDisk(im, bb, w, h)
    local path = self:_bmDiskPath(im, w, h)
    if not path then return end
    local item = TileCacheItem:new{ bb = bb }
    pcall(function() item:dump(path) end)
end

-- Keep the shared thumbnail cache bounded: once per viewer session, drop the
-- coldest files (by mtime) until the directory is back under the byte cap.
-- Cheap — a single directory scan, only when we actually cache bookmarks.
function Glimpse:_pruneBookmarkDiskCache()
    if self._bm_pruned then return end
    self._bm_pruned = true
    local dir = self:_bmDiskDir()
    if not dir then return end
    local CAP = 64 * 1024 * 1024 -- 64 MB across all books
    local files, total = {}, 0
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local p = dir .. name
            local a = lfs.attributes(p)
            if a and a.mode == "file" then
                files[#files + 1] = { path = p, size = a.size, mtime = a.modification }
                total = total + (a.size or 0)
            end
        end
    end
    if total <= CAP then return end
    table.sort(files, function(a, b) return a.mtime < b.mtime end) -- coldest first
    for _, f in ipairs(files) do
        if total <= CAP then break end
        if pcall(os.remove, f.path) then total = total - (f.size or 0) end
    end
end

-- ReaderThumbnail renders the page with its dogear fold showing (the page IS
-- bookmarked), which is redundant with our own bookmark badge and clutters the
-- thumbnail. The render forks from this process, so stubbing the shared
-- dogear's paintTo suppresses it in the child; the reader's own dogear is
-- hidden behind our drawer meanwhile, and we restore it on teardown.
function Glimpse:_suppressDogear()
    local dogear = self.ui and self.ui.view and self.ui.view.dogear
    if dogear and not self._dogear_orig_paint then
        self._dogear_orig_paint = dogear.paintTo
        dogear.paintTo = function() end
    end
end

function Glimpse:_restoreDogear()
    local dogear = self.ui and self.ui.view and self.ui.view.dogear
    if dogear and self._dogear_orig_paint then
        dogear.paintTo = self._dogear_orig_paint
    end
    self._dogear_orig_paint = nil
end

-- Kick off an async page render for a bookmark (idempotent). On completion we
-- copy the tile out of ReaderThumbnail's cache (it owns the original, so we
-- must not free it) and poke the viewer to repaint with the real page. The
-- tile is rendered in day polarity; the ImageWidget's original_in_nightmode
-- =false gets it night-styled at paint (exactly like KOReader's PageBrowser),
-- so no night handling is needed here.
function Glimpse:_requestBookmarkThumb(im)
    if not (im and im.is_bookmark and im.page) then return end
    self._bm_cache = self._bm_cache or {}
    self._bm_pending = self._bm_pending or {}
    if self._bm_cache[im.path] or self._bm_pending[im.path] then return end
    -- Disk cache first: a page render from an earlier session (this book was
    -- closed and reopened) loads instantly, skipping the subprocess entirely.
    -- The caller re-checks _bookmarkThumb after this returns, so a disk hit
    -- shows the real page immediately with no async round-trip.
    local disk_bb = self:_loadBookmarkThumbFromDisk(im)
    if disk_bb then
        self._bm_cache[im.path] = disk_bb
        return
    end
    local thumb = self.ui and self.ui.thumbnail
    if not (thumb and thumb.getPageThumbnail) then return end
    self._bm_batch = self._bm_batch or "glimpse_bookmarks"
    self:_suppressDogear() -- keep the dogear fold out of the rendered page
    self._bm_pending[im.path] = true
    -- Render at the drawer's display size, not full screen. The single view
    -- fits the page into the ~80%-wide drawer, so a full-screen tile is
    -- oversampled (and the Gallery's 1/3-width cells downscale it further); a
    -- drawer-sized tile is still crisp at the resting (fit) view while cutting
    -- each cached page's memory to ~two-thirds. Zoom past fit just upscales,
    -- as it already did — a bookmark has no sharper source than its thumbnail.
    local w, h = self:_bmThumbSize()
    -- A cached tile makes getPageThumbnail invoke the callback SYNCHRONOUSLY,
    -- re-entering during the closure that requested it. In that case the
    -- closure's own re-check picks up the tile, so we must NOT also poke the
    -- viewer from here (it would re-enter switchToImageNum mid-build and get
    -- clobbered). `is_async` is false for a synchronous callback (it runs
    -- before the line after this call) and true for a real deferred one.
    local is_async = false
    thumb:getPageThumbnail(im.page, w, h, self._bm_batch,
        function(tile)
            if not self._bm_pending then return end -- torn down meanwhile
            self._bm_pending[im.path] = nil
            if tile and tile.bb then
                self._bm_cache[im.path] = tile.bb:copy()
                -- persist for instant reopens after the book is closed
                self:_saveBookmarkThumbToDisk(im, tile.bb, w, h)
                self:_pruneBookmarkDiskCache()
                if is_async and self._viewer
                        and self._viewer._onBookmarkThumbReady then
                    self._viewer:_onBookmarkThumbReady(im.path)
                end
            end
        end)
    is_async = true
end

-- Free our page-thumbnail copies and cancel any in-flight renders (called
-- when the viewer closes).
function Glimpse:_freeBookmarkThumbs()
    self:_restoreDogear()
    local thumb = self.ui and self.ui.thumbnail
    if thumb and thumb.cancelPageThumbnailRequests and self._bm_batch then
        pcall(function() thumb:cancelPageThumbnailRequests(self._bm_batch) end)
    end
    if self._bm_cache then
        for k, bb in pairs(self._bm_cache) do
            if bb then pcall(function() bb:free() end) end
            self._bm_cache[k] = nil
        end
    end
    self._bm_cache, self._bm_pending = nil, nil
end

-- ── document access ─────────────────────────────────────────────────────────

-- Which book format Glimpse handles this document as:
--   "fb2"   a single FictionBook XML file (images self-parsed from <binary>)
--   "epub"  any other crengine container format (EPUB scanner path)
--   "other" no crengine file access (PDF/DjVu and the like) — unsupported
-- FB2 is detected by extension because it is not a container; the EPUB path
-- reads image files by archive path through crengine.
function Glimpse:_docFormat()
    local doc = self.ui and self.ui.document
    if not doc or not doc.file then return nil end
    if type(doc.getDocumentFileContent) ~= "function" then return "other" end
    local low = doc.file:lower()
    if low:match("%.fb2$") then return "fb2" end
    if low:match("%.mobi$") or low:match("%.prc$") then return "mobi" end
    return "epub"
end

-- The raw byte size of the MOBI cover image, from crengine, or nil. scan_mobi
-- flags the enumerated image whose bytes match, so the filter sets the cover
-- aside. The cover data is C-owned, so free it after reading its size.
function Glimpse:_mobiCoverSize()
    local doc = self.ui and self.ui.document
    local cre = doc and doc._document
    if not (cre and cre.getCoverPageImageData) then return nil end
    local ok, data, size = pcall(function() return cre:getCoverPageImageData() end)
    if not (ok and data and size and size > 0) then return nil end
    pcall(function() require("ffi").C.free(data) end)
    return size
end

-- Read the whole FB2 file once and cache it (keyed by path, so a new book
-- reloads it). FB2 has no archive; the scanner and the viewer both work from
-- this text.
function Glimpse:_fb2Text()
    local doc = self.ui and self.ui.document
    local file = doc and doc.file
    if not file then return nil end
    if self._fb2_text_file == file and self._fb2_text ~= nil then
        return self._fb2_text or nil
    end
    local f = io.open(file, "rb")
    local data = f and f:read("*a")
    if f then f:close() end
    self._fb2_text_file = file
    self._fb2_text = data or false
    return data
end

function Glimpse:_supportedReason()
    local doc = self.ui and self.ui.document
    if not doc or not doc.file then
        return false, _("No book is open.")
    end
    if not scanner then
        return false, _("Glimpse failed to load its scanner module. Try reinstalling the plugin.")
    end
    -- crengine documents expose getDocumentFileContent; paged formats
    -- (PDF/DjVu) do not, and their APIs must not be touched at all
    if type(doc.getDocumentFileContent) ~= "function" then
        return false, _("Glimpse works with EPUB, FB2 and MOBI books only (this document format is not supported)."), "unsupported"
    end
    return true
end

-- Returns read_file(path) -> data|nil, plus a close() for the fallback
-- archive handle. Primary path is crengine's own archive access; libarchive
-- is the fallback for entries crengine won't hand over.
function Glimpse:_makeReader()
    -- FB2: no archive. read_file(id) decodes the <binary> block by id from the
    -- in-memory FB2 text.
    if self:_docFormat() == "fb2" then
        local fb2 = self:_fb2Text()
        local function read_file(id)
            if not fb2 or not id then return nil end
            return scanner.fb2_read_binary(fb2, id)
        end
        return read_file, function() end
    end
    local doc = self.ui.document
    local arc
    local function read_file(path)
        local ok, data = pcall(doc.getDocumentFileContent, doc, path)
        if ok and type(data) == "string" and #data > 0 then
            return data
        end
        if arc == nil then
            local ok2, Archiver = pcall(require, "ffi/archiver")
            if ok2 and Archiver and Archiver.Reader then
                local r = Archiver.Reader:new()
                arc = r:open(doc.file) and r or false
            else
                arc = false
            end
        end
        if arc then
            local ok3, d = pcall(arc.extractToMemory, arc, path)
            if ok3 and type(d) == "string" and #d > 0 then
                return d
            end
        end
        return nil
    end
    local function close()
        if arc then pcall(arc.close, arc) end
        arc = nil
    end
    return read_file, close
end

-- 1-based spine position of the reading position, from the xpointer's
-- DocFragment index (crengine maps spine items to DocFragments in order).
-- Chapter granularity is deliberate: an image in the chapter you are
-- currently reading should be visible.
function Glimpse:_currentSpineIndex()
    local doc = self.ui.document
    if type(doc.getXPointer) ~= "function" then return nil end
    local ok, xp = pcall(doc.getXPointer, doc)
    if ok and type(xp) == "string" then
        -- EPUB: /body/DocFragment[N]/... — N is the spine document index.
        local n = xp:match("DocFragment%[(%d+)%]")
        if n then return tonumber(n) end
        -- FB2: /FictionBook/body/section[N]/... — N is the top-level section.
        -- The first section[N] in the path is the top-level ancestor.
        local sect = xp:match("[sS]ection%[(%d+)%]")
        if sect then return tonumber(sect) end
    end
    return nil
end

-- The xpointer for the top of a chapter (spine_index), per format: EPUB spine
-- fragments and FB2 top-level sections use different DOM paths.
function Glimpse:_chapterXPointer(spine_index)
    if not spine_index or spine_index < 1 then return nil end
    if self:_docFormat() == "fb2" then
        return string.format("/FictionBook/body/section[%d]", spine_index)
    end
    return string.format("/body/DocFragment[%d]", spine_index)
end

-- ── scan + sidecar cache ────────────────────────────────────────────────────

function Glimpse:_cachePath()
    -- Live in the book's own sidecar (.sdr) folder, next to KOReader's
    -- metadata, so the scan travels with the book when it's copied between
    -- devices (getSidecarDir honours the user's metadata-location setting:
    -- doc/dir/hash — the cache follows wherever the metadata lives). Older
    -- builds kept a central koreader/glimpse/<key>.lua; those files are now
    -- orphaned and simply re-scanned into the sidecar on next open.
    local dir = DocSettings:getSidecarDir(self.ui.document.file)
    lfs.mkdir(dir)
    return dir .. "/glimpse.scan.lua"
end

-- cache_only: return an in-memory or valid on-disk cached scan (or nil) WITHOUT
-- running a fresh scan. showViewer uses this to open silently on a cache hit,
-- and only put up the "Scanning…" message (a visible e-ink double refresh) when
-- a real scan is actually needed.
function Glimpse:_getScan(force, cache_only)
    if self._scan and not force then
        return self._scan
    end
    local doc = self.ui.document
    local a = lfs.attributes(doc.file)
    -- record mtime as read here and compare by equality later (never compare
    -- against the cache file's own mtime: clock skew on shared mounts)
    local mtime = a and a.modification or 0
    local size = a and a.size or 0
    local cache = LuaSettings:open(self:_cachePath())

    if not force then
        local c = cache:readSetting("scan")
        if c and c.version == scanner.VERSION
           and cache:readSetting("mtime") == mtime
           and cache:readSetting("size") == size then
            self._scan = c
            return c
        end
    end
    if cache_only then return nil end

    local ok, result, err
    local fmt = self:_docFormat()
    if fmt == "fb2" then
        local fb2 = self:_fb2Text()
        if not fb2 then
            self._scan_err = "error"
            return nil
        end
        ok, result, err = pcall(scanner.scan_fb2, fb2)
    elseif fmt == "mobi" then
        local read_file, close = self:_makeReader()
        local cover_size = self:_mobiCoverSize()
        ok, result, err = pcall(scanner.scan_mobi, read_file, cover_size)
        close()
    else
        local read_file, close = self:_makeReader()
        ok, result, err = pcall(scanner.scan, read_file)
        close()
    end
    if not ok then
        logger.warn("Glimpse: scan failed:", result)
        self._scan_err = "error"
        return nil
    end
    if not result then
        self._scan_err = err or "error"
        return nil
    end
    self._scan = result
    self._scan_err = nil
    cache:saveSetting("mtime", mtime)
    cache:saveSetting("size", size)
    cache:saveSetting("scan", result)
    cache:flush()
    return result
end

-- ── rendering ───────────────────────────────────────────────────────────────

-- Flatten a rendered image onto opaque white. PNGs (and SVGs) with a
-- transparent background are usually black line art meant to sit on the page;
-- left transparent they vanish in night mode (black lines over the black
-- backdrop) and their anti-aliased edges invert into jaggies. Compositing onto
-- white makes every pixel opaque, so night-mode framebuffer inversion turns it
-- into clean white-on-black. A no-op for images that carry no alpha channel.
local function _flatten_on_white(bb)
    if not bb then return bb end
    local ok, btype = pcall(function() return bb:getType() end)
    if not ok then return bb end
    if btype ~= Blitbuffer.TYPE_BB8A and btype ~= Blitbuffer.TYPE_BBRGB32 then
        return bb  -- no alpha channel, nothing to flatten
    end
    local w, h = bb:getWidth(), bb:getHeight()
    -- opaque target of a matching family (colour stays colour, gray stays gray)
    local out_type = (btype == Blitbuffer.TYPE_BBRGB32)
        and Blitbuffer.TYPE_BBRGB32 or Blitbuffer.TYPE_BB8
    local flat = Blitbuffer.new(w, h, out_type)
    flat:fill(Blitbuffer.COLOR_WHITE)
    flat:alphablitFrom(bb, 0, 0, 0, 0, w, h)
    bb:free()
    return flat
end

function Glimpse:_render(read_file, im)
    local data
    if im.is_external then
        -- an image the reader added: our own copy in the book's sidecar, not
        -- the book's archive, so neither crengine nor the fallbacks apply
        if im.external_abs then
            local f = io.open(im.external_abs, "rb")
            if f then data = f:read("*a"); f:close() end
        end
    else
        data = read_file(im.path)
        if not data and im.raw_path and im.raw_path ~= im.path then
            data = read_file(im.raw_path)
        end
    end
    local bb
    if data then
        if im.format == "svg" or im.is_svg_doc then
            local ok, res = pcall(RenderImage.renderSVGImageDataWithCRengine,
                                  RenderImage, data, #data)
            if ok then bb = res end
        end
        if not bb then
            local ok, res = pcall(RenderImage.renderImageData,
                                  RenderImage, data, #data)
            if ok then bb = res end
        end
    end
    if not bb then
        logger.warn("Glimpse: could not render image", im.path)
        bb = RenderImage:renderCheckerboard(
            math.floor(Screen:getWidth() / 2),
            math.floor(Screen:getHeight() / 2),
            Screen.bb:getType())
    end
    return _flatten_on_white(bb)
end

-- ── the viewer flow ─────────────────────────────────────────────────────────

-- whole_book_once: bypass the read-so-far scope for this one opening
-- (the empty state's "Search whole book" offer) without touching the
-- user's scope setting.
function Glimpse:showViewer(whole_book_once)
    -- a second trigger while the drawer is open (the same gesture again,
    -- or the menu entry) toggles it closed instead of stacking viewers
    if self._viewer then
        self._viewer:onClose()
        return
    end
    local ok, msg, why = self:_supportedReason()
    if not ok then
        -- Advanced → suppress the "not supported" notice: silences only the
        -- unsupported-format case (e.g. a stray gesture on a PDF/manga), never
        -- "No book is open" or a loader failure.
        if not (why == "unsupported"
                and G_reader_settings:isTrue(SUPPRESS_UNSUPPORTED_KEY)) then
            UIManager:show(InfoMessage:new{ text = msg })
        end
        return
    end

    -- Try an in-memory or valid on-disk cached scan silently first: a cache
    -- hit opens with a single refresh. Only a genuine (slow) scan puts up the
    -- "Scanning…" message — whose show+close forceRePaints read as a double
    -- refresh/flash on e-ink, and used to fire on the FIRST open of every book
    -- even when the scan was already cached.
    local scan = self:_getScan(false, true)
    if not scan then
        local info = InfoMessage:new{ text = _("Scanning book for images…") }
        UIManager:show(info)
        UIManager:forceRePaint()
        scan = self:_getScan()
        UIManager:close(info)
        -- repaint the page below NOW: the viewer is translucent (shadow,
        -- corner notches), and without this the message's outline stays
        -- visible through those areas until the next full repaint
        UIManager:forceRePaint()
    end
    if not scan then
        local why
        if self._scan_err == "no_container" or self._scan_err == "no_opf" then
            why = _("Glimpse works with EPUB, FB2 and MOBI books only (this document format is not supported).")
        else
            why = _("Could not scan this book for images.")
        end
        UIManager:show(InfoMessage:new{ text = why })
        return
    end

    local level = self:getFilterLevel()
    local kept_list = scanner.filter(scan.images, level)
    local kept_paths = {}
    for _, im in ipairs(kept_list) do kept_paths[im.path] = true end
    local forced = self:_forcedPaths()
    local hidden = self:_hiddenPaths()

    -- The images the reader supplied from outside the book join the same pool
    -- as the scanned ones, never the other way round: mutating scan.images
    -- would duplicate them on every reopen (the scan is memoized, and every
    -- Ignore/scope toggle reopens the viewer). They are always kept — there is
    -- nothing for the relevance filter to judge — which leaves them subject to
    -- the same Ignore/Add-back partition below as any other image.
    local pool = {}
    for _, im in ipairs(scan.images) do pool[#pool + 1] = im end
    for _, im in ipairs(self:_externalMetas()) do
        pool[#pool + 1] = im
        kept_paths[im.path] = true
    end

    -- Partition every scanned image (kept in reading order) into the
    -- collection the user sees ("shown") and the pool the Gallery's Ignored
    -- tab offers ("ignored"). Shown = kept by the relevance filter OR
    -- force-added by the user, and not hidden. Ignored = everything else:
    -- images the filter dropped (and the user hasn't re-added) plus images
    -- the user hid. Long-pressing a thumbnail in the Gallery moves an image
    -- between the two (see on_ignore/on_unignore); the paths persist per book.
    local shown_metas, ignored_metas = {}, {}
    for _, im in ipairs(pool) do
        local is_shown = (kept_paths[im.path] or forced[im.path])
            and not hidden[im.path]
        if is_shown then
            shown_metas[#shown_metas + 1] = im
        else
            ignored_metas[#ignored_metas + 1] = im
        end
    end

    -- scope: drop images beyond the reading position from BOTH pools (the
    -- Ignored tab respects spoiler scope too). scope_hidden counts what the
    -- chapter scope holds back from the shown collection (gallery heading).
    local scope_hidden = 0
    if self:getScope() == "read_so_far" and not whole_book_once then
        local cur = self:_currentSpineIndex()
        if cur then
            local function clip(list)
                local kept = {}
                for _, im in ipairs(list) do
                    if im.spine_index <= cur then kept[#kept + 1] = im end
                end
                return kept
            end
            local before = #shown_metas
            shown_metas = clip(shown_metas)
            scope_hidden = before - #shown_metas
            ignored_metas = clip(ignored_metas)
        end
    end

    -- Advanced → Include bookmarked pages: merge the user's dogear bookmarks
    -- into the shown collection, in reading order. Bookmarks ignore the
    -- spoiler scope (a deliberate flag), so they go in AFTER the clip. Both
    -- lists are already reading-ordered, so assign each image a page number
    -- and merge the two monotonic lists (images first on ties).
    if G_reader_settings:isTrue(BOOKMARKS_KEY) then
        local bms = self:_collectBookmarkMetas()
        if #bms > 0 then
            for _, im in ipairs(shown_metas) do
                -- an external image has no page to interleave with (it lives
                -- outside the book), and the pool already puts it after the
                -- book's own images: keep it there rather than letting a
                -- page number of 0 pull it to the front
                im._page = im.is_external and math.huge
                    or self:_metaPageNumber(im)
            end
            local merged, a, b = {}, 1, 1
            while a <= #shown_metas or b <= #bms do
                local ia, ib = shown_metas[a], bms[b]
                if ib == nil or (ia and (ia._page or 0) <= ib._page) then
                    merged[#merged + 1] = ia; a = a + 1
                else
                    merged[#merged + 1] = ib; b = b + 1
                end
            end
            shown_metas = merged
        end
    end

    -- The single-image viewer works on the shown collection. When the filter
    -- has left nothing shown but there ARE ignored images, opening is opt-in:
    -- the empty state offers "Review filtered-out", which reopens with the
    -- ignored pool as primary (a long-press reopen — _pending_gallery — does
    -- the same). Otherwise the common decorative-only book (every image
    -- correctly filtered) lands on the plain "No images" state instead of
    -- suddenly displaying its ornaments.
    local want_ignored_primary = self._review_ignored
        or (self._pending_gallery ~= nil)
    local primary_tab = "shown"
    if #shown_metas == 0 and want_ignored_primary and #ignored_metas > 0 then
        primary_tab = "ignored"
    end
    local imgs = (primary_tab == "shown") and shown_metas or ignored_metas

    if #imgs == 0 then
        -- Only offer "Search whole book" when the read-so-far scope is
        -- actually holding images back (scope_hidden > 0) — i.e. the search
        -- WILL return something. Offering it when the whole book has none
        -- (scope_hidden == 0) misleads: it implies images exist, then finds
        -- nothing. In that case just say so plainly.
        if self:getScope() == "read_so_far" and not whole_book_once
                and scope_hidden > 0 then
            local msg = scope_hidden == 1
                and _("No images up to here yet – 1 further in the book.")
                or T(_("No images up to here yet – %1 further in the book."),
                    scope_hidden)
            UIManager:show(ConfirmBox:new{
                text = msg,
                ok_text = _("Show whole book"),
                cancel_text = _("Close"),
                ok_callback = function()
                    self:showViewer(true)
                end,
            })
        elseif #ignored_metas > 0 then
            -- everything in scope was filtered out (the #4 case): let the
            -- user review and re-add from the Gallery's Ignored tab
            local msg = #ignored_metas == 1
                and _("No images to show – 1 was filtered out as irrelevant.")
                or T(_("No images to show – %1 were filtered out as irrelevant."),
                    #ignored_metas)
            UIManager:show(ConfirmBox:new{
                text = msg,
                ok_text = _("Review filtered-out"),
                ok_callback = function()
                    self._review_ignored = true
                    self:showViewer(whole_book_once)
                end,
            })
        else
            UIManager:show(InfoMessage:new{ text = _("No images to show.") })
        end
        return
    end
    self._review_ignored = nil -- consumed once we're actually opening

    -- lazy render functions: one image decoded at a time, freed on switch;
    -- "invert in night mode" (a global setting) is applied here so
    -- re-renders pick up setting and night-mode changes live.
    -- Night handling (device-agnostic): whenever night mode is on and the
    -- user has NOT ticked "Invert in Night Mode", pre-invert the image pixels
    -- so the screen's own global night inversion brings them back to their
    -- ORIGINAL colours — exactly what KOReader's ImageWidget does for every
    -- image (original_in_nightmode), just baked once here instead of per
    -- paint. Ticking the box skips the pre-invert, so the image ends up
    -- inverted (negative) on screen. Crucially this depends only on the
    -- SAME Screen.night_mode flag ImageWidget keys off (not getInverse() nor
    -- the persisted setting) so our pre-invert is always paired with the
    -- screen's actual inversion state — the old code keyed off getInverse()
    -- and the setting, which could disagree with it and reversed the image on
    -- some devices ("Invert in Night Mode reversed").
    local read_file, close_reader = self:_makeReader()
    -- The RESTING (fit) view decodes each image capped at 2× the drawer's
    -- content box (one C-speed, aspect-preserving downscale): ImageWidget
    -- rescales from the source on EVERY zoom/pan render, so browsing and
    -- swiping off a capped bitmap stays fast even for multi-megapixel maps.
    -- Zooming in past fit trades that for sharpness: GlimpseViewer lazily
    -- re-decodes THAT ONE image at full resolution (see _getHiRes /
    -- _new_image_wg), so magnifying shows real detail instead of upscaling
    -- the cap. The capped bitmap is only ever shown at/near fit.
    local cap_w = 2 * math.floor(Screen:getWidth() * GlimpseViewer.panel_ratio)
    local cap_h = 2 * Screen:getHeight()
    -- Decode + night/invert-bake one image. hires=false applies the resting
    -- cap; hires=true keeps native resolution. The night baking is identical
    -- both ways, so the sharp copy matches the resting copy where they overlap.
    local function decode(im, hires)
        local night = Screen.night_mode
        local checked = G_reader_settings:isTrue(INVERT_KEY)
        local bb = self:_render(read_file, im)
        if bb and not hires then
            local w, h = bb:getWidth(), bb:getHeight()
            local s = math.min(1, cap_w / w, cap_h / h)
            if s < 1 then
                local scaled = RenderImage:scaleBlitBuffer(bb,
                    math.floor(w * s + 0.5), math.floor(h * s + 0.5), true)
                if scaled then bb = scaled end
            end
        end
        -- pre-invert so the screen's night inversion restores the original,
        -- unless the user asked for an inverted (negative) image
        if bb and night and not checked then
            pcall(bb.invertRect, bb, 0, 0, bb:getWidth(), bb:getHeight())
        end
        return bb
    end
    -- Build a lazy render-closure list (parallel to a metas list) — one for
    -- the shown collection, one for the ignored pool (the Gallery tabs). Both
    -- share the single-slot decoded-bitmap cache below, keyed by path, so a
    -- thumbnail and the full view of the same image hit the same slot.
    local function make_list(metas)
        local list = { image_disposable = true }
        for i, im in ipairs(metas) do
            if im.is_bookmark then
                -- a bookmarked page: render lazily via ReaderThumbnail. Hand
                -- out our cached page copy, or a placeholder while it renders
                -- (the async callback repaints once the real tile lands). No
                -- night pre-invert: pages should invert WITH night mode (like
                -- the book), and ImageWidget's original_in_nightmode=false does
                -- exactly that.
                list[i] = function()
                    local bb = self:_bookmarkThumb(im)
                    if bb then return bb:copy() end
                    self:_requestBookmarkThumb(im)
                    -- the request can complete SYNCHRONOUSLY when the page is
                    -- already in KOReader's thumbnail cache (e.g. after a
                    -- close+reopen), so re-check before falling back to the
                    -- placeholder — otherwise we'd show a blank page that never
                    -- refreshes (the sync path fires no async notification)
                    bb = self:_bookmarkThumb(im)
                    if bb then return bb:copy() end
                    return self:_bookmarkPlaceholder(im)
                end
            else
            list[i] = function()
                local night = Screen.night_mode
                local checked = G_reader_settings:isTrue(INVERT_KEY)
                -- decoded-bitmap cache (small LRU, see _bbCacheGet): reopening
                -- on the image you left, or switching to a prefetched neighbor,
                -- skips the decode and cap-scale — on device that is most of the
                -- open time. The key bakes in everything baked into pixels.
                local key = im.path .. "|" .. tostring(night) .. tostring(checked)
                local cached = self:_bbCacheGet(key)
                if cached then
                    -- hand out a copy: the viewer owns and frees what we return
                    return cached:copy()
                end
                local bb = decode(im, false)
                if bb then self:_bbCachePut(key, bb:copy()) end
                return bb
            end
            end
        end
        return list
    end
    local shown_render = make_list(shown_metas)
    local ignored_render = make_list(ignored_metas)
    local images_list = (primary_tab == "shown") and shown_render or ignored_render
    -- Full-resolution decode for the zoomed view, called on demand by the
    -- viewer (one image at a time). read_file stays valid after close_reader()
    -- — it just reopens the libarchive fallback if the primary path misses.
    local hires_decode = function(index)
        local im = imgs[index]
        if not im then return nil end
        -- bookmarked pages have no sharper source than the rendered thumbnail;
        -- keep the resting page (zoom just upscales it)
        if im.is_bookmark then
            local bb = self:_bookmarkThumb(im)
            return bb and bb:copy() or nil
        end
        return decode(im, true)
    end

    -- reopen on the image viewed last time (per book), if still in the list
    local start = 1
    local last = self.ui.doc_settings:readSetting("glimpse_last")
    if last then
        for i, im in ipairs(imgs) do
            if im.path == last then
                start = i
                break
            end
        end
    end

    -- effective scope of THIS opening: whole_book_once (the empty-state
    -- "search whole book" path) shows everything even while the setting
    -- stays read_so_far, so the viewer's scope label must reflect that.
    local effective_scope = (self:getScope() == "read_so_far"
        and not whole_book_once) and "read_so_far" or "whole_book"

    local viewer
    viewer = GlimpseViewer:new{
        image = images_list,
        image_metas = imgs,
        -- lazily supplies the full-res decode of the zoomed image (sharp zoom)
        hires_decode = hires_decode,
        -- Gallery tabs: the two pools, independent of which one is primary
        -- (the single-image view uses `image`/`image_metas` = the primary).
        shown_metas = shown_metas,
        shown_list = shown_render,
        ignored_metas = ignored_metas,
        ignored_list = ignored_render,
        primary_tab = primary_tab,
        -- for the gallery heading: images the chapter scope holds back
        gallery_hidden_count = scope_hidden,
        images_keep_pan_and_zoom = false,
        -- hold refreshes until the initial state is fully built (see below)
        _suppress_refresh = true,
        on_image_shown = function(meta)
            self.ui.doc_settings:saveSetting("glimpse_last", meta.path)
        end,
        on_hide = function(meta)
            local h = self:_hiddenPaths()
            h[meta.path] = true
            self.ui.doc_settings:saveSetting("glimpse_hidden", h)
        end,
        get_pref = function(meta)
            return self:_imgPrefs()[meta.path] or {}
        end,
        set_pref = function(meta, key, value)
            self:_setImgPref(meta.path, key, value)
        end,
        on_add_image = function()
            -- the picker is a full-screen widget, so the drawer has to close
            -- first; adding then reopens the viewer on the new collection
            self:_showImagePicker(function()
                if self._viewer then self._viewer:onClose() end
                self:showViewer(whole_book_once)
            end)
        end,
        on_show_in_book = function(meta)
            if not self.ui.rolling then return end
            -- a bookmarked page jumps straight to its own location
            if meta.is_bookmark then
                if self.ui.link then
                    self.ui.link:addCurrentLocationToStack()
                end
                self.ui.rolling:onGotoXPointer(meta.xpointer)
                return
            end
            if not meta.spine_index then return end
            if self.ui.link then
                self.ui.link:addCurrentLocationToStack()
            end
            -- Chapter-level target is always available; try to refine it to
            -- the exact image first. The scanner's node_path is derived from
            -- raw HTML, so crengine's normalized DOM can disagree — validate
            -- the built xpointer resolves to THIS image (its filename appears
            -- in the element's HTML) before trusting it, else fall back to the
            -- chapter top (the pre-fix behaviour).
            local target = self:_chapterXPointer(meta.spine_index)
            if not target then return end
            local doc = self.ui.document
            if meta.node_path and doc and doc.isXPointerInDocument then
                local xp = string.format("/body/DocFragment[%d]/body/%s",
                    meta.spine_index, meta.node_path)
                local ok = pcall(function() return doc:isXPointerInDocument(xp) end)
                    and doc:isXPointerInDocument(xp)
                if ok then
                    local fname = meta.path and meta.path:match("[^/]+$")
                    local ok2, html = pcall(function()
                        return doc:getHTMLFromXPointer(xp, 0)
                    end)
                    if ok2 and html and fname
                            and html:find(fname, 1, true) then
                        target = xp
                    end
                end
            end
            self.ui.rolling:onGotoXPointer(target)
        end,
        -- the viewer closed itself on a G-sensor rotation: re-layout the
        -- reader, then reopen (zoom/pan persistence restores the view)
        on_rotate = function(rotation)
            self.ui.view:onSetRotationMode(rotation)
            self:showViewer(whole_book_once)
        end,
        -- a tap in KOReader's top-menu zone opens ONLY the top menu, over
        -- the still-open drawer (ShowMenu, not onTapShowMenu, so the
        -- bottom config menu never tags along regardless of show_bottom_menu)
        on_show_menu = function()
            self.ui:handleEvent(Event:new("ShowMenu"))
        end,
        scope = effective_scope,
        scope_locked = self:isScopeLocked(),
        scope_lock_reason = self:scopeLockReason(),
        -- ⋯ → "Showing: …": flip the persistent scope to the opposite of
        -- what's on screen, then close and reopen so the image list rebuilds
        -- (onClose runs onCloseWidget synchronously, clearing self._viewer,
        -- so showViewer opens fresh rather than toggling itself shut).
        -- glimpse_last lands us on the same image when it's still in scope.
        on_toggle_scope = function()
            local new_scope = effective_scope == "whole_book"
                and "read_so_far" or "whole_book"
            G_reader_settings:saveSetting(SCOPE_KEY, new_scope)
            if self._viewer then self._viewer:onClose() end
            self:showViewer()
            -- name the mode the user just switched to (Quick Actions ⋯ row)
            UIManager:show(Notification:new{
                text = new_scope == "whole_book"
                    and _("Mode: All images")
                    or _("Mode: Images up to here"),
            })
        end,
        -- ⋯ → "Include Bookmarks in Gallery": flip the setting and reopen so
        -- the dogear pages fold in/out of the collection (same close+reopen
        -- dance as the scope switch; glimpse_last keeps our place).
        on_toggle_bookmarks = function()
            local now_on = G_reader_settings:isTrue(BOOKMARKS_KEY)
            G_reader_settings:saveSetting(BOOKMARKS_KEY, not now_on)
            if self._viewer then self._viewer:onClose() end
            self:showViewer()
            UIManager:show(Notification:new{
                text = now_on and _("Bookmarked pages hidden")
                    or _("Bookmarked pages shown"),
            })
        end,
        -- ⋯ → "Layout": open the Left/Right side chooser; picking a side saves
        -- the setting and reopens the drawer on that edge (see _showLayoutDialog).
        on_choose_layout = function()
            self:_showLayoutDialog()
        end,
        -- Gallery long-press, Shown tab: move this image to Ignored (hide it
        -- and drop any force-add). Persist, then reopen back into the Gallery
        -- on the same tab/page (the scan is cached, so the reopen is cheap).
        on_ignore = function(meta, tab, page)
            local h = self:_hiddenPaths(); h[meta.path] = true
            local f = self:_forcedPaths(); f[meta.path] = nil
            self.ui.doc_settings:saveSetting("glimpse_hidden", h)
            self.ui.doc_settings:saveSetting("glimpse_forced", next(f) and f or nil)
            self.ui.doc_settings:flush()
            self._pending_gallery = { tab = tab, page = page }
            if self._viewer then self._viewer:onClose() end
            self:showViewer(whole_book_once)
            UIManager:show(Notification:new{ text = _("Moved to Ignored") })
        end,
        -- Gallery long-press, Ignored tab: add this image back to Shown
        -- (force-include it and clear any hide). Same reopen-into-gallery.
        on_unignore = function(meta, tab, page)
            local f = self:_forcedPaths(); f[meta.path] = true
            local h = self:_hiddenPaths(); h[meta.path] = nil
            self.ui.doc_settings:saveSetting("glimpse_forced", f)
            self.ui.doc_settings:saveSetting("glimpse_hidden", next(h) and h or nil)
            self.ui.doc_settings:flush()
            self._pending_gallery = { tab = tab, page = page }
            if self._viewer then self._viewer:onClose() end
            self:showViewer(whole_book_once)
            UIManager:show(Notification:new{ text = _("Added to Gallery") })
        end,
        -- Remove a bookmarked page: delete the dogear in the book, then drop it
        -- from Glimpse. From the Gallery long-press we reopen into the same
        -- tab/page (like on_ignore); from the single-view ⋯ menu the viewer has
        -- already removed the item in place, so we only delete the dogear.
        on_remove_bookmark = function(meta, from_gallery, tab, page)
            self:_removeBookmark(meta)
            if from_gallery then
                self._pending_gallery = { tab = tab, page = page }
                if self._viewer then self._viewer:onClose() end
                self:showViewer(whole_book_once)
                -- the single-view path shows its own notice after in-place
                -- removal; here (reopened into the Gallery) we show it
                UIManager:show(Notification:new{ text = _("Bookmark removed.") })
            end
        end,
    }
    self._viewer = viewer
    -- release the fallback archive handle together with the viewer; also
    -- remember the view as it was left (zoom level and pan position of
    -- the image on display) so reopening puts the user right back there.
    -- At fit the entry is cleared — the image itself is already restored
    -- via glimpse_last.
    local orig_close_widget = viewer.onCloseWidget
    viewer.onCloseWidget = function(v)
        local meta = v.image_metas and v.image_metas[v._images_list_cur or 1]
        local view
        if meta and v.scale_factor ~= 0 then
            view = {
                path = meta.path,
                scale = v.scale_factor,
                cx = v._center_x_ratio,
                cy = v._center_y_ratio,
            }
        end
        self.ui.doc_settings:saveSetting("glimpse_view", view)
        self._viewer = nil
        self:_freeBookmarkThumbs()
        close_reader()
        return orig_close_widget(v)
    end

    -- Build the complete initial state (remembered image, restored zoom)
    -- BEFORE showing: every update() is otherwise its own e-ink refresh,
    -- making the drawer visibly repaint up to three times on open.
    if start > 1 then
        viewer:switchToImageNum(start)
    end
    self.ui.doc_settings:saveSetting("glimpse_last", imgs[start].path)
    local view = self.ui.doc_settings:readSetting("glimpse_view")
    if view and view.path == imgs[start].path
            and type(view.scale) == "number" and view.scale ~= 0 then
        viewer.scale_factor = view.scale
        viewer._center_x_ratio = view.cx or 0.5
        viewer._center_y_ratio = view.cy or 0.5
        viewer:update()
    end
    -- Land directly in the Gallery when this open is a long-press move
    -- reopen (return to the tab/page the user was on) or the "Review
    -- filtered-out" path (open on the Ignored tab). Done before the first
    -- show so it paints as the gallery, not a flash from single view.
    -- When there are no accepted images (primary is the Ignored pool), the
    -- gallery IS the root view — there's no kept collection to drop into, so
    -- the gallery's Back button closes Glimpse instead of surfacing an ignored
    -- image as if it were kept (tapping a specific ignored thumbnail still
    -- opens it, and clears this).
    viewer._gallery_is_root = (primary_tab == "ignored")
    if self._pending_gallery then
        local pg = self._pending_gallery
        self._pending_gallery = nil
        local tab = pg.tab
        -- if the tab we were on emptied out (moved its last image), show
        -- the other one instead of a blank grid
        local n = (tab == "ignored") and #ignored_metas or #shown_metas
        if n == 0 then tab = (tab == "ignored") and "shown" or "ignored" end
        viewer:_enterGallery(pg.page, tab)
    elseif primary_tab == "ignored" then
        -- opened via "Review filtered-out": land in the Ignored grid
        viewer:_enterGallery(1, "ignored")
    end
    viewer._suppress_refresh = nil
    -- The framebuffer already shows the page exactly as-is, so skip the
    -- numeric-alpha below-repaint on open (a full crengine redraw — and
    -- a full-screen per-pixel Lua blit on SW-invert night devices): the
    -- shadow blends over the live fb instead. If a below repaint IS
    -- already queued (menu close, rotation, ConfirmBox), stack order
    -- still paints it before us, so the blend stays accumulation-free.
    -- false, not nil: nil falls back to the class alpha via the metatable.
    viewer.alpha = false
    -- Refresh isolation: Glimpse lives in its own refresh world. Snapshot the
    -- reader's ghost-clear counter and reset it to 0 for the session, so the
    -- reader's accumulated count can't promote a Glimpse refresh into a
    -- full-screen flash, and Glimpse's own refreshes don't push the reader
    -- toward its periodic flash. The count is restored on close (onCloseWidget).
    viewer._reader_refresh_count = UIManager.refresh_count
    UIManager.refresh_count = 0
    -- one dithered refresh covering the drawer (plus its gradient shadow when
    -- the shadow is on — it falls onto the page). With the shadow OFF, the region
    -- hugs the drawer only, so the untouched book area is never in it (otherwise
    -- KOReader's periodic promotion to a flashing full flashes the page black).
    -- The region hugs the drawer's flush screen edge and grows toward the page by
    -- the shadow: left/right for a side panel, top/bottom for a band.
    local SW, SH = Screen:getWidth(), Screen:getHeight()
    local open_region
    if viewer._mini then
        -- Mini Mode has no flush screen edge to hug: the card floats anywhere,
        -- so the region is the card's own rect (grown for its shadow below).
        -- The edge-band branches would start at x=0 and cut the card in half.
        open_region = Geom:new{ x = viewer._mini_x or 0, y = viewer._mini_y or 0,
            w = viewer._panel_w, h = viewer._panel_h }
    elseif viewer._horizontal then
        local rh = math.min(SH, viewer._panel_h + 2)
        local ry = viewer._place == "bottom" and (SH - rh) or 0
        open_region = Geom:new{ x = 0, y = ry, w = SW, h = rh }
    else
        local rw = math.min(SW, viewer._panel_w + 2)
        local rx = viewer._on_right and (SW - rw) or 0
        open_region = Geom:new{ x = rx, y = 0, w = rw, h = SH }
    end
    UIManager:show(viewer, Device:hasKaleidoWfm() and "partial" or "ui",
        viewer:_growForShadow(open_region), nil, nil, true)
    viewer.alpha = nil -- back to the class default for later paths
end

-- ── GitHub auto-update ──────────────────────────────────────────────────────
-- Ported from Footcream. Checks the repo's releases, downloads the attached
-- .zip and installs it over this plugin folder (with backup + rollback).
-- Additions over Footcream:
--   * optional GitHub token (GH_TOKEN_KEY): lets the updater read a PRIVATE
--     repo — release info via the API, assets via the API asset URL with
--     Accept: application/octet-stream. The Authorization header is only
--     ever sent to api.github.com — GitHub's CDN rejects requests that
--     carry both auth and the signed redirect URL.
--   * pre-release channel (PRERELEASE_KEY): /releases/latest NEVER returns
--     releases marked "pre-release", so those form a test channel invisible
--     to normal update checks; the toggle opts this device in.
local GH_TOKEN_KEY = "glimpse_github_token"
local PRERELEASE_KEY = "glimpse_update_prerelease"

local function _installed_version()
    local ok, meta = pcall(dofile, _PLUGIN_DIR .. "/_meta.lua")
    if ok and type(meta) == "table" and meta.version then
        return tostring(meta.version)
    end
    return "0"
end

-- "v1.2" / "1.2.0" → {1,2,(0)}; numeric, dot-separated, leading v optional.
local function _parse_ver(s)
    local t = {}
    for n in tostring(s):gsub("^[vV]", ""):gmatch("%d+") do
        t[#t + 1] = tonumber(n)
    end
    return t
end

local function _ver_gt(a, b) -- is version a strictly newer than b?
    local va, vb = _parse_ver(a), _parse_ver(b)
    for i = 1, math.max(#va, #vb) do
        local x, y = va[i] or 0, vb[i] or 0
        if x ~= y then return x > y end
    end
    return false
end

local function _json_decode(s)
    local ok, rj = pcall(require, "rapidjson")
    if ok and rj and rj.decode then
        local ok2, t = pcall(rj.decode, s)
        if ok2 then return t end
    end
    local ok3, J = pcall(require, "json") -- fallback if rapidjson is missing
    if ok3 and J and J.decode then
        local ok4, t = pcall(J.decode, s)
        if ok4 then return t end
    end
    return nil
end

local function _file_exists(path)
    local f = io.open(path)
    if f then f:close() return true end
    return false
end

-- HTTPS GET. With dest_path, streams the body to that file (for the zip);
-- otherwise returns the body string. Follows redirects manually (GitHub
-- asset URLs 302 to a CDN host, which luasec won't re-handshake for).
local function _http_fetch(url, dest_path, accept, depth)
    depth = depth or 0
    if depth > 6 then return nil, "too many redirects" end
    local ltn12      = require("ltn12")
    local socketutil = require("socketutil")
    local socket_url = require("socket.url")
    local requester  = url:match("^https:") and require("ssl.https")
                                             or require("socket.http")

    local body, fh, sink = {}, nil, nil
    if dest_path then
        fh = io.open(dest_path, "wb")
        if not fh then return nil, "cannot write " .. dest_path end
        sink = ltn12.sink.file(fh)
    else
        sink = ltn12.sink.table(body)
    end

    local headers = { ["User-Agent"] = "glimpse-updater" }
    if accept then headers["Accept"] = accept end
    local token = G_reader_settings:readSetting(GH_TOKEN_KEY)
    if token and token ~= "" and url:match("^https://api%.github%.com/") then
        headers["Authorization"] = "token " .. token
    end

    -- socketutil has globally overridden socket.tcp, so these bound
    -- connect/read. Two budgets, because the two callers are not alike.
    -- A DOWNLOAD streams a zip of a few hundred KB and deserves patience.
    -- The update CHECK fetches a few KB of JSON, and it runs in front of a
    -- banner the reader is waiting on. KOReader's LARGE preset (10s per
    -- operation, 30s total) applied to the check turned an unreachable
    -- network into a 23-second stare at a screen that never repaints, so the
    -- check gets the short budget instead: 5s per operation, 15s total.
    if dest_path then
        socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT,
            socketutil.LARGE_TOTAL_TIMEOUT)
    else
        socketutil:set_timeout(5, 15)
    end
    local ok, code, resp_headers = requester.request{
        url      = url,
        method   = "GET",
        headers  = headers,
        sink     = sink,
        redirect = false, -- handled below
    }
    socketutil:reset_timeout()

    if not ok then
        local msg = tostring(code)
        if msg:find("host or service", 1, true)
           or msg:find("not known", 1, true) then
            msg = "couldn't reach GitHub (network/DNS) — check WiFi and try again"
        end
        return nil, "network error: " .. msg
    end
    code = tonumber(code)
    if code and code >= 300 and code < 400 then
        local loc = resp_headers and (resp_headers.location or resp_headers.Location)
        if not loc then return nil, "redirect without Location" end
        return _http_fetch(socket_url.absolute(url, loc), dest_path, accept, depth + 1)
    end
    if not code or code >= 400 then return nil, "HTTP " .. tostring(code) end
    if dest_path then return true end
    return table.concat(body)
end

-- After unzipping, find the directory that holds both main.lua and
-- _meta.lua, wherever it sits in the archive (asset-zip root,
-- "glimpse.koplugin/", or a source zip's "<repo>-<tag>/plugin/").
local function _find_plugin_root(dir)
    local p = io.popen('find "' .. dir .. '" -name main.lua 2>/dev/null')
    if not p then return nil end
    for line in p:lines() do
        local d = line:match("^(.*)/[^/]*$")
        local mf = d and io.open(d .. "/_meta.lua")
        if mf then mf:close() p:close() return d end
    end
    p:close()
    return nil
end

function Glimpse._confirm(text, ok_text, ok_callback, cancel_text)
    -- Headless test driver: accept every confirmation without showing the
    -- dialog. Set only by VM verification runs — never exists on a device.
    if os.getenv("GLIMPSE_AUTOCONFIRM") == "1" then
        logger.info("Glimpse: auto-confirmed — " .. (ok_text or "?"))
        ok_callback()
        return
    end
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    dialog = ButtonDialog:new{
        title       = text,
        title_align = "left",
        buttons = {{
            {
                text = cancel_text or _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = ok_text,
                callback = function()
                    UIManager:close(dialog)
                    ok_callback()
                end,
            },
        }},
    }
    UIManager:show(dialog)
end

-- Entry point (menu callback): ensure we're connected, then check releases.
-- Wrapped in Trapper so the network wait shows a dismissable spinner.
--
-- We use runWhenCONNECTED, not runWhenOnline: runWhenOnline calls isOnline(),
-- which does a BLOCKING DNS resolve on the UI thread (socket.dns.toip) — when
-- the network is up but DNS isn't ready yet (common right after Wi-Fi
-- associates on Kobo) that stalls the whole UI for seconds, and every repeat
-- tap stalls it again. isConnected() only checks the interface has an IP (a
-- fast sysfs read), and the real reachability test then happens inside the
-- dismissable subprocess below (which reports a DNS/network error cleanly
-- instead of freezing). A re-entrancy guard drops repeat taps while a check
-- is already in flight, with a safety-net timer so it can never stick on if
-- the connect callback never fires (e.g. the user declines the Wi-Fi prompt).
function Glimpse:_checkForUpdate()
    if self._update_checking then return end
    self._update_checking = true
    UIManager:scheduleIn(90, function() self._update_checking = nil end)
    local NetworkMgr = require("ui/network/manager")
    local go = function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local ok, err = pcall(function() self:_runUpdateCheck(Trapper) end)
            self._update_checking = nil
            if not ok then logger.warn("Glimpse update check error:", err) end
        end)
    end
    if NetworkMgr.runWhenConnected then
        NetworkMgr:runWhenConnected(go)
    else
        NetworkMgr:runWhenOnline(go) -- older KOReader without runWhenConnected
    end
end

function Glimpse:_runUpdateCheck(Trapper)
    local pre = G_reader_settings:isTrue(PRERELEASE_KEY)
    local api = "https://api.github.com/repos/" .. self.github_repo
        .. (pre and "/releases?per_page=10" or "/releases/latest")
    -- Fetch in a subprocess so the UI stays responsive and dismissable.
    --
    -- Two attempts at most, and each one is its OWN subprocess call. That is
    -- deliberate: Trapper draws the banner when the call starts and removes it
    -- when the call ends, so the second attempt redraws the screen with its
    -- own text. On e-ink a screen that never changes reads as a hang, and the
    -- reader has no other sign that the check is still alive.
    --
    -- The retry exists for one case: right after Wi-Fi associates, the
    -- resolver is not ready yet and the first attempt fails in a second or
    -- two. It must never DOUBLE a long wait, so an attempt that ran to its
    -- timeout is not retried. A network that hangs is not a network that is
    -- slow to start, and asking it twice only makes the reader wait twice.
    local RETRY_IF_FAILED_WITHIN = 5     -- seconds; see above
    -- Two independent LINES, not a sentence, so joining them here is safe and
    -- it keeps "Checking for updates…" as the msgid the 52 catalogues already
    -- translate. Folding the hint into that msgid would have orphaned every
    -- one of them and shown the banner in English until Crowdin caught up.
    local tap_hint = _("Tap to cancel")
    local labels = {
        _("Checking for updates…") .. "\n" .. tap_hint,
        _("Still checking…") .. "\n" .. tap_hint,
    }
    local completed, body
    for attempt = 1, 2 do
        local started = os.time()
        local first = attempt == 1
        completed, body = Trapper:dismissableRunInSubprocess(function()
            -- the pause happens in the CHILD, so the UI never blocks
            if not first then require("socket").sleep(1.5) end
            local b, err = _http_fetch(api)
            return b or ("ERR:" .. tostring(err))
        end, labels[attempt], true)
        if not completed then return end -- dismissed by the user
        if body and not body:match("^ERR:") then break end
        if os.time() - started >= RETRY_IF_FAILED_WITHIN then break end
    end
    if not body or body:match("^ERR:") then
        UIManager:show(InfoMessage:new{
            text = _("Update check failed:") .. "\n"
                .. ((body or "no response"):gsub("^ERR:", "")) })
        return
    end
    local rel
    if pre then
        -- the release LIST includes pre-releases; take the newest non-draft
        local list = _json_decode(body)
        if type(list) == "table" then
            for _, r in ipairs(list) do
                if type(r) == "table" and not r.draft then
                    rel = r
                    break
                end
            end
        end
    else
        rel = _json_decode(body)
    end
    if not rel or not rel.tag_name then
        UIManager:show(InfoMessage:new{
            text = _("Could not read the latest release info.") })
        return
    end
    local installed = _installed_version()
    if not _ver_gt(rel.tag_name, installed) then
        UIManager:show(InfoMessage:new{
            text = T(_("You're up to date (v%1)."), installed) })
        return
    end
    -- prefer an attached .zip asset; private repos must download it through
    -- the API asset URL (browser_download_url needs a browser session)
    local browser_url, api_asset_url
    for _, a in ipairs(rel.assets or {}) do
        if a.name and a.name:match("%.zip$") then
            browser_url = a.browser_download_url
            api_asset_url = a.url
            break
        end
    end
    local token = G_reader_settings:readSetting(GH_TOKEN_KEY)
    local dl_url, dl_accept
    if api_asset_url and token and token ~= "" then
        dl_url, dl_accept = api_asset_url, "application/octet-stream"
    else
        dl_url = browser_url or rel.zipball_url
    end
    if not dl_url then
        UIManager:show(InfoMessage:new{
            text = _("No downloadable release package found.") })
        return
    end
    local label = rel.tag_name .. (rel.prerelease and " (pre-release)" or "")
    Glimpse._confirm(
        T(_("Update available: %1\n(installed: v%2)\n\nDownload and install now?"),
            label, installed),
        _("Update"), function()
            local Trapper2 = require("ui/trapper")
            Trapper2:wrap(function()
                self:_installUpdate(Trapper2, dl_url, dl_accept, rel.tag_name)
            end)
        end)
end

function Glimpse:_installUpdate(Trapper, dl_url, dl_accept, tag)
    local base = DataStorage:getDataDir() .. "/glimpse"
    lfs.mkdir(base)
    local tmp_zip    = base .. "/update.zip"
    local tmp_dir    = base .. "/update"
    local plugin_dir = _PLUGIN_DIR
    local backup     = plugin_dir .. ".bak"

    -- download → unzip → install in ONE subprocess so the UI never freezes
    -- and the message stays dismissable; returns "OK" or "ERR:<reason>".
    -- (No UIManager use inside — not allowed in the subprocess.)
    local completed, result = Trapper:dismissableRunInSubprocess(function()
        os.execute('rm -rf "' .. tmp_dir .. '" "' .. tmp_zip .. '" "' .. backup .. '"')
        local ok, err = _http_fetch(dl_url, tmp_zip, dl_accept)
        if not ok then return "ERR:Download failed: " .. tostring(err) end
        os.execute('mkdir -p "' .. tmp_dir .. '"')
        os.execute('unzip -o "' .. tmp_zip .. '" -d "' .. tmp_dir .. '" >/dev/null 2>&1')
        local src = _find_plugin_root(tmp_dir)
        if not src then return "ERR:Update package didn't contain the plugin files." end
        os.execute('cp -rf "' .. plugin_dir .. '" "' .. backup .. '"')
        os.execute('cp -rf "' .. src .. '/." "' .. plugin_dir .. '/"')
        if not _file_exists(plugin_dir .. "/main.lua") then
            os.execute('rm -rf "' .. plugin_dir .. '" && mv "' .. backup .. '" "' .. plugin_dir .. '"')
            os.execute('rm -rf "' .. tmp_dir .. '" "' .. tmp_zip .. '"')
            return "ERR:Install failed — restored the previous version."
        end
        os.execute('rm -rf "' .. backup .. '" "' .. tmp_dir .. '" "' .. tmp_zip .. '"')
        return "OK"
    end, T(_("Updating to %1…"), tag), true)

    if not completed then
        -- dismissed → the subprocess was SIGKILLed; if it died mid-copy,
        -- restore from the backup so we never leave a broken plugin
        if _file_exists(backup .. "/main.lua")
           and not _file_exists(plugin_dir .. "/main.lua") then
            os.execute('rm -rf "' .. plugin_dir .. '" && mv "' .. backup .. '" "' .. plugin_dir .. '"')
        end
        os.execute('rm -rf "' .. backup .. '" "' .. tmp_dir .. '" "' .. tmp_zip .. '"')
        return
    end
    if result == "OK" then
        Glimpse._confirm(
            T(_("Updated to %1.\nRestart KOReader now to load it?"), tag),
            _("Restart"), function() UIManager:restartKOReader() end,
            _("Later"))
    else
        UIManager:show(InfoMessage:new{
            text = (type(result) == "string" and result:gsub("^ERR:", ""))
                or _("Update failed.") })
    end
end

-- ── menu ────────────────────────────────────────────────────────────────────

function Glimpse:addToMainMenu(menu_items)
    menu_items.glimpse = {
        text = _("Glimpse"),
        sorting_hint = "tools",
        sub_item_table_func = function()
            return self:_menuItems()
        end,
    }
end

-- Which gesture (if any) currently triggers Glimpse in this context —
-- read from the gestures plugin's live table for the current mode
-- (reader vs file manager). Keys are prettified ("hold_top_left_corner"
-- → "Hold top left corner"); the friendly-name table is a local of the
-- gestures plugin and not reachable.
-- Is any gesture in the current context bound to open Glimpse? Used to
-- gate the one-time "bind a gesture" nudge (no point nagging someone who
-- already has one).
-- Gestures the user has bound to open Glimpse. The gesture is a global
-- (reader) binding, but self.ui.gestures.gestures is only the CURRENT context's
-- table — "gesture_fm" when no book is open, which never holds glimpse_show, so
-- reading it there wrongly reports no gesture. The plugin's persisted data
-- (self.ui.gestures.data) carries both the "gesture_reader" and "gesture_fm"
-- sections in either context, so scan those directly for a book-independent
-- answer. Returns a de-duplicated list of gesture names.
function Glimpse:_glimpseGestures()
    local g = self.ui and self.ui.gestures
    local data = g and g.data
    local seen, found = {}, {}
    if type(data) == "table" then
        for _, section in ipairs({ "gesture_reader", "gesture_fm" }) do
            local tbl = data[section]
            if type(tbl) == "table" then
                for ges, actions in pairs(tbl) do
                    if type(actions) == "table" and actions.glimpse_show
                            and not seen[ges] then
                        seen[ges] = true
                        found[#found + 1] = ges
                    end
                end
            end
        end
    elseif g and type(g.gestures) == "table" then
        -- fallback if the data table isn't exposed for some reason
        for ges, actions in pairs(g.gestures) do
            if type(actions) == "table" and actions.glimpse_show
                    and not seen[ges] then
                seen[ges] = true
                found[#found + 1] = ges
            end
        end
    end
    return found
end

function Glimpse:_hasGesture()
    return #self:_glimpseGestures() > 0
end

function Glimpse:_gestureLabel()
    local found = self:_glimpseGestures()
    if #found == 0 then return _("Gesture to open: none set") end
    table.sort(found)
    for i, ges in ipairs(found) do
        found[i] = ges:gsub("_", " "):gsub("^%l", string.upper)
    end
    return T(_("Gesture to open: %1"), table.concat(found, ", "))
end

-- Layout preview: two labelled device mockups (Portrait + Landscape) that
-- illustrate the current Portrait Position / Preferred Alignment choice, drawn
-- from the exported Figma SVGs (assets/layout/*.svg). The images swap live as
-- the radio buttons change. All portrait states are 288×365 and all landscape
-- states 365×288, so the widget's size is constant across selections — a change
-- only repaints, never relayouts. Rendered in day polarity; night mode's
-- framebuffer inversion flips it like the rest of the dialog.
local _LAYOUT_DIR = _PLUGIN_DIR .. "/assets/layout/"
local _layout_img_cache = {}
local function render_layout_svg(name, pane_h)
    local key = name .. ":" .. pane_h
    local cached = _layout_img_cache[key]
    if cached ~= nil then return cached or nil end
    -- native aspect: portrait_* are 288×365, landscape_* are 365×288
    local nw, nh = 288, 365
    if name:sub(1, 9) == "landscape" then nw, nh = 365, 288 end
    -- pick the box width so height is the binding dimension (exact fit at pane_h)
    local w = math.floor(pane_h * nw / nh + 0.5)
    local ok, bb = pcall(RenderImage.renderSVGImageFile, RenderImage,
        _LAYOUT_DIR .. name .. ".svg", w, pane_h)
    if not (ok and bb) then
        _layout_img_cache[key] = false
        return nil
    end
    _layout_img_cache[key] = bb
    return bb
end

local GlimpseLayoutPreview = Widget:extend{
    pos = "side",                       -- "side"/"bottom"/"top"
    align = "left",                     -- "left"/"right"
    pane_h = Screen:scaleBySize(190),   -- rendered height of each device image
    gap = Screen:scaleBySize(28),       -- space between the two panes
    label_gap = Screen:scaleBySize(6),  -- label baseline -> image top
}

function GlimpseLayoutPreview:_portraitFile()
    if self.pos == "bottom" then return "portrait_bottom" end
    if self.pos == "top" then return "portrait_top" end
    return self.align == "right" and "portrait_right" or "portrait_left"
end

function GlimpseLayoutPreview:_landscapeFile()
    return self.align == "right" and "landscape_right" or "landscape_left"
end

function GlimpseLayoutPreview:_labelFace()
    return Font:getFace("cfont", 12)
end

function GlimpseLayoutPreview:_labelHeight()
    if not self._label_h then
        local probe = TextWidget:new{ text = "PORTRAIT", face = self:_labelFace(),
            bold = true }
        self._label_h = probe:getSize().h
        probe:free()
    end
    return self._label_h
end

function GlimpseLayoutPreview:getSize()
    -- portrait pane is always 288×365, landscape always 365×288, so the two
    -- widths never change with the selection
    local pw = math.floor(self.pane_h * 288 / 365 + 0.5)
    local lw = math.floor(self.pane_h * 365 / 288 + 0.5)
    return Geom:new{
        w = pw + self.gap + lw,
        h = self:_labelHeight() + self.label_gap + self.pane_h,
    }
end

function GlimpseLayoutPreview:paintTo(bb, x, y)
    local sz = self:getSize()
    self.dimen = Geom:new{ x = x, y = y, w = sz.w, h = sz.h }
    local label_h = self:_labelHeight()
    local img_y = y + label_h + self.label_gap
    local pbb = render_layout_svg(self:_portraitFile(), self.pane_h)
    local lbb = render_layout_svg(self:_landscapeFile(), self.pane_h)
    local pw = pbb and pbb:getWidth() or math.floor(self.pane_h * 288 / 365 + 0.5)
    -- PORTRAIT column
    local pl = TextWidget:new{ text = _("PORTRAIT"), face = self:_labelFace(),
        bold = true, fgcolor = Blitbuffer.COLOR_DARK_GRAY }
    pl:paintTo(bb, x, y)
    pl:free()
    if pbb then bb:alphablitFrom(pbb, x, img_y, 0, 0, pbb:getWidth(), self.pane_h) end
    -- LANDSCAPE column
    local col2_x = x + pw + self.gap
    local ll = TextWidget:new{ text = _("LANDSCAPE"), face = self:_labelFace(),
        bold = true, fgcolor = Blitbuffer.COLOR_DARK_GRAY }
    ll:paintTo(bb, col2_x, y)
    ll:free()
    if lbb then bb:alphablitFrom(lbb, col2_x, img_y, 0, 0, lbb:getWidth(), self.pane_h) end
end

-- Layout chooser dialog: two independent radio groups — Portrait Position
-- (Side/Bottom/Top) and Preferred Alignment (Left/Right). Modelled on
-- RadioButtonWidget, but that widget is single-group, so we compose two
-- RadioButtonTables in one frame. on_apply(pos, align) fires on Apply.
local GlimpseLayoutDialog = FocusManager:extend{
    pos = nil,      -- "side"/"bottom"/"top"
    align = nil,    -- "left"/"right"
    on_apply = nil, -- function(pos, align)
}

function GlimpseLayoutDialog:init()
    -- FocusManager has no init and leaves self.layout nil ("mandatory"); the
    -- focus/scroll code does #self.layout, so seed it before mergeLayoutInVertical
    self.layout = {}
    self.screen_width = Screen:getWidth()
    self.screen_height = Screen:getHeight()
    self.width = math.floor(math.min(self.screen_width, self.screen_height) * 0.78)
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
    end
    self.ges_events.TapClose = {
        GestureRange:new{ ges = "tap",
            range = Geom:new{ w = self.screen_width, h = self.screen_height } },
    }
    self.preview = GlimpseLayoutPreview:new{
        pos = self.pos or "side", align = self.align or "left" }
    -- repaint the preview panes when either radio group changes (the widget's
    -- size is constant, so only its own region needs to refresh)
    local function refresh_preview()
        self.preview.pos = self.pos_table.checked_button.provider
        self.preview.align = self.align_table.checked_button.provider
        UIManager:setDirty(self, function() return "ui", self.preview.dimen end)
    end

    -- Each option is sized to its own content and separated by a fixed gap, so the
    -- space between "Side"/"Bottom"/"Top" is even. (RadioButtonTable uses equal
    -- columns, which left the long word "Bottom" flush against "Top".) radio_gap
    -- is the margin between adjacent options. A radio CheckButton does not toggle
    -- itself, so radio_group manages the mutual exclusion.
    local radio_gap = Size.padding.large * 2
    local radio_face = Font:getFace("cfont", 22)
    local mark_w
    do
        local m = TextWidget:new{ text = "◉ ", face = Font:getFace("smallinfofont") }
        mark_w = m:getSize().w
        m:free()
    end
    local function radio_group(entries)
        local row = HorizontalGroup:new{ align = "center" }
        local buttons = {}
        for i, e in ipairs(entries) do
            local probe = TextWidget:new{ text = e.text, face = radio_face }
            local text_w = probe:getSize().w
            probe:free()
            local btn = CheckButton:new{
                text = e.text, radio = true, checked = e.checked,
                provider = e.provider, single_line = true,
                width = mark_w + text_w + Size.padding.small,
                bordersize = 0, margin = 0, padding = 0,
                face = radio_face, parent = self, show_parent = self,
            }
            btn.callback = function()
                if btn.checked then return end
                if row.checked_button and row.checked_button ~= btn then
                    row.checked_button:toggleCheck()
                end
                btn:toggleCheck()
                row.checked_button = btn
                refresh_preview()
            end
            if e.checked then row.checked_button = btn end
            buttons[#buttons + 1] = btn
            table.insert(row, btn)
            if i < #entries then
                table.insert(row, HorizontalSpan:new{ width = radio_gap })
            end
        end
        table.insert(self.layout, buttons) -- one focus row for key/D-pad devices
        return row
    end

    self.align_table = radio_group{
        { text = _("Left"),  provider = "left",  checked = self.align == "left" },
        { text = _("Right"), provider = "right", checked = self.align == "right" },
    }
    self.pos_table = radio_group{
        { text = _("Side"),   provider = "side",   checked = self.pos == "side" },
        { text = _("Bottom"), provider = "bottom", checked = self.pos == "bottom" },
        { text = _("Top"),    provider = "top",    checked = self.pos == "top" },
    }

    local function section(text)
        return FrameContainer:new{
            bordersize = 0, margin = 0, padding = 0,
            padding_left = Size.padding.large,
            padding_top = Size.padding.large,
            TextWidget:new{ text = text, bold = true,
                face = Font:getFace("cfont", 18) },
        }
    end
    -- left-align a radio table under the section labels (same left padding), so
    -- the buttons no longer sit centred with a gap on the left
    local function left_aligned(tbl)
        return FrameContainer:new{
            bordersize = 0, margin = 0, padding = 0,
            padding_left = Size.padding.large,
            tbl,
        }
    end

    local buttons = ButtonTable:new{
        width = self.width - 2 * Size.padding.default,
        buttons = { {
            { text = _("Close"), callback = function() self:onClose() end },
            { text = _("Apply"), callback = function()
                local p = self.pos_table.checked_button.provider
                local a = self.align_table.checked_button.provider
                self:onClose()
                if self.on_apply then self.on_apply(p, a) end
            end },
        } },
        zero_sep = true, show_parent = self,
    }
    self:mergeLayoutInVertical(buttons)

    -- the preview sits in a rounded card (Figma #a9a9a9 hairline border) above
    -- the radio groups it illustrates. The card stretches the full dialog width
    -- (matching the radio rows below); the two panes are centred inside it.
    local card_pad = Size.padding.large
    local card_w = self.width - 2 * card_pad
    local preview_card = FrameContainer:new{
        radius = Size.radius.window, bordersize = Size.border.thick,
        color = Blitbuffer.COLOR_LIGHT_GRAY, margin = 0,
        padding = card_pad, background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{ w = card_w - 2 * card_pad,
                h = self.preview:getSize().h },
            self.preview,
        },
    }

    -- No title bar: the dialog opens straight into the preview and options.
    local vgroup = VerticalGroup:new{ align = "left",
        VerticalSpan:new{ width = Size.padding.large } }
    table.insert(vgroup, CenterContainer:new{
        dimen = Geom:new{ w = self.width, h = preview_card:getSize().h },
        preview_card })
    -- Preferred Alignment on top, Portrait Position below.
    table.insert(vgroup, section(_("Preferred Alignment")))
    table.insert(vgroup, left_aligned(self.align_table))
    table.insert(vgroup, section(_("Portrait Position")))
    table.insert(vgroup, left_aligned(self.pos_table))
    table.insert(vgroup, VerticalSpan:new{ width = Size.padding.large })
    table.insert(vgroup, CenterContainer:new{
        dimen = Geom:new{ w = self.width, h = buttons:getSize().h }, buttons })

    self.widget_frame = FrameContainer:new{
        radius = Size.radius.window, padding = 0, margin = 0,
        background = Blitbuffer.COLOR_WHITE, vgroup,
    }
    self.movable = MovableContainer:new{ self.widget_frame }
    self[1] = WidgetContainer:new{
        align = "center",
        dimen = Geom:new{ x = 0, y = 0,
            w = self.screen_width, h = self.screen_height },
        self.movable,
    }
    UIManager:setDirty(self, function() return "ui", self.widget_frame.dimen end)
end

function GlimpseLayoutDialog:onShow()
    UIManager:setDirty(self, function() return "ui", self.widget_frame.dimen end)
    return true
end
function GlimpseLayoutDialog:onCloseWidget()
    UIManager:setDirty(nil, function() return "ui", self.widget_frame.dimen end)
end
function GlimpseLayoutDialog:onTapClose(arg, ges_ev)
    if ges_ev.pos:notIntersectWith(self.widget_frame.dimen) then self:onClose() end
    return true
end
function GlimpseLayoutDialog:onClose()
    UIManager:close(self)
    return true
end

-- Layout chooser (Settings → Layout, and the ⋯ Quick Action): pick the portrait
-- position and the preferred (landscape/side) alignment. Applying re-lays-out the
-- open drawer in place; from the plugin menu it just saves for next time.
function Glimpse:_showLayoutDialog()
    UIManager:show(GlimpseLayoutDialog:new{
        pos = _portraitPos(),
        align = _prefAlign(),
        on_apply = function(pos, align)
            -- effective placement BEFORE the change (reads the old settings)
            local old_place = _resolvePlacement()
            -- store nil for the "side" default so it reads as unset; keep the
            -- legacy LAYOUT_RIGHT_KEY in sync so a downgrade still honors the side
            G_reader_settings:saveSetting(PORTRAIT_POS_KEY,
                pos ~= "side" and pos or nil)
            G_reader_settings:saveSetting(PREF_ALIGN_KEY, align)
            G_reader_settings:saveSetting(LAYOUT_RIGHT_KEY,
                align == "right" or nil)
            if not self._viewer then return end
            -- Only redraw if the drawer's VISIBLE placement actually changes (e.g.
            -- changing the portrait position while in landscape is a no-op now).
            if _resolvePlacement() == old_place then return end
            -- Close + reopen rather than an in-place relayout: closing the drawer
            -- first repaints the reader over the OLD footprint, clearing it, then
            -- it reopens on the new placement. An in-place refresh leaves the strip
            -- the old drawer vacated (e.g. a left panel → right panel) uncleared.
            -- Zoom/pan/image are remembered, so it reopens on the same image (same
            -- as the rotation reopen).
            self._viewer:onClose()
            self:showViewer()
        end,
    })
end

-- One radio row of the "Panel Size" setting. Picking a size while the viewer is
-- open applies it there and then, the same way the ⋯ row does — otherwise the
-- menu would report a size the drawer on screen is not using.
function Glimpse:_panelSizeItem(compact, text)
    return {
        text = text,
        radio = true,
        checked_func = function()
            return G_reader_settings:isTrue(MINI_MODE_KEY) == compact
        end,
        callback = function()
            if G_reader_settings:isTrue(MINI_MODE_KEY) == compact then return end
            local v = self._viewer
            if v and v._toggleMiniMode then
                v:_toggleMiniMode()       -- saves the setting AND re-lays out
            else
                G_reader_settings:saveSetting(MINI_MODE_KEY, compact)
            end
        end,
    }
end

function Glimpse:_menuItems()
    local function scope_item(value, text, help)
        return {
            text = text,
            -- a locked book (MOBI) explains itself in the help text too
            help_text_func = function()
                if self:isScopeLocked() then
                    return self:scopeLockReason() .. "\n\n" .. help
                end
                return help
            end,
            radio = true,
            checked_func = function() return self:getScope() == value end,
            -- greyed out where the format cannot carry the scope, so the radio
            -- can never show a mode the book will not actually use
            enabled_func = function() return not self:isScopeLocked() end,
            callback = function()
                G_reader_settings:saveSetting(SCOPE_KEY, value)
            end,
        }
    end
    return {
        {
            -- master on/off: leaves the bound gesture in place but makes it
            -- (and Open Glimpse) inert, so the user can silence Glimpse
            -- without hunting through the gesture manager to unbind it
            text = _("Enable Glimpse"),
            help_text = _("Master switch. When off, the bound gesture and the Open Glimpse entry do nothing – a quick way to silence Glimpse without unbinding its gesture."),
            checked_func = function()
                return G_reader_settings:nilOrTrue(ENABLED_KEY)
            end,
            callback = function()
                G_reader_settings:flipNilOrTrue(ENABLED_KEY)
            end,
        },
        {
            -- which gesture opens Glimpse here — informational only (KOReader
            -- has no API to deep-link the gesture manager), so it's shown as a
            -- dimmed label; the how-to lives in its help text.
            text_func = function() return self:_gestureLabel() end,
            enabled_func = function() return false end,
            help_text = _("Assign or change it under Taps and gestures → Gesture manager → (pick a gesture) → Reader → 'Open Glimpse'."),
        },
        {
            text = _("Open Glimpse"),
            help_text = _("Browse the maps, family trees and other reference images found in this book, without losing your reading position. Tip: bind the gesture action 'Open Glimpse' for one-touch access."),
            -- greyed out with no book open (e.g. from the file manager), or
            -- when the master switch (Enable Glimpse) is off
            enabled_func = function()
                return self.ui and self.ui.document ~= nil
                    and G_reader_settings:nilOrTrue(ENABLED_KEY)
            end,
            callback = function(touchmenu_instance)
                if touchmenu_instance then
                    touchmenu_instance:closeMenu()
                end
                -- let the menu-close animation finish, or the page repaint
                -- lands on top of the viewer
                UIManager:scheduleIn(0.3, function()
                    self:showViewer()
                    -- first menu-open without a gesture bound: nudge once,
                    -- on top of the now-open drawer (gated on the viewer
                    -- actually opening, so unsupported/empty books don't tip)
                    if self._viewer and not self:_hasGesture()
                            and not G_reader_settings:isTrue(GESTURE_TIP_KEY) then
                        G_reader_settings:saveSetting(GESTURE_TIP_KEY, true)
                        UIManager:show(InfoMessage:new{
                            text = _("Tip: open Glimpse instantly with a gesture.\n\nSet one under Settings → Taps and gestures → Gesture manager → pick a gesture → Reader → 'Open Glimpse'.\n\n(This tip is shown only once.)"),
                        })
                    end
                end)
            end,
        },
        {
            -- the full option name, not an abbreviation, so the current
            -- mode is unambiguous at a glance
            text_func = function()
                return self:getScope() == "whole_book"
                    and _("Mode: Show all images")
                    or _("Mode: Show images up to current chapter")
            end,
            sub_item_table = {
                scope_item("read_so_far", _("Show images up to current chapter"),
                    _("Images that appear beyond your current position stay hidden, so you can't spoil yourself. Granularity is per chapter: images in the chapter you are currently reading are shown.")),
                scope_item("whole_book", _("Show all images"),
                    _("Show reference images from anywhere in the book, including parts you haven't reached yet.")),
            },
        },
        {
            -- sits directly under Mode: it also shapes what the Gallery holds.
            -- Renamed from "Include bookmarked pages"; also a Quick Action.
            text = _("Include Bookmarks in Gallery"),
            help_text = _("Also show the pages you've bookmarked (the dogear bookmark) in the Gallery, rendered as page thumbnails and marked with a bookmark badge, in reading order alongside the images – a quick way to keep a reference page a swipe away. Off by default. Also available from the viewer's ⋯ menu (see Quick Actions)."),
            checked_func = function()
                return G_reader_settings:isTrue(BOOKMARKS_KEY)
            end,
            callback = function()
                G_reader_settings:saveSetting(BOOKMARKS_KEY,
                    not G_reader_settings:isTrue(BOOKMARKS_KEY))
            end,
            separator = true,
        },
        {
            text = _("External Images"),
            help_text = _("Show images that are not part of the book, such as a map you redrew or upscaled. Pick one from anywhere on the device: Glimpse keeps its own copy beside the book's notes and leaves your file where it is. The book itself is never modified. Like your bookmarks, these images are always shown, whatever the spoiler mode says."),
            -- built on open, not at registration: the list has to reflect
            -- images added since, and the removal rows have to be current
            sub_item_table_func = function()
                return self:_externalMenuItems()
            end,
            separator = true,
        },
        {
            text = _("Quick Actions"),
            help_text = _("Choose which actions appear in the viewer's ⋯ menu. Reset Rotation is automatic (shown while an image is rotated)."),
            sub_item_table = (function()
                local t = {}
                for _, d in ipairs(QUICK_ACTIONS) do
                    local key = d.key
                    t[#t + 1] = {
                        text = _quick_label(key),
                        checked_func = function() return _quick_enabled(key) end,
                        keep_menu_open = true,
                        callback = function()
                            local cfg = G_reader_settings:readSetting(QUICK_ACTIONS_KEY)
                            if type(cfg) ~= "table" then cfg = {} end
                            cfg[key] = not _quick_enabled(key)
                            G_reader_settings:saveSetting(QUICK_ACTIONS_KEY, cfg)
                        end,
                    }
                end
                return t
            end)(),
            separator = true,
        },
        {
            text = _("Settings"),
            sub_item_table = {
                {
                    text = _("Gestures"),
                    -- One new string on the submenu row, rather than a sentence
                    -- appended to each of the three below: editing those msgids
                    -- would fuzzy them in every language and drop the existing
                    -- translations (see the l10n notes).
                    help_text = _("These apply to the large panel. The compact panel always keeps swipe, pinch and double-tap on, because it hides the navigation buttons and the reset button."),
                    sub_item_table = {
                        {
                            text = _("Double-tap for maximum zoom"),
                            help_text = _("Double-tap the image to jump to the maximum zoom (centered on the tap), and again to return to the fitted view. On by default."),
                            checked_func = function()
                                return G_reader_settings:nilOrTrue(GESTURE_DOUBLETAP_KEY)
                            end,
                            callback = function()
                                G_reader_settings:flipNilOrTrue(GESTURE_DOUBLETAP_KEY)
                            end,
                        },
                        {
                            text = _("Swipe left/right to navigate"),
                            help_text = _("Swipe left or right across the image to move to the next or previous image. On by default. (The Gallery's swipe-to-page is unaffected.)"),
                            checked_func = function()
                                return G_reader_settings:nilOrTrue(GESTURE_SWIPE_KEY)
                            end,
                            callback = function()
                                G_reader_settings:flipNilOrTrue(GESTURE_SWIPE_KEY)
                            end,
                        },
                        {
                            text = _("Pinch to zoom in/out"),
                            help_text = _("Pinch or spread two fingers on the image to zoom out or in. On by default."),
                            checked_func = function()
                                return G_reader_settings:nilOrTrue(GESTURE_PINCH_KEY)
                            end,
                            callback = function()
                                G_reader_settings:flipNilOrTrue(GESTURE_PINCH_KEY)
                            end,
                        },
                    },
                    separator = true,
                },
                {
                    text_func = function()
                        local pos = _portraitPos()
                        local pos_label = pos == "bottom" and _("Bottom")
                            or pos == "top" and _("Top") or _("Side")
                        local align_label = _prefAlign() == "right"
                            and _("Right") or _("Left")
                        -- e.g. "Layout: Side · Left"
                        return T(_("Layout: %1 · %2"), pos_label, align_label)
                    end,
                    help_text = _("Where Glimpse opens: a side panel (left or right) or, in portrait, a band across the top or bottom. In landscape it always uses the preferred side."),
                    keep_menu_open = true,
                    callback = function() self:_showLayoutDialog() end,
                },
                {
                    -- Sits under Layout: both decide the shape of the drawer.
                    -- Also a Quick Action ("Switch to Compact"/"Switch to
                    -- Large"), so the two must always agree — they read and
                    -- write the same setting.
                    text_func = function()
                        return G_reader_settings:isTrue(MINI_MODE_KEY)
                            and _("Panel Size: Compact")
                            or _("Panel Size: Large")
                    end,
                    help_text = _("Large fills one edge of the screen. Compact is a small card that floats over the page, which you drag by the grip in its top-right corner. The compact card hides the captions, the bookmark label, the navigation buttons and the reset button, and the Gallery always opens at the large size."),
                    sub_item_table = {
                        self:_panelSizeItem(false, _("Large")),
                        self:_panelSizeItem(true, _("Compact")),
                    },
                },
                {
                    text_func = function()
                        return T(_("Maximum zoom: %1%"),
                            math.floor(_maxZoomMult() * 100 + 0.5))
                    end,
                    help_text = _("How far you can zoom in, as a percentage of the image's own resolution. Double-tap jumps to this level and pinch stops here. Higher reveals more on detailed maps, but past 100% it is upscaling, so very high can look soft."),
                    sub_item_table = (function()
                        local t = {}
                        for _idx, mult in ipairs(MAX_ZOOM_CHOICES) do
                            local pct = math.floor(mult * 100 + 0.5)
                            t[_idx] = {
                                text = (mult == DEFAULT_MAX_ZOOM)
                                    and T(_("%1% (recommended)"), pct)
                                    or T(_("%1%"), pct),
                                radio = true,
                                checked_func = function()
                                    return _maxZoomMult() == mult
                                end,
                                callback = function()
                                    G_reader_settings:saveSetting(MAX_ZOOM_KEY, mult)
                                end,
                            }
                        end
                        t[#t + 1] = {
                            text_func = function()
                                local cur = _maxZoomMult()
                                if not _isPresetZoom(cur) then
                                    return T(_("Custom: %1%"),
                                        math.floor(cur * 100 + 0.5))
                                end
                                return _("Custom…")
                            end,
                            radio = true,
                            checked_func = function()
                                return not _isPresetZoom(_maxZoomMult())
                            end,
                            keep_menu_open = true,
                            separator = true,
                            callback = function(touchmenu_instance)
                                local SpinWidget = require("ui/widget/spinwidget")
                                UIManager:show(SpinWidget:new{
                                    -- Reuse the menu row's own string rather than
                                    -- adding a bare "Maximum zoom" msgid: gettext
                                    -- fuzzy-matches the two, and every language
                                    -- then inherits a translation carrying a %1
                                    -- the plain title has no argument for.
                                    title_text = T(_("Maximum zoom: %1%"),
                                        math.floor(_maxZoomMult() * 100 + 0.5)),
                                    info_text = _("Set the zoom ceiling as a percentage of the image's own resolution. Past 100% Glimpse enlarges the pixels, so a very high value can look soft."),
                                    value = math.floor(_maxZoomMult() * 100 + 0.5),
                                    value_min = math.floor(MIN_MAX_ZOOM * 100 + 0.5),
                                    value_max = math.floor(MAX_MAX_ZOOM * 100 + 0.5),
                                    value_step = 25,
                                    value_hold_step = 100,
                                    unit = "%",
                                    ok_text = _("Set"),
                                    callback = function(spin)
                                        G_reader_settings:saveSetting(
                                            MAX_ZOOM_KEY, spin.value / 100)
                                        if touchmenu_instance then
                                            touchmenu_instance:updateItems()
                                        end
                                    end,
                                })
                            end,
                        }
                        return t
                    end)(),
                },
                {
                    text = _("Navigation Loops Around"),
                    help_text = _("Let the ‹ › buttons and swipes wrap around at the ends: Next on the last image goes to the first, and Previous on the first goes to the last. The Gallery pages wrap the same way."),
                    checked_func = function()
                        return G_reader_settings:isTrue(NAV_LOOP_KEY)
                    end,
                    callback = function()
                        G_reader_settings:saveSetting(NAV_LOOP_KEY,
                            not G_reader_settings:isTrue(NAV_LOOP_KEY))
                    end,
                    separator = true,
                },
                {
                    text = _("Show Nav Buttons"),
                    help_text = _("Show ‹ and › buttons in the viewer for switching between images, as an alternative to swiping. A button is grayed out when there is no image on its side."),
                    checked_func = function()
                        return G_reader_settings:isTrue(NAV_BUTTONS_KEY)
                    end,
                    callback = function()
                        G_reader_settings:saveSetting(NAV_BUTTONS_KEY,
                            not G_reader_settings:isTrue(NAV_BUTTONS_KEY))
                    end,
                },
                {
                    text = _("Show Zoom Controls"),
                    help_text = _("Show a vertical −/fit/+ control in the viewer for zooming in and out, as an alternative to double-tap and pinch. The middle button returns to the fitted view."),
                    checked_func = function()
                        return G_reader_settings:isTrue(ZOOMCTL_KEY)
                    end,
                    callback = function()
                        G_reader_settings:saveSetting(ZOOMCTL_KEY,
                            not G_reader_settings:isTrue(ZOOMCTL_KEY))
                    end,
                },
                {
                    text = _("Show Mini Map"),
                    help_text = _("While zoomed in, show a small overview of the image with a rectangle marking the visible area. Tap the map to jump there. It docks to the zoom controls when those are on, and is hidden at the fitted view."),
                    checked_func = function()
                        return G_reader_settings:isTrue(MINIMAP_KEY)
                    end,
                    callback = function()
                        G_reader_settings:saveSetting(MINIMAP_KEY,
                            not G_reader_settings:isTrue(MINIMAP_KEY))
                    end,
                },
                {
                    text = _("Invert Images in Night Mode"),
                    help_text = _("While KOReader's night mode is on, show images inverted (light lines on a dark background). Also toggleable from the viewer's ⋯ menu."),
                    checked_func = function()
                        return G_reader_settings:isTrue(INVERT_KEY)
                    end,
                    callback = function()
                        G_reader_settings:saveSetting(INVERT_KEY,
                            not G_reader_settings:isTrue(INVERT_KEY))
                    end,
                },
                {
                    text = _("Show image captions"),
                    help_text = _("Show the image's caption from the book, overlaid in the viewer's top-left corner."),
                    checked_func = function()
                        return G_reader_settings:nilOrTrue(CAPTIONS_KEY)
                    end,
                    callback = function()
                        G_reader_settings:flipNilOrTrue(CAPTIONS_KEY)
                    end,
                },
                {
                    text = _("Show bookmark label in corner"),
                    help_text = _("On a bookmarked page, show a label with the page number and chapter in the viewer's top-left corner. Turn off to hide it."),
                    checked_func = function()
                        return G_reader_settings:nilOrTrue(BOOKMARK_LABEL_KEY)
                    end,
                    callback = function()
                        G_reader_settings:flipNilOrTrue(BOOKMARK_LABEL_KEY)
                    end,
                },
                {
                    text = _("Numbered indicator instead of dots"),
                    help_text = _("Show the position as a compact \"3 / 42\" counter instead of a row of dots. Useful when a book has so many images that the dots pill grows very wide. Off by default. (With many images Glimpse switches to the counter on its own; this makes it always so.)"),
                    checked_func = function()
                        return G_reader_settings:isTrue(NUMERIC_PILL_KEY)
                    end,
                    callback = function()
                        G_reader_settings:saveSetting(NUMERIC_PILL_KEY,
                            not G_reader_settings:isTrue(NUMERIC_PILL_KEY))
                    end,
                },
            },
        },
        {
            text = _("Advanced"),
            sub_item_table = {
                {
                    text = _("Respect KOReader top menu activation"),
                    help_text = _("On (default): while the viewer is open, a tap along the top edge opens KOReader's top menu over the drawer, but only when KOReader itself opens its menu on a tap (Settings → Taps and gestures → menu activation includes Tap). Off: Glimpse keeps the top edge for itself, so a top tap never opens the menu."),
                    checked_func = function()
                        return G_reader_settings:nilOrTrue(TOP_MENU_KEY)
                    end,
                    callback = function()
                        G_reader_settings:flipNilOrTrue(TOP_MENU_KEY)
                    end,
                    separator = true,
                },
                {
                    -- inverted sense: checked = filtering OFF (default unchecked,
                    -- i.e. filtering ON). Flips the same balanced/all setting.
                    text = _("Disable irrelevant image filtering"),
                    help_text = _("By default Glimpse sets aside covers, publisher logos, ornaments and other non-reference imagery, keeping maps, family trees, diagrams and illustrations. Enable this to switch that off and see every image in the book. (Individual wrongly-kept images can instead be ignored from the viewer's ⋯ menu; wrongly set-aside ones added back from the Gallery's Ignored tab.)"),
                    checked_func = function()
                        return self:getFilterLevel() == "all"
                    end,
                    callback = function()
                        local disabled_now = self:getFilterLevel() == "all"
                        G_reader_settings:saveSetting(FILTER_KEY,
                            disabled_now and "balanced" or "all")
                    end,
                },
                {
                    text = _("Suppress \"format not supported\" notice"),
                    help_text = _("Silence the message shown when Glimpse is opened on a book format it doesn't support (PDF, comics, manga…). Handy if a reading gesture sometimes triggers Glimpse on non-EPUB files. Off by default."),
                    checked_func = function()
                        return G_reader_settings:isTrue(SUPPRESS_UNSUPPORTED_KEY)
                    end,
                    callback = function()
                        G_reader_settings:saveSetting(SUPPRESS_UNSUPPORTED_KEY,
                            not G_reader_settings:isTrue(SUPPRESS_UNSUPPORTED_KEY))
                    end,
                },
                {
                    text = _("Disable shadows"),
                    help_text = _("Remove the drawer's drop shadow. The shadow is a dithered gradient – the main cause of e-ink ghosting behind the drawer – so turn it off if a ghost lingers after closing Glimpse. No visible effect on LCD screens."),
                    checked_func = function()
                        return G_reader_settings:isTrue(SHADOW_KEY)
                    end,
                    callback = function()
                        G_reader_settings:saveSetting(SHADOW_KEY,
                            not G_reader_settings:isTrue(SHADOW_KEY))
                    end,
                },
                {
                    text = _("Fast image switching"),
                    help_text = _("Switch between images with a quick, flashless refresh instead of a full clear. On by default: faster and no flash. Turn it off if the previous image ghosts through the next one – most noticeable on detailed maps and on slower e-ink panels. No visible effect on LCD screens."),
                    checked_func = function()
                        return G_reader_settings:nilOrTrue(FAST_SWITCH_KEY)
                    end,
                    callback = function()
                        G_reader_settings:flipNilOrTrue(FAST_SWITCH_KEY)
                    end,
                    separator = true,
                },
                {
                    text = _("Rescan this book"),
                    help_text = _("Glimpse caches its scan of the book. Use this if the book file was replaced or images seem out of date."),
                    keep_menu_open = true,
                    callback = function()
                        local okay = self:_supportedReason()
                        if not okay then return end
                        self._scan = nil
                        local info = InfoMessage:new{ text = _("Scanning book for images…") }
                        UIManager:show(info)
                        UIManager:forceRePaint()
                        local scan = self:_getScan(true)
                        UIManager:close(info)
                        if scan then
                            UIManager:show(Notification:new{
                                text = T(_("Found %1 image(s)."), #scan.images),
                            })
                        else
                            UIManager:show(Notification:new{ text = _("Scan failed.") })
                        end
                    end,
                },
            },
        },
        {
            text = _("Updates"),
            sub_item_table = {
                {
                    text_func = function()
                        return T(_("Check for updates (v%1)"), _installed_version())
                    end,
                    callback = function() self:_checkForUpdate() end,
                },
                {
                    text = _("Include pre-release versions"),
                    help_text = _("Also offer releases marked as pre-release on GitHub – test builds published before a proper release. Normal update checks never see those."),
                    checked_func = function()
                        return G_reader_settings:isTrue(PRERELEASE_KEY)
                    end,
                    callback = function()
                        G_reader_settings:saveSetting(PRERELEASE_KEY,
                            not G_reader_settings:isTrue(PRERELEASE_KEY))
                    end,
                },
            },
        },
    }
end

return Glimpse
