-- Walking the SDK mount table.
--
-- The whole module is pointer chasing through memory the launcher does not
-- own, so the tests build real tables in real memory - well-formed, cyclic,
-- truncated and over-long - and check that only the well-formed one is
-- followed. Nothing here calls into the image.
---@param T table test runner
---@param H table harness
---@return nil
return function(T, H)
    local check = T.check
    local ffi = require("ffi")
    local mounts = require("launcher.mounts")

    -- A fake SDK region holding a mount list. Nodes sit 8 bytes after their
    -- accessor; the name is at accessor+24 and the implementation at +40.
    local SPAN = 0x20000
    local region = ffi.new("uint8_t[?]", SPAN)
    local base = tonumber(ffi.cast("uintptr_t", region))
    base = base + (8 - base % 8) % 8
    local HEAD = 0x1000

    ---@param address integer
    ---@param value integer
    ---@return nil
    local function u64(address, value)
        ffi.cast("uint64_t*", ffi.cast("uintptr_t", address))[0] =
            ffi.cast("uint64_t", value)
    end
    ---@param accessor integer
    ---@param text string
    ---@return nil
    local function name_at(accessor, text)
        ffi.copy(ffi.cast("void*", ffi.cast("uintptr_t", accessor + 24)),
                 text .. "\0", #text + 1)
    end

    local info = {sdk_base = base, off = {save_mount_head = HEAD}}
    -- Host allocations sit above the console's 39-bit bound, so the test
    -- supplies the bound it can satisfy; the console default is checked
    -- separately below.
    ---@param a any
    ---@return boolean
    local host_ok = function(a)
        return type(a) == "number" and a > 0x10000 and a % 8 == 0
    end

    local head = base + HEAD
    ---@param names string[]
    ---@return integer[] nodes
    local function build(names)
        -- head -> node per name -> head
        local nodes = {}
        for index = 1, #names do nodes[index] = base + 0x2000 + index * 0x100 end
        u64(head + 8, #names > 0 and nodes[1] or head)
        for index, node in ipairs(nodes) do
            u64(node + 8, nodes[index + 1] or head)
            name_at(node - 8, names[index])
            u64(node - 8 + 40, base + 0x8000 + index * 8)
        end
        return nodes
    end

    -- ------------------------------------------------------------- a walk
    build{"save", "romfs", "content"}
    local entries = assert(mounts.list(ffi, info, host_ok))
    check("every mount is listed, in table order", #entries == 3
          and entries[1].name == "save" and entries[2].name == "romfs"
          and entries[3].name == "content")
    check("each entry carries its accessor and implementation",
          entries[1].accessor == entries[1].node - 8
          and entries[1].implementation == base + 0x8000 + 8)

    local found = assert(mounts.find(ffi, info, "romfs", host_ok))
    check("find returns the named mount", found.name == "romfs")
    local missing, missing_why = mounts.find(ffi, info, "absent", host_ok)
    check("find reports a name that is not mounted",
          missing == nil and tostring(missing_why):find("mount in table", 1, true))

    -- An empty table is a valid answer, not a failure: the save may not be
    -- mounted yet.
    build{}
    local empty = assert(mounts.list(ffi, info, host_ok))
    check("an empty table lists nothing and does not fail", #empty == 0)
    check("describe says so rather than printing nothing",
          mounts.describe(empty):find("no mounts", 1, true) ~= nil)

    -- ------------------------------------------------- malformed tables
    -- A cycle must terminate the walk. Without the visited set this loops
    -- until the limit and reports a plausible-looking list.
    local nodes = build{"save", "romfs"}
    u64(nodes[2] + 8, nodes[1])
    local cyclic, cyclic_why = mounts.list(ffi, info, host_ok)
    check("a cyclic table is refused", cyclic == nil
          and tostring(cyclic_why):find("cyclic", 1, true))

    -- A node pointer that is not plausible must not be dereferenced.
    build{"save"}
    u64(head + 8, 0x4)
    local wild, wild_why = mounts.list(ffi, info, host_ok)
    check("an implausible node is refused before it is followed",
          wild == nil and tostring(wild_why):find("invalid", 1, true))

    -- A list longer than the limit is following something else.
    local many = {}
    for index = 1, mounts.TABLE_LIMIT + 2 do many[index] = "m" .. index end
    build(many)
    local long, long_why = mounts.list(ffi, info, host_ok)
    check("a table longer than the limit is refused",
          long == nil and tostring(long_why):find("longer than", 1, true))

    -- ------------------------------------------------------ the gates
    local absent, absent_why = mounts.list(ffi, {sdk_base = base, off = {}}, host_ok)
    check("an image declaring no mount head has no mount table",
          absent == nil and tostring(absent_why):find("save_mount_head", 1, true))
    local nobase, nobase_why = mounts.list(ffi, {off = {save_mount_head = HEAD}}, host_ok)
    check("an unresolved image is refused", nobase == nil
          and tostring(nobase_why):find("no sdk image", 1, true))

    -- The console bound is what runs in production: a host address is
    -- outside it, which is why the tests inject their own.
    check("the console bound rejects a host heap address and accepts a console one",
          mounts.plausible(base) == false and mounts.plausible(0x8000000) == true
          and mounts.plausible(0x8000001) == false)

    -- save_commit walks through this module, so a save mount it can see is
    -- the same one the committer resolves.
    build{"romfs", "save"}
    local save = assert(mounts.find(ffi, info, "save", host_ok))
    check("the save mount is reachable for the committer",
          save.name == "save" and save.implementation ~= 0)
end
