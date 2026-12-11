-- JBG_Collab — audiodir.lua: cartella di registrazione per utente (funzioni pure)
-- Ognuno registra in "<nome> Audio Files" dentro la cartella di registrazione del progetto (P8).
-- Qui dentro non si chiama mai reaper.*. Compito: docs/compiti/C11_audiodir.md.

local M = {}

local gsub, sub, lower = string.gsub, string.sub, string.lower

-- Nome utente adatto a un nome di cartella su macOS e Windows.
function M.safe_name(name)
  if type(name) ~= "string" then name = "" end
  local s = gsub(name, '[<>:"/\\|%?%*%c]', "_")
  s = gsub(s, "^[%s%.]+", "")
  s = gsub(s, "[%s%.]+$", "")
  if s == "" then return "utente" end
  return s
end

-- "\" → "/" e via le "/" finali (ma "/" da sola resta).
local function norm(path)
  local s = gsub(path, "\\", "/")
  while #s > 1 and sub(s, -1) == "/" do s = sub(s, 1, -2) end
  return s
end

-- Cartella di registrazione dell'utente, relativa al progetto.
-- eff = cartella di registrazione effettiva (assoluta), proj_dir = cartella del progetto.
-- Ritorna rel, base (base = cartella di registrazione senza la cartella utente, "" = progetto);
-- nil se la cartella di registrazione è fuori dal progetto.
function M.user_record_path(eff, proj_dir, name)
  if type(eff) ~= "string" or eff == "" or type(proj_dir) ~= "string" or proj_dir == "" then
    return nil
  end
  local sep = (proj_dir:find("\\", 1, true) and not proj_dir:find("/", 1, true)) and "\\" or "/"
  local e, p = norm(eff), norm(proj_dir)
  local ce, cp = e, p
  if p:match("^%a:") then ce, cp = lower(e), lower(p) end

  local rel
  if ce == cp then
    rel = ""
  else
    local prefix = (sub(cp, -1) == "/") and cp or (cp .. "/")
    if sub(ce, 1, #prefix) ~= prefix then return nil end
    rel = sub(e, #prefix + 1)
  end

  local parts = {}
  for part in rel:gmatch("[^/]+") do parts[#parts + 1] = part end
  local last = parts[#parts]
  if last and #last > 12 and sub(last, -12) == " Audio Files" then
    parts[#parts] = nil
  end
  local base = table.concat(parts, sep)
  local user = M.safe_name(name) .. " Audio Files"
  if base == "" then return user, base end
  return base .. sep .. user, base
end

return M
