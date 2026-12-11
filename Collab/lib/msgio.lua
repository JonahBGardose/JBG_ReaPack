-- JBG_Collab — msgio.lua
-- Scambio di messaggi a file fra l'agente (REAPER) e il sidecar (Python).
-- Contratto: docs/PROTOCOL.md §1 (cartella e formato) e §6 (firme).
--
--   IO/out/NNNNNNNN.msg    agente → sidecar (li scrive questo modulo)
--   IO/in/NNNNNNNN.msg     sidecar → agente (li legge questo modulo)
--   IO/agent_state.txt     scritto da qui      IO/sidecar_state.txt   scritto dal sidecar
--
-- Usa solo io/os/string/table (più math.random per l'epoch): funziona su macOS e Windows.
-- Se la variabile `reaper` esiste la usa per creare le cartelle e per elencare i file
-- da cancellare, ma il modulo funziona anche senza.

local M = {}

local ALIVE_SECONDS = 5      -- sidecar vivo = `alive` scritto negli ultimi 5 secondi
local SWEEP_DEFAULT = 500    -- numeri da cancellare se non c'è un vecchio agent_state.txt
local SWEEP_MARGIN = 200     -- quanti numeri oltre l'ultimo contatore noto
local SWEEP_MAX = 100000     -- tetto, per non bloccare REAPER se il vecchio stato è rovinato

local epoch_count = 0        -- rende l'epoch diverso anche fra due reset nello stesso istante

---------------------------------------------------------------------------
-- Piccoli aiuti sui file (sempre in modalità binaria: i fine riga non si toccano)
---------------------------------------------------------------------------

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("a")
  f:close()
  return data
end

local function write_file(path, data)
  local f, err = io.open(path, "wb")
  if not f then return false, err end
  local ok, werr = f:write(data)
  f:close()
  if not ok then return false, werr end
  return true
end

-- Scrive in modo sicuro: prima il file temporaneo, poi lo rinomina.
-- Chi legge non vede mai un file a metà.
-- Il vecchio file va tolto prima di rinominare (su Windows rename non sovrascrive).
local function write_atomic(path, tmp, data)
  local ok, err = write_file(tmp, data)
  if not ok then return false, err end
  os.remove(path)
  local rok, rerr = os.rename(tmp, path)
  if not rok then
    os.remove(tmp)
    return false, rerr
  end
  return true
end

local function msg_name(n)
  return string.format("%08d", n)
end

---------------------------------------------------------------------------
-- Formato dei messaggi (PROTOCOL §1.1)
---------------------------------------------------------------------------

-- Valore dell'intestazione: testo su una riga sola.
local function header_value(v)
  -- un numero intero scritto come decimale (12.0) diventa "12"
  if math.type(v) == "float" and v == math.floor(v) and v > -2 ^ 53 and v < 2 ^ 53 then
    v = math.tointeger(v) or v
  end
  return (tostring(v):gsub("[\r\n]", " "))
end

-- Costruisce il testo di un messaggio.
-- header: tabella chiave → valore, con `type` obbligatorio. Le chiavi sono fatte solo di a-z e _.
-- body: testo del corpo (può mancare).
-- `type` va sulla prima riga, le altre chiavi in ordine alfabetico; poi una riga vuota e il corpo.
function M.format(header, body)
  if type(header) ~= "table" or header.type == nil then
    error("msgio.format: manca 'type' nell'intestazione", 2)
  end
  local keys = {}
  for k in pairs(header) do
    if type(k) ~= "string" or not k:match("^[a-z_]+$") then
      error("msgio.format: chiave non valida: " .. tostring(k), 2)
    end
    if k ~= "type" then keys[#keys + 1] = k end
  end
  table.sort(keys)
  local parts = { "type=", header_value(header.type), "\n" }
  for _, k in ipairs(keys) do
    parts[#parts + 1] = k
    parts[#parts + 1] = "="
    parts[#parts + 1] = header_value(header[k])
    parts[#parts + 1] = "\n"
  end
  parts[#parts + 1] = "\n"
  if body ~= nil then parts[#parts + 1] = tostring(body) end
  return table.concat(parts)
end

-- Legge il testo di un messaggio. Ritorna header (tabella di stringhe) e body (stringa).
-- Se il testo non è un messaggio valido ritorna nil e una descrizione dell'errore.
-- L'intestazione finisce alla prima riga vuota; ogni riga si divide al primo "=".
-- Il corpo è tutto quello che segue, senza toccarlo.
function M.parse(data)
  if type(data) ~= "string" or data == "" then return nil, "messaggio vuoto" end
  local header = {}
  local first = true
  local body = ""
  local pos, len = 1, #data
  while pos <= len do
    local nl = data:find("\n", pos, true)
    local line = data:sub(pos, (nl or (len + 1)) - 1)
    pos = (nl or len) + 1
    if line:sub(-1) == "\r" then line = line:sub(1, -2) end
    if line == "" then
      -- riga vuota: da qui in poi è il corpo
      body = data:sub(pos)
      break
    end
    local eq = line:find("=", 1, true)
    if not eq then return nil, "riga senza '=': " .. line:sub(1, 60) end
    local key = line:sub(1, eq - 1)
    if first and key ~= "type" then return nil, "la prima riga non è type=..." end
    first = false
    header[key] = line:sub(eq + 1)
  end
  if header.type == nil then return nil, "manca type" end
  return header, body
end

---------------------------------------------------------------------------
-- Oggetto di scambio
---------------------------------------------------------------------------

local Link = {}
Link.__index = Link

local function new_epoch()
  epoch_count = epoch_count + 1
  return string.format("%x-%08x-%x-%x", os.time(), math.random(0, 0x7fffffff),
    math.floor(os.clock() * 1000000) % 0x100000000, epoch_count)
end

-- Crea le cartelle di scambio, se REAPER è disponibile. Altrimenti si assume che esistano.
local function make_dirs(self)
  local r = reaper
  if r and r.RecursiveCreateDirectory then
    r.RecursiveCreateDirectory(self.in_dir, 0)
    r.RecursiveCreateDirectory(self.out_dir, 0)
  end
end

-- Cancella i .msg/.tmp davvero presenti in una cartella (solo se c'è reaper.EnumerateFiles).
local function remove_listed(dir)
  local r = reaper
  if not (r and r.EnumerateFiles) then return end
  r.EnumerateFiles(dir, -1) -- fa rileggere la cartella (svuota la cache di REAPER)
  local names = {}
  local i = 0
  while true do
    local name = r.EnumerateFiles(dir, i)
    if not name then break end
    local low = name:lower()
    if low:sub(-4) == ".msg" or low:sub(-4) == ".tmp" then names[#names + 1] = name end
    i = i + 1
  end
  -- prima si raccolgono i nomi, poi si cancella: cancellare mentre si elenca sposta gli indici
  for _, name in ipairs(names) do os.remove(dir .. "/" .. name) end
  r.EnumerateFiles(dir, -1)
end

-- Crea l'oggetto di scambio sulla cartella io_dir. Non cancella niente: per partire puliti
-- chiamare :reset().
function M.new(io_dir)
  local dir = tostring(io_dir):gsub("[/\\]+$", "")
  local self = setmetatable({
    dir = dir,
    in_dir = dir .. "/in",
    out_dir = dir .. "/out",
    next_in = 1,
    next_out = 1,
    epoch = new_epoch(),
    sidecar_seen = nil, -- ultimo valore buono di `alive` letto da sidecar_state.txt
  }, Link)
  make_dirs(self)
  return self
end

-- Avvio dell'agente: cancella i vecchi messaggi, rimette i contatori a 1, crea un epoch
-- nuovo e scrive agent_state.txt (dall'epoch nuovo il sidecar capisce che si riparte).
function Link:reset()
  make_dirs(self)

  -- Lua da solo non sa elencare una cartella: si cancellano i numeri in una finestra
  -- attorno agli ultimi contatori noti (cancellare un file che non c'è non fa danni).
  local last = SWEEP_DEFAULT
  local old = read_file(self.dir .. "/agent_state.txt")
  if old then
    local a = tonumber(old:match("next_in=(%d+)")) or 0
    local b = tonumber(old:match("next_out=(%d+)")) or 0
    last = math.max(last, math.max(a, b) + SWEEP_MARGIN)
  end
  last = math.max(last, math.max(self.next_in, self.next_out) + SWEEP_MARGIN)
  if last > SWEEP_MAX then last = SWEEP_MAX end
  for n = 1, last do
    local name = msg_name(n)
    os.remove(self.in_dir .. "/" .. name .. ".msg")
    os.remove(self.in_dir .. "/" .. name .. ".tmp")
    os.remove(self.out_dir .. "/" .. name .. ".msg")
    os.remove(self.out_dir .. "/" .. name .. ".tmp")
  end
  -- In più, con REAPER, si cancella tutto quello che c'è davvero nelle due cartelle.
  remove_listed(self.in_dir)
  remove_listed(self.out_dir)

  self.next_in = 1
  self.next_out = 1
  self.epoch = new_epoch()
  return self:write_state()
end

-- Manda un messaggio al sidecar: scrive out/NNNNNNNN.tmp e poi lo rinomina in .msg.
-- Ritorna true, oppure false e l'errore (in quel caso il contatore non avanza).
function Link:send(header, body)
  local data = M.format(header, body)
  local base = self.out_dir .. "/" .. msg_name(self.next_out)
  local ok, err = write_atomic(base .. ".msg", base .. ".tmp", data)
  if not ok then return false, err end
  self.next_out = self.next_out + 1
  return true
end

-- Legge il prossimo messaggio del sidecar, se c'è: lo cancella, avanza il contatore
-- e ritorna header, body. Ritorna nil se il prossimo numero atteso non c'è ancora.
-- Un file illeggibile come messaggio viene consumato lo stesso: ritorna nil e l'errore.
function Link:poll()
  local path = self.in_dir .. "/" .. msg_name(self.next_in) .. ".msg"
  local data = read_file(path)
  if not data then return nil end
  os.remove(path)
  self.next_in = self.next_in + 1
  return M.parse(data)
end

-- Scrive agent_state.txt (PROTOCOL §1.2). Da chiamare circa una volta al secondo.
-- Ritorna true, oppure false e l'errore.
function Link:write_state()
  local data = string.format("epoch=%s\nnext_in=%d\nnext_out=%d\nalive=%d\n",
    self.epoch, self.next_in, self.next_out, os.time())
  local path = self.dir .. "/agent_state.txt"
  return write_atomic(path, path .. ".tmp", data)
end

-- True se il sidecar ha scritto `alive` negli ultimi 5 secondi.
-- Se il file manca o è scritto a metà vale l'ultimo valore buono letto.
function Link:sidecar_alive()
  local data = read_file(self.dir .. "/sidecar_state.txt")
  local t = data and tonumber(data:match("alive=(%d+)"))
  if t then self.sidecar_seen = t end
  if not self.sidecar_seen then return false end
  return math.abs(os.time() - self.sidecar_seen) <= ALIVE_SECONDS
end

return M
