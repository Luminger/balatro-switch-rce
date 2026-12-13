local ok, why = install.compatible(image, {app_id = 72283544162263040, identity = ".lovegame"})
if not ok then return "ERR incompatible: " .. tostring(why) end
local session, swhy = service.open(ffi, call, image, 0x4000)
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
