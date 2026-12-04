-- fs_plan.lua — port of CivSwitchFS analysis/{bytes,cache-plan,root-layout}.js.
-- PURE LOGIC: no IPC, no memory access, fully unit-testable on the host
-- (scripts/host_smoke.lua asserts parity with the JS originals).
--
-- Integer discipline: Lua 5.1/LuaJIT doubles are exact to 2^53. Every value
-- here fits: addresses < 2^39, storage sizes < 2^40, the signed-offset
-- arithmetic is bounded by 2^63 only through explicit 64-bit emulation in
-- {hi,lo} pairs where the JS used BigInt. The encoder below mirrors
-- cache-plan.js byte-for-byte (same search order, same constraints), so the
-- bytes it emits for a given (bias, bucketCount) equal the JS output.
local M = {}

-- ---------------------------------------------------------------- AnalysisBytes

local AB = {}

function AB.readU64LE(bytes, off)
    local lo, hi = 0, 0
    for i = 7, 0, -1 do
        local b = bytes[off + i + 1] or 0
        if i >= 4 then hi = hi * 256 + b else lo = lo * 256 + b end
    end
    return hi, lo  -- caller composes as needed
end

function AB.readU64LEn(bytes, off)
    local hi, lo = AB.readU64LE(bytes, off)
    return hi * 4294967296 + lo
end

function AB.writeU64LE(bytes, off, value)
    -- value: Lua number < 2^53, or {hi, lo} pair
    local hi, lo
    if type(value) == "table" then
        hi, lo = value[1], value[2]
    else
        hi = math.floor(value / 4294967296)
        lo = value - hi * 4294967296
    end
    for i = 0, 7 do
        local v
        if i < 4 then v = math.floor(lo / 2 ^ (8 * i)) % 256
        else v = math.floor(hi / 2 ^ (8 * (i - 4))) % 256 end
        bytes[off + i + 1] = v
    end
end

function AB.writeU32LE(bytes, off, value)
    for i = 0, 3 do
        bytes[off + i + 1] = math.floor(value / 2 ^ (8 * i)) % 256
    end
end

function AB.readU32LE(bytes, off)
    local v = 0
    for i = 3, 0, -1 do v = v * 256 + (bytes[off + i + 1] or 0) end
    return v
end

function AB.toHex(bytes, off, n)
    local out = {}
    for i = 0, n - 1 do
        out[#out + 1] = ("%02x"):format(bytes[off + i + 1] or 0)
    end
    return table.concat(out)
end

function AB.equal(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end

-- utf8Step (bytes.js:65-80): state = {remaining, low, high}.
function AB.utf8Step(state, byte)
    local remaining, low, high = state[1], state[2], state[3]
    if remaining ~= 0 then
        if byte < low or byte > high then return nil end
        if remaining > 1 then return { remaining - 1, 0x80, 0xBF } end
        return { 0, 0, 0 }
    end
    if byte >= 1 and byte <= 0x7F then return { 0, 0, 0 } end
    if byte >= 0xC2 and byte <= 0xDF then return { 1, 0x80, 0xBF } end
    if byte == 0xE0 then return { 2, 0xA0, 0xBF } end
    if byte >= 0xE1 and byte <= 0xEF then
        return { 2, 0x80, (byte == 0xED) and 0x9F or 0xBF }
    end
    if byte == 0xF0 then return { 3, 0x90, 0xBF } end
    if byte >= 0xF1 and byte <= 0xF4 then
        return { 3, 0x80, (byte == 0xF4) and 0x8F or 0xBF }
    end
    return nil
end
M.AB = AB

-- ------------------------------------------------------------------ CachePlan

local CP = {}

CP.DEFAULTS = {
    controlSize = 0x4000,
    range = { 0x7E7E7E7E, 0x7E7E7E7E },  -- 0x7E7E7E7E7E7E7E7E as {hi,lo}
    supportedCycles = { 0x28000, 0x500000 },
    withinOffsets = { 0, 0x40, 0x140, 0x200 },
    minimumTarget = 0x100000000,
    maximumTargetExclusive = 2 ^ 39,
    encodingTimeoutMs = 5000,
    lowerWindowMaxPrefix = 0x4000000,
    lowerWindowStorageReserve = 0x8000,
}

-- 64-bit helpers over {hi, lo} for the few places the JS used BigInt math
-- beyond 2^53. All inputs/outputs here stay non-negative.
local function hilo(n)
    local hi = math.floor(n / 4294967296)
    return { hi, n - hi * 4294967296 }
end
local function unhilo(p) return p[1] * 4294967296 + p[2] end

local function nowMs(opts)
    if opts and type(opts.nowMs) == "function" then return opts.nowMs() end
    if love and love.timer and type(love.timer.getTime) == "function" then
        return love.timer.getTime() * 1000
    end
    return os.clock() * 1000 -- host-only fallback for pure-logic tests
end

-- Bitwise AND for small non-negative ints (bit library is LuaJIT-only; the
-- host smoke harness runs under plain lua too).
local band = bit and bit.band or function(a, b)
    local r, bb, v = 0, 1, a
    while v > 0 do
        if v % 2 == 1 and math.floor(b / bb) % 2 == 1 then r = r + bb end
        v = math.floor(v / 2)
        bb = bb * 2
    end
    return r
end

-- encodeSignedCacheOffset (cache-plan.js:30-100). bias and bucketCount are
-- small; the 64-bit assembly is only in the final raw value.
function CP.encodeSignedCacheOffset(bias, bucketCount, deadline, opts)
    opts = opts or CP.DEFAULTS
    local timeoutMs = opts.encodingTimeoutMs or CP.DEFAULTS.encodingTimeoutMs
    deadline = deadline or (nowMs(opts) + timeoutMs)
    local blockSize = opts.controlSize
    if bias < 0 or bias >= opts.maximumTargetExclusive or
       bucketCount <= 0 or math.floor(bias) ~= bias then
        return nil
    end

    local odd, power = bucketCount, 0
    while odd % 2 == 0 do odd = odd / 2 power = power + 1 end
    local zeroBits = (2 ^ power - 1) * blockSize
    local displacement = {}
    local word = bias
    for i = 1, 8 do
        displacement[i] = word % 256
        word = math.floor(word / 256)
    end
    local wanted = (2 ^ 50) % odd
    local misses = {}
    local visits = 0

    local function contribution(position, left)
        if position == 1 then return math.floor(left / 64) end
        if position >= 2 then
            return (left * ((2 ^ (position * 8 - 14)) % odd)) % odd
        end
        return 0
    end

    -- choose() is 0-BASED like the JS (positions 0..7 pick bytes, position 8
    -- is terminal); displacement[] is indexed position+1 accordingly.
    local function choose(position, ls, rs, carry, remainder)
        visits = visits + 1
        if visits % 4096 == 0 and nowMs(opts) > deadline then
            error("No signed cache encoding found within " ..
                  tostring(timeoutMs) .. " ms")
        end
        if position == 8 then
            if ls[1] == 0 and rs[1] == 0 and remainder == wanted then
                return {}
            end
            return nil
        end
        local key = table.concat({ position, ls[1], ls[2], ls[3],
            rs[1], rs[2], rs[3], carry, remainder }, ",")
        if misses[key] then return nil end

        local first = 1
        if position == 6 then first = 0xC2
        elseif position == 7 then first = 0x81 end
        local last = (position >= 6) and first or 0xF4
        local mask = math.floor(zeroBits / 2 ^ (position * 8)) % 256
        for left = first, last do
            if left ~= 0 and left ~= 0x2F and left ~= 0x5C and
               band(left, mask) == 0 then
                local total = left + displacement[position + 1] + carry
                local right = total % 256
                if right ~= 0 and right ~= 0x2F and right ~= 0x5C then
                    local nls = AB.utf8Step(ls, left)
                    local nrs = AB.utf8Step(rs, right)
                    if nls and nrs then
                        local contrib = contribution(position, left)
                        local suffix = choose(position + 1, nls, nrs,
                            math.floor(total / 256),
                            (remainder + contrib) % odd)
                        if suffix then
                            local out = { left }
                            for _, v in ipairs(suffix) do
                                out[#out + 1] = v
                            end
                            return out
                        end
                    end
                end
            end
        end
        misses[key] = true
        return nil
    end

    if nowMs(opts) > deadline then
        error("No signed cache encoding found within " ..
              tostring(timeoutMs) .. " ms")
    end
    local encoded = choose(0, { 0, 0, 0 }, { 0, 0, 0 }, 0, 0)
    if not encoded then return nil end
    local hi, lo = AB.readU64LE(encoded, 0)
    return { offset = { hi, lo }, bytes = encoded }
end

-- buildSignedCachePlan (cache-plan.js:102-154).
function CP.buildSignedCachePlan(target, storageSize, cycle, opts)
    opts = opts or CP.DEFAULTS
    local timeoutMs = opts.encodingTimeoutMs or CP.DEFAULTS.encodingTimeoutMs
    local deadline = nowMs(opts) + timeoutMs
    local block = opts.controlSize
    cycle = cycle or opts.supportedCycles[1]
    if target < opts.minimumTarget or target >= opts.maximumTargetExclusive then
        error("Target is outside the configured address width")
    end
    if storageSize < block then error("IStorage size is invalid") end
    local supported = false
    for _, c in ipairs(opts.supportedCycles) do
        if c == cycle then supported = true end
    end
    if not supported or cycle % block ~= 0 then
        error("Unsupported cache bucket period")
    end

    local bucketCount = cycle / block
    local start = 0
    while start + block <= storageSize do
        if nowMs(opts) > deadline then
            error("No signed cache encoding found within " ..
                  tostring(timeoutMs) .. " ms")
        end
        for _, wi in ipairs(opts.withinOffsets) do
            local readOffset = start + wi
            if readOffset + block <= storageSize then
                local addressBias = target - readOffset
                if addressBias >= 0 then
                    local encoded = CP.encodeSignedCacheOffset(addressBias,
                                                               bucketCount,
                                                               deadline, opts)
                    if encoded then
                        local bytes = {}
                        for i = 1, 0x28 do bytes[i] = 0x41 end
                        for oi = 1, 8 do bytes[oi] = encoded.bytes[oi] end
                        AB.writeU64LE(bytes, 8, opts.range)
                        for fi = 0x11, 0x14 do bytes[fi] = 1 end
                        -- base = asUintN(offset + addressBias)
                        local offPair = encoded.offset
                        local sumLo = offPair[2] + (addressBias % 4294967296)
                        local sumHi = offPair[1] +
                                      math.floor(addressBias / 4294967296)
                        if sumLo >= 4294967296 then
                            sumLo = sumLo - 4294967296
                            sumHi = sumHi + 1
                        end
                        sumHi = sumHi % 4294967296
                        AB.writeU64LE(bytes, 0x20, { sumHi, sumLo })

                        -- bucketRemainder = (offset >> 14) mod bucketCount,
                        -- exact 64-bit arithmetic on the {hi,lo} pair (the
                        -- magnitude exceeds 2^53, so doubles cannot hold it).
                        -- offset is negative: offset>>14 = -ceil(mag/2^14);
                        -- the JS check === 0 is equivalent to
                        -- ceil(mag/2^14) == 0 (mod bucketCount), i.e.
                        -- ((mag + 16383) div 16384) mod bc == 0, computable
                        -- mod M = 16384*bc because 16384 divides M.
                        local bc = bucketCount
                        local M = 16384 * bc
                        local magHi, magLo
                        if offPair[2] == 0 then
                            magHi, magLo = 4294967296 - offPair[1], 0
                        else
                            magHi = 4294967295 - offPair[1]
                            magLo = 4294967296 - offPair[2]
                        end
                        local r = magHi % M
                        r = (r * (4294967296 % M)) % M
                        r = (r + magLo % M) % M
                        local bucketRemainder = math.floor((r + 16383) / 16384) % bc
                        -- offset + range: range 0x7E7E7E7E7E7E7E7E is
                        -- positive-huge; offset is around -(2^63 - x), so the
                        -- JS check (readOffset+block) > offset+range compares
                        -- a small number against ~-7.3e18 — never true. The
                        -- offset+range >= 2^63 check: also never true for
                        -- these encodings (verified by the JS invariants).
                        if bucketRemainder == 0 and
                           math.floor(readOffset / block) % bucketCount == 0 and
                           readOffset + block <= storageSize then
                            -- offset (signed) as {magHi, magLo} of its
                            -- magnitude; consumers use offsetPair / magPair.
                            return { target = target,
                                     storageSize = storageSize,
                                     readOffset = readOffset,
                                     addressBias = addressBias,
                                     cycle = cycle,
                                     offsetPair = offPair,
                                     offsetMagPair = { magHi, magLo },
                                     offset = -(magHi * 4294967296 + magLo),
                                     basePair = { sumHi, sumLo },
                                     base = sumHi * 4294967296 + sumLo,
                                     bytes = bytes }
                        end
                    end
                end
            end
        end
        start = start + cycle
    end
    error("No signed cache encoding fits measured IStorage")
end

-- buildLowerWindowPlan (cache-plan.js:156-201).
function CP.buildLowerWindowPlan(target, storageSize, cycle, pointers, opts)
    opts = opts or CP.DEFAULTS
    local block = opts.controlSize
    cycle = cycle or opts.supportedCycles[1]
    if not pointers or #pointers == 0 then
        error("Lower-window plan needs an observed pointer")
    end
    for _, p in ipairs(pointers) do
        if p < opts.minimumTarget or p >= opts.maximumTargetExclusive or
           p % block ~= 0 then
            error("Observed pointer is not a qualified cache-block address")
        end
    end
    local low = math.min(unpack(pointers))
    local maximumPrefix = math.min(opts.lowerWindowMaxPrefix,
        storageSize - opts.lowerWindowStorageReserve,
        target - opts.minimumTarget)
    local prefix = math.floor(maximumPrefix / cycle) * cycle
    if prefix <= 0 then error("No lower-window prefix fits measured IStorage") end

    local plan = CP.buildSignedCachePlan(target - prefix, storageSize, cycle, opts)
    plan.target = target
    plan.readOffset = plan.readOffset + prefix
    plan.lowerWindow = {
        lowestObservedPointer = low,
        proposedStart = target - prefix,
        prefix = prefix,
        qualification = "lower mapping remains unverified" }
    return plan
end

M.CP = CP

-- ----------------------------------------------------------------- RootLayout

local RL = {}

RL.DEFAULTS = {
    controlSize = 0x4000,
    poolSize = 0x2000000,
    poolAlignment = 0x200000,
    maxPoolCandidates = 4,
    minimumPointer = 0x100000000,
    maximumPointerExclusive = 0x8000000000,
    externalLinkMinimumDistance = 0x8000000,
    minimumExtent = 0x10000,
    maximumExtent = 0x10000000,
    extentAlignment = 0x1000,
    linkAlignment = 8,
    metadataBlockSize = 0x4000,
    metadataPageSize = 0x1000,
}

function RL.rangeContains(start, length, address, size)
    return length > 0 and size > 0 and address >= start and
           address + size <= start + length
end

function RL.isCanonicalPointer(value)
    return value >= RL.DEFAULTS.minimumPointer and
           value < RL.DEFAULTS.maximumPointerExclusive and
           value % RL.DEFAULTS.linkAlignment == 0
end

local function rlOpts(opts)
    local out = {}
    for k, v in pairs(RL.DEFAULTS) do out[k] = v end
    if opts then for k, v in pairs(opts) do out[k] = v end end
    return out
end

function RL.derivePoolBounds(links, seed, opts)
    opts = rlOpts(opts)
    local candidates = {}
    if not links or #links == 0 or seed % opts.controlSize ~= 0 then
        return { candidates = candidates, size = opts.poolSize,
                 alignment = opts.poolAlignment }
    end
    local firstStart = math.ceil((seed + opts.controlSize - opts.poolSize) /
                                 opts.poolAlignment) * opts.poolAlignment
    local start = firstStart
    while start <= seed do
        local inside = {}
        for _, link in ipairs(links) do
            if link.source >= start and link.source + opts.controlSize <=
               start + opts.poolSize then
                inside[#inside + 1] = link
            end
        end
        if #inside > 0 then
            local allInside = true
            for _, l in ipairs(inside) do
                if l.value < start or l.value + opts.controlSize >
                   start + opts.poolSize then
                    allInside = false break
                end
            end
            if allInside then candidates[#candidates + 1] = start end
        end
        start = start + opts.poolAlignment
    end
    return { first = candidates[1], last = candidates[#candidates],
             candidates = candidates, size = opts.poolSize,
             alignment = opts.poolAlignment, observedLinks = #links }
end

function RL.choosePoolRefinementStart(bounds, links, captures, bias, cycle,
                                      attemptIndex, opts)
    opts = rlOpts(opts)
    if not bounds or not bounds.candidates or not links or not captures or
       cycle <= 0 or #bounds.candidates <= opts.maxPoolCandidates then
        return nil
    end
    local function covered(s)
        for _, item in ipairs(captures) do
            if item.address <= s and s + cycle <= item.address + item.length then
                return true
            end
        end
        return false
    end
    local function inside(s)
        return s >= bounds.last and s + cycle <= bounds.first + bounds.size
    end
    local targets, seen = {}, {}
    for _, l in ipairs(links) do
        if not seen[l.value] then seen[l.value] = true
            targets[#targets + 1] = l.value end
    end
    table.sort(targets, function(a, b)
        return (attemptIndex % 2 == 1) and (a > b) or (a < b)
    end)
    for _, t in ipairs(targets) do
        local ts = bias + math.floor((t - bias) / cycle) * cycle
        if inside(ts) and not covered(ts) then return ts end
    end
    local s = bias + math.ceil((bounds.last - bias) / cycle) * cycle
    while inside(s) do
        if not covered(s) then return s end
        s = s + cycle
    end
    return nil
end

function RL.parseExternalLink(bytes, offset, address, opts)
    opts = opts or RL.DEFAULTS
    if offset < 0 or offset + 24 > #bytes then return nil end
    local next_ = AB.readU64LEn(bytes, offset)
    local previous = AB.readU64LEn(bytes, offset + 8)
    local extent = AB.readU64LEn(bytes, offset + 16)
    local distance = (next_ >= address) and (next_ - address) or (address - next_)
    if next_ < opts.minimumPointer or next_ >= opts.maximumPointerExclusive or
       next_ % opts.linkAlignment ~= 0 or next_ ~= previous or
       distance <= opts.externalLinkMinimumDistance or
       extent < opts.minimumExtent or extent > opts.maximumExtent or
       extent % opts.extentAlignment ~= 0 then
        return nil
    end
    return { next_ = next_, previous = previous, extent = extent }
end

function RL.metadataWindowFromNext(next_, opts)
    opts = opts or RL.DEFAULTS
    if next_ < opts.minimumPointer or next_ >= opts.maximumPointerExclusive then
        return nil
    end
    local blockOffset = next_ % opts.metadataBlockSize
    local length = (blockOffset >= opts.metadataPageSize) and
        opts.metadataPageSize or opts.metadataBlockSize
    local page = math.floor(next_ / length) * length
    return { address = page, length = length,
             anchorOffset = next_ - page,
             originalBlockOffset = blockOffset }
end

function RL.makeDomainCandidate(address, first, second, manager, opts)
    opts = opts or RL.DEFAULTS
    if second - first ~= opts.domainVptrDelta or first < opts.rootVptrDelta or
       not RL.isCanonicalPointer(first) or not RL.isCanonicalPointer(second) or
       not RL.isCanonicalPointer(manager) then
        return nil
    end
    local rootVptr = first - opts.rootVptrDelta
    if not RL.isCanonicalPointer(rootVptr) then return nil end
    return { address = address, first = first, second = second,
             rootVptr = rootVptr, manager = manager }
end

function RL.groupDomainCandidates(candidates)
    local groups, indexes = {}, {}
    for _, c in ipairs(candidates) do
        local key = ("%x:%x"):format(c.rootVptr, c.manager)
        local gi = indexes[key]
        if gi == nil then
            gi = #groups + 1
            indexes[key] = gi
            groups[gi] = { rootVptr = c.rootVptr, manager = c.manager,
                           domains = {} }
        end
        table.insert(groups[gi].domains, c)
    end
    return groups
end

M.RL = RL
return M
