-- JBG_Collab — core.lua
-- La logica dell'agente REAPER, senza finestra e senza defer.
-- Contratto: docs/PROTOCOL.md §1.4, §1.5, §2.1 e §6; comportamento: docs/SPEC.md §3 e §5.
--
--   local core = M.new({ proj=, io_dir=, chunk=, msgio=, tracks=, now=, rpp= })
--   core:start()             una volta, all'avvio
--   core:step()              un giro leggero, circa 30 volte al secondo
--   core:claim_selected()    Checkout delle tracce selezionate
--   core:release_selected()  Rilascio delle tracce selezionate
--   core:stop()              alla chiusura
--
-- Stato leggibile dalla finestra:
--   core.session     { state = "waiting"|"connected"|"lost", role = "", peer = "", name = "" }
--   core.me          il mio nome (lo dice il sidecar)
--   core.sidecar_ok  true se il sidecar è vivo
--   core.recording   true mentre REAPER registra
--   core.notices     ultimi avvisi { {time=, level=, text=}, ... } (il più nuovo in fondo)
--   core:rows()      tracce nell'ordine del progetto:
--                    { {guid=, name=, owner=, mine=, pending=, kind="mine"|"peer"|"free"|"wait"}, ... }
--
-- MANDATE FRA TRACCE (fatto verificato in REAPER 7.84): nel chunk di una traccia la riga
--   AUXRECV <n> ...
-- dice "ricevo dalla traccia numero n" (0 = la prima). È una POSIZIONE, non un GUID: se
-- l'ordine delle tracce cambia REAPER riscrive il numero, anche se la traccia non è stata
-- toccata. Per questo qui dentro la base di confronto tiene le mandate in forma "con GUID"
-- (AUXRECV {GUID} ...): così un riordino non sembra una modifica. Sul filo (messaggi) il
-- chunk resta quello di REAPER, con i numeri, come dice il contratto.

local M = {}

local reaper = reaper

local SCAN_MIN = 0.2      -- mai più di una scansione ogni 0,2 s
local SCAN_MAX = 3.0      -- e comunque una ogni 3 s
local STABLE = 1.0        -- un ritocco "solo FX" parte dopo 1 s che non cambia
local SETTLE_MAX = 10.0   -- tracce non mie: una modifica di forma senza punto di undo si annulla dopo 10 s
local STATE_EVERY = 1.0   -- agent_state.txt una volta al secondo
local ALIVE_EVERY = 0.5   -- ogni quanto si guarda se il sidecar è vivo
local RETRY_EVERY = 1.0   -- attesa prima di riprovare un rapporto completo fallito
local MAX_MSGS = 50       -- messaggi letti al massimo in un giro
local MAX_SECONDS = 0.05  -- tempo massimo speso a leggere messaggi in un giro
local MAX_NOTICES = 8

local Core = {}
Core.__index = Core

---------------------------------------------------------------------------
-- Mandate: da numero di traccia a GUID e ritorno
---------------------------------------------------------------------------

-- Riscrive le righe AUXRECV di un chunk (senza rientri, come lo dà REAPER).
-- Per ogni riga chiama fn(riferimento):
--   nil      → la riga resta com'è
--   false    → la riga viene tolta (con gli envelope <AUX...ENV che la seguono)
--   stringa  → nuovo riferimento
-- Le righe AUXRECV stanno tutte insieme nell'intestazione della traccia: si lavora solo lì.
-- Se non cambia niente ritorna la stessa stringa.
local function aux_rewrite(c, fn)
  local s = c:find("\nAUXRECV ", 1, true)
  if not s then return c end
  local out = { c:sub(1, s) }
  local pos, len = s + 1, #c
  local changed, drop, depth = false, false, 0
  while pos <= len do
    local nl = c:find("\n", pos, true) or len
    local line = c:sub(pos, nl)
    if depth > 0 then
      -- dentro un envelope della mandata
      if line:sub(1, 1) == "<" then
        depth = depth + 1
      elseif line:find("^>%s*$") then
        depth = depth - 1
      end
      if drop then changed = true else out[#out + 1] = line end
    else
      local ref, rest = line:match("^AUXRECV (%S+)(.*)$")
      if ref then
        local r = fn(ref)
        if r == false then
          drop, changed = true, true
        else
          drop = false
          if r ~= nil and r ~= ref then
            line = "AUXRECV " .. r .. rest
            changed = true
          end
          out[#out + 1] = line
        end
      elseif line:sub(1, 4) == "<AUX" then
        depth = 1
        if drop then changed = true else out[#out + 1] = line end
      else
        break -- finite le righe delle mandate
      end
    end
    pos = nl + 1
  end
  if not changed then return c end
  out[#out + 1] = c:sub(pos)
  return table.concat(out)
end

local function has_aux(c)
  return c:find("\nAUXRECV ", 1, true) ~= nil
end

-- numero → GUID (guid_at[numero] = GUID). Un numero senza traccia resta com'è.
local function aux_norm(c, guid_at)
  return aux_rewrite(c, function(ref)
    local n = tonumber(ref)
    if n then return guid_at[n] end
    return nil
  end)
end

-- GUID → numero (index_of[GUID] = numero). Se la traccia sorgente non c'è la mandata viene tolta.
local function aux_denorm(c, index_of)
  return aux_rewrite(c, function(ref)
    if ref:sub(1, 1) ~= "{" then return nil end
    local n = index_of[ref]
    if n == nil then return false end
    return tostring(n)
  end)
end

-- Toglie le mandate che arrivano da tracce che non esistono più.
local function aux_drop_missing(c, index_of)
  return aux_rewrite(c, function(ref)
    if ref:sub(1, 1) == "{" and index_of[ref] == nil then return false end
    return nil
  end)
end

-- Toglie le mandate che arrivano dalle tracce dell'insieme `set`.
local function aux_strip(c, set)
  return aux_rewrite(c, function(ref)
    if set[ref] then return false end
    return nil
  end)
end

---------------------------------------------------------------------------
-- Piccoli aiuti
---------------------------------------------------------------------------

local function split_guids(body)
  local out = {}
  for line in (body or ""):gmatch("[^\r\n]+") do
    local g = line:match("^%s*(.-)%s*$")
    if g ~= "" then out[#out + 1] = g end
  end
  return out
end

local function shown(name)
  if name == nil or name == "" then return "(senza nome)" end
  return name
end

-- Tabelle "numero ↔ GUID" da una lista di GUID nell'ordine del progetto.
local function make_maps(guids)
  local guid_at, index_of = {}, {}
  for i, g in ipairs(guids) do
    guid_at[i - 1] = g
    index_of[g] = i - 1
  end
  return { guid_at = guid_at, index_of = index_of, guids = guids }
end

local function maps_from_list(list)
  local guids = {}
  for i, t in ipairs(list) do guids[i] = t.guid end
  return make_maps(guids)
end

---------------------------------------------------------------------------
-- Creazione
---------------------------------------------------------------------------

function M.new(opts)
  assert(type(opts) == "table", "core.new: servono le opzioni")
  assert(opts.chunk and opts.msgio and opts.tracks, "core.new: mancano i moduli chunk/msgio/tracks")
  assert(opts.io_dir, "core.new: manca io_dir")
  local proj = opts.proj or 0
  local self = setmetatable({
    proj = proj,
    chunk = opts.chunk,
    tracks = opts.tracks,
    items = opts.items, -- facoltativo: senza, un item spostato su una traccia non mia viene solo tolto
    link = opts.msgio.new(opts.io_dir),
    now = opts.now or reaper.time_precise,
    play_state = opts.play_state or function() return reaper.GetPlayStateEx(proj) end,
    change_count = opts.change_count or function() return reaper.GetProjectStateChangeCount(proj) end,
    rpp = opts.rpp or "",
    -- facoltativo: audio_dir(me) prepara la cartella di registrazione dell'utente e ritorna la
    -- cartella base (relativa al progetto, "/" o "\\") da dire al sidecar, o nil
    audio_dir = opts.audio_dir,
    -- facoltativo: save_copy(file) salva una copia del progetto in `file` senza cambiare il
    -- progetto aperto (P7: la copia va al client). Ritorna true, oppure nil e il motivo.
    save_copy = opts.save_copy,
    -- facoltativo: cartella (assoluta, con "/" o "\\" in fondo) dei PNG di stato (P19)
    icon_dir = opts.icon_dir,

    -- stato per la finestra
    session = { state = "waiting", role = "", peer = "", name = "" },
    me = "",
    sidecar_ok = false,
    recording = false,
    notices = {},

    -- stato interno
    recs = {},          -- GUID → scheda della traccia (base di confronto e ultimo chunk visto)
    own = {},           -- GUID → { owner = nome o "", mine = true|false }
    pending = {},       -- GUID → true: checkout/rilascio chiesto, si aspetta `owner`
    order = {},         -- ultimo ordine noto delle tracce (lista di GUID)
    last_order = nil,   -- ordine (testo) all'ultimo invio o all'ultima applicazione
    queue = {},         -- messaggi arrivati durante la registrazione, da applicare allo stop
    pending_order = nil,-- ordine da applicare quando il progetto torna in primo piano
    need_full = false,  -- c'è da mandare il rapporto completo
    full_retry_at = 0,
    sidecar_gone = false, -- il sidecar ha detto `bye`
    gone_dirty = false, -- qualche traccia è sparita per davvero: controllare le mandate
    started = false,
    scan_now = false,
    rescan_at = nil,
    last_scan = -1e9,
    last_cc = nil,
    last_state = -1e9,
    last_alive = -1e9,
    last_ps = nil,
    view_rev = 0,
    view_cache = nil,
    view_cache_rev = -1,
    lm = {},            -- GUID → ascolto locale su una traccia non mia (P9)
    icons_rev = -1,     -- view_rev all'ultimo aggiornamento delle icone
  }, Core)
  return self
end

---------------------------------------------------------------------------
-- Avvisi e vista per la finestra
---------------------------------------------------------------------------

function Core:notice(level, text)
  text = tostring(text)
  local n = self.notices
  local stamp = os.date("%H:%M:%S")
  local last = n[#n]
  if last and last.text == text and last.level == level then
    last.time = stamp -- stesso avviso di prima: si aggiorna solo l'ora
    return
  end
  n[#n + 1] = { time = stamp, level = level, text = text }
  while #n > MAX_NOTICES do table.remove(n, 1) end
end

function Core:touch()
  self.view_rev = self.view_rev + 1
end

function Core:rows()
  if self.view_cache and self.view_cache_rev == self.view_rev then return self.view_cache end
  local out = {}
  for _, g in ipairs(self.order) do
    local rec = self.recs[g]
    if rec then
      local o = self.own[g]
      local mine = o ~= nil and o.mine == true
      local owner = o and o.owner or ""
      local pend = self.pending[g] == true
      local kind = "free"
      if pend then kind = "wait" elseif mine then kind = "mine" elseif owner ~= "" then kind = "peer" end
      local e = self.lm[g]
      out[#out + 1] = { guid = g, name = rec.name or "", owner = owner, mine = mine, pending = pend, kind = kind,
        solo = rec.solo == true, lmute = e ~= nil and e.mute == "1", altered = e ~= nil }
    end
  end
  self.view_cache, self.view_cache_rev = out, self.view_rev
  return out
end

---------------------------------------------------------------------------
-- Invio
---------------------------------------------------------------------------

-- Manda un messaggio. Ritorna true se è stato scritto. Un errore diventa un avviso.
function Core:send(header, body)
  if header.type == "track_state" and body and self.chunk.personal_color then
    -- "Colore personale": il colore è tolto solo per il confronto, al collega va quello vero
    local track = self.tracks.find(self.proj, header.guid)
    local raw = track and self.tracks.get_chunk(self.proj, track)
    if raw then body = self.chunk.with_color(body, raw) end
  end
  local ok, err = self.link:send(header, body)
  if not ok then
    self:notice("error", "Non riesco a scrivere un messaggio per il sidecar: " .. tostring(err))
    return false
  end
  return true
end

-- Accende o spegne "Colore personale". Le basi vengono rifatte con la regola nuova, così il
-- cambio da solo non sembra una modifica (niente invii, ripristini o checkout).
function Core:set_personal_color(on)
  on = on and true or false
  if self.chunk.personal_color == on then return end
  self.chunk.personal_color = on
  for _, rec in pairs(self.recs) do
    if rec.norm then
      if on then
        rec.norm = self.chunk.clean(rec.norm)
        rec.clean = rec.clean and self.chunk.clean(rec.clean)
      else
        local o = self.own[rec.guid]
        if rec.remote_col and not (o and o.mine) then
          -- traccia non mia: torna il colore arrivato dal collega (la scansione lo rimette)
          rec.norm = self.chunk.with_color_line(rec.norm, rec.remote_col)
          rec.clean = rec.clean and self.chunk.with_color_line(rec.clean, rec.remote_col)
          rec.recolor = true
        else
          rec.norm = self.chunk.with_color(rec.norm, rec.raw)
          rec.clean = rec.clean and self.chunk.with_color(rec.clean, rec.raw)
        end
      end
      rec.struct = nil
    end
    rec.raw = nil       -- al prossimo giro `see` rilegge e ripulisce con la regola nuova
    rec.cur_norm = nil
    rec.cur_struct = nil
  end
  self.scan_now = true
  self:touch()
end

-- Si può mandare qualcosa di propria iniziativa? (sidecar vivo e non ha detto bye)
function Core:can_send()
  return self.sidecar_ok and not self.sidecar_gone
end

---------------------------------------------------------------------------
-- Schede delle tracce
---------------------------------------------------------------------------

-- Struttura della base (calcolata solo quando serve).
function Core:base_struct(rec)
  if not rec.struct then rec.struct = self.chunk.structure(rec.norm) end
  return rec.struct
end

-- Fissa la base di una traccia: `clean` è il chunk pulito in forma REAPER (mandate con i numeri),
-- `norm` lo stesso con le mandate in forma GUID.
local function set_base(rec, clean, norm, struct)
  rec.clean = clean
  rec.norm = norm
  rec.struct = struct
  rec.fx_flag = false
end

-- Aggiorna la parte "adesso" della scheda dal chunk grezzo letto da REAPER.
-- Con `nomask` il mute e il colore locali (ascolto locale) NON si nascondono: serve quando
-- la base si rifà da REAPER subito dopo una scrittura, che ha rimesso i valori veri.
function Core:see(rec, raw, maps, now, nomask)
  if raw ~= rec.raw then
    rec.raw = raw
    rec.cur_clean = self.chunk.clean(raw)
    if self.lm[rec.guid] and not nomask and rec.norm then
      -- ascolto locale: per il confronto mute e colore sono quelli veri della base
      rec.cur_clean = self.chunk.with_mute(
        self.chunk.with_color_line(rec.cur_clean, self.chunk.color_line(rec.norm)), self:base_mute(rec))
    end
    rec.cur_aux = has_aux(rec.cur_clean)
    rec.cur_norm = nil
    local name = self.chunk.track_name(rec.cur_clean) or ""
    if name ~= rec.name then
      rec.name = name
      self:touch()
    end
  end
  if rec.cur_aux or rec.cur_norm == nil then
    local n = rec.cur_aux and aux_norm(rec.cur_clean, maps.guid_at) or rec.cur_clean
    if n ~= rec.cur_norm then
      rec.cur_norm = n
      rec.cur_struct = nil
      rec.changed_at = now
    end
  end
end

-- Confronta "adesso" con la base: "same", "data" (solo dati dei plugin) o "struct".
function Core:diff(rec)
  if rec.cur_norm == rec.norm then
    rec.cur_norm = rec.norm -- stessa stringa: una copia sola in memoria
    return "same"
  end
  if not rec.cur_struct then rec.cur_struct = self.chunk.structure(rec.cur_norm) end
  if rec.cur_struct == self:base_struct(rec) then return "data" end
  return "struct"
end

-- La base diventa lo stato di adesso.
local function rebase_to_current(rec)
  set_base(rec, rec.cur_clean, rec.cur_norm, rec.cur_struct)
end

-- Crea (o rifà) la scheda di una traccia con base = stato di adesso.
function Core:adopt(guid, raw, maps, now)
  local rec = self.recs[guid]
  if not rec then
    rec = { guid = guid, name = "" }
    self.recs[guid] = rec
    self:touch()
  end
  rec.raw = nil
  self:see(rec, raw, maps, now, true)
  rebase_to_current(rec)
  rec.raw = nil -- il prossimo `see` rilegge con le regole normali
  return rec
end

function Core:forget(guid)
  self.recs[guid] = nil
  self.own[guid] = nil
  self.pending[guid] = nil
  self.gone_dirty = true
  self:touch()
end

-- Allinea l'ordine noto a quello vero del progetto (dopo una modifica arrivata dal collega:
-- così la prossima scansione non la rimanda indietro come se fosse mia).
function Core:sync_order()
  local guids = self.tracks.guids(self.proj)
  self.order = guids
  self.last_order = table.concat(guids, "\n")
  self:touch()
  return make_maps(guids)
end

---------------------------------------------------------------------------
-- Ascolto locale (P9): mute e solo solo per me sulle tracce non mie
---------------------------------------------------------------------------
-- Una traccia del collega è "alterata" quando il suo mute qui è diverso da quello vero (la
-- base) oppure è in solo. Allora:
--   - self.lm[guid] = { mute = "0"|"1" (quello che voglio sentire), saved_col = riga PEAKCOL di prima }
--   - la traccia diventa ciano (solo qui, via API: niente undo, niente invio)
--   - nel confronto (see) mute e colore si prendono dalla base: per l'agente non è una modifica
-- Quando torna normale il colore di prima si rimette.

local LOCAL_RGB = { 77, 217, 242 } -- ciano (come nella finestra)

function Core:cyan_line()
  if not self.cyan then
    self.cyan = "PEAKCOL " .. (reaper.ColorToNative(LOCAL_RGB[1], LOCAL_RGB[2], LOCAL_RGB[3]) | 0x1000000)
  end
  return self.cyan
end

-- Mute vero (della base) di una traccia.
function Core:base_mute(rec)
  local m = self.chunk.mutesolo(rec.norm)
  return m or "0"
end

-- Scrive in REAPER mute e colore di una traccia passando dal chunk (così il chunk riletto
-- ha esattamente la riga PEAKCOL voluta). Ritorna la riga PEAKCOL riletta.
function Core:write_mute_color(track, mute, col)
  local raw = self.tracks.get_chunk(self.proj, track)
  if not raw then return nil end
  local c = self.chunk.with_mute(self.chunk.with_color_line(raw, col), mute)
  if c ~= raw then self.tracks.apply(self.proj, track, c) end
  return self.chunk.color_line(self.tracks.get_chunk(self.proj, track))
end

-- Toglie l'ascolto locale da una traccia: mute vero, solo spento, colore di prima.
function Core:clear_local(guid, track)
  local e = self.lm[guid]
  if not e then return end
  self.lm[guid] = nil
  local rec = self.recs[guid]
  track = track or self.tracks.find(self.proj, guid)
  if rec and rec.norm and track then
    self.tracks.set_solo(self.proj, track, false)
    local col = e.saved_col
    if not self.chunk.personal_color then col = self.chunk.color_line(rec.norm) or col end
    self:write_mute_color(track, self:base_mute(rec), col)
    rec.raw = nil
    rec.solo = false
  end
  self:touch()
end

function Core:clear_local_all()
  local list = {}
  for g in pairs(self.lm) do list[#list + 1] = g end
  for _, g in ipairs(list) do self:clear_local(g) end
end

-- Rimette mute locale e ciano su una traccia alterata (dopo che REAPER l'ha riscritta).
function Core:paint_local(rec, track)
  local e = self.lm[rec.guid]
  if not e or not track then return end
  e.cyan = self:write_mute_color(track, e.mute, self:cyan_line())
  rec.raw = nil
end

-- Guarda mute e solo di una traccia del collega e decide se è alterata. Da chiamare nella
-- scansione prima di `see`. Ritorna true se ha riscritto qualcosa (il chunk va riletto).
function Core:local_check(rec, track, raw)
  local mute, solo = self.chunk.mutesolo(raw)
  if not mute then return false end
  local soloed = solo ~= nil and solo ~= "0"
  if rec.solo ~= soloed then
    rec.solo = soloed
    self:touch()
  end
  local e = self.lm[rec.guid]
  local real = self:base_mute(rec)
  if e then
    if mute ~= e.mute then e.mute = mute; self:touch() end -- cliccato M in REAPER: vale come mute locale
    if e.mute == real and not soloed then
      self:clear_local(rec.guid, track)
      return true
    elseif self.chunk.color_line(raw) ~= e.cyan then
      self:paint_local(rec, track)
      return true
    end
  elseif mute ~= real or soloed then
    self.lm[rec.guid] = { mute = mute, saved_col = self.chunk.color_line(raw) }
    self:paint_local(rec, track)
    self:touch()
    return true
  end
  return false
end

-- Mute solo per me su una traccia non mia (dalla finestra).
function Core:set_local_mute(guid, on)
  local o = self.own[guid]
  local track = self.tracks.find(self.proj, guid)
  if not track or not self.recs[guid] or (o and o.mine) then return false end
  self.tracks.set_mute(self.proj, track, on)
  self.scan_now = true
  return true
end

-- Solo acceso/spento su una traccia (dalla finestra).
function Core:toggle_solo(guid)
  local rec = self.recs[guid]
  local track = self.tracks.find(self.proj, guid)
  if not track or not rec then return false end
  self.tracks.set_solo(self.proj, track, not rec.solo)
  rec.solo = not rec.solo
  self.scan_now = true
  self:touch()
  return true
end

---------------------------------------------------------------------------
-- Icone di stato (P19): un quadratino colorato nel pannello delle tracce
---------------------------------------------------------------------------
-- Le icone sono file PNG nostri in una cartella nostra (opts.icon_dir). Una traccia con
-- un'icona scelta dall'utente (fuori dalla nostra cartella) non si tocca.

function Core:icon_ok(path)
  return path == "" or path:sub(1, #self.icon_dir) == self.icon_dir
end

function Core:update_icons(remove)
  if not self.icon_dir or not self.tracks.set_icon then return end
  local kinds = {}
  if not remove then
    -- nome del file: tipo, poi _s se in solo, _m se col mute locale (es. "peer_s_m")
    for _, r in ipairs(self:rows()) do
      kinds[r.guid] = r.kind .. (r.solo and "_s" or "") .. (r.lmute and "_m" or "")
    end
  end
  for _, t in ipairs(self.tracks.handles(self.proj)) do
    local cur = self.tracks.get_icon(self.proj, t.track)
    if cur and self:icon_ok(cur) then
      local want = kinds[t.guid] and (self.icon_dir .. kinds[t.guid] .. ".png") or ""
      if want ~= cur then self.tracks.set_icon(self.proj, t.track, want) end
    end
  end
end

---------------------------------------------------------------------------
-- Rapporto completo
---------------------------------------------------------------------------

function Core:full_report(now)
  local list = self.tracks.list(self.proj)
  local maps = maps_from_list(list)
  local hello = { type = "agent_hello", rpp = self.rpp }
  if self.audio_dir and self.me ~= "" then
    local ok, base = pcall(self.audio_dir, self.me)
    if ok and type(base) == "string" then
      hello.audio = base:gsub("\\", "/")
    elseif not ok then
      self:notice("error", "Non riesco a preparare la cartella audio: " .. tostring(base))
    end
  end
  local okall = self:send(hello)
  self.recs = {}
  self.queue = {}
  self.pending_order = nil
  self.gone_dirty = false
  for _, t in ipairs(list) do
    if t.chunk then
      local rec = self:adopt(t.guid, t.chunk, maps, now)
      if not self:send({ type = "track_state", guid = t.guid, name = rec.name, mode = "initial" }, rec.norm) then
        okall = false
      end
    end
  end
  local text = table.concat(maps.guids, "\n")
  if not self:send({ type = "order" }, text .. "\n") then okall = false end
  if not self:send({ type = "full_done" }) then okall = false end
  self.order = maps.guids
  self.last_order = text
  self.last_scan = now
  self.last_cc = self.change_count()
  self.rescan_at = nil
  self:touch()
  if okall then
    self.need_full = false
  else
    self.need_full = true
    self.full_retry_at = now + RETRY_EVERY
  end
end

---------------------------------------------------------------------------
-- Scansione (PROTOCOL §2.1)
---------------------------------------------------------------------------

function Core:send_mine(rec)
  if not self:send({ type = "track_state", guid = rec.guid, name = rec.name, mode = "mine" }, rec.cur_norm) then
    return false
  end
  rebase_to_current(rec)
  return true
end

-- Rimette una traccia che esiste allo stato della base. Poi rilegge e la base diventa quello
-- che REAPER ha davvero (dopo una scrittura il chunk riletto è un po' diverso da quello scritto).
function Core:restore(rec, track, raw, maps, now)
  local base = aux_denorm(rec.norm, maps.index_of)
  local ok = self.tracks.apply(self.proj, track, self.chunk.keep_local(base, raw))
  local again = self.tracks.get_chunk(self.proj, track)
  if again then
    rec.raw = nil
    self:see(rec, again, maps, now, true)
    rebase_to_current(rec)
    rec.raw = nil
    self:paint_local(rec, track)
  end
  self:touch() -- la scrittura toglie l'icona: va rimessa
  return ok
end

-- Tracce sparite dal progetto. Ritorna true se ne ha ricreata qualcuna.
function Core:handle_missing(list, now)
  local present = {}
  for _, t in ipairs(list) do present[t.guid] = true end
  local missing = {}
  for guid in pairs(self.recs) do
    if not present[guid] then missing[#missing + 1] = guid end
  end
  if #missing == 0 then return false end

  -- nell'ordine in cui stavano, così ognuna ritrova il suo posto
  local old_pos = {}
  for i, g in ipairs(self.order) do old_pos[g] = i end
  table.sort(missing, function(a, b) return (old_pos[a] or 1e9) < (old_pos[b] or 1e9) end)

  local recreated = {}
  local any = false
  for _, guid in ipairs(missing) do
    local rec = self.recs[guid]
    local o = self.own[guid]
    if self.pending[guid] then
      -- checkout in attesa: si decide quando arriva `owner`
    elseif o and o.mine then
      if self:send({ type = "track_gone", guid = guid }) then self:forget(guid) end
    else
      -- del collega o libera: si rimette dov'era
      local after = ""
      local i = (old_pos[guid] or 1) - 1
      while i >= 1 do
        local g = self.order[i]
        if present[g] then after = g break end
        i = i - 1
      end
      -- numeri delle mandate come saranno DOPO l'inserimento
      local guids = self.tracks.guids(self.proj)
      local at = #guids + 1
      if after == "" then
        at = 1
      else
        for k, g in ipairs(guids) do
          if g == after then at = k + 1 break end
        end
      end
      table.insert(guids, at, guid)
      local maps = make_maps(guids)
      local track, err = self.tracks.create(self.proj, after, aux_denorm(rec.norm, maps.index_of))
      if track then
        any = true
        present[guid] = true
        recreated[guid] = true
        local raw = self.tracks.get_chunk(self.proj, track)
        if raw then
          rec.raw = nil
          self:see(rec, raw, maps, now)
          rebase_to_current(rec)
        end
        if o and o.owner ~= "" then
          self:send({ type = "violation", guid = guid, name = rec.name, kind = "delete" })
          self:notice("warn", "La traccia «" .. shown(rec.name) .. "» è di " .. o.owner
            .. ": non si può cancellare. L'ho rimessa.")
        else
          self:notice("warn", "La traccia «" .. shown(rec.name)
            .. "» è libera: per cancellarla fai prima Checkout. L'ho rimessa.")
        end
      else
        -- non si riesce a ricrearla: si smette di seguirla, per non riprovare all'infinito
        self:notice("error", "Non riesco a rimettere la traccia «" .. shown(rec.name) .. "»: " .. tostring(err))
        self:forget(guid)
      end
    end
  end

  if any then self:repair_receives(recreated, now) end
  return any
end

-- Cancellando una traccia REAPER toglie anche le mandate che partivano da lei. Dopo averla
-- ricreata si rimettono: solo sulle tracce che, a parte quelle mandate, sono uguali alla base.
function Core:repair_receives(recreated, now)
  local list = self.tracks.list(self.proj)
  local maps = maps_from_list(list)
  for _, t in ipairs(list) do
    local rec = self.recs[t.guid]
    if rec and t.chunk and not recreated[t.guid] and has_aux(rec.norm) then
      local stripped = aux_strip(rec.norm, recreated)
      if stripped ~= rec.norm then
        rec.raw = nil
        self:see(rec, t.chunk, maps, now)
        if rec.cur_norm == stripped then
          self:restore(rec, t.track, t.chunk, maps, now)
        end
      end
    end
  end
end

-- Si può già agire su una modifica di forma (ripristino, item rimesso, checkout automatico,
-- invio di una traccia mia)? Mentre si trascina un item REAPER lo sposta già da una traccia all'altra,
-- ma il punto di undo arriva solo quando si lascia il mouse: riscrivere il chunk a metà
-- trascinamento fa sparire l'item. Quindi si agisce solo in una scansione partita da un
-- cambio di GetProjectStateChangeCount (`settled`), oppure se la stessa modifica resta
-- ferma da SETTLE_MAX secondi.
function Core:struct_ready(rec, settled, now)
  if settled or rec.ready_once then
    rec.ready_once = nil
    rec.wait_norm, rec.wait_since = nil, nil
    return true
  end
  if rec.wait_norm ~= rec.cur_norm then
    rec.wait_norm, rec.wait_since = rec.cur_norm, now
    return false
  end
  return now - rec.wait_since >= SETTLE_MAX
end

-- Item trascinato da una traccia mia (o libera) su una traccia del collega (P16).
-- La traccia del collega torna com'era (l'item sparisce da lì) e l'item torna sulla traccia
-- di partenza, nella posizione di partenza. Ritorna true se ha cambiato qualcosa.
function Core:put_back_moved(list, maps, now, settled)
  local items = self.items
  if not items then return false end
  -- tracce del collega con una modifica di forma: quali item hanno in più rispetto alla base?
  local arrived = nil -- iguid → { rec, t }
  for _, t in ipairs(list) do
    local rec = t.chunk and self.recs[t.guid]
    local o = self.own[t.guid]
    if rec and o and not o.mine and o.owner ~= "" and not self.pending[t.guid] then
      self:see(rec, t.chunk, maps, now)
      if self:diff(rec) == "struct" and self:struct_ready(rec, settled, now) then
        local before = items.list(rec.norm)
        for iguid in pairs(items.list(rec.cur_norm)) do
          if not before[iguid] then
            arrived = arrived or {}
            arrived[iguid] = { rec = rec, t = t }
          end
        end
      end
    end
  end
  if not arrived then return false end

  -- da quale traccia (mia o libera) sono partiti?
  local changed = false
  for _, t in ipairs(list) do
    local rec = t.chunk and self.recs[t.guid]
    local o = self.own[t.guid]
    if rec and not (o and not o.mine and o.owner ~= "") and not self.pending[t.guid] then
      self:see(rec, t.chunk, maps, now)
      if rec.cur_norm ~= rec.norm then
        local had = items.list(rec.norm)
        local has = items.list(rec.cur_norm)
        for iguid, block in pairs(had) do
          local dst = arrived[iguid]
          if dst and not has[iguid] then
            -- prima la traccia del collega torna com'era (così l'item non esiste due volte)
            local peer = dst.rec
            if not peer.put_back_done then
              peer.put_back_done = true
              self:restore(peer, dst.t.track, dst.t.chunk, maps, now)
              self:send({ type = "violation", guid = peer.guid, name = peer.name, kind = "edit" })
            end
            -- poi l'item torna sulla traccia di partenza, con la posizione della base
            local raw = self.tracks.get_chunk(self.proj, t.track)
            local put = raw and items.insert(raw, block)
            if put and self.tracks.apply(self.proj, t.track, put) then
              t.chunk = self.tracks.get_chunk(self.proj, t.track)
              has[iguid] = true
              changed = true
              self:notice("warn", "La traccia «" .. shown(peer.name) .. "» è di "
                .. self.own[peer.guid].owner .. ": l'item è tornato su «" .. shown(rec.name) .. "».")
            end
          end
        end
      end
    end
  end
  for _, a in pairs(arrived) do a.rec.put_back_done = nil end
  return changed
end

function Core:scan(now, stopped, settled)
  if settled == nil then settled = true end
  local list = self.tracks.list(self.proj)
  if self:handle_missing(list, now) then
    list = self.tracks.list(self.proj)
  end
  if self.items and self:put_back_moved(list, maps_from_list(list), now, settled) then
    list = self.tracks.list(self.proj)
  end
  local maps = maps_from_list(list)

  -- una traccia è sparita per davvero: una mandata che arrivava da lei non è una differenza
  if self.gone_dirty then
    self.gone_dirty = false
    for _, rec in pairs(self.recs) do
      if has_aux(rec.norm) then
        local n = aux_drop_missing(rec.norm, maps.index_of)
        if n ~= rec.norm then
          rec.norm = n
          rec.struct = nil
        end
      end
    end
  end

  -- ordine: prima dei chunk, perché i numeri delle mandate valgono per l'ordine nuovo
  local text = table.concat(maps.guids, "\n")
  if text ~= self.last_order then
    if self:send({ type = "order" }, text .. "\n") then self.last_order = text end
  end
  self.order = maps.guids
  self:touch()

  local rescan = nil
  for _, t in ipairs(list) do
    if t.chunk then
      local guid = t.guid
      local rec = self.recs[guid]
      if not rec then
        -- traccia mai vista: è nuova, creata qui
        local clean = self.chunk.clean(t.chunk)
        local name = self.chunk.track_name(clean) or ""
        if self:send({ type = "track_state", guid = guid, name = name, mode = "new" }, aux_norm(clean, maps.guid_at)) then
          self:adopt(guid, t.chunk, maps, now)
          self.pending[guid] = true
        end
      else
        local o = self.own[guid]
        local wrote = false
        if o and o.owner ~= "" and not o.mine and not self.pending[guid] then
          wrote = self:local_check(rec, t.track, t.chunk)
        elseif self.lm[guid] then
          self:clear_local(guid, t.track)
          wrote = true
        end
        if wrote then t.chunk = self.tracks.get_chunk(self.proj, t.track) or t.chunk end
        self:see(rec, t.chunk, maps, now)
        if rec.recolor and not self.pending[guid] and not (o and o.mine) then
          -- "Colore personale" spento: la traccia riprende il colore del collega, senza avvisi
          rec.recolor = nil
          if self:diff(rec) ~= "same" then self:restore(rec, t.track, t.chunk, maps, now) end
        end
        if self.pending[guid] then
          -- checkout in attesa: niente finché non arriva `owner`
        elseif o and o.mine then
          local d = self:diff(rec)
          if d == "struct" then
            -- a metà trascinamento la base deve ancora avere l'item (serve a put_back_moved)
            if self:struct_ready(rec, settled, now) then self:send_mine(rec) end
          elseif d == "data" then
            if stopped and now - rec.changed_at >= STABLE then
              self:send_mine(rec)
            elseif stopped then
              local t2 = rec.changed_at + STABLE
              if not rescan or t2 < rescan then rescan = t2 end
            end
          end
        elseif o and o.owner ~= "" then
          local d = self:diff(rec)
          if d == "struct" and not self:struct_ready(rec, settled, now) then
            -- forse un trascinamento ancora in corso: si decide più avanti
          elseif d == "struct" then
            self:restore(rec, t.track, t.chunk, maps, now)
            self:send({ type = "violation", guid = guid, name = rec.name, kind = "edit" })
            self:notice("warn", "La traccia «" .. shown(rec.name) .. "» è di " .. o.owner
              .. ": la tua modifica è stata annullata.")
          elseif d == "data" and not rec.fx_flag then
            rec.fx_flag = true
            self:send({ type = "violation", guid = guid, name = rec.name, kind = "fx" })
          end
        else
          if self:diff(rec) == "struct" and self:struct_ready(rec, settled, now) then
            -- traccia libera modificata: checkout automatico. La base NON cambia: se il
            -- checkout viene dato la prossima scansione manda le differenze come "mia",
            -- se viene negato la traccia torna alla base.
            if self:send({ type = "track_state", guid = guid, name = rec.name, mode = "claim" }, rec.cur_norm) then
              self.pending[guid] = true
              self:touch()
            end
          end
        end
      end
    end
  end
  self.rescan_at = rescan
end

---------------------------------------------------------------------------
-- Messaggi in arrivo (PROTOCOL §1.5)
---------------------------------------------------------------------------

local handlers = {}

function handlers.sidecar_hello(self, h)
  self:clear_local_all() -- prima del rapporto completo: al collega vanno i valori veri
  self.me = h.me or ""
  self.own = {}
  self.pending = {}
  self.queue = {}
  self.pending_order = nil
  self.sidecar_gone = false
  self.sidecar_ok = true
  self.need_full = true
  self.full_retry_at = 0
  self:touch()
end

function handlers.session(self, h)
  self.session = { state = h.state or "waiting", role = h.role or "", peer = h.peer or "", name = h.name or "" }
end

function handlers.owner(self, h)
  local guid = h.guid
  if not guid or guid == "" then return end
  local was_pending = self.pending[guid]
  self.own[guid] = { owner = h.owner or "", mine = h.mine == "1" }
  self.pending[guid] = nil
  if self.lm[guid] and (h.mine == "1" or (h.owner or "") == "") then self:clear_local(guid) end
  local rec = self.recs[guid]
  if rec then
    rec.fx_flag = false
    -- risposta a un checkout chiesto da una modifica già finita: si manda (o ripristina) subito
    rec.ready_once = was_pending or nil
  end
  self.scan_now = true
  self:touch()
end

function handlers.notice(self, h)
  local level = h.level
  if level ~= "info" and level ~= "warn" and level ~= "error" then level = "info" end
  self:notice(level, h.text or "")
end

function handlers.bye(self)
  self:clear_local_all()
  self.sidecar_gone = true
  -- sessione finita: nessuna traccia è più di qualcuno (la proprietà vive solo nel sidecar)
  self.own = {}
  self.pending = {}
  self.session = { state = "waiting", role = "", peer = "", name = "" }
  self:touch()
  self:notice("info", "Il sidecar si è fermato.")
end

function handlers.track_state(self, h, body, now)
  local guid = h.guid or ""
  local rev = h.rev or ""
  local function reply(ok, clean)
    self:send({ type = "applied", guid = guid, rev = rev, ok = ok and "1" or "0" }, ok and clean or nil)
  end
  if guid == "" or self.chunk.track_guid(body) ~= guid then
    self:notice("error", "Arrivata una traccia con dati non validi: non applicata.")
    reply(false)
    return
  end
  local proj = self.proj
  local track = self.tracks.find(proj, guid)
  local ok, created = false, false
  if track then
    -- sul filo le mandate sono "AUXRECV {GUID}": qui tornano numeri secondo l'ordine locale
    local here = make_maps(self.tracks.guids(proj))
    ok = self.tracks.apply(proj, track,
      self.chunk.keep_local(aux_denorm(body, here.index_of), self.tracks.get_chunk(proj, track)))
  else
    local err
    -- prima la traccia senza mandate (i numeri cambiano quando la inserisco), poi le mandate
    track, err = self.tracks.create(proj, h.after or "", aux_denorm(body, {}))
    ok = track ~= nil
    created = ok
    if ok and has_aux(body) then
      local here = make_maps(self.tracks.guids(proj))
      ok = self.tracks.apply(proj, track, aux_denorm(body, here.index_of))
    end
    if not ok then
      self:notice("error", "Non riesco a creare la traccia arrivata dal collega: " .. tostring(err))
    end
  end
  local rec
  if track then
    -- la base si rilegge sempre da REAPER, mai dal chunk ricevuto
    local maps = created and self:sync_order() or make_maps(self.tracks.guids(proj))
    local raw = self.tracks.get_chunk(proj, track)
    if raw then rec = self:adopt(guid, raw, maps, now) end
    -- colore deciso dal collega: serve quando si spegne "Colore personale"
    if rec then
      rec.remote_col = self.chunk.color_line(body)
      self:paint_local(rec, track) -- ascolto locale: mute e ciano tornano sopra i valori nuovi
    end
  end
  if ok then
    -- il nome del proprietario serve alla finestra; "è mia" lo decide solo il messaggio `owner`
    local o = self.own[guid]
    local owner = h.owner or ""
    if not o then
      self.own[guid] = { owner = owner, mine = false }
    elseif o.owner ~= owner then
      o.owner = owner
      o.mine = false
    end
    self:touch()
  elseif track and not created then
    self:notice("error", "REAPER ha rifiutato l'aggiornamento della traccia «"
      .. shown(rec and rec.name) .. "».")
  end
  reply(ok and rec ~= nil, rec and rec.norm)
end

function handlers.track_remove(self, h)
  local guid = h.guid or ""
  local track = self.tracks.find(self.proj, guid)
  if track then self.tracks.delete(self.proj, track) end
  if self.recs[guid] or track then
    self:forget(guid)
    self:sync_order()
  end
end

function handlers.order(self, _, body)
  local guids = split_guids(body)
  local ok, why = self.tracks.reorder(self.proj, guids)
  if ok then
    self.pending_order = nil
    self:sync_order()
  elseif why == "inactive" then
    -- REAPER riordina solo il progetto in primo piano: si riprova quando ci torna
    self.pending_order = guids
    self:notice("info", "Il collega ha cambiato l'ordine delle tracce: lo applico quando torni su questo progetto.")
  else
    self:notice("error", "Non riesco a riordinare le tracce: " .. tostring(why))
    self:sync_order()
  end
end

function handlers.resend(self, h, _, now)
  local guid = h.guid or ""
  local rec = self.recs[guid]
  local track = self.tracks.find(self.proj, guid)
  if not rec or not track then return end
  local raw = self.tracks.get_chunk(self.proj, track)
  if not raw then return end
  local maps = make_maps(self.tracks.guids(self.proj))
  local o = self.own[guid]
  if o and o.mine and not self.pending[guid] then
    -- traccia mia: parte lo stato di adesso, che diventa la base
    self:see(rec, raw, maps, now)
    self:send_mine(rec)
  else
    -- traccia non mia: parte l'ultimo stato buono (la base), non i miei ritocchi locali
    self:send({ type = "track_state", guid = guid, name = self.chunk.track_name(rec.norm) or rec.name, mode = "mine" },
      rec.norm)
  end
end

-- P7: il sidecar dell'host chiede una copia del progetto per il client (PROTOCOL §1.5).
-- Non tocca le tracce: si fa anche durante la registrazione.
function handlers.copy_request(self, h)
  local id, file = h.id or "", h.file or ""
  local ok, err = false, "copia non disponibile"
  if file == "" then
    err = "manca il nome del file"
  elseif self.save_copy then
    local fine, res, why = pcall(self.save_copy, file)
    if not fine then
      err = tostring(res)
    elseif res then
      ok, err = true, nil
    else
      err = why or "copia non riuscita"
    end
  end
  self:send({ type = "copy_done", id = id, ok = ok and "1" or "0", error = err or "" })
end

-- P22: un file audio di una mia traccia è stato copiato in "Shared Audio Files": le righe FILE
-- che puntano al vecchio file (scritto in assoluto o relativo al progetto) puntano al nuovo.
-- La traccia cambia e parte subito verso il collega.
function handlers.media_move(self, h)
  local guid, to = h.guid or "", h.to or ""
  local o = self.own[guid]
  local rec = self.recs[guid]
  local track = self.tracks.find(self.proj, guid)
  if to == "" or not rec or not track or not (o and o.mine) or self.pending[guid] then return end
  local raw = self.tracks.get_chunk(self.proj, track)
  if not raw then return end
  local c, total = raw, 0
  local seen = {}
  for _, from in ipairs({ h.from or "", h.from_rel or "", ((h.from_rel or ""):gsub("/", "\\")) }) do
    if from ~= "" and not seen[from] then
      seen[from] = true
      local n
      c, n = self.chunk.replace_file(c, from, to)
      total = total + n
    end
  end
  if total == 0 then return end
  if self.tracks.apply(self.proj, track, c) then
    rec.ready_once = true
    self.scan_now = true
    self:notice("info", "Traccia «" .. shown(rec.name) .. "»: il file audio ora sta in Shared Audio Files.")
  end
end

-- P22: è arrivata una versione nuova di un file in "Shared Audio Files" (`new` accanto a `file`).
-- Tutti i file del progetto vanno offline (così nessuno li tiene aperti, anche su Windows), il
-- file si sostituisce, poi tornano online e REAPER rilegge quello nuovo.
-- (Fatto verificato in REAPER 7.84: rimettere il chunk o una sorgente nuova NON rilegge il file;
-- le azioni 40100/40101 sì, e lasciano due punti di undo.)
function handlers.media_swap(self, h)
  local file, new = h.file or "", h.new or ""
  local ok, err = false, "dati mancanti"
  if file ~= "" and new ~= "" then
    reaper.Main_OnCommandEx(40100, 0, self.proj) -- media offline
    os.remove(file)
    ok, err = os.rename(new, file)
    reaper.Main_OnCommandEx(40101, 0, self.proj) -- media online
    if ok then err = nil else os.remove(new) end
  end
  self:send({ type = "media_swapped", file = file, ok = ok and "1" or "0", error = err or "" })
  if ok then
    self:notice("info", "File audio condiviso aggiornato: " .. (file:match("([^/\\]+)$") or file))
  end
end

-- Messaggi che toccano le tracce: durante la registrazione aspettano lo stop.
local WAITS_FOR_STOP = { track_state = true, track_remove = true, order = true, resend = true,
  media_move = true, media_swap = true }

-- Mette in coda un messaggio arrivato mentre si registra. Per `track_state` e `resend` vale
-- l'ultimo per GUID, per `order` vale l'ultimo.
function Core:enqueue(h, body)
  local q = self.queue
  local t = h.type
  for i = #q, 1, -1 do
    local e = q[i]
    if e.h.type == t and (t == "order" or ((t == "track_state" or t == "resend") and e.h.guid == h.guid)) then
      table.remove(q, i)
    end
  end
  q[#q + 1] = { h = h, body = body }
end

function Core:handle(h, body, now)
  local fn = handlers[h.type]
  if not fn then
    self:notice("warn", "Messaggio sconosciuto dal sidecar: " .. tostring(h.type))
    return
  end
  if self.recording and WAITS_FOR_STOP[h.type] then
    self:enqueue(h, body)
    return
  end
  fn(self, h, body, now)
end

-- Esegue una funzione senza che un errore Lua fermi il giro: l'errore diventa un avviso.
function Core:guard(what, fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then
    self:notice("error", "Errore interno (" .. what .. "): " .. tostring(err))
  end
  return ok
end

---------------------------------------------------------------------------
-- Ciclo
---------------------------------------------------------------------------

function Core:start()
  local now = self.now()
  self.link:reset()
  self.last_state = now
  self.started = true
  self.need_full = true
  self.full_retry_at = 0
  self.sidecar_ok = self.link:sidecar_alive()
  self.last_alive = now
  local ps = self.play_state()
  self.last_ps = ps
  self.recording = (ps & 4) ~= 0
  if not self.recording then
    self:guard("rapporto completo", self.full_report, self, now)
  end
end

function Core:step()
  if not self.started then return end
  local now = self.now()

  -- 1. agent_state.txt una volta al secondo
  if now - self.last_state >= STATE_EVERY then
    self.last_state = now
    self.link:write_state()
  end

  -- 2. il sidecar è vivo?
  if now - self.last_alive >= ALIVE_EVERY then
    self.last_alive = now
    local alive = self.link:sidecar_alive()
    if alive ~= self.sidecar_ok then
      self.sidecar_ok = alive
      if alive then self.scan_now = true end
    end
  end

  -- 3. registrazione / play
  local ps = self.play_state()
  if ps ~= self.last_ps then
    self.last_ps = ps
    self.scan_now = true
  end
  self.recording = (ps & 4) ~= 0
  local stopped = (ps & 1) == 0 and not self.recording

  -- 4. messaggi in arrivo: tutti quelli pronti (con un tetto per non bloccare REAPER)
  local t0 = os.clock()
  for _ = 1, MAX_MSGS do
    local h, body = self.link:poll()
    if h then
      self:guard("messaggio " .. tostring(h.type), self.handle, self, h, body, now)
    elseif body then
      self:notice("warn", "Messaggio illeggibile dal sidecar: " .. tostring(body))
    else
      break
    end
    if os.clock() - t0 > MAX_SECONDS then break end
  end

  -- icone di stato: quando cambia la vista (anche durante la registrazione: è solo grafica)
  if self.icons_rev ~= self.view_rev or now - (self.icons_at or -1e9) >= SCAN_MAX then
    self.icons_rev = self.view_rev
    self.icons_at = now
    self:guard("icone", self.update_icons, self)
  end

  if self.recording then return end

  -- 5. finita la registrazione: si applica quello che aspettava, nell'ordine di arrivo
  if #self.queue > 0 then
    local q = self.queue
    self.queue = {}
    for _, e in ipairs(q) do
      self:guard("messaggio " .. tostring(e.h.type), self.handle, self, e.h, e.body, now)
    end
  end
  if self.pending_order and self.tracks.is_active(self.proj) then
    local guids = self.pending_order
    self.pending_order = nil
    self:guard("ordine", handlers.order, self, {}, table.concat(guids, "\n"))
  end

  -- 6. rapporto completo (all'avvio e dopo ogni sidecar_hello)
  if self.need_full then
    if now >= self.full_retry_at then
      self:guard("rapporto completo", self.full_report, self, now)
    end
    return
  end

  -- 7. scansione delle tracce
  if not self:can_send() then return end
  local cc = self.change_count()
  local since = now - self.last_scan
  local due = since >= SCAN_MAX
    or ((cc ~= self.last_cc or self.scan_now) and since >= SCAN_MIN)
    or (self.rescan_at ~= nil and now >= self.rescan_at and since >= SCAN_MIN)
  if due then
    -- c'è stato un punto di undo dall'ultima scansione? (il trascinamento è finito)
    local settled = self.last_cc == nil or cc ~= self.last_cc
    self.last_scan = now
    self.last_cc = cc
    self.scan_now = false
    self:guard("scansione", self.scan, self, now, stopped, settled)
  end
end

function Core:stop()
  if not self.started then return end
  self.started = false
  self:guard("ascolto locale", self.clear_local_all, self)
  self:guard("icone", self.update_icons, self, true)
  self.link:send({ type = "bye" })
  self.link:write_state()
end

---------------------------------------------------------------------------
-- Checkout e rilascio espliciti
---------------------------------------------------------------------------

function Core:ready_for_command()
  if not self.started or not self:can_send() then
    self:notice("warn", "Il sidecar non è attivo: non posso farlo adesso.")
    return false
  end
  if self.need_full then
    self:notice("warn", "Sto ancora mandando il progetto al sidecar: riprova fra un attimo.")
    return false
  end
  return true
end

-- Chiede il checkout delle tracce selezionate che non sono già mie.
-- Ritorna quante tracce ha chiesto.
function Core:claim_selected()
  if not self:ready_for_command() then return 0 end
  local out = {}
  for _, g in ipairs(self.tracks.selected_guids(self.proj)) do
    local o = self.own[g]
    if self.recs[g] and not (o and o.mine) and not self.pending[g] then out[#out + 1] = g end
  end
  if #out == 0 then
    self:notice("info", "Checkout: nessuna traccia selezionata da prendere.")
    return 0
  end
  if not self:send({ type = "claim" }, table.concat(out, "\n") .. "\n") then return 0 end
  for _, g in ipairs(out) do self.pending[g] = true end
  self:touch()
  return #out
end

-- Rilascia le tracce selezionate che sono mie. Prima manda le modifiche non ancora inviate.
-- Ritorna quante tracce ha rilasciato.
function Core:release_selected()
  if not self:ready_for_command() then return 0 end
  if self.recording then
    self:notice("warn", "Stai registrando: rilascia le tracce dopo lo stop.")
    return 0
  end
  local out = {}
  for _, g in ipairs(self.tracks.selected_guids(self.proj)) do
    local o = self.own[g]
    if self.recs[g] and o and o.mine and not self.pending[g] then out[#out + 1] = g end
  end
  if #out == 0 then
    self:notice("info", "Rilascia: nessuna traccia tua fra quelle selezionate.")
    return 0
  end
  local now = self.now()
  local maps = make_maps(self.tracks.guids(self.proj))
  for _, g in ipairs(out) do
    local rec = self.recs[g]
    local track = self.tracks.find(self.proj, g)
    local raw = track and self.tracks.get_chunk(self.proj, track)
    if raw then
      self:see(rec, raw, maps, now)
      if self:diff(rec) ~= "same" or rec.cur_clean ~= rec.clean then self:send_mine(rec) end
    end
  end
  if not self:send({ type = "release" }, table.concat(out, "\n") .. "\n") then return 0 end
  for _, g in ipairs(out) do self.pending[g] = true end
  self:touch()
  return #out
end

return M
