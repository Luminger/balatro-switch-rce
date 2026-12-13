
local offsets = require("launcher.offsets")
local launcher = rawget(_G, "__BL") or rawget(_G, "__LAUNCHER")
local info, ffi = launcher.info, love.ffi.raw
-- The running launcher names the profile it resolved. One from before
-- profiles had names is matched by its version string instead.
local profile = info.profile and offsets.by_id(info.profile)
if not profile then
  for _, candidate in ipairs(offsets.profiles) do
    for _, version in ipairs(candidate.versions or {}) do
      if version == info.version then profile = profile or candidate end
    end
  end
end
if not profile then
  return "ERR no staged profile for image " .. tostring(info.profile or info.version)
end
local image = { version = info.version, sdk_base = info.sdk_base, off = profile.sdk,
                app_id = profile.app_id, identity = profile.identity,
                game = profile.game }
local service = require("launcher.service")
local accounts = require("launcher.accounts")
local install = require("launcher.save_install")
local session, swhy = service.open(ffi, launcher.call, image, 0x4000)
if not session then return "ERR service.open: " .. tostring(swhy) end
local writer, wwhy = install.open(session, image, install.decode_base64("uyIAAAAAAAAAAAAAAAAAAA=="), install.decode_base64("qhEAAAAAAAAAAAAAAAAAAA=="))
if not writer then session.close_all(); return "ERR open_save: " .. tostring(wwhy) end
local out = {}
do local crc, size = writer.checksum("/.lovegame/launcher/a.lua")
  out[#out+1] = crc and ("CRC\t/.lovegame/launcher/a.lua\t" .. crc .. "\t" .. tostring(size)) or ("ERR\t/.lovegame/launcher/a.lua\t" .. tostring(size)) end
do local crc, size = writer.checksum("/.lovegame/launcher/empty.txt")
  out[#out+1] = crc and ("CRC\t/.lovegame/launcher/empty.txt\t" .. crc .. "\t" .. tostring(size)) or ("ERR\t/.lovegame/launcher/empty.txt\t" .. tostring(size)) end
do local crc, size = writer.checksum("/.lovegame/main.lua")
  out[#out+1] = crc and ("CRC\t/.lovegame/main.lua\t" .. crc .. "\t" .. tostring(size)) or ("ERR\t/.lovegame/main.lua\t" .. tostring(size)) end
writer.close()
session.close_all()
return table.concat(out, "\n")
