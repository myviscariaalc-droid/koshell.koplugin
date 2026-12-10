-- Small binary codec used when the reader's LuaSocket MIME helper is absent.
local Codec = {}
local has_mime, mime = pcall(require, "mime")
local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local values = {}
for i = 1, #alphabet do values[alphabet:byte(i)] = i - 1 end
function Codec.encode(raw)
  if raw == "" then return "" end
  if has_mime and mime.b64 then return (mime.b64(raw)) end
  local out, chunk = {}, {}
  for i = 1, #raw, 3 do
    local a, b, c = raw:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    local x, y, z, w = math.floor(n / 262144) % 64, math.floor(n / 4096) % 64, math.floor(n / 64) % 64, n % 64
    chunk[#chunk + 1] = alphabet:sub(x + 1, x + 1) .. alphabet:sub(y + 1, y + 1)
      .. (b and alphabet:sub(z + 1, z + 1) or "=") .. (c and alphabet:sub(w + 1, w + 1) or "=")
    if #chunk == 1024 then out[#out + 1] = table.concat(chunk); chunk = {} end
  end
  if #chunk > 0 then out[#out + 1] = table.concat(chunk) end
  return table.concat(out)
end
function Codec.decode(encoded)
  if type(encoded) ~= "string" then return nil end
  encoded = encoded:gsub("%s", "")
  if #encoded % 4 ~= 0 or encoded:find("[^%w+/=]") then return nil end
  local out, chunk = {}, {}
  for i = 1, #encoded, 4 do
    local a, b, c, d = encoded:byte(i, i + 3)
    if not values[a] or not values[b] or (c == 61 and d ~= 61) or ((c == 61 or d == 61) and i + 3 ~= #encoded) then return nil end
    if c ~= 61 and values[c] == nil or d ~= 61 and values[d] == nil then return nil end
    local n = values[a] * 262144 + values[b] * 4096 + (values[c] or 0) * 64 + (values[d] or 0)
    chunk[#chunk + 1] = string.char(math.floor(n / 65536) % 256)
      .. (c ~= 61 and string.char(math.floor(n / 256) % 256) or "") .. (d ~= 61 and string.char(n % 256) or "")
    if #chunk == 1024 then out[#out + 1] = table.concat(chunk); chunk = {} end
  end
  if #chunk > 0 then out[#out + 1] = table.concat(chunk) end
  return table.concat(out)
end
return Codec
