-- Full-screen, resolution-independent launch console.
--
-- Exactly two regions: a fixed status bar carrying brand, state and credit,
-- and the event log filling everything below it. The installed-file hashes
-- are ordinary log entries written at boot, not a separate pinned widget,
-- so there is nothing between the bar and the log. Old events evict and
-- long lines wrap. All widths follow getWidth(), so the same layout works
-- at 1280x720 and above.
local log = require("launcher.log")
-- WRAP_INDENT aligns continuation rows past the "HH:MM:SS.mmm  " stamp
-- written by launcher.log, so a wrapped event reads as one block.
-- Module state the whole renderer measures through, so the font and its
-- size carry a contract instead of being inferred from nil.
---@class launcher.console
---@field font love.Font?
---@field font_size number
local M = { visible = true, font = nil, font_size = 0, grid = nil,
            WRAP_INDENT = 14 }

-- Injected by launcher.app so the bar owns clock placement, not the status text.
M.clock = nil

-- LÖVE bundles no monospace face, and none of Balatro's shipped fonts are
-- fixed-pitch (measured on hardware: m6x11plus i=3 W=9, Noto i=40 W=120).
-- A subset of JetBrains Mono NL (printable ASCII only, 8.8 KB) therefore
-- ships in savedata and is loaded from there; hardware confirms genuine
-- fixed pitch (i == W == 0 == space == 80 at size 16). The title's own
-- pixel font is the fallback, then LÖVE's default face, and a forced fixed
-- advance keeps columns aligned even on those proportional fallbacks.
--
-- Lines are baked into cached Text objects, so a line costs ONE draw call
-- per frame and zero allocation after its first appearance; per-frame
-- allocation is what drove GC steps into the native-call borrow window.
local MONO_PATHS = { "launcher/assets/mono.ttf", "resources/fonts/m6x11plus.ttf" }
-- The cached console face and its metrics. Every width in this module is
-- derived from `cellw`, which is measured from `font`, so both carry a
-- contract rather than being inferred from a nil initialiser.
---@class launcher.console.mono
---@field font love.Font?
---@field size number?
---@field cellw number
---@field cache table<string, love.Text>
---@field cached integer
---@field max integer
---@field face string
---@field budget integer
local mono = { font=nil, size=nil, cellw=0, cache={}, cached=0, max=768,
               face="none", budget=0 }

local C = {
    bg={0.025,0.018,0.044,0.97}, bar={0.11,0.045,0.19,1},
    -- Footer: the same hue family as the status bar but muted, so it reads
    -- as a frame rather than competing with the header for attention.
    foot={0.07,0.032,0.125,1}, foot_rule={0.33,0.16,0.42,1},
    accent={0.93,0.20,0.68,1}, green={0.45,1.00,0.68,1},
    cyan={0.46,0.88,1.00,1}, pale={0.89,0.85,0.95,1},
    dim={0.62,0.57,0.70,1}, error={1.00,0.44,0.48,1},
    warn={1.00,0.75,0.28,1}, operator={1.00,0.28,0.04,1},
}
---@param g love.graphics
---@param c number[] rgba, as the C palette stores it
---@return nil
local function color(g, c) g.setColor(c[1],c[2],c[3],c[4]) end

-- Text scales with the display: roughly 47 rows of console at any height,
-- so 720p gives 15px and a 2160p output gives 45px. The upper bound only
-- guards against an absurd reported height, not real hardware - a 21px cap
-- left 4K output unreadably small. The face is a scalable TTF and each size
-- is cached once, so large sizes cost nothing per frame.
---@param height number display height in pixels
---@return love.Font? face nil when no face could be created at all
local function font(height)
    local size = math.max(14, math.min(48, math.floor(height / 47)))
    if M.font and M.font_size == size then return M.font end
    local face, source = nil, nil
    for _, path in ipairs(MONO_PATHS) do
        if love.filesystem.getInfo(path) then
            face = log.try("newFont:" .. path, love.graphics.newFont, path, size)
            if face then source = path; break end
        end
    end
    if not face then
        face = log.try("newFont", love.graphics.newFont, size)
        source = "love-default"
    end
    if not face then return nil end
    -- face and source are set together by every branch above.
    ---@cast face love.Font
    ---@cast source string
    -- Cell width is the widest printable glyph. On the bundled face every
    -- glyph is identical, so this IS the font's advance; on a proportional
    -- fallback it degrades to a correct, if airy, fixed grid.
    local cellw = 0
    for c = 32, 126 do
        local glyph = face:getWidth(string.char(c))
        if glyph > cellw then cellw = glyph end
    end
    M.font, M.font_size = face, size
    mono.font, mono.size, mono.cellw, mono.face = face, size, cellw, source
    mono.cache, mono.cached = {}, 0
    M.grid = nil
    return face
end

-- The console grid is one CELL per CHARACTER, but a Lua string is bytes, and
-- half of a multibyte sequence is not text: LOVE refuses to draw it. So
-- characters are counted and sliced on sequence boundaries. Log traffic is
-- ASCII, where character count and byte count agree; the brand and the
-- credit footer carry the only multibyte text the console draws.
--
-- Byte length of the sequence starting at i, or 1 for a byte that cannot
-- start one (a stray continuation byte, or a truncated sequence). Returning
-- 1 there keeps every caller advancing, so no input can hang the walk.
---@param line string
---@param i integer byte index the sequence starts at
---@return integer bytes
local function seq_len(line, i)
    local b = line:byte(i)
    if not b or b < 0x80 then return 1 end
    local n = (b >= 0xf0 and 4) or (b >= 0xe0 and 3) or (b >= 0xc0 and 2) or 1
    if n == 1 then return 1 end
    for k = i + 1, i + n - 1 do
        local c = line:byte(k)
        if not c or c < 0x80 or c >= 0xc0 then return 1 end
    end
    return n
end

-- Characters, not bytes: this is the cell count a string occupies.
---@param line string
---@return integer cells
local function display_len(line)
    local n, i = 0, 1
    while i <= #line do
        i = i + seq_len(line, i)
        n = n + 1
    end
    return n
end

-- A cut index no greater than `upto` that does not land inside a sequence.
-- Worst case a wrapped row comes out one or two cells narrower than the
-- column limit, which can only under-fill a row, never overflow it.
---@param line string
---@param upto integer byte index the cut may not exceed
---@return integer cut byte index of the last byte to keep
local function safe_cut(line, upto)
    if upto >= #line then return #line end
    local i = upto + 1
    while i > 1 do
        local b = line:byte(i)
        if not b or b < 0x80 or b >= 0xc0 then break end
        i = i - 1
    end
    return i - 1
end

-- Fixed-advance text, cached per unique string. Proportional fallback keeps
-- working if the mono face is unavailable.
---@param line string
---@return love.Text? obj nil when out of budget or the face is missing
local function baked(line)
    local hit = mono.cache[line]
    if hit then return hit end
    -- Every log line is timestamp-unique, so cache misses are the norm.
    -- Cap NEW text-object construction per frame: a cache reset used to
    -- rebuild every visible row in one draw (hundreds of Text:add calls),
    -- which stalled frames for hundreds of ms under rapid logging and made
    -- lines appear in delayed bursts. Unbudgeted rows fall back to g.print
    -- for that frame and bake on a later one.
    if mono.budget <= 0 then return nil end
    mono.budget = mono.budget - 1
    if mono.cached >= mono.max then mono.cache, mono.cached = {}, 0 end
    local obj = log.try("newText", love.graphics.newText, mono.font)
    if not obj then return nil end
    ---@cast obj love.Text
    local cell = mono.cellw
    local i, col = 1, 0
    while i <= #line do
        local n = seq_len(line, i)
        local ch = line:sub(i, i + n - 1)
        -- A byte that cannot start a sequence has no glyph and would make
        -- Text:add reject the whole line, so it is drawn as a placeholder
        -- and still occupies its cell.
        if n == 1 and line:byte(i) >= 0x80 then ch = "?" end
        local font = mono.font
        if not font then return nil end
        local pad = (cell - font:getWidth(ch)) * 0.5
        local ok = log.try("Text:add", obj.add, obj, ch,
                           math.floor(col * cell + pad), 0)
        if not ok then return nil end
        i, col = i + n, col + 1
    end
    mono.cache[line], mono.cached = obj, mono.cached + 1
    return obj
end

---@param line string
---@return number pixels
local function mono_width(line)
    if mono.cellw > 0 then return display_len(line) * mono.cellw end
    return M.font and M.font:getWidth(line) or display_len(line) * 9
end

-- How many characters fit in a pixel width. Monospace makes this exact, so
-- wrapping needs no measuring loop and no per-frame string building.
---@param width number pixels
---@return integer columns
local function columns_for(width)
    if mono.cellw > 0 then return math.max(8, math.floor(width / mono.cellw)) end
    local glyph = M.font and M.font:getWidth("0") or 9
    return math.max(8, math.floor(width / math.max(1, glyph)))
end

-- Continuation rows line up under the MESSAGE, past both the timestamp and
-- the tag, so a wrapped [RPC] payload reads as one event and the tag column
-- stays clean. Falls back to the stamp width, then a constant, when a line
-- has no tag or no stamp at all.
---@param line string
---@param limit integer columns available for the whole row
---@return integer indent in cells
local function indent_for(line, limit)
    local tagged = line:match("^%d%d:%d%d:%d%d%.%d%d%d%s+[IWES]%s+%[%w+%]%s")
    local indent = tagged and #tagged
        or (line:match("^%d%d:%d%d:%d%d%.%d%d%d%s+") and #line:match("^%d%d:%d%d:%d%d%.%d%d%d%s+"))
        or M.WRAP_INDENT
    -- Never let the indent swallow the usable width.
    return math.min(indent, math.max(8, math.floor(limit / 2)))
end
M.indent_for = indent_for

-- Fold one event into viewport-width rows. Continuation rows are indented
-- under the message so a wrapped RPC payload stays visually one event.
-- Results are cached per (line,width): the log is append-only, so a line's
-- folding never changes once computed.
local wrap = { width = 0, cache = {}, cached = 0, max = 512 }

---@param line string
---@param limit integer columns per row
---@param indent integer cells of continuation indent
---@return string[]? rows nil when the line already fits
local function fold(line, limit, indent)
    if display_len(line) <= limit then return nil end
    if wrap.width ~= limit then wrap.width, wrap.cache, wrap.cached = limit, {}, 0 end
    local hit = wrap.cache[line]
    if hit then return hit end
    if wrap.cached >= wrap.max then wrap.cache, wrap.cached = {}, 0 end
    local pad = (" "):rep(indent)
    local rows, pos, room = {}, 1, limit - indent
    local first = safe_cut(line, limit)
    rows[1] = line:sub(1, first)
    pos = first + 1
    while pos <= #line do
        -- Prefer a word boundary, but never loop: fall back to a hard cut.
        local chunk = line:sub(pos, safe_cut(line, pos + room - 1))
        if pos + room - 1 < #line then
            local brk = chunk:find("%s[^%s]*$")
            if brk and brk > room * 0.55 then chunk = chunk:sub(1, brk - 1) end
        end
        rows[#rows + 1] = pad .. chunk
        pos = pos + #chunk
        while line:sub(pos, pos) == " " do pos = pos + 1 end
    end
    wrap.cache[line], wrap.cached = rows, wrap.cached + 1
    return rows
end

M.fold = fold
M.display_len = display_len

-- Layout metrics, for tests and RPC inspection: the renderer's own idea of
-- character cell width and how many columns a pixel width holds.
---@return table metrics {cell, mono, size, face, baked}
function M.metrics()
    return { cell = mono.cellw, mono = mono.cellw > 0, size = mono.size,
             face = mono.face, baked = mono.cached }
end
M.columns_for = columns_for

-- Single text-drawing entry point: monospace when available, otherwise the
-- plain proportional path. Never printf: wrapping is handled by layout.
---@param g love.graphics
---@param line string
---@param x number
---@param y number
---@return nil
local function put(g, line, x, y)
    if mono.cellw > 0 then
        local obj = baked(line)
        if obj then g.draw(obj, math.floor(x), math.floor(y)); return end
    end
    g.print(line, math.floor(x), math.floor(y))
end

---@param line string
---@return number[] rgba
local function event_color(line)
    -- Facility is the bracketed source; severity is the preceding single
    -- letter. No parsing of prose such as "ready" or "FAILED" to guess an
    -- outcome. The operator action tag alone owns its reserved color.
    if line:find("[OPERATOR]",1,true) then return C.operator end
    local level = line:match("^%d%d:%d%d:%d%d%.%d%d%d%s+([IWES])%s+%[%w+%]")
    if level == "E" then return C.error end
    if level == "W" then return C.warn end
    if level == "S" then return C.green end
    return C.dim
end

-- Frame gating. The console's content only changes when the clock's
-- second ticks, a log line arrives, the status changes or the resolution
-- moves - yet the stock loop repaints AND PRESENTS at the title's frame
-- rate. The custom love.run in the shadowed main.lua only enters the
-- graphics block when the console needs a frame, so an unchanged frame
-- neither draws nor presents: the front buffer simply keeps displaying
-- (the port's error handler has always relied on exactly that between
-- its 10 fps presents). Every presented frame is therefore a fully
-- drawn one - presenting an undrawn back buffer is what flickered.
-- The canvas approach was abandoned: this port's canvas stack produced
-- three separate hardware-only rendering defects (userdata detection,
-- silent target-reset, wrong color compositing).
local frame = { w=0, h=0, clock=nil, status=nil, gen=-1, force=true }

---@return nil
function M.invalidate() frame.force = true end

-- The custom run loop calls this before entering the graphics block.
-- status is the same string draw gets.
---@param status string? the same status string draw gets
---@return boolean
function M.needs_frame(status)
    if not M.visible then return true end
    local g = love.graphics
    local w, h = g.getWidth(), g.getHeight()
    local clock = M.clock and M.clock() or ""
    local gen = log.generation or 0
    return frame.force or frame.w ~= w or frame.h ~= h
        or frame.clock ~= clock or frame.status ~= status
        or frame.gen ~= gen
end

---@param g love.graphics
---@return nil
local function state_reset(g)
    pcall(g.setCanvas)
    pcall(g.setShader)
    pcall(g.origin)
    pcall(g.setBlendMode, "alpha")
    pcall(g.setScissor)
    pcall(g.setStencilTest)
    pcall(g.setColorMask)
end

-- The full repaint, into whatever canvas is active.
---@param g love.graphics
---@param w number viewport width in pixels
---@param h number viewport height in pixels
---@param status string? bar text
---@param clock string bar clock text, already formatted
---@return nil
local function paint(g, w, h, status, clock)
    mono.budget = 8 -- per-rebuild bake allowance (see baked)
    local f = font(h)
    if f then g.setFont(f) end
    local glyph_h = f and f:getHeight() or M.font_size
    local step = glyph_h + 4
    local margin = math.max(12,math.floor(w * 0.012))
    local width = w - 2 * margin
    local bar = step + 14

    color(g,C.bg);g.rectangle("fill",0,0,w,h)
    color(g,C.bar);g.rectangle("fill",0,0,w,bar)
    color(g,C.accent);g.rectangle("fill",0,bar-2,w,2)

    -- One bar, in reading order: brand, service addresses, clock at the
    -- right edge. Credits live in the footer instead.
    local brand = "LÖVE 2D // SWITCH RCE"
    local state = tostring(status or "")
    -- Halted runs embed whole halt chains (300+ chars); a bar that long
    -- overflows the screen and repaints garbage over the top log rows.
    -- The full text lives in the log; the bar only needs the headline.
    if #state > 96 then state = state:sub(1, 93) .. "..." end

    -- Centred in the bar above its 2px accent rule, by the same rule as the
    -- footer: derive the baseline from the glyph height, never a constant.
    local bar_text_y = math.floor((bar - 2 - glyph_h) / 2)
    local clock_w = mono_width(clock)
    color(g,C.dim);put(g,clock,margin+width-clock_w,bar_text_y)

    if mono_width(brand) + mono_width(state) + clock_w + 60 > width then
        brand = "LÖ2D//RCE"
    end
    color(g,C.accent);put(g,brand,margin,bar_text_y)
    color(g,C.green);put(g,state,margin+mono_width(brand)+mono_width("  "),
                         bar_text_y)

    -- Footer: attribution pinned to the bottom-right, outside the scrolling
    -- region so it can never be evicted by log traffic. It gets its own band
    -- and a hairline, mirroring the status bar at lower contrast; bare text
    -- floating on the background read as unfinished.
    local credit = log.CREDIT or ""
    local footer = 0
    if #credit > 0 and mono_width(credit) + 2*margin <= w then
        footer = step + 4
        local top = h - footer
        color(g,C.foot);g.rectangle("fill",0,top,w,footer)
        color(g,C.foot_rule);g.rectangle("fill",0,top,w,1)
        color(g,C.dim)
        -- Centred in the band BELOW the hairline, so the visible gap above
        -- and below the text matches instead of hugging the rule.
        put(g,credit,margin+width-mono_width(credit),
            top + 1 + math.floor((footer - 1 - glyph_h) / 2))
    end

    -- Everything between the bar and the footer is log. The log runs right up
    -- to the footer: reserving a bottom margin on top of the band left an
    -- obvious dead strip and cost a usable row.
    local y=bar+8
    local floor_y=h-(footer>0 and footer or margin)
    local capacity=math.max(0,math.floor((floor_y-y)/step))
    -- Exposed for layout tests: dead space at the bottom is a real defect,
    -- and asserting it needs the renderer's own numbers.
    M.layout={top=y,floor=floor_y,step=step,capacity=capacity,footer=footer,
              bar=bar,glyph=glyph_h,bar_text=bar_text_y}
    local limit=columns_for(width)
    -- Walk BACKWARDS from the newest event, accumulating wrapped rows until
    -- the viewport is full. Wrapping therefore evicts old events instead of
    -- pushing recent ones off the bottom edge.
    local rows={}
    for i=#log.lines,1,-1 do
        local line=log.lines[i]
        -- A display filter narrows the viewport, not the record: a line the
        -- filter hides stays in the ring and the save, it is simply not
        -- drawn. Default is no filter, so every line is shown.
        if log.displayed(line) then
        local folded=fold(line,limit,indent_for(line,limit))
        local tint=event_color(line)
        if folded then
            for j=#folded,1,-1 do
                rows[#rows+1]={text=folded[j],tint=tint}
                if #rows>=capacity then break end
            end
        else
            rows[#rows+1]={text=line,tint=tint}
        end
        end
        if #rows>=capacity then break end
    end
    M.layout.rows=#rows
    M.layout.last_bottom=y+math.min(#rows,capacity)*step
    for i=math.min(#rows,capacity),1,-1 do
        color(g,rows[i].tint)
        put(g,rows[i].text,margin,y)
        y=y+step
    end
end

---@param status string? bar text
---@return nil
function M.draw(status)
    local g = love.graphics
    local w, h = g.getWidth(), g.getHeight()
    local clock = M.clock and M.clock() or ""
    local gen = log.generation or 0
    local dirty = frame.force or frame.w ~= w or frame.h ~= h
        or frame.clock ~= clock or frame.status ~= status
        or frame.gen ~= gen
    state_reset(g)
    paint(g, w, h, status, clock)
    frame.clock, frame.status = clock, status
    -- re-read: the repaint itself may log, which bumps the generation
    frame.gen = log.generation or gen
    frame.w, frame.h = w, h
    frame.force = false
end

return M
