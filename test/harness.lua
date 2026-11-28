-- A fake `love` good enough to exercise the launcher off-target: in-memory
-- filesystem, no-op graphics, channel-based threads that do NOT actually
-- run. Shared by every test so they stay comparable.

local H = { files = {}, channels = {}, threads = {}, drawn = 0, presented = 0,
            printed = {}, rects = {} }

local function channel(name)
    H.channels[name] = H.channels[name] or {}
    -- Resolve the queue by NAME on every call: closing over the table meant a
    -- test replacing H.channels[name] was invisible to an already-handed-out
    -- channel object, which is not how love.thread channels behave.
    local function q() H.channels[name] = H.channels[name] or {}; return H.channels[name] end
    return {
        push = function(_, v) local t = q(); t[#t + 1] = v end,
        pop = function() return table.remove(q(), 1) end,
        ---@return any value the head of the queue, without taking it
        peek = function() return q()[1] end,
        demand = function() return table.remove(q(), 1) end,
        ---@return nil
        clear = function() H.channels[name] = {} end,
        getCount = function() return #q() end,
    }
end

function H.install()
    H.files, H.channels, H.threads = {}, {}, {}
    H.identity = ".lovegame"
    H.romfs = {}

    -- EVERY FILE STARTS FROM A DEFINED STATE.
    --
    -- On a console each state loads its own copy of a module, so whether this
    -- state draws the console is a fact about the state. Here one interpreter
    -- runs every test file in turn, so without this reset that fact is
    -- inherited from whichever file ran first - and a test then passes or
    -- fails depending on its position in the suite.
    --
    -- A file that stands in for main says so with log.claim_console().
    local ok, log = pcall(require, "launcher.log")
    if ok and log then
        log.owns_console = false
        log.lines = {}
        log.set_committer(nil)
    end

    H.drawn, H.printed, H.rects, H.color = 0, {}, {}, nil
    ---@param r number
    ---@param g number
    ---@param b number
    ---@param a number
    ---@return nil
    local function record_color(r,g,b,a) H.color={r,g,b,a} end
    H.canvas_blits, H.deny_canvas, H.active_canvas = 0, false, nil
    _G.love = {
        filesystem = {
            getInfo = function(n)
                local v = H.files[n]
                if v == nil then return nil end
                -- a stored table models a directory (or explicit metadata)
                if type(v) == "table" then return v end
                return { size = #v, type = "file" }
            end,
            read = function(n) return H.files[n] end,
            write = function(n, d) H.files[n] = d; return true end,
            append = function(n, d) H.files[n] = (H.files[n] or "") .. d; return true end,
            remove = function(n) H.files[n] = nil; return true end,
            createDirectory = function() return true end,
            -- Directory-aware, because the launcher now deliberately lists
            -- only its own directories (the real love.filesystem merges
            -- savedata with the romfs game source).
            getDirectoryItems = function(dir)
                local out, seen = {}, {}
                local prefix = (dir or "") == "" and "" or (dir .. "/")
                for path in pairs(H.files) do
                    local d, name = path:match("^(.*)/([^/]+)$")
                    if (d or "") == (dir or "") then
                        out[#out + 1] = name or path
                    elseif path:sub(1, #prefix) == prefix then
                        -- a nested key aggregates as a directory entry
                        local seg = path:sub(#prefix + 1):match("^([^/]+)")
                        if seg and not seen[seg] then
                            seen[seg] = true
                            out[#out + 1] = seg
                        end
                    end
                end
                table.sort(out)
                return out
            end,
            getSaveDirectory = function() return "save:/.lovegame" end,
            -- The real love.filesystem merges savedata with the romfs game
            -- source, and getRealDirectory is the only thing that tells
            -- them apart. H.romfs[path] marks an entry as the game's.
            getRealDirectory = function(p)
                if H.romfs and H.romfs[p] then return "romfs:/" end
                return "save:/.lovegame"
            end,
            -- Set by the title, not by us: the launcher uses it as
            -- independent evidence of which game it booted inside.
            getIdentity = function() return H.identity end,
        },
        graphics = {
            -- Mirrors the hardware signatures: newFont(size) and
            -- newFont(path,size). Per-glyph widths vary so forced-monospace
            -- cell math is exercised, with "W" widest as on the real face.
            newFont = function(a, b)
                local s = tonumber(b) or tonumber(a) or 14
                local path = (type(a) == "string") and a or nil
                -- The title ships m6x11plus; set H.deny_font to prove the
                -- proportional fallback still renders.
                if path and H.deny_font then
                    error("could not open file " .. path, 0)
                end
                return {
                    path = path,
                    getHeight = function() return s end,
                    getWidth = function(_, text)
                        text = tostring(text)
                        local total = 0
                        for i = 1, #text do
                            local ch = text:sub(i, i)
                            local w = (ch == "W" or ch == "M") and 9
                                or (ch == "i" or ch == "l" or ch == "."
                                    or ch == ":" or ch == " ") and 3 or 7
                            total = total + math.floor(w * s / 16)
                        end
                        return total
                    end,
                }
            end,
            newText = function(f)
                local obj = {font = f, glyphs = {}}
                obj.add = function(self, ch, x, y)
                    self.glyphs[#self.glyphs+1] = {ch=ch,x=x,y=y}
                    return #self.glyphs
                end
                obj.getWidth = function(self)
                    local right = 0
                    for _, gl in ipairs(self.glyphs) do
                        right = math.max(right, gl.x + 7)
                    end
                    return right
                end
                return obj
            end,
            draw = function(obj,x,y)
                H.drawn = H.drawn + 1
                local on_canvas = H.active_canvas ~= nil
                if type(obj) == "table" and obj.is_canvas then
                    H.canvas_blits = H.canvas_blits + 1
                    H.canvas_blit_targets = H.canvas_blit_targets or {}
                    H.canvas_blit_targets[H.canvas_blits] = on_canvas
                    return
                end
                local chars = {}
                for _, gl in ipairs(obj.glyphs or {}) do chars[#chars+1]=gl.ch end
                H.printed[#H.printed+1] = {text=table.concat(chars),x=x,y=y,
                                             baked=true,glyphs=#(obj.glyphs or {}),
                                             on_canvas=on_canvas,color=H.color}
            end,
            setFont = function() end, setShader = function() end,
            newCanvas = function(w, h)
                if H.deny_canvas then error("canvas unavailable", 0) end
                return { is_canvas = true, w = w, h = h }
            end,
            setCanvas = function(c) H.active_canvas = c end,
            setBlendMode = function() end, origin = function() end,
            setColor = record_color,
            ---@return nil
            clear = function() end,
            -- Recorded so layout tests can assert bands and rules, not just text.
            rectangle = function(mode,x,y,w,hh)
                H.rects[#H.rects+1]={mode=mode,x=x,y=y,w=w,h=hh,
                                      on_canvas=H.active_canvas~=nil}
            end,
            print = function(text,x,y)
                H.drawn = H.drawn + 1
                local on_canvas = H.active_canvas ~= nil
                H.printed[#H.printed+1] = {text=tostring(text),x=x,y=y,
                                          on_canvas=on_canvas,color=H.color}
            end,
            printf = function(text,x,y,limit,align)
                H.drawn = H.drawn + 1
                local on_canvas = H.active_canvas ~= nil
                H.printed[#H.printed+1] = {text=tostring(text),x=x,y=y,
                                             limit=limit,align=align,
                                             on_canvas=on_canvas,color=H.color}
            end,
            present = function() H.presented = H.presented + 1 end,
            isActive = function() return true end,
            getWidth = function() return 1280 end, getHeight = function() return 720 end,
            present_marker = true,
        },
        timer = { getTime = function() return 1.5 end, step = function() return 1/60 end, sleep = function() end },
        event = { pump = function() end, poll = function() return function() end end, quit = function() end },
        system = { getOS = function() return "Nintendo Switch" end },
        keyboard = { isDown = function() return false end },
        thread = {
            getChannel = channel,
            newThread = function(file)
                local t = { file = file, args = nil, err = nil,
                            running = false }
                t.start = function(_, ...)
                    t.args = { ... }; t.running = true; return true
                end
                t.getError = function() return t.err end
                ---@return boolean running
                t.isRunning = function() return t.running end
                ---@return nil
                t.wait = function() t.running = false end
                H.threads[#H.threads + 1] = t
                return t
            end,
        },
        getVersion = function() return 11, 4, 0, "Mysterious Mysteries" end,
    }
    love.graphics.present = function() H.presented = H.presented + 1 end
    return H
end

-- The module cache must be cleared between tests or state leaks across them.
function H.reset_modules()
    for _, name in ipairs({ "launcher.app", "launcher.log", "launcher.console", "launcher.hooks",
                            "launcher.native", "launcher.native_call", "launcher.jank_ffi", "launcher.fingerprint",
                            "launcher.rpc", "launcher.ftp", "launcher.ftp_server",
                            "launcher.socket", "launcher.offsets", "launcher.resolve", "launcher.awake" }) do
        package.loaded[name] = nil
    end
    _G.__LAUNCHER = nil
end

function H.log()
    return H.files["launcher_log.txt"] or ""
end

return H
