-- fs_config.lua — verbatim port of CivSwitchFS src/core/config.mjs
-- (createFspIdentityConfig). Every constant value is identical; the JS source
-- is the authority (class-(b)/(c) classification in
-- evidence/civ7-fs-port-20261201/payload-audit/SUMMARY.md §2).
--
-- NOTE on worker count: config.mjs:63 sets workerRoles WITHOUT the filler
-- roles 7/8, so 11 workers run even though roleLabels describes 13 slots.
-- The docs (HOW_IT_WORKS.md:108) are stale; this port follows the CODE.
local M = {}

M.VERBOSE_LOGGING = false

M.SLOT_SIZE = 0x800
M.WAVE_READ_SIZE = 0x10000          -- 64 KiB IStorage::Read per wave
M.DIRTY_FILE_SIZE = 0x700000        -- 7 MiB dirty write
M.MAX_CONTROL_WAVES = 13            -- canary-wave budget per attempt
M.CANARY_BENCH_MODE = false
M.MAX_CACHE_WAVES_PER_STEP = 10
M.MAX_ADDRESS_CANDIDATES = 5
M.MAX_POOL_REFINEMENT_READS = 16
M.MAX_POOL_ANCHOR_CANDIDATES = 4
M.MAX_METADATA_ANCHOR_CHECKS = 16
M.MAX_METADATA_PAGE_PROBES = 16
M.MAX_ROOT_LAYOUT_SCANS = 4
M.CANARY_LENGTH = 0x5A0
M.EXTENT_SIZE = 0x2440
M.POSITIVE_FILL_SEGMENT = 200
M.PINNING_ALLOCATION_BYTES = 6960
M.HEAP_JITTER_BYTES = 192
M.ALIAS_OFFSET = 0x1400000          -- 20 MiB alias target
M.MARKER_OFFSET = 0x2340
M.WINDOW_MINIMUM_CACHE_HELD = 0x2600
M.FIELD_MINIMUM_CACHE_HELD = 0x2810
M.MONITORING_ROUNDS = 4
M.CACHE_READ_SIZE = 0x200000        -- 2 MiB widened read
M.CONTROL_SIZE = 0x4000             -- one cache block
M.ROOT_CAPTURE_SIZE = 0x4D8000
M.ROOT_CAPTURE_BACK = 0x500000
M.ROOT_CAPTURE_GAP = 0x28000
M.ROOT_CAPTURE_CHUNK = 0x28000
M.ROOT_CAPTURE_CHUNKS = M.ROOT_CAPTURE_SIZE / M.ROOT_CAPTURE_CHUNK  -- 31

-- CACHE_ALIAS_PREFIX (config.mjs:39-43): 18 bytes.
M.CACHE_ALIAS_PREFIX = {
    0x00, 0x00, 0x40, 0x01, 0x00, 0x00, 0x00, 0x00,
    0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41,
    0x01, 0x00 }

-- roleDelays in NANOSECONDS (config.mjs:50 lists microseconds in comment;
-- the values are the ns constants from the JS).
M.roleDelays = { 0, 300000, 350000, 450000, 550000, 650000,
                 1000000, 1200000, 1300000, 1700000 }
M.guardDelays = { 150000, 300000 }
M.roleLabels = { "commit", "bottleneck", "frag0", "frag1", "frag2", "frag3",
                 "canary", "filler0", "filler1", "release", "guard0", "guard1",
                 "trigger" }
M.roleShort = { "C", "B", "F0", "F1", "F2", "F3", "Y", "X0", "X1", "R",
                "G0", "G1", "T" }

M.workerRoles = { 0, 1, 2, 3, 4, 5, 6, 9, 10, 11, 12 }
M.WORKER_COUNT = #M.workerRoles

local function roleIndex(name)
    for i, v in ipairs(M.roleLabels) do if v == name then return i - 1 end end
end

M.throughRoles = { "commit", "frag0", "frag1", "frag2", "frag3" }
M.heldRoles = {}
for _, name in ipairs({ "canary", "filler0", "filler1", "guard0", "guard1" }) do
    local idx = roleIndex(name)
    local active = false
    for _, r in ipairs(M.workerRoles) do if r == idx then active = true end end
    if active then M.heldRoles[#M.heldRoles + 1] = name end
end
M.overlapRoles = {}
for _, n in ipairs(M.throughRoles) do M.overlapRoles[#M.overlapRoles + 1] = n end
for _, n in ipairs(M.heldRoles) do M.overlapRoles[#M.overlapRoles + 1] = n end
M.OVERLAP_COUNT = #M.overlapRoles

M.protectedRoles = {}
for _, role in ipairs(M.workerRoles) do
    if role ~= 1 and role ~= 9 and role ~= 12 then
        M.protectedRoles[#M.protectedRoles + 1] = role
    end
end

return M
