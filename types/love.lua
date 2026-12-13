---@meta
-- Host-only contract for the LÖVE API the launcher actually uses. Never
-- shipped: these are comments to the console's LuaJIT 5.1.
--
-- Deliberately not a complete LÖVE binding. Declaring only the surface the
-- launcher touches means an accidental call into some other part of the API
-- is a type error here, which is the point: the console's port is LÖVE
-- 11.4 with its own quirks, and code that drifts outside the proven surface
-- should not type-check silently.

---@class love.Font
---@field getWidth fun(self: love.Font, text: string): number
---@field getHeight fun(self: love.Font): number

---@class love.Text
---@field add fun(self: love.Text, text: string, x: number, y: number): integer
---@field getWidth fun(self: love.Text): number
---@field clear fun(self: love.Text)
---@field release fun(self: love.Text)

---@class love.Channel
---@field push fun(self: love.Channel, value: any)
---@field pop fun(self: love.Channel): any
---@field demand fun(self: love.Channel, timeout?: number): any
---@field getCount fun(self: love.Channel): integer
---@field peek fun(self: love.Channel): any
---@field supply fun(self: love.Channel, value: any, timeout?: number): boolean
-- Discard everything queued. A handshake that must start from an empty
-- channel depends on it, so its absence here reported correct code as
-- wrong - in two separate modules.
---@field clear fun(self: love.Channel)

---@class love.Thread
---@field start fun(self: love.Thread, ...: any)
---@field isRunning fun(self: love.Thread): boolean
---@field getError fun(self: love.Thread): string?
---@field wait fun(self: love.Thread)

---@class love.FileInfo
---@field type "file"|"directory"|"symlink"
---@field size integer?
---@field modtime integer?

---@class love.filesystem
---@field read fun(name: string, size?: integer): string?, integer|string
---@field write fun(name: string, data: string, size?: integer): boolean, string?
---@field append fun(name: string, data: string, size?: integer): boolean, string?
---@field remove fun(name: string): boolean
---@field getInfo fun(path: string, filtertype?: string): love.FileInfo?
---@field getDirectoryItems fun(dir: string): string[]
---@field createDirectory fun(name: string): boolean
---@field getSaveDirectory fun(): string
---@field getRealDirectory fun(path: string): string?
---@field getIdentity fun(): string
---@field setIdentity fun(identity: string, appendToPath?: boolean)

---@class love.graphics
---@field present fun()
---@field clear fun(r?: number, g?: number, b?: number, a?: number)
---@field setColor fun(r: number, g: number, b: number, a?: number)
---@field rectangle fun(mode: string, x: number, y: number, w: number, h: number)
---@field print fun(text: string|love.Text, x?: number, y?: number)
---@field printf fun(text: string, font: love.Font, x: number, y: number, limit: number)
---@field newFont fun(path: string|number, size?: number): love.Font?
---@field newText fun(font: love.Font, text?: string): love.Text?
---@field getWidth fun(): number
---@field getHeight fun(): number
---@field isActive fun(): boolean
---@field origin fun()
---@field setCanvas fun(canvas?: any)
---@field getFont fun(): love.Font
---@field setFont fun(font: love.Font)
---@field draw fun(drawable: love.Text, x?: number, y?: number)
-- The console resets the graphics state the game may have left behind
-- before it paints. Each of these is called through pcall with no
-- arguments (or one), because a LOVE build without the feature should
-- degrade rather than abort the frame.
---@field setShader fun(shader?: any)
---@field setBlendMode fun(mode?: string, alphamode?: string)
---@field setScissor fun(x?: number, y?: number, w?: number, h?: number)
---@field setStencilTest fun(mode?: string, value?: number)
---@field setColorMask fun(r?: boolean, g?: boolean, b?: boolean, a?: boolean)

---@class love.window
---@field isOpen fun(): boolean
---@field setMode fun(w: number, h: number, flags?: table): boolean
---@field setTitle fun(title: string)

---@class love.timer
---@field getTime fun(): number
---@field sleep fun(seconds: number)
---@field step fun(): number

---@class love.event
---@field pump fun()
---@field poll fun(): fun(): string?, any, any, any, any, any, any
---@field quit fun(code?: integer|string)

---@class love.thread
---@field getChannel fun(name: string): love.Channel
---@field newThread fun(source: string): love.Thread

---@class love.arg
---@field parseGameArguments fun(argv: table): table

-- One connected controller. The passthrough reads the trigger axes and
-- gamepad buttons to decide whether to play the game instead of booting.
---@class love.Joystick
---@field isGamepad fun(self: love.Joystick): boolean
---@field getGamepadAxis fun(self: love.Joystick, axis: string): number
---@field isGamepadDown fun(self: love.Joystick, button: string): boolean

---@class love.joystick
---@field getJoysticks fun(): love.Joystick[]

-- The launcher's own native-call surface, installed onto the love table at
-- boot by launcher/native.lua. It is part of the love table on the console
-- precisely so pushed code can reach it without a require.
-- Exactly what launcher/native.lua installs. The table also indexes through
-- to the real ffi module, so ordinary cdefs, casts and reads work on it.
---@class love.ffi
---@field raw ffilib
---@field declare fun(ret: string, args: string[], address: number): function?, table?
---@field invoke fun(target: number, ...: any): any
---@field describe fun(fn: function): table?
---@field metatype fun(ctype: string, mt: table): any
---@field u64_eq fun(a: any, b: any): boolean
---@field u64_is_zero fun(v: any): boolean
---@field native_ready fun(): boolean?, string?
---@field ffi_call table the native-call module itself

---@class love
---@field filesystem love.filesystem
---@field graphics love.graphics
---@field window love.window
---@field timer love.timer
---@field event love.event
---@field thread love.thread
---@field joystick love.joystick?
---@field arg love.arg
---@field ffi love.ffi
---@field conf fun(t: table)
---@field load fun(args?: table, rawargs?: table)
---@field update fun(dt: number)
---@field draw fun(): boolean?
---@field run fun(): fun(): integer?
---@field quit fun(): boolean?
---@field keypressed fun(key: string)
---@field errhand fun(msg: string)
---@field handlers table<string, function>
love = {}
