-- JBG_Collab — temporaneo.lua: progetto temporaneo del client (P7), funzioni pure.
-- Qui dentro non si chiama mai reaper.*: le funzioni del sistema arrivano come argomenti.
-- M.avanzi: Tiel-Coder (docs/compiti/C18b). Il resto: orchestratore.

local M = {}

M.SEGNO = "JBG_Collab_temporaneo.txt"

-- Separatore e percorso senza separatori finali ("/" e "C:\" restano come sono).
local function pulisci_percorso(path)
  local sep = (path:find("\\", 1, true) and not path:find("/", 1, true)) and "\\" or "/"
  while #path > 1 and path:sub(-1):match("[/\\]") and not path:match("^%a:[/\\]$") do
    path = path:sub(1, -2)
  end
  return sep, path
end
M._pulisci_percorso = pulisci_percorso

-- Cartella sopra `c` (nil = c è la radice).
local function sopra(c)
  if c == "/" or c:match("^%a:[/\\]?$") then return nil end
  local su = c:match("^(.*)[/\\][^/\\]*$")
  if su == nil then return nil end              -- percorso relativo di un pezzo solo
  if su == "" then return "/" end               -- "/a" → "/"
  if su:match("^%a:$") then return su .. c:sub(#su + 1, #su + 1) end -- "C:\a" → "C:\"
  return su
end
M._sopra = sopra

-- Vero se `path` o una cartella sopra contiene `.plastic` (dentro un workspace Gluon).
-- is_dir(p) → true se la cartella esiste.
function M.dentro_gluon(path, is_dir)
  if type(path) ~= "string" or path == "" then return false end
  local sep, c = pulisci_percorso(path)
  while c do
    local base = c:match("[/\\]$") and c or (c .. sep)
    if is_dir(base .. ".plastic") then return true end
    c = sopra(c)
  end
  return false
end

-- Legge un file "chiave=valore" (presa.txt, pulizia.txt): testo → tabella.
function M.leggi_kv(testo)
  local t = {}
  for k, v in tostring(testo or ""):gmatch("([%w_]+)=([^\r\n]*)") do t[k] = v end
  return t
end

-- Ultimo pezzo di un percorso (nome della cartella).
function M.nome(path)
  return (tostring(path or ""):gsub("[/\\]+$", ""):match("([^/\\]+)$")) or ""
end

function M.avanzi(radice, subdirs, file_exists)
    -- radice deve essere una stringa non vuota
    if type(radice) ~= "string" or radice == "" then
        return {}
    end
    -- togli i separatori finali da radice
    while radice:sub(-1) == "\\" or radice:sub(-1) == "/" do
        radice = radice:sub(1, -2)
    end
    -- separatore: "\" se radice contiene "\" e nessuna "/", altrimenti "/"
    local sep = "/"
    if radice:find("\\", 1, true) and not radice:find("/", 1, true) then
        sep = "\\"
    end
    -- raccogli i percorsi delle sessioni valide
    local tenuti = {}
    for _, nome in ipairs(subdirs(radice)) do
        -- salta i nomi che iniziano con "."
        if nome:sub(1, 1) ~= "." then
            local percorso = radice .. sep .. nome
            -- tiene il percorso se esiste il file di segnatura
            if file_exists(percorso .. sep .. M.SEGNO) then
                table.insert(tenuti, percorso)
            end
        end
    end
    -- ordina al contrario per nome: a parità di inizio la più nuova viene prima
    table.sort(tenuti, function(a, b)
        return a > b
    end)
    return tenuti
end

return M
