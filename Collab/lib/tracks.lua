-- JBG_Collab — tracks.lua
-- Tutto quello che tocca le tracce di REAPER passa da qui: elenco, lettura e scrittura
-- del chunk, creazione, cancellazione, riordino, selezione.
-- Contratto: docs/PROTOCOL.md §6. Solo API native di REAPER.
--
-- Ogni funzione prende il progetto come primo argomento.
-- Le modifiche fatte da qui NON creano punti di undo (sono gli aggiornamenti del collega),
-- tranne il riordino: REAPER lo registra sempre (vedi M.reorder).
-- La traccia master non compare mai negli elenchi.
--
-- Fatti verificati in REAPER 7.84:
-- - InsertTrackInProject e DeleteTrack non cambiano la profondità di cartella delle altre tracce.
-- - ReorderSelectedTracks lavora SOLO sul progetto attivo (la scheda in primo piano). Quando
--   sposta una traccia ritocca la profondità di cartella delle vicine, e se la traccia è
--   l'inizio di una cartella si porta dietro le figlie. Per questo il riordino prima spiana
--   le cartelle, poi sposta, poi ridà a ogni traccia la SUA profondità di prima (la profondità
--   viaggia nel chunk della traccia, riga ISBUS, non nell'ordine).

local M = {}

local reaper = reaper

-- Nome della voce di undo lasciata dal riordino (vedi M.reorder).
M.UNDO_REORDER = "JBG_Collab: ordine delle tracce dal collega"

---------------------------------------------------------------------------
-- Aiuti interni
---------------------------------------------------------------------------

-- Esegue fn tenendo ferma la grafica di REAPER. Se fn dà errore la grafica viene
-- sbloccata lo stesso e l'errore torna a chi ha chiamato.
local function quiet(fn)
  reaper.PreventUIRefresh(1)
  local ok, a, b = pcall(fn)
  reaper.PreventUIRefresh(-1)
  if not ok then error(a, 0) end
  return a, b
end

local function valid(proj, track)
  return track ~= nil and reaper.ValidatePtr2(proj, track, "MediaTrack*")
end

-- Aggiorna i pannelli delle tracce e la vista dopo una modifica.
local function refresh()
  reaper.TrackList_AdjustWindows(false)
  reaper.UpdateArrange()
end

---------------------------------------------------------------------------
-- Lettura
---------------------------------------------------------------------------

-- Lista dei GUID delle tracce, nell'ordine del progetto.
function M.guids(proj)
  local out = {}
  for i = 0, reaper.CountTracks(proj) - 1 do
    out[i + 1] = reaper.GetTrackGUID(reaper.GetTrack(proj, i))
  end
  return out
end

-- Lista delle tracce nell'ordine del progetto: { {guid=, track=, chunk=}, ... }.
-- `chunk` è il chunk grezzo; se REAPER non riesce a leggerlo vale nil (la traccia resta in lista).
function M.list(proj)
  local out = {}
  for i = 0, reaper.CountTracks(proj) - 1 do
    local tr = reaper.GetTrack(proj, i)
    local ok, chunk = reaper.GetTrackStateChunk(tr, "", false)
    out[i + 1] = { guid = reaper.GetTrackGUID(tr), track = tr, chunk = ok and chunk or nil }
  end
  return out
end

-- Come list ma senza chunk (veloce): { {guid=, track=}, ... }.
function M.handles(proj)
  local out = {}
  for i = 0, reaper.CountTracks(proj) - 1 do
    local tr = reaper.GetTrack(proj, i)
    out[i + 1] = { guid = reaper.GetTrackGUID(tr), track = tr }
  end
  return out
end

-- Cerca una traccia dal GUID. Ritorna la traccia e la sua posizione (0 = prima), oppure nil.
function M.find(proj, guid)
  if type(guid) ~= "string" or guid == "" then return nil end
  for i = 0, reaper.CountTracks(proj) - 1 do
    local tr = reaper.GetTrack(proj, i)
    if reaper.GetTrackGUID(tr) == guid then return tr, i end
  end
  return nil
end

-- Chunk grezzo di una traccia, oppure nil.
function M.get_chunk(proj, track)
  if not valid(proj, track) then return nil end
  local ok, chunk = reaper.GetTrackStateChunk(track, "", false)
  if not ok then return nil end
  return chunk
end

-- True se `proj` è il progetto attivo (la scheda in primo piano).
function M.is_active(proj)
  local active = reaper.EnumProjects(-1)
  return proj == 0 or proj == nil or active == proj
end

-- GUID delle tracce selezionate, nell'ordine del progetto (master esclusa).
function M.selected_guids(proj)
  local out = {}
  for i = 0, reaper.CountSelectedTracks(proj) - 1 do
    out[#out + 1] = reaper.GetTrackGUID(reaper.GetSelectedTrack(proj, i))
  end
  return out
end

---------------------------------------------------------------------------
-- Scrittura
---------------------------------------------------------------------------

-- Controllo veloce della forma: un chunk di traccia inizia con <TRACK e finisce con una riga ">".
local function looks_like_track(chunk)
  return type(chunk) == "string" and chunk:find("^%s*<TRACK[^\n]*\n") ~= nil
    and chunk:find("\n%s*>%s*$") ~= nil
end

-- Scrive un chunk su una traccia che esiste già. Niente punto di undo.
-- Ritorna true se REAPER ha accettato il chunk.
-- ATTENZIONE (verificato): se il chunk non è buono REAPER risponde false ma ha GIÀ svuotato
-- la traccia (spariscono item e FX). Per questo prima si mette da parte il chunk di adesso e,
-- se la scrittura fallisce, lo si rimette.
function M.apply(proj, track, chunk)
  if not valid(proj, track) or not looks_like_track(chunk) then return false end
  local ok = quiet(function()
    local had, old = reaper.GetTrackStateChunk(track, "", false)
    if reaper.SetTrackStateChunk(track, chunk, false) then return true end
    if had then reaper.SetTrackStateChunk(track, old, false) end
    return false
  end)
  refresh()
  return ok and true or false
end

-- Icona della traccia (percorso del file, "" = nessuna). P19.
function M.get_icon(proj, track)
  if not valid(proj, track) then return nil end
  local ok, path = reaper.GetSetMediaTrackInfo_String(track, "P_ICON", "", false)
  return ok and path or ""
end

function M.set_icon(proj, track, path)
  if not valid(proj, track) then return false end
  reaper.GetSetMediaTrackInfo_String(track, "P_ICON", path or "", true)
  return true
end

-- Mute e colore scritti solo qui (P9: ascolto locale). Niente punto di undo, il contatore
-- delle modifiche non si muove (fatto verificato per le modifiche via API).
function M.set_mute(proj, track, on)
  if not valid(proj, track) then return false end
  reaper.SetMediaTrackInfo_Value(track, "B_MUTE", on and 1 or 0)
  return true
end

function M.set_rgb(proj, track, r, g, b)
  if not valid(proj, track) then return false end
  reaper.SetMediaTrackInfo_Value(track, "I_CUSTOMCOLOR", reaper.ColorToNative(r, g, b) | 0x1000000)
  return true
end

-- Rimette il colore scritto in una riga "PEAKCOL n" (nil o senza colore = colore di REAPER).
function M.set_peakcol(proj, track, line)
  if not valid(proj, track) then return false end
  local n = tonumber(line and line:match("^PEAKCOL%s+(%-?%d+)") or "")
  if not n or (n & 0x1000000) == 0 then n = 0 end
  reaper.SetMediaTrackInfo_Value(track, "I_CUSTOMCOLOR", n)
  return true
end

-- Solo di una traccia (0 = spento). Il solo è sempre personale.
function M.set_solo(proj, track, on)
  if not valid(proj, track) then return false end
  reaper.SetMediaTrackInfo_Value(track, "I_SOLO", on and 2 or 0)
  return true
end

-- Traccia sotto il mouse (nel pannello delle tracce o nella timeline), oppure nil.
function M.under_mouse(proj)
  local x, y = reaper.GetMousePosition()
  local tr = reaper.GetTrackFromPoint(x, y)
  if tr and valid(proj, tr) then return reaper.GetTrackGUID(tr) end
  return nil
end

-- Crea una traccia nuova subito dopo la traccia con GUID `after` e le scrive il chunk.
--   after vuoto o nil   → in cima
--   after sconosciuto   → in fondo
-- La traccia prende il GUID scritto nel chunk (riga TRACKID).
-- Ritorna la traccia, oppure nil e il motivo.
function M.create(proj, after, chunk)
  if not looks_like_track(chunk) then return nil, "non è il chunk di una traccia" end
  local idx
  if after == nil or after == "" then
    idx = 0
  else
    local _, pos = M.find(proj, after)
    idx = pos and (pos + 1) or reaper.CountTracks(proj)
  end
  local track, err = quiet(function()
    reaper.InsertTrackInProject(proj, idx, 0)
    local tr = reaper.GetTrack(proj, idx)
    if not tr then return nil, "REAPER non ha creato la traccia" end
    if not reaper.SetTrackStateChunk(tr, chunk, false) then
      reaper.DeleteTrack(tr) -- via la traccia vuota: il chunk non era buono
      return nil, "REAPER ha rifiutato il chunk"
    end
    return tr
  end)
  refresh()
  return track, err
end

-- Cancella una traccia. Ritorna true se c'era.
function M.delete(proj, track)
  if not valid(proj, track) then return false end
  quiet(function() reaper.DeleteTrack(track) end)
  refresh()
  return true
end

---------------------------------------------------------------------------
-- Riordino
---------------------------------------------------------------------------

-- Dato l'elenco delle posizioni attuali (nell'ordine voluto), segna quali tracce possono
-- restare ferme: la più lunga serie già in ordine crescente. Le altre vanno spostate.
local function keepers(pos)
  local n = #pos
  local len, prev = {}, {}
  local best, best_i = 0, 0
  for i = 1, n do
    len[i], prev[i] = 1, 0
    for j = 1, i - 1 do
      if pos[j] < pos[i] and len[j] + 1 > len[i] then
        len[i], prev[i] = len[j] + 1, j
      end
    end
    if len[i] > best then best, best_i = len[i], i end
  end
  local keep = {}
  local i = best_i
  while i > 0 do
    keep[i] = true
    i = prev[i]
  end
  return keep
end

-- Mette le tracce nell'ordine della lista di GUID.
-- - I GUID sconosciuti o ripetuti si ignorano.
-- - Le tracce che non sono in lista restano in fondo, nel loro ordine.
-- - La selezione dell'utente viene salvata e rimessa.
-- - Cartelle: ogni traccia si porta dietro la propria profondità (inizio cartella, fine
--   cartella) così com'era. È una permutazione pura: non "ripara" le cartelle. Quando il
--   collega sposta una traccia dentro o fuori da una cartella arrivano anche i chunk delle
--   tracce che hanno cambiato profondità, e sono quelli a sistemarla.
-- Ritorna true e il numero di spostamenti fatti, oppure false e il motivo
-- ("inactive" = il progetto non è la scheda attiva: REAPER non sa riordinare le altre).
function M.reorder(proj, guids)
  if type(guids) ~= "table" then return false, "lista non valida" end
  local n = reaper.CountTracks(proj)
  local cur_pos, track_of = {}, {}
  local cur = {}
  for i = 0, n - 1 do
    local tr = reaper.GetTrack(proj, i)
    local g = reaper.GetTrackGUID(tr)
    cur[i + 1] = g
    cur_pos[g] = i + 1
    track_of[g] = tr
  end

  -- ordine voluto: prima quelle in lista (presenti, una volta sola), poi le altre
  local target, seen = {}, {}
  for _, g in ipairs(guids) do
    if cur_pos[g] and not seen[g] then
      seen[g] = true
      target[#target + 1] = g
    end
  end
  for _, g in ipairs(cur) do
    if not seen[g] then target[#target + 1] = g end
  end

  local same = true
  for i = 1, n do
    if target[i] ~= cur[i] then same = false break end
  end
  if same then return true, 0 end
  if not M.is_active(proj) then return false, "inactive" end

  local pos = {}
  for i = 1, n do pos[i] = cur_pos[target[i]] end
  local keep = keepers(pos)

  -- cose da rimettere a posto alla fine: selezione, profondità di cartella, cartelle compresse
  local master = reaper.GetMasterTrack(proj)
  local master_sel = reaper.IsTrackSelected(master)
  local saved = {}
  for i = 1, n do
    local tr = track_of[cur[i]]
    saved[i] = {
      track = tr,
      sel = reaper.IsTrackSelected(tr),
      depth = reaper.GetMediaTrackInfo_Value(tr, "I_FOLDERDEPTH"),
      compact = reaper.GetMediaTrackInfo_Value(tr, "I_FOLDERCOMPACT"),
    }
  end

  local moves = 0
  -- ATTENZIONE (verificato): ReorderSelectedTracks crea SEMPRE un punto di undo
  -- ("Change track order") e con le API native non si può evitare. Si mette tutto in un
  -- blocco con un nome chiaro, così nella lista degli undo c'è una sola voce riconoscibile.
  reaper.Undo_BeginBlock2(proj)
  local done, fail = pcall(quiet, function()
    -- Prima si "spianano" le cartelle (tutte le tracce a profondità 0): altrimenti REAPER,
    -- spostando l'inizio di una cartella, si porta dietro anche le figlie.
    for i = 1, n do
      if saved[i].depth ~= 0 then
        reaper.SetMediaTrackInfo_Value(saved[i].track, "I_FOLDERDEPTH", 0)
      end
    end
    for i = 1, n do
      if not keep[i] then
        local tr = track_of[target[i]]
        -- numero (1 = prima) della traccia che deve stare subito sopra; 0 = va in cima.
        -- ReorderSelectedTracks vuole "prima della traccia con indice N" (0 = prima):
        -- l'indice della traccia sotto quella sopra è proprio il numero di quella sopra.
        local before = 0
        if i > 1 then
          before = math.floor(reaper.GetMediaTrackInfo_Value(track_of[target[i - 1]], "IP_TRACKNUMBER") + 0.5)
        end
        local mine = math.floor(reaper.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER") + 0.5)
        if mine ~= before + 1 then
          reaper.SetOnlyTrackSelected(tr)
          reaper.ReorderSelectedTracks(before, 0)
          moves = moves + 1
        end
      end
    end
    -- ogni traccia riprende la sua profondità di cartella
    for i = 1, n do
      local s = saved[i]
      if reaper.GetMediaTrackInfo_Value(s.track, "I_FOLDERDEPTH") ~= s.depth then
        reaper.SetMediaTrackInfo_Value(s.track, "I_FOLDERDEPTH", s.depth)
      end
    end
    for i = 1, n do
      local s = saved[i]
      if reaper.GetMediaTrackInfo_Value(s.track, "I_FOLDERCOMPACT") ~= s.compact then
        reaper.SetMediaTrackInfo_Value(s.track, "I_FOLDERCOMPACT", s.compact)
      end
    end
    -- selezione dell'utente come prima
    for i = 1, n do
      reaper.SetTrackSelected(saved[i].track, saved[i].sel)
    end
    reaper.SetTrackSelected(master, master_sel)
  end)
  reaper.Undo_EndBlock2(proj, M.UNDO_REORDER, -1)
  if not done then error(fail, 0) end
  refresh()

  -- controllo finale
  for i = 1, n do
    if reaper.GetTrackGUID(reaper.GetTrack(proj, i - 1)) ~= target[i] then
      return false, "REAPER non ha messo le tracce nell'ordine chiesto"
    end
  end
  return true, moves
end

return M
