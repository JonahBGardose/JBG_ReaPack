-- avvio.lua — fa partire e fermare il sidecar Python da dentro REAPER (niente terminale).
-- Contratto: docs/PROTOCOL.md §1.3. Solo API native di REAPER.
--
-- Fatti provati in REAPER 7.84 su macOS: `reaper.ExecProcess(cmd, -1)` lancia il programma e torna subito;
-- gli argomenti fra virgolette doppie arrivano interi (anche con spazi); NON passa da una shell.

local M = {}

M.MIN_VERSION = 309 -- Python 3.9 (quello già presente sui Mac con gli strumenti Xcode)
M.DOWNLOAD_URL = "https://www.python.org/downloads/"

local function is_windows()
  return reaper.GetOS():match("^Win") ~= nil
end
M.is_windows = is_windows

local function q(s) return '"' .. tostring(s) .. '"' end

-- Prova un comando Python. Ritorna il percorso vero dell'eseguibile se è almeno MIN_VERSION, altrimenti nil.
-- `prefix` è già pronto per la riga di comando (es. '"/usr/bin/python3"' oppure 'py -3').
local PROBE = ' -c "import sys;print(sys.version_info[0]*100+sys.version_info[1]);print(sys.executable)"'
local function probe(prefix)
  local out = reaper.ExecProcess(prefix .. PROBE, 5000)
  if not out then return nil end
  local code, version, exe = out:match("^(%-?%d+)%s*[\r\n]+(%d+)%s*[\r\n]+([^\r\n]+)")
  if code ~= "0" or not version or tonumber(version) < M.MIN_VERSION then return nil end
  return exe
end

-- Guarda le sottocartelle di `base` e tiene quelle che sembrano un'installazione di Python 3:
--   "Python313", "Python313-32"   (installatore classico di python.org)
--   "pythoncore-3.14-64"          (il nuovo "Python Install Manager")
-- Ritorna i percorsi di python.exe, dal più nuovo al più vecchio (a 64 bit prima di quelli a 32).
-- `sep` = separatore delle cartelle ("\\" su Windows; nei test sul Mac si usa "/").
function M.python_dirs(base, sep)
  sep = sep or "\\"
  local found = {}
  if not base or base == "" then return {} end
  base = base:gsub("[/\\]+$", "")
  reaper.EnumerateSubdirectories(base, -1) -- -1 = rileggi la cartella (Python può essere appena stato installato)
  local i = 0
  while true do
    local name = reaper.EnumerateSubdirectories(base, i)
    if not name then break end
    local minor = name:match("^[Pp]ython3(%d+)") or name:match("^[Pp]ythoncore%-3%.(%d+)")
    if minor then
      found[#found + 1] = { minor = tonumber(minor), is32 = name:find("%-32") ~= nil,
        path = base .. sep .. name .. sep .. "python.exe" }
    end
    i = i + 1
  end
  table.sort(found, function(a, b)
    if a.minor ~= b.minor then return a.minor > b.minor end
    if a.is32 ~= b.is32 then return not a.is32 end
    return a.path < b.path
  end)
  local paths = {}
  for _, f in ipairs(found) do paths[#paths + 1] = f.path end
  return paths
end

-- Posti dove di solito sta Python, dal più nuovo al più vecchio.
local function candidates()
  local list = {}
  local os_name = reaper.GetOS()
  if is_windows() then
    -- Prima le cartelle vere: si controlla che il file esista, quindi è veloce e sicuro.
    -- Poi i comandi "py -3" e "python", che dipendono dal PATH (REAPER lo legge solo quando parte).
    local local_app = os.getenv("LOCALAPPDATA")
    local bases = {
      local_app and (local_app .. "\\Programs\\Python"), -- installatore classico, "solo per me"
      local_app and (local_app .. "\\Python"),           -- Python Install Manager
      os.getenv("ProgramFiles"),                         -- installatore classico, "per tutti gli utenti"
      os.getenv("ProgramFiles(x86)"),
      (os.getenv("SystemDrive") or "C:") .. "\\",        -- vecchie installazioni in C:\Python3xx
    }
    for k = 1, 5 do
      if bases[k] then
        for _, p in ipairs(M.python_dirs(bases[k])) do list[#list + 1] = p end
      end
    end
    list[#list + 1] = "py -3"   -- il "launcher" installato da python.org
    list[#list + 1] = "python"
  elseif os_name:match("^macOS") or os_name:match("^OSX") then
    for minor = 15, 9, -1 do
      list[#list + 1] = "/Library/Frameworks/Python.framework/Versions/3." .. minor .. "/bin/python3"
    end
    list[#list + 1] = "/opt/homebrew/bin/python3"
    list[#list + 1] = "/usr/local/bin/python3"
    -- /usr/bin/python3 esiste sempre, ma senza gli strumenti Xcode fa comparire una finestra
    -- "installa gli strumenti": lo si prova solo se gli strumenti ci sono davvero.
    if reaper.file_exists("/Library/Developer/CommandLineTools/usr/bin/python3") then
      list[#list + 1] = "/Library/Developer/CommandLineTools/usr/bin/python3"
    end
  else
    list[#list + 1] = "/usr/bin/python3"
    list[#list + 1] = "/usr/local/bin/python3"
  end
  return list
end

-- Cerca un Python adatto. `cached` = percorso trovato l'ultima volta (può essere "" o nil).
-- Ritorna il percorso dell'eseguibile, oppure nil se non c'è.
function M.find_python(cached)
  if cached and cached ~= "" and reaper.file_exists(cached) then
    local exe = probe(q(cached))
    if exe then return cached end
  end
  for _, c in ipairs(candidates()) do
    local absolute = c:find("[/\\]") ~= nil
    if not absolute then
      local exe = probe(c)
      if exe then return exe end
    elseif reaper.file_exists(c) then
      if probe(q(c)) then return c end
    end
  end
  return nil
end

-- Dove sta avvia.py: accanto agli script (installazione) oppure nella cartella sorella (cartella di sviluppo).
function M.find_sidecar(here)
  local tries = { here .. "sidecar/avvia.py", here .. "../sidecar/avvia.py" }
  for _, p in ipairs(tries) do
    if reaper.file_exists(p) then return p end
  end
  return nil
end

-- L'indirizzo finisce in una riga di comando: si accettano solo caratteri innocui.
function M.valid_host(s) return s ~= nil and s:match("^[%w%.%-:]+$") ~= nil end
-- Password (o codice) e nome della sessione viaggiano in un file, non nella riga di comando:
-- va bene tutto tranne i caratteri di controllo (a capo compresi). La password non può essere vuota.
function M.valid_code(s) return s ~= nil and s ~= "" and s:find("%c") == nil end
function M.valid_session(s) return s ~= nil and s:find("%c") == nil end
-- Un percorso che finisce fra virgolette nella riga di comando: niente virgolette né caratteri di controllo.
function M.valid_path(s) return type(s) == "string" and s ~= "" and s:find('[%c"]') == nil end

M.START_FILE = "sidecar_avvio.txt"
M.SESSIONS_FILE = "sessioni.txt"

-- Su Windows: pythonw.exe = stesso Python ma senza finestra nera.
local function quiet_python(py)
  if is_windows() then
    local w = py:gsub("[Pp]ython%.exe$", "pythonw.exe")
    if w ~= py and reaper.file_exists(w) then return w end
  end
  return py
end

-- Riga di comando per il sidecar. role = "host" oppure "join" (con ip e, se diversa dal solito, la porta).
-- Password e nome della sessione NON stanno qui: il sidecar li legge dal file di avvio (PROTOCOL §1.3b).
-- extra (solo join, P7): { temporaneo = cartella del progetto temporaneo, gluon = copia Gluon o nil }.
function M.command(py, script, io_dir, role, ip, port, extra)
  local cmd = q(quiet_python(py)) .. " " .. q(script) .. " "
  if role == "host" then
    cmd = cmd .. "host"
  else
    cmd = cmd .. "join " .. ip
    if port then cmd = cmd .. " --port " .. string.format("%d", port) end
    if extra and extra.temporaneo then cmd = cmd .. " --temporaneo " .. q(extra.temporaneo) end
    if extra and extra.gluon and extra.gluon ~= "" then cmd = cmd .. " --gluon " .. q(extra.gluon) end
  end
  return cmd .. " --avvio-file " .. q(io_dir .. "/" .. M.START_FILE) .. " --da-reaper --io " .. q(io_dir)
end

-- Fa partire il sidecar in sottofondo. Ritorna true, oppure false e il motivo.
-- host: code = password scelta ("" o nil = codice a caso), session = nome della sessione.
-- join: ip, code = password, port = porta dell'host (nil = quella solita).
function M.launch(py, script, io_dir, role, ip, code, session, port, extra)
  code = code or ""
  if extra then
    if not M.valid_path(extra.temporaneo) then return false, "Cartella temporanea non valida." end
    if extra.gluon and extra.gluon ~= "" and not M.valid_path(extra.gluon) then
      return false, "Cartella Gluon non valida."
    end
  end
  if role ~= "host" then
    if not M.valid_host(ip) then return false, "Indirizzo non valido." end
    if not M.valid_code(code) then return false, "Password non valida." end
    port = tonumber(port)
    if port and (port < 1 or port > 65535 or port ~= math.floor(port)) then return false, "Porta non valida." end
  else
    if code ~= "" and not M.valid_code(code) then return false, "Password non valida." end
    if session and not M.valid_session(session) then return false, "Nome della sessione non valido." end
  end
  reaper.RecursiveCreateDirectory(io_dir, 0)
  os.remove(io_dir .. "/sidecar_stop")
  os.remove(io_dir .. "/sidecar_info.txt")
  local f = io.open(io_dir .. "/" .. M.START_FILE, "wb")
  if not f then return false, "Non riesco a scrivere nella cartella di JBG_Collab." end
  f:write("codice=" .. code .. "\n")
  if role == "host" and session and session ~= "" then f:write("sessione=" .. session .. "\n") end
  f:close()
  local out = reaper.ExecProcess(M.command(py, script, io_dir, role, ip, port, extra), is_windows() and -2 or -1)
  if out == nil then
    os.remove(io_dir .. "/" .. M.START_FILE)
    return false, "REAPER non riesce a lanciare Python."
  end
  return true
end

-- Lancia la ricerca delle sessioni aperte sulla rete (dura circa 2 secondi, in sottofondo).
-- Il risultato arriva in <io>/sessioni.txt: si legge con M.read_sessions.
function M.search(py, script, io_dir)
  reaper.RecursiveCreateDirectory(io_dir, 0)
  os.remove(io_dir .. "/" .. M.SESSIONS_FILE)
  local cmd = q(quiet_python(py)) .. " " .. q(script) .. " cerca --io " .. q(io_dir)
  local out = reaper.ExecProcess(cmd, is_windows() and -2 or -1)
  if out == nil then return false, "REAPER non riesce a lanciare Python." end
  return true
end

-- Legge il risultato della ricerca. Ritorna nil se non è ancora pronto; altrimenti la lista delle sessioni
-- ({ip, port, busy, proto, name, session}) e, se la ricerca è fallita, il motivo come secondo valore.
function M.read_sessions(io_dir)
  local f = io.open(io_dir .. "/" .. M.SESSIONS_FILE, "rb")
  if not f then return nil end
  local data = f:read("a") or ""
  f:close()
  local list, done, err = {}, false, nil
  for row in data:gmatch("[^\r\n]+") do
    local ip, port, busy, proto, name, session = row:match("^s=([^|]*)|(%d+)|(%d)|(%d+)|([^|]*)|(.*)$")
    if ip and M.valid_host(ip) then
      list[#list + 1] = { ip = ip, port = tonumber(port), busy = busy == "1", proto = tonumber(proto),
        name = name, session = session }
    elseif row == "fatto=1" then
      done = true
    elseif row:sub(1, 7) == "errore=" then
      err = row:sub(8)
    end
  end
  if not done then return nil end
  return list, err
end

-- Legge sidecar_info.txt. Ritorna una tabella chiave → valore (vuota se il file non c'è).
function M.read_info(io_dir)
  local info = {}
  local f = io.open(io_dir .. "/sidecar_info.txt", "rb")
  if not f then return info end
  local data = f:read("a") or ""
  f:close()
  for k, v in data:gmatch("([%w_]+)=([^\r\n]*)") do info[k] = v end
  return info
end

-- Chiede al sidecar di chiudersi (lui guarda questo file ogni mezzo secondo).
function M.request_stop(io_dir)
  local f = io.open(io_dir .. "/sidecar_stop", "wb")
  if f then
    f:write("stop\n")
    f:close()
  end
end

-- Legge un file "chiave=valore". Ritorna una tabella (vuota se il file non c'è).
function M.read_kv(path)
  local t = {}
  local f = io.open(path, "rb")
  if not f then return t end
  local data = f:read("a") or ""
  f:close()
  for k, v in data:gmatch("([%w_]+)=([^\r\n]*)") do t[k] = v end
  return t
end

---------------------------------------------------------------------------
-- P7: presa del progetto dell'host e pulizia della cartella temporanea
---------------------------------------------------------------------------

M.PRESA_FILE = "presa.txt"
M.PULIZIA_FILE = "pulizia.txt"

-- Riga di comando per `prendi`. La password sta nel file di avvio, come per join.
function M.prendi_command(py, script, io_dir, ip, port, radice)
  local cmd = q(quiet_python(py)) .. " " .. q(script) .. " prendi " .. ip
  if port then cmd = cmd .. " --port " .. string.format("%d", port) end
  return cmd .. " --cartella " .. q(radice) .. " --avvio-file " .. q(io_dir .. "/" .. M.START_FILE)
    .. " --da-reaper --io " .. q(io_dir)
end

-- Fa partire in sottofondo la presa del progetto. Lo stato arriva in <io>/presa.txt (M.read_kv).
function M.prendi(py, script, io_dir, ip, code, port, radice)
  if not M.valid_host(ip) then return false, "Indirizzo non valido." end
  if not M.valid_code(code) then return false, "Password non valida." end
  if not M.valid_path(radice) then return false, "Cartella dei progetti temporanei non valida." end
  port = tonumber(port)
  if port and (port < 1 or port > 65535 or port ~= math.floor(port)) then return false, "Porta non valida." end
  reaper.RecursiveCreateDirectory(io_dir, 0)
  os.remove(io_dir .. "/" .. M.PRESA_FILE)
  local f = io.open(io_dir .. "/" .. M.START_FILE, "wb")
  if not f then return false, "Non riesco a scrivere nella cartella di JBG_Collab." end
  f:write("codice=" .. code .. "\n")
  f:close()
  local out = reaper.ExecProcess(M.prendi_command(py, script, io_dir, ip, port, radice), is_windows() and -2 or -1)
  if out == nil then
    os.remove(io_dir .. "/" .. M.START_FILE)
    return false, "REAPER non riesce a lanciare Python."
  end
  return true
end

-- Riga di comando per `pulisci` (prova = solo controllo e misura, non cancella).
function M.pulisci_command(py, script, io_dir, cartella, radice, prova)
  return q(quiet_python(py)) .. " " .. q(script) .. " pulisci --cartella " .. q(cartella) .. " --radice "
    .. q(radice) .. (prova and " --prova" or "") .. " --io " .. q(io_dir)
end

-- Fa partire in sottofondo il controllo (prova) o la cancellazione. Esito in <io>/pulizia.txt.
function M.pulisci(py, script, io_dir, cartella, radice, prova)
  if not M.valid_path(cartella) or not M.valid_path(radice) then return false, "Cartella non valida." end
  reaper.RecursiveCreateDirectory(io_dir, 0)
  os.remove(io_dir .. "/" .. M.PULIZIA_FILE)
  local out = reaper.ExecProcess(M.pulisci_command(py, script, io_dir, cartella, radice, prova),
    is_windows() and -2 or -1)
  if out == nil then return false, "REAPER non riesce a lanciare Python." end
  return true
end

-- Apre una pagina nel browser.
function M.open_url(url)
  if is_windows() then
    reaper.ExecProcess('cmd.exe /C start "" ' .. q(url), 5000)
  elseif reaper.GetOS():match("^macOS") or reaper.GetOS():match("^OSX") then
    reaper.ExecProcess("/usr/bin/open " .. q(url), 5000)
  else
    reaper.ExecProcess("/usr/bin/xdg-open " .. q(url), 5000)
  end
end

-- Percorso del registro del sidecar (accanto alla cartella io).
function M.log_path(io_dir)
  return (io_dir:gsub("[/\\][^/\\]+$", "")) .. "/sidecar.log"
end

return M
