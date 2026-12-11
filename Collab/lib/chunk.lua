-- JBG_Collab — chunk.lua
-- Funzioni sui "chunk" delle tracce (il testo che REAPER dà con GetTrackStateChunk).
-- Contratto: docs/PROTOCOL.md §2.
-- Sono funzioni pure su stringhe: qui dentro non si chiama mai reaper.*.

local M = {}

local byte, find, match, sub, gmatch = string.byte, string.find, string.match, string.sub, string.gmatch
local concat = table.concat

-- Blocchi che contengono una catena di effetti.
-- Le regole sulle finestre FX valgono solo per le righe figlie dirette di questi blocchi.
-- <CONTAINER è il "contenitore FX": dentro ha una catena sua, con le sue righe di finestra.
local FX_PARENTS = { FXCHAIN = true, FXCHAIN_REC = true, TAKEFX = true, CONTAINER = true }

---------------------------------------------------------------------------
-- Lettura riga per riga
---------------------------------------------------------------------------

-- Scorre il chunk una riga alla volta tenendo il conto dei blocchi aperti.
-- Una riga che inizia con "<" apre un blocco, una riga uguale a ">" lo chiude
-- (gli spazi a inizio riga non contano).
-- Per ogni riga chiama visit(kind, s, p, e, depth, parent, name):
--   kind   0 = riga normale, 1 = riga che apre un blocco, 2 = riga ">" che lo chiude
--   s      posizione del primo carattere della riga (spazi iniziali compresi)
--   p      posizione del primo carattere che non è uno spazio
--   e      posizione del "\n" che chiude la riga (o lunghezza+1 se è l'ultima senza "\n")
--   depth  quanti blocchi sono aperti attorno alla riga (le righe dentro <TRACK hanno 1).
--          Per le righe "<" e ">" è la profondità del blocco che le contiene.
--   parent nome del blocco che contiene la riga ("TRACK", "ITEM", "FXCHAIN", ...)
--   name   solo per kind 1 e 2: nome del blocco aperto o chiuso
-- Se visit ritorna true la lettura si ferma.
-- Non crea una stringa per ogni riga: passa solo le posizioni (i chunk possono essere di qualche MB).
local function scan(chunk, visit)
  local len = #chunk
  local stack, depth = {}, 0
  local s = 1
  while s <= len do
    local e = find(chunk, "\n", s, true) or (len + 1)
    -- salta spazi e tabulazioni a inizio riga
    local p = s
    local b = byte(chunk, p)
    while b == 32 or b == 9 do
      p = p + 1
      b = byte(chunk, p)
    end
    local stop
    if b == 60 then
      -- "<NOME ...": si apre un blocco
      local name = match(chunk, "^<(%S*)", p) or ""
      stop = visit(1, s, p, e, depth, stack[depth], name)
      depth = depth + 1
      stack[depth] = name
    else
      local closes = false
      if b == 62 then
        -- chiude solo se sulla riga c'è ">" e basta (tollera spazi o "\r" dopo)
        local q = p + 1
        local c = byte(chunk, q)
        while c == 32 or c == 9 or c == 13 do
          q = q + 1
          c = byte(chunk, q)
        end
        closes = (q == e)
      end
      if closes then
        local name = stack[depth]
        if depth > 0 then
          stack[depth] = nil
          depth = depth - 1
        end
        stop = visit(2, s, p, e, depth, stack[depth], name)
      else
        stop = visit(0, s, p, e, depth, stack[depth])
      end
    end
    if stop then return end
    s = e + 1
  end
end

-- Riscrive alcune righe del chunk e lascia tutto il resto identico, byte per byte.
-- choose(depth, parent) dice quali regole valgono in quel punto: una tabella
-- { CHIAVE = funzione(riga) } oppure nil (nessuna regola).
-- La funzione riceve la riga senza spazi iniziali e senza fine riga, e ritorna:
--   una stringa → la riga diventa quella;  false → la riga viene tolta;  nil → resta com'è.
-- Il risultato si costruisce a pezzi in una tabella (niente concatenazioni nel ciclo).
local function rewrite(chunk, choose)
  local out, n = {}, 0
  local seg = 1 -- inizio del pezzo non ancora copiato
  scan(chunk, function(kind, s, p, e, depth, parent)
    if kind ~= 0 then return end
    local rules = choose(depth, parent)
    if not rules then return end
    local key = match(chunk, "^(%S+)", p)
    local rule = key and rules[key]
    if not rule then return end
    -- fine del testo della riga (senza l'eventuale "\r")
    local ce = e - 1
    if byte(chunk, ce) == 13 then ce = ce - 1 end
    local line = sub(chunk, p, ce)
    local new = rule(line)
    if new == false then
      -- riga tolta, insieme al suo fine riga
      n = n + 1; out[n] = sub(chunk, seg, s - 1)
      seg = e + 1
    elseif new and new ~= line then
      -- riga cambiata: spazi iniziali e fine riga restano quelli di prima
      n = n + 1; out[n] = sub(chunk, seg, p - 1)
      n = n + 1; out[n] = new
      seg = ce + 1
    end
  end)
  if n == 0 then return chunk end
  n = n + 1; out[n] = sub(chunk, seg)
  return concat(out)
end

---------------------------------------------------------------------------
-- Campi di una riga "CHIAVE a b c"
---------------------------------------------------------------------------

-- Ritorna il campo numero idx (1 = il primo dopo la chiave), o nil se non c'è.
local function get_field(line, idx)
  local i = 0
  for tok in gmatch(line, "%S+") do
    if i == idx then return tok end
    i = i + 1
  end
  return nil
end

-- Ritorna la riga con il campo numero idx sostituito da value (nil se il campo non c'è).
local function set_field(line, idx, value)
  local i = 0
  for from, to in gmatch(line, "()%S+()") do
    if i == idx then
      return sub(line, 1, from - 1) .. value .. sub(line, to)
    end
    i = i + 1
  end
  return nil
end

-- Posizione dei valori personali dentro le loro righe
local SOLO_FIELD = 2   -- MUTESOLO mute SOLO ...
local RECARM_FIELD = 1 -- REC ARM input monitor ...

---------------------------------------------------------------------------
-- clean
---------------------------------------------------------------------------

-- Righe figlie dirette di <TRACK (profondità 1)
local CLEAN_TRACK = {
  MUTESOLO = function(line) return set_field(line, SOLO_FIELD, "0") end,
  REC = function(line) return set_field(line, RECARM_FIELD, "0") end,
  TRACKHEIGHT = function() return "TRACKHEIGHT 0 0 0 0 0 0 0" end,
  SHOWINMIX = function() return "SHOWINMIX 1 0.6667 0.5 1 0.5 0 0 0 0" end,
  BUSCOMP = function() return "BUSCOMP 0 0 0 0 0" end,
  -- icona della traccia: personale (lo script ci mette il quadratino dello stato, P19)
  TRACKIMGFN = function() return false end,
}

-- Righe figlie dirette di <ITEM
local CLEAN_ITEM = {
  SEL = function() return "SEL 0" end,
}

-- Righe figlie dirette di <FXCHAIN, <FXCHAIN_REC, <TAKEFX, <CONTAINER (stato delle finestre FX)
local CLEAN_FX = {
  SHOW = function() return "SHOW 0" end,
  LASTSEL = function() return "LASTSEL 0" end,
  DOCKED = function() return "DOCKED 0" end,
  WNDRECT = function() return false end,
  FLOAT = function() return "FLOATPOS 0 0 0 0" end,
  FLOATPOS = function() return "FLOATPOS 0 0 0 0" end,
}

-- Colore della traccia come valore personale (spunta "Colore personale" nella finestra).
-- Spento di base: il colore viaggia come tutto il resto.
M.personal_color = false
local NO_COLOR = "PEAKCOL 16576" -- il "nessun colore" di REAPER

local CLEAN_TRACK_COLOR = {}
for k, f in pairs(CLEAN_TRACK) do CLEAN_TRACK_COLOR[k] = f end
CLEAN_TRACK_COLOR.PEAKCOL = function() return NO_COLOR end

-- Blocchi envelope: <VOLENV2, <PANENV, <MUTEENV, <AUXVOLENV, <PARMENV, … (anche quelli dei take).
local function is_env(name)
  return name ~= nil and (find(name, "ENV%d*$") ~= nil)
end

-- Righe figlie dirette di un envelope: visibilità e altezza della lane sono personali
local CLEAN_ENV = {
  VIS = function() return "VIS 1 1 1" end,
  LANEHEIGHT = function() return "LANEHEIGHT 0 0" end,
}

local function clean_choose(depth, parent)
  if depth == 1 then return M.personal_color and CLEAN_TRACK_COLOR or CLEAN_TRACK end
  if parent == "ITEM" then return CLEAN_ITEM end
  if FX_PARENTS[parent] then return CLEAN_FX end
  if is_env(parent) then return CLEAN_ENV end
  return nil
end

-- Toglie gli envelope "vuoti": nessun punto, oppure un punto solo al tempo 0, e nessun
-- automation item. REAPER li crea quando si apre la lane di un'automazione che non c'era
-- (traccia, take o parametro FX) e li toglie quando la si richiude: aprirli è solo un modo
-- di guardare, quindi sono personali (P20). Un envelope con 2 o più punti è automazione vera.
function M.drop_empty_env(chunk)
  if not find(chunk, "ENV", 1, true) then return chunk end
  local out, n, seg = {}, 0, 1
  local env = nil -- envelope in cui sono: { s =, depth =, pts =, real = }
  scan(chunk, function(kind, s, p, e, depth, parent, name)
    if kind == 1 then
      if not env and is_env(name) then
        env = { s = s, depth = depth, pts = 0, real = false }
      elseif env then
        env.real = true -- blocco dentro l'envelope: non lo tocco
      end
    elseif kind == 2 then
      if env and depth == env.depth then
        if not env.real and env.pts <= 1 then
          n = n + 1; out[n] = sub(chunk, seg, env.s - 1)
          seg = e + 1
        end
        env = nil
      end
    elseif env and depth == env.depth + 1 then
      local key = match(chunk, "^(%S+)", p)
      if key == "PT" then
        env.pts = env.pts + 1
        local t = tonumber(match(chunk, "^PT%s+(%S+)", p))
        if t ~= 0 then env.real = true end
      elseif key == "POOLEDENVINST" then
        env.real = true
      end
    end
  end)
  if n == 0 then return chunk end
  n = n + 1; out[n] = sub(chunk, seg)
  return concat(out)
end

-- Toglie dal chunk i valori personali (solo, altezza, rec-arm, visibilità nel mixer,
-- cartella compressa, selezione item, finestre FX, visibilità e altezza delle lane envelope,
-- envelope vuoti, icona; il colore se M.personal_color). Regole: PROTOCOL §2.
-- Tutto il resto resta identico. Pulire due volte dà lo stesso risultato.
function M.clean(chunk)
  return M.drop_empty_env(rewrite(chunk, clean_choose))
end

---------------------------------------------------------------------------
-- keep_local
---------------------------------------------------------------------------

local LOCAL_KEYS = { TRACKHEIGHT = true, SHOWINMIX = true, BUSCOMP = true, MUTESOLO = true, REC = true,
  PEAKCOL = true }
local LOCAL_KEYS_COUNT = 6

-- Raccoglie le righe personali a profondità 1 di un chunk: { CHIAVE = riga }.
-- Si ferma appena le ha trovate tutte.
local function local_lines(chunk)
  local found, count = {}, 0
  scan(chunk, function(kind, s, p, e, depth)
    if kind ~= 0 or depth ~= 1 then return end
    local key = match(chunk, "^(%S+)", p)
    if key and LOCAL_KEYS[key] and not found[key] then
      local ce = e - 1
      if byte(chunk, ce) == 13 then ce = ce - 1 end
      found[key] = sub(chunk, p, ce)
      count = count + 1
      if count == LOCAL_KEYS_COUNT then return true end
    end
  end)
  return found
end

-- Ritorna `incoming` (chunk arrivato dal collega) con i valori personali presi da
-- `current` (chunk grezzo della traccia locale): righe TRACKHEIGHT, SHOWINMIX, BUSCOMP
-- intere, il campo solo di MUTESOLO e il campo rec-arm di REC.
-- Se `current` è nil, o una riga manca in `current`, resta quella di `incoming`.
function M.keep_local(incoming, current)
  if type(current) ~= "string" then return incoming end
  return M.keep_local_env(M.keep_local_track(incoming, current), current)
end

function M.keep_local_track(incoming, current)
  local mine = local_lines(current)
  if next(mine) == nil then return incoming end

  local rules = {}
  for _, key in ipairs({ "TRACKHEIGHT", "SHOWINMIX", "BUSCOMP" }) do
    local line = mine[key]
    if line then rules[key] = function() return line end end
  end
  local solo = mine.MUTESOLO and get_field(mine.MUTESOLO, SOLO_FIELD)
  if solo then
    rules.MUTESOLO = function(line) return set_field(line, SOLO_FIELD, solo) end
  end
  local arm = mine.REC and get_field(mine.REC, RECARM_FIELD)
  if arm then
    rules.REC = function(line) return set_field(line, RECARM_FIELD, arm) end
  end

  if M.personal_color and mine.PEAKCOL then
    local col = mine.PEAKCOL
    rules.PEAKCOL = function() return col end
  end

  return rewrite(incoming, function(depth)
    if depth == 1 then return rules end
    return nil
  end)
end

-- Scorre gli envelope di un chunk. Per ogni riga figlia diretta di un envelope chiama
-- visit(key, eguid, s, p, e): key = "riga di apertura#numero" (es. "<VOLENV2#1"), eguid = GUID
-- dell'envelope se la riga EGUID è già passata (in REAPER 7 viene subito dopo l'apertura).
local function scan_env(chunk, visit)
  local ctx = nil      -- envelope in cui sono
  local seen = {}      -- quante volte ho visto ogni riga di apertura
  scan(chunk, function(kind, s, p, e, depth, parent, name)
    if kind == 1 then
      if is_env(name) and not ctx then
        local ce = e - 1
        if byte(chunk, ce) == 13 then ce = ce - 1 end
        local open = match(sub(chunk, p, ce), "^(.-)%s*$")
        seen[open] = (seen[open] or 0) + 1
        ctx = { key = open .. "#" .. seen[open], depth = depth }
      end
    elseif kind == 2 then
      if ctx and depth == ctx.depth then ctx = nil end
    elseif ctx and depth == ctx.depth + 1 then
      local key = match(chunk, "^(%S+)", p)
      if key == "EGUID" then
        ctx.eguid = match(chunk, "^EGUID%s+(%S+)", p)
      else
        visit(ctx, key, s, p, e)
      end
    end
  end)
end

local ENV_LOCAL = { VIS = true, LANEHEIGHT = true }

-- Rimette in `incoming` visibilità e altezza delle lane envelope di `current`.
-- Ogni envelope si riconosce dal suo EGUID; senza EGUID dalla riga di apertura e dal numero d'ordine.
-- Un envelope che in `current` non c'è (automazione appena creata dal collega) arriva NASCOSTO:
-- la visualizzazione resta locale, altrimenti la sua lane si aprirebbe e sposterebbe le tracce.
-- `current` = "" → tutti gli envelope di `incoming` arrivano nascosti (traccia nuova del collega).
function M.keep_local_env(incoming, current)
  local lines = {}
  scan_env(current, function(ctx, key, s, p, e)
    if ENV_LOCAL[key] then
      local ce = e - 1
      if byte(current, ce) == 13 then ce = ce - 1 end
      local line = sub(current, p, ce)
      lines[ctx.key .. "|" .. key] = line
      if ctx.eguid then lines[ctx.eguid .. "|" .. key] = line end
    end
  end)

  local out, n, seg = {}, 0, 1
  scan_env(incoming, function(ctx, key, s, p, e)
    if not ENV_LOCAL[key] then return end
    local ce = e - 1
    if byte(incoming, ce) == 13 then ce = ce - 1 end
    local line = (ctx.eguid and lines[ctx.eguid .. "|" .. key]) or lines[ctx.key .. "|" .. key]
    if not line then
      -- envelope nuovo: lane nascosta (primo campo di VIS = 0), il resto com'è
      if key ~= "VIS" then return end
      line = set_field(sub(incoming, p, ce), 1, "0")
      if not line then return end
    end
    if sub(incoming, p, ce) == line then return end
    n = n + 1; out[n] = sub(incoming, seg, p - 1)
    n = n + 1; out[n] = line
    seg = ce + 1
  end)
  if n == 0 then return incoming end
  n = n + 1; out[n] = sub(incoming, seg)
  return concat(out)
end

-- Riga PEAKCOL (colore della traccia) di un chunk, o nil.
function M.color_line(chunk)
  if type(chunk) ~= "string" then return nil end
  return local_lines(chunk).PEAKCOL
end

-- Ritorna `clean` con la riga PEAKCOL sostituita da `col` (invariato se `col` è nil).
function M.with_color_line(clean, col)
  if not col then return clean end
  return rewrite(clean, function(depth)
    if depth == 1 then return { PEAKCOL = function() return col end } end
    return nil
  end)
end

-- Ritorna `clean` con la riga PEAKCOL (colore della traccia) presa da `raw`.
-- Serve con M.personal_color: per il confronto il colore è tolto, ma al collega va il colore vero.
function M.with_color(clean, raw)
  if type(raw) ~= "string" then return clean end
  local col = local_lines(raw).PEAKCOL
  if not col then return clean end
  return rewrite(clean, function(depth)
    if depth == 1 then return { PEAKCOL = function() return col end } end
    return nil
  end)
end

-- Mute e solo della traccia (riga MUTESOLO): due stringhe ("0"/"1", solo "0".."n"), o nil.
function M.mutesolo(chunk)
  if type(chunk) ~= "string" then return nil end
  local line = local_lines(chunk).MUTESOLO
  if not line then return nil end
  return get_field(line, 1), get_field(line, SOLO_FIELD)
end

-- Ritorna `clean` con il campo mute di MUTESOLO = `mute` (invariato se `mute` è nil).
-- Serve all'ascolto locale (P9): il mute locale non è una modifica della traccia.
function M.with_mute(clean, mute)
  if not mute then return clean end
  return rewrite(clean, function(depth)
    if depth == 1 then
      return { MUTESOLO = function(line) return set_field(line, 1, mute) or line end }
    end
    return nil
  end)
end

---------------------------------------------------------------------------
-- structure
---------------------------------------------------------------------------

-- Ritorna il chunk senza le righe interne dei blocchi plugin, cioè di ogni blocco
-- figlio diretto di <FXCHAIN / <FXCHAIN_REC / <TAKEFX (<VST, <AU, <JS, <CLAP, ...).
-- Un <CONTAINER dentro una catena viene svuotato per intero, come un plugin.
-- La riga che apre il blocco e il suo ">" restano.
-- Serve a capire se è cambiata la "forma" della traccia o solo i dati di un plugin.
function M.structure(chunk)
  local out, n = {}, 0
  local seg = 1          -- inizio del pezzo non ancora copiato
  local skip_from = nil  -- inizio delle righe da saltare (nil = non sto saltando)
  local skip_depth = nil -- profondità a cui si trova il blocco che sto svuotando
  scan(chunk, function(kind, s, p, e, depth, parent)
    if skip_from then
      -- sono dentro un blocco plugin: aspetto il ">" che lo chiude
      if kind == 2 and depth == skip_depth then
        if s > skip_from then
          n = n + 1; out[n] = sub(chunk, seg, skip_from - 1)
          seg = s
        end
        skip_from = nil
      end
    elseif kind == 1 and FX_PARENTS[parent] then
      skip_from = e + 1
      skip_depth = depth
    end
  end)
  if n == 0 then return chunk end
  n = n + 1; out[n] = sub(chunk, seg)
  return concat(out)
end

---------------------------------------------------------------------------
-- track_guid, track_name
---------------------------------------------------------------------------

-- Cerca la prima riga a profondità 1 che inizia con `key` e ritorna il testo dopo la chiave
-- (senza spazi attorno), oppure nil se la riga non c'è.
local function track_value(chunk, key)
  local value = nil
  scan(chunk, function(kind, s, p, e, depth)
    if kind ~= 0 or depth ~= 1 then return end
    if match(chunk, "^(%S+)", p) == key then
      local ce = e - 1
      if byte(chunk, ce) == 13 then ce = ce - 1 end
      value = match(sub(chunk, p + #key, ce), "^%s*(.-)%s*$")
      return true
    end
  end)
  return value
end

-- GUID della traccia dalla riga "TRACKID {…}" (con le graffe), o nil se non c'è.
function M.track_guid(chunk)
  local v = track_value(chunk, "TRACKID")
  return v and match(v, "^({[^{}%s]+})") or nil
end

-- Nome della traccia dalla riga "NAME ..." a profondità 1, senza virgolette.
-- NAME "Audio Stereo" → Audio Stereo;  NAME FX → FX;  NAME "" → stringa vuota.
-- REAPER usa "…" di norma, '…' se il nome contiene ", `…` se contiene tutti e due.
-- Se la riga NAME non c'è ritorna la stringa vuota.
function M.track_name(chunk)
  local v = track_value(chunk, "NAME")
  if not v then return "" end
  local q = sub(v, 1, 1)
  if (q == '"' or q == "'" or q == "`") and #v >= 2 and sub(v, -1) == q then
    return sub(v, 2, -2)
  end
  return v
end

---------------------------------------------------------------------------
-- replace_file (P22)
---------------------------------------------------------------------------

-- Percorso scritto fra le virgolette giuste (come fa REAPER).
local function quote_path(path)
  if not find(path, '"', 1, true) then return '"' .. path .. '"' end
  if not find(path, "'", 1, true) then return "'" .. path .. "'" end
  return "`" .. path .. "`"
end

-- Ritorna `chunk` con ogni riga FILE che punta a `from` (confronto esatto) che punta a `to`,
-- e quante righe sono cambiate. Il resto delle righe resta identico byte per byte.
function M.replace_file(chunk, from, to)
  if type(chunk) ~= "string" or from == nil or from == "" or to == nil then return chunk, 0 end
  local out, n, count = {}, 0, 0
  local pos, len = 1, #chunk
  while pos <= len do
    local e = find(chunk, "\n", pos, true)
    local stop = e or (len + 1)
    local ce = stop - 1
    if ce >= pos and byte(chunk, ce) == 13 then ce = ce - 1 end
    local line = sub(chunk, pos, ce)
    local new
    local ind, rest = match(line, "^([ \t]*)FILE[ \t]+(.*)$")
    if ind then
      local q = sub(rest, 1, 1)
      local path, tail
      if q == '"' or q == "'" or q == "`" then
        local close = find(rest, q, 2, true)
        if close then path, tail = sub(rest, 2, close - 1), sub(rest, close + 1) end
      else
        path, tail = match(rest, "^(%S+)(.*)$")
      end
      if path == from then
        new = ind .. "FILE " .. quote_path(to) .. tail
      end
    end
    if new then
      count = count + 1
      n = n + 1; out[n] = new
      n = n + 1; out[n] = sub(chunk, ce + 1, stop)
    else
      n = n + 1; out[n] = sub(chunk, pos, stop)
    end
    pos = stop + 1
  end
  if count == 0 then return chunk, 0 end
  return concat(out), count
end

return M
