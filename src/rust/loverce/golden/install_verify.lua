local session, swhy = service.open(ffi, call, image, 0x4000)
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
