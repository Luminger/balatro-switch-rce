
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
local ok, why = install.compatible(image, {app_id = 72283544162263040, identity = ".lovegame"})
if not ok then return "ERR incompatible: " .. tostring(why) end
local session, swhy = service.open(ffi, launcher.call, image, 0x4000)
if not session then return "ERR service.open: " .. tostring(swhy) end
local writer, wwhy = install.open(session, image, install.decode_base64("uyIAAAAAAAAAAAAAAAAAAA=="), install.decode_base64("qhEAAAAAAAAAAAAAAAAAAA=="))
if not writer then session.close_all(); return "ERR open_save: " .. tostring(wwhy) end
local out = {}
do local written, why = writer.put("/.lovegame/launcher/a.lua", install.decode_base64([==[cmV0dXJuIHt9]==]), 0, 9)
  out[#out+1] = written and ("OK\t/.lovegame/launcher/a.lua\t0\t" .. written) or ("ERR\t/.lovegame/launcher/a.lua\t0\t" .. tostring(why)) end
do local written, why = writer.put("/.lovegame/launcher/empty.txt", install.decode_base64([==[]==]), 0, 0)
  out[#out+1] = written and ("OK\t/.lovegame/launcher/empty.txt\t0\t" .. written) or ("ERR\t/.lovegame/launcher/empty.txt\t0\t" .. tostring(why)) end
do local written, why = writer.put("/.lovegame/main.lua", install.decode_base64([==[cmV0dXJuIDE=]==]), 0, 8)
  out[#out+1] = written and ("OK\t/.lovegame/main.lua\t0\t" .. written) or ("ERR\t/.lovegame/main.lua\t0\t" .. tostring(why)) end
local committed, commit_why = writer.commit()
out[#out+1] = committed and "COMMIT\tok" or ("ERR\tcommit\t" .. tostring(commit_why))
writer.close()
local released = session.close_all()
out[#out+1] = ("HANDLES\t%d\t%d"):format(#released.closed, #released.failed)
return table.concat(out, "\n")
