-- installa.lua — aiuti puri per l'installatore (nessuna funzione reaper.*, nessun file).
-- Legge l'elenco degli script registrati in reaper-kb.ini e confronta percorsi.
local M = {}

-- Righe "SCR <numero> <sezione> <id> "<nome>" <percorso>" → { section, id, name, path }.
function M.kb_scripts(text)
  local list = {}
  if not text then return list end
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("\r$", "")
    local sec, id, name, rest = line:match('^SCR%s+%-?%d+%s+(%-?%d+)%s+(%S+)%s+"([^"]*)"%s+(.-)%s*$')
    if sec and rest ~= "" then
      local path = rest:match('^"([^"]*)"$') or (not rest:find('"', 1, true) and rest) or nil
      if path and path ~= "" then
        list[#list + 1] = { section = tonumber(sec), id = id, name = name, path = path }
      end
    end
  end
  return list
end

-- Percorso assoluto: "/...", "\...", oppure "C:\..." / "c:/...".
function M.full_path(path, scripts_dir)
  if path:match("^[/\\]") or path:match("^%a:[/\\]") then return path end
  return scripts_dir .. "/" .. path
end

-- Percorso uniforme per i confronti (Windows: senza maiuscole).
function M.norm(path, is_win)
  local p = path:gsub("\\", "/"):gsub("/+", "/")
  if #p > 1 then p = p:gsub("/$", "") end
  if is_win then p = p:lower() end
  return p
end

function M.same_path(a, b, is_win)
  return M.norm(a, is_win) == M.norm(b, is_win)
end

function M.base_name(path)
  return path:match("([^/\\]*)$")
end

return M
