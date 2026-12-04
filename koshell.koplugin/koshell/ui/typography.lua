-- Keep the reading font with the plugin, without changing KOReader's fonts.
local Typography = {}
local root = debug.getinfo(1, "S").source:sub(2):match("^(.*)/koshell/ui/[^/]+$")
if root and not root:match("^/") and not root:match("^%./") then root = "./" .. root end
local regular = root and root .. "/assets/fonts/SourceSerif4-Regular.ttf"
local semibold = root and root .. "/assets/fonts/SourceSerif4-Semibold.ttf"
local installed = setmetatable({}, { __mode = "k" })

function Typography.install(Font)
  if installed[Font] then return unpack(installed[Font]) end
  -- Older KOReader versions prepend fonts/ even to an absolute path, then
  -- search FontList. Register our two files in that in-memory list so both
  -- old and new font loaders can resolve them without a system font install.
  if regular and Font.fontmap then
    local ok, FontList = pcall(require, "fontlist")
    if ok and FontList.getFontList then
      local fonts = FontList:getFontList()
      for _, path in ipairs({ regular, semibold }) do
        local present = false
        for _, found in ipairs(fonts) do if found == path then present = true break end end
        if not present then
          local file = io.open(path, "rb")
          if file then file:close() fonts[#fonts + 1] = path end
        end
      end
    end
  end
  local ok, face = false, nil
  if regular then ok, face = pcall(Font.getFace, Font, regular, 18) end
  local body = ok and face and regular or "NotoSerif-Regular.ttf"
  local heading = "NotoSerif-Bold.ttf"
  if body == regular then
    ok, face = pcall(Font.getFace, Font, semibold, 22)
    if ok and face then heading = semibold end
  end
  if body == regular then
    if Font.bold_font_variant then Font.bold_font_variant[body] = heading end
    if Font.regular_font_variant then Font.regular_font_variant[heading] = body end
  end
  installed[Font] = { body, heading }
  return body, heading
end

return Typography
