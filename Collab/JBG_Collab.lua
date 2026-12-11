-- @description JBG Collab
-- @author JBG
-- @version 2026.12.11
-- @changelog Istruzioni per installare con ReaPack nel LEGGIMI
-- @about
--   Lavorare in due sullo stesso progetto REAPER sulla stessa rete locale.
--   Serve Python 3 (sul Mac di solito c'e' gia').
-- @provides
--   [main] JBG_Collab_Checkout.lua
--   [main] JBG_Collab_Rilascia.lua
--   lib/*.lua
--   sidecar/avvia.py
--   sidecar/jbg_collab/*.py

-- JBG_Collab.lua — script principale (sottile): ciclo defer + finestra di stato.
-- Tutta la logica sta in lib/core.lua; qui ci sono solo l'avvio, la finestra e i pulsanti.
-- Contratto: docs/PROTOCOL.md §6 e §6.1. Solo API native di REAPER.
--
-- Come si usa: avvia questo script, poi nella finestra scegli "Apri una sessione" (lavora sul
-- progetto salvato della scheda attiva: sceglie nome e password) oppure "Entra nella sessione del
-- collega" (cerca da solo le sessioni aperte sulla rete; chiede solo la password).
-- Il sidecar Python lo fa partire e lo ferma questo script (lib/avvio.lua): niente terminale.
-- P7: chi entra riceve una copia del progetto dell'host in una cartella temporanea, aperta in una
-- scheda nuova. Lo script si lega a un progetto solo quando parte una sessione, e alla fine se ne slega.

local SECTION = "JBG_Collab"
local TITLE = "JBG_Collab"

---------------------------------------------------------------------------
-- Avvio
---------------------------------------------------------------------------

-- una sola copia alla volta: se un'altra ha scritto `alive` da poco, si esce
do
  local alive = tonumber(reaper.GetExtState(SECTION, "alive"))
  if alive and math.abs(os.time() - alive) <= 3 then
    reaper.ShowMessageBox("JBG_Collab è già avviato.", TITLE, 0)
    return
  end
end

-- Progetto a cui lo script è legato (nil = nessuno: nessuna sessione in corso).
local proj, rpp, PROJ_NAME = nil, nil, nil

-- i moduli stanno nella cartella lib/ accanto a questo script
local here = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or ""
local function load_module(name)
  return dofile(here .. "lib/" .. name .. ".lua")
end

-- Numero di versione: VERSIONE.txt accanto allo script (installato) o una cartella sopra (repo).
local VERSION = "?"
for _, path in ipairs({ here .. "VERSIONE.txt", here .. "../VERSIONE.txt" }) do
  local f = io.open(path, "rb")
  if f then
    local v = (f:read("l") or ""):match("^%s*(.-)%s*$")
    f:close()
    if v ~= "" then VERSION = v break end
  end
end
local chunk = load_module("chunk")
local msgio = load_module("msgio")
local tracks = load_module("tracks")
local core_mod = load_module("core")
local avvio = load_module("avvio")
local items = load_module("items")
local audiodir = load_module("audiodir")
local temporaneo = load_module("temporaneo")
local icone = load_module("icone")

-- "Colore personale" (scelta di ognuno, ricordata da REAPER)
chunk.personal_color = reaper.GetExtState(SECTION, "personal_color") == "1"

local IO_DIR = reaper.GetResourcePath() .. "/JBG_Collab/io"

-- Ognuno registra nella sua cartella "<nome> Audio Files" dentro la cartella di registrazione
-- del progetto. RECORD_PATH di partenza si rimette alla chiusura.
local orig_record_path = nil
local function user_audio_dir(me)
  local proj_dir = rpp:match("^(.*)[/\\]")
  local rel, base = audiodir.user_record_path(reaper.GetProjectPathEx(proj), proj_dir, me)
  if not rel then return nil end -- cartella di registrazione fuori dal progetto: non si tocca
  if orig_record_path == nil then
    local _, cur = reaper.GetSetProjectInfo_String(proj, "RECORD_PATH", "", false)
    -- già una cartella utente (es. REAPER chiuso di colpo l'ultima volta): si torna alla base
    local last = (cur or ""):match("([^/\\]+)[/\\]*$")
    if last and last:sub(-12) == " Audio Files" then cur = base end
    orig_record_path = cur or ""
  end
  reaper.GetSetProjectInfo_String(proj, "RECORD_PATH", rel, true)
  return base
end
local function restore_record_path()
  if orig_record_path == nil then return end
  -- solo se il progetto è ancora quello (REAPER può riusare il puntatore per un progetto nuovo)
  local i = 0
  while true do
    local p, path = reaper.EnumProjects(i)
    if not p then break end
    if p == proj and path == rpp then
      reaper.GetSetProjectInfo_String(proj, "RECORD_PATH", orig_record_path, true)
      break
    end
    i = i + 1
  end
  orig_record_path = nil
end

-- P7: l'agente dell'host salva una copia del progetto aperto per il collega (Main_SaveProjectEx
-- con opzioni 0: il progetto aperto resta quello di prima, non diventa "modificato").
local function save_copy(file)
  local dir = file:match("^(.*)[/\\]")
  if dir then reaper.RecursiveCreateDirectory(dir, 0) end
  os.remove(file)
  reaper.Main_SaveProjectEx(proj, file, 0)
  if not reaper.file_exists(file) then return false, "REAPER non ha scritto la copia" end
  return true
end

local core = nil

-- P19: icone PNG dello stato (mia/collega/libera/in attesa): pallino piccolo in alto a destra
-- e, se accesi, S e M in ciano. Si scrivono nella cartella delle icone di REAPER.
local ICON_DIR = reaper.GetResourcePath() .. "/data/track_icons/JBG_Collab/"
local ICON_RGB = {
  mine = { 90, 217, 102 }, peer = { 255, 153, 51 }, free = { 158, 158, 158 }, wait = { 242, 217, 64 },
}
local ICON_CYAN = { 77, 217, 242 }
local function make_icons()
  reaper.RecursiveCreateDirectory(ICON_DIR, 0)
  for kind, c in pairs(ICON_RGB) do
    for _, solo in ipairs({ false, true }) do
      for _, mute in ipairs({ false, true }) do
        local name = kind .. (solo and "_s" or "") .. (mute and "_m" or "")
        local ok, err = icone.scrivi(ICON_DIR .. name .. ".png", icone.stato(c, solo, mute, ICON_CYAN))
        if not ok then return nil, err end
      end
    end
  end
  return ICON_DIR
end

-- Lega lo script al progetto `p` (file `path`): da qui in poi l'agente lavora su quello.
local function bind(p, path)
  proj, rpp = p, path
  PROJ_NAME = (rpp:match("([^/\\]+)$") or rpp)
  orig_record_path = nil
  -- icone di stato: se non si riescono a scrivere si va avanti senza
  local okicons, icon_dir = pcall(make_icons)
  if not okicons then icon_dir = nil end
  core = core_mod.new({
    proj = proj,
    io_dir = IO_DIR,
    chunk = chunk,
    msgio = msgio,
    tracks = tracks,
    items = items,
    now = reaper.time_precise,
    rpp = rpp,
    audio_dir = user_audio_dir,
    save_copy = save_copy,
    icon_dir = icon_dir,
  })
  core:start()
end

-- Slega lo script: l'agente si ferma, RECORD_PATH torna com'era.
local function unbind()
  if core then pcall(core.stop, core) end
  pcall(restore_record_path)
  core, proj, rpp, PROJ_NAME = nil, nil, nil, nil
end

---------------------------------------------------------------------------
-- Finestra
---------------------------------------------------------------------------

local COLORS = {
  mine = { 0.35, 0.85, 0.40 }, -- mia: verde
  peer = { 1.00, 0.60, 0.20 }, -- del collega: arancione
  cyan = { 0.30, 0.85, 0.95 }, -- ascolto locale (mute/solo solo per me)
  solo = { 0.95, 0.85, 0.25 },
  free = { 0.62, 0.62, 0.62 }, -- libera: grigio
  wait = { 0.95, 0.85, 0.25 }, -- in attesa: giallo
  text = { 0.90, 0.90, 0.90 },
  dim = { 0.55, 0.55, 0.55 },
  good = { 0.35, 0.85, 0.40 },
  bad = { 0.95, 0.40, 0.35 },
  warn = { 0.95, 0.85, 0.25 },
}
local PAD = 10
local scroll = 0          -- prima riga visibile nell'elenco delle tracce
local mouse_was_down = false
local closed = false
local last_alive = 0
local last_draw_err = nil

-- Stato dell'avvio guidato. phase: "idle" (scegli cosa fare), "nopython", "starting",
-- "searching" (ricerca in corso), "list" (elenco delle sessioni trovate).
local wiz = { phase = "idle", t0 = 0, msg = nil, ours = false, found = {} }
local SEARCH_WAIT = 8           -- secondi concessi alla ricerca
local DEFAULT_PORT = 47800
local SEP = "\n"                -- separatore dei VALORI nelle finestre di domanda (così la password può avere virgole)
local info, info_at = {}, -1   -- sidecar_info.txt, riletto ogni mezzo secondo
local START_WAIT = 20           -- secondi concessi al sidecar per farsi vivo

local function sidecar_active() return core ~= nil and core.sidecar_ok and not core.sidecar_gone end

-- P7, client: il progetto temporaneo in corso (nil = nessuno).
-- { cartella, radice, gluon, ip, code, port } — la password resta solo in memoria.
local temp = nil
local TAKE_WAIT = 20            -- secondi concessi a `prendi` per farsi vivo
local leftovers, leftovers_at = {}, -100

-- Sessione finita da sola (es. l'owner l'ha chiusa): si avvisa con una finestra, una volta.
local was_active = false
local ended_at = nil            -- quando la sessione si è fermata (si aspetta sidecar_info.txt)
local ENDED_WAIT = 3            -- secondi concessi al sidecar per scrivere il motivo

local function refresh_info()
  local now = reaper.time_precise()
  if now - info_at >= 0.5 then
    info_at = now
    info = avvio.read_info(IO_DIR)
  end
end

-- Trova Python e il sidecar. Ritorna py, script; oppure nil (e mette il messaggio giusto nella finestra).
local function find_tools()
  wiz.msg = nil
  local script = avvio.find_sidecar(here)
  if not script then
    wiz.phase, wiz.msg = "idle", "Non trovo la cartella sidecar accanto allo script: reinstalla JBG_Collab."
    return nil
  end
  local py = avvio.find_python(reaper.GetExtState(SECTION, "python"))
  if not py then
    wiz.phase = "nopython"
    return nil
  end
  reaper.SetExtState(SECTION, "python", py, true)
  return py, script
end

-- Fa partire il sidecar. role = "host" (code = password o "", session = nome) oppure "join" (ip, code, port).
local function start_sidecar(role, ip, code, session, port, extra)
  local py, script = find_tools()
  if not py then return false end
  local ok, err = avvio.launch(py, script, IO_DIR, role, ip, code, session, port, extra)
  if not ok then
    wiz.phase, wiz.msg = "idle", err
    return false
  end
  wiz.phase, wiz.t0, wiz.ours = "starting", reaper.time_precise(), true
  info, info_at = {}, -1
  return true
end

---------------------------------------------------------------------------
-- P7: cartella dei progetti temporanei, presa del progetto, fine e pulizia
---------------------------------------------------------------------------

-- Una cartella esiste? (REAPER non ha una funzione apposta: una cartella vuota risulta assente,
-- ma `.plastic` non è mai vuota e la radice viene comunque controllata anche dal sidecar.)
local function is_dir(p)
  return reaper.EnumerateFiles(p, 0) ~= nil or reaper.EnumerateSubdirectories(p, 0) ~= nil
end

local function subdirs(p)
  local list, i = {}, 0
  reaper.EnumerateSubdirectories(p, -1) -- rileggi la cartella
  while true do
    local name = reaper.EnumerateSubdirectories(p, i)
    if not name then break end
    list[#list + 1] = name
    i = i + 1
  end
  return list
end

-- Fa scegliere la cartella dei progetti temporanei. Ritorna il percorso o nil.
local function choose_temp_root()
  local ok, dir = reaper.GetUserFileName(3, "Dove metto i progetti temporanei di JBG_Collab?",
    reaper.GetExtState(SECTION, "temp_root"), "")
  if not ok or dir == "" then return nil end
  dir = dir:gsub("[/\\]+$", "")
  if temporaneo.dentro_gluon(dir, is_dir) then
    reaper.ShowMessageBox("Questa cartella è dentro un workspace Gluon:\n" .. dir
      .. "\n\nScegline una fuori da Gluon (per esempio una cartella \"JBG_Collab temporanei\" in Documenti).",
      TITLE, 0)
    return nil
  end
  if not avvio.valid_path(dir) then
    reaper.ShowMessageBox("Nome di cartella non valido (niente virgolette).", TITLE, 0)
    return nil
  end
  reaper.SetExtState(SECTION, "temp_root", dir, true)
  leftovers_at = -100
  return dir
end

-- La cartella dei progetti temporanei (scelta una volta e ricordata). Se è sparita si ricrea:
-- il sidecar controlla comunque che esista e che non stia dentro Gluon.
local function temp_root()
  local dir = reaper.GetExtState(SECTION, "temp_root")
  if dir ~= "" then
    reaper.RecursiveCreateDirectory(dir, 0)
    return dir
  end
  reaper.ShowMessageBox("Prima volta: scegli la cartella dove JBG_Collab mette i progetti temporanei "
    .. "(una copia del progetto del collega per ogni sessione).\n\nNon deve stare dentro Gluon.", TITLE, 0)
  return choose_temp_root()
end

-- Cartelle temporanee rimaste da sessioni vecchie (riletto ogni 3 secondi).
local function refresh_leftovers()
  local now = reaper.time_precise()
  if now - leftovers_at < 3 then return end
  leftovers_at = now
  local dir = reaper.GetExtState(SECTION, "temp_root")
  leftovers = dir ~= "" and temporaneo.avanzi(dir, subdirs, reaper.file_exists) or {}
end

-- Lancia il controllo (prova = true) o la cancellazione di una cartella temporanea.
local function start_cleanup(cartella, radice, prova)
  local py, script = find_tools()
  if not py then return end
  local ok, err = avvio.pulisci(py, script, IO_DIR, cartella, radice, prova)
  if not ok then
    wiz.phase, wiz.msg = "idle", err
    return
  end
  wiz.phase, wiz.t0 = prova and "checking" or "cleaning", reaper.time_precise()
  wiz.clean = { cartella = cartella, radice = radice }
end

-- Esito di `pulisci` arrivato: domanda all'utente (prova) oppure messaggio finale.
local function cleanup_result(kv)
  local c = wiz.clean or {}
  local nome = temporaneo.nome(c.cartella)
  if wiz.phase == "checking" then
    wiz.phase = "idle"
    if kv.stato == "si_puo" then
      local answer = reaper.ShowMessageBox("Tutti i tuoi file audio sono arrivati all'host.\n\n"
        .. "Elimino la cartella temporanea?\n" .. c.cartella .. "\n\n(" .. (kv.file or "?") .. " file, "
        .. (kv.mb or "?") .. " MB. Non si può annullare.)", TITLE, 4)
      if answer == 6 then start_cleanup(c.cartella, c.radice, false) end
    elseif tonumber(kv.mancano or "0") and tonumber(kv.mancano or "0") > 0 then
      reaper.ShowMessageBox("Mancano " .. kv.mancano .. " file audio tuoi dall'host: la cartella temporanea "
        .. "resta qui, non cancello niente.\n" .. c.cartella .. "\n\nLa ritrovi nella finestra di JBG_Collab "
        .. "(\"Cartelle temporanee rimaste\").", TITLE, 0)
    else
      wiz.msg = "La cartella «" .. nome .. "» resta: " .. (kv.errore or "?") .. "."
    end
  else
    wiz.phase = "idle"
    if kv.stato == "fatto" then
      wiz.msg = "Cartella temporanea «" .. nome .. "» eliminata."
    else
      wiz.msg = "Cartella «" .. nome .. "» non eliminata: " .. (kv.errore or "?") .. "."
    end
  end
  wiz.clean = nil
  leftovers_at = -100
end

-- Il progetto legato è ancora aperto con lo stesso file? (vedi project_still_open più sotto)
local function find_tab(p, path)
  local i = 0
  while true do
    local q, qpath = reaper.EnumProjects(i)
    if not q then return nil end
    if q == p and qpath == path then return q end
    i = i + 1
  end
end

-- Fine sessione del client temporaneo: si salva e si chiude la scheda (sul Windows i file aperti
-- non si cancellano), poi si controlla se la cartella si può eliminare. `tab_ok` = la scheda c'è ancora.
local function end_temp()
  local t = temp
  temp = nil
  local p, path = proj, rpp
  unbind()
  if not t then return end
  local tab = p and path and find_tab(p, path)
  if tab then
    reaper.SelectProjectInstance(tab)
    reaper.Main_SaveProject(tab, false)
    reaper.Main_OnCommand(40860, 0) -- chiude la scheda attiva (appena salvata: nessuna domanda)
  end
  start_cleanup(t.cartella, t.radice, true)
end

-- Sessione finita (per qualsiasi motivo): si torna a "nessun progetto".
local function session_ended()
  if temp then end_temp() else unbind() end
end

-- Stessi percorsi? (REAPER può cambiare maiuscole o barre su Windows)
local function same_path(a, b)
  local function n(x) return (tostring(x or ""):gsub("\\", "/"):lower()) end
  return n(a) == n(b)
end

-- `prendi` ha finito: si apre il progetto temporaneo in una scheda nuova, ci si lega, si entra.
local function open_temp(kv)
  local t = wiz.take or {}
  wiz.take = nil
  wiz.phase = "idle"
  reaper.Main_OnCommand(40859, 0) -- scheda nuova
  reaper.Main_openProject("noprompt:" .. kv.rpp)
  local p, path = reaper.EnumProjects(-1)
  if not p or not same_path(path, kv.rpp) then
    wiz.phase, wiz.msg = "idle", "REAPER non ha aperto il progetto temporaneo: " .. kv.rpp
    return
  end
  temp = { cartella = kv.cartella, radice = kv.radice, gluon = kv.gluon }
  bind(p, path)
  if not start_sidecar("join", t.ip, t.code, nil, t.port,
      { temporaneo = kv.cartella, gluon = kv.gluon ~= "" and kv.gluon or nil }) then
    session_ended()
  end
end

-- "Apri una sessione": chiede nome e password, poi parte.
local function ask_host()
  local p, path = reaper.EnumProjects(-1)
  if not p or not path or path == "" then
    wiz.msg = "Salva prima il progetto (la sessione lavora sul progetto della scheda attiva)."
    return
  end
  -- Si chiede conferma, perché la scheda sbagliata manda i file audio ricevuti nella cartella di un
  -- altro progetto (prova del 2026-11-17).
  local nome_rpp = path:match("([^/\\]+)$") or path
  if reaper.ShowMessageBox("JBG_Collab lavorerà su questo progetto:\n\n" .. nome_rpp .. "\n" .. path
      .. "\n\nI file audio ricevuti andranno nella sua cartella. È il progetto giusto?", TITLE, 1) ~= 1 then
    return
  end
  local name = reaper.GetExtState(SECTION, "last_session")
  if name == "" then name = nome_rpp:gsub("%.[Rr][Pp][Pp]$", "") end
  local ok, out = reaper.GetUserInputs(TITLE .. " - Apri una sessione", 2,
    "Nome della sessione:,Password (vuota = codice a caso):,extrawidth=140,separator=" .. SEP, name .. SEP)
  if not ok then return end
  local session, code = out:match("^([^\n]*)\n(.*)$")
  session = (session or ""):match("^%s*(.-)%s*$")
  code = code or ""
  if not avvio.valid_session(session) or (code ~= "" and not avvio.valid_code(code)) then
    wiz.msg = "Nome o password non validi."
    return
  end
  reaper.SetExtState(SECTION, "last_session", session, true)
  bind(p, path)
  if not start_sidecar("host", nil, code, session) then unbind() end
end

-- Avviso prima di entrare, poi parte. `who` = come chiamare la sessione nell'avviso.
local function confirm_and_join(who, ip, code, port)
  local radice = temp_root()
  if not radice then return end
  local answer = reaper.ShowMessageBox(
    "Stai per entrare nella sessione " .. who .. ".\n\n"
    .. "Ricevi una copia del progetto del collega in una cartella temporanea dentro:\n" .. radice .. "\n"
    .. "e si apre in una scheda nuova. I progetti già aperti non cambiano.\n\n"
    .. "Alla fine i tuoi file audio restano all'host; la cartella temporanea si elimina solo se dici Sì.\n\nContinuo?",
    TITLE, 1)
  if answer ~= 1 then return end
  reaper.SetExtState(SECTION, "last_ip", ip, true)
  local py, script = find_tools()
  if not py then return end
  port = port ~= DEFAULT_PORT and port or nil
  local ok, err = avvio.prendi(py, script, IO_DIR, ip, code, port, radice)
  if not ok then
    wiz.phase, wiz.msg = "idle", err
    return
  end
  wiz.phase, wiz.t0, wiz.msg = "taking", reaper.time_precise(), nil
  wiz.take = { ip = ip, code = code, port = port }
end

-- Entra in una sessione trovata dalla ricerca: chiede solo la password.
local function join_found(f)
  local ok, code = reaper.GetUserInputs(TITLE .. " - Entra", 1,
    "*Password (o codice):,extrawidth=140,separator=" .. SEP, "")
  if not ok then return end
  if not avvio.valid_code(code) then
    wiz.msg = "Serve la password (o il codice che vede il collega nella sua finestra)."
    return
  end
  confirm_and_join("«" .. (f.session ~= "" and f.session or "senza nome") .. "» di " .. f.name, f.ip, code, f.port)
end

-- Entra scrivendo l'indirizzo a mano (se la ricerca non trova niente).
local function ask_join_manual()
  local last = reaper.GetExtState(SECTION, "last_ip")
  local ok, out = reaper.GetUserInputs(TITLE .. " - Entra", 2,
    "Indirizzo del collega:,*Password (o codice):,extrawidth=140,separator=" .. SEP, last .. SEP)
  if not ok then return end
  local ip, code = out:match("^%s*([^\n]-)%s*\n(.*)$")
  if not avvio.valid_host(ip) or not avvio.valid_code(code) then
    wiz.msg = "Indirizzo o password non validi. L'indirizzo è nella finestra JBG_Collab del collega."
    return
  end
  confirm_and_join("di " .. ip, ip, code, nil)
end

-- Fa partire la ricerca delle sessioni aperte sulla rete.
local function start_search()
  local py, script = find_tools()
  if not py then return end
  local ok, err = avvio.search(py, script, IO_DIR)
  if not ok then
    wiz.phase, wiz.msg = "idle", err
    return
  end
  wiz.phase, wiz.t0, wiz.found = "searching", reaper.time_precise(), {}
end

local function close_session()
  refresh_info()
  local mancano = tonumber(info.mancano or "0") or 0
  if info.ruolo == "host" and mancano > 0 then
    if reaper.ShowMessageBox("Mancano " .. mancano .. " file audio del collega che non sono ancora arrivati qui.\n"
        .. "Se chiudi adesso restano solo da lui.\n\nChiudo lo stesso?", TITLE, 1) ~= 1 then
      return
    end
  elseif reaper.ShowMessageBox("Chiudo la sessione?\nLe tracce restano come sono, ma smettono di aggiornarsi.", TITLE, 1) ~= 1 then
    return
  end
  avvio.request_stop(IO_DIR)
  wiz.phase, wiz.msg, wiz.ours = "idle", nil, false
end

local function color(c) gfx.set(c[1], c[2], c[3], 1) end

-- Spezza un testo in righe che stanno in `width` punti (a capo fra le parole).
local function wrap(text, width)
  local lines, cur = {}, ""
  for word in tostring(text):gmatch("%S+") do
    local try = (cur == "") and word or (cur .. " " .. word)
    if cur ~= "" and gfx.measurestr(try) > width then
      lines[#lines + 1] = cur
      cur = word
    else
      cur = try
    end
  end
  if cur ~= "" then lines[#lines + 1] = cur end
  return lines
end

-- Accorcia un testo perché stia in `width` punti.
local function fit(text, width)
  if gfx.measurestr(text) <= width then return text end
  local n = #text
  while n > 1 do
    n = n - 1
    -- non tagliare a metà una lettera accentata (byte di continuazione UTF-8)
    while n > 1 and (text:byte(n + 1) or 0) >= 0x80 and (text:byte(n + 1) or 0) < 0xC0 do n = n - 1 end
    local cut = text:sub(1, n) .. "…"
    if gfx.measurestr(cut) <= width then return cut end
  end
  return ""
end

local function line(x, y, text, c, width)
  color(c)
  gfx.x, gfx.y = x, y
  gfx.drawstr(width and fit(text, width) or text)
end

-- Disegna un pulsante. Ritorna true se è stato cliccato in questo giro.
local function button(x, y, w, h, label, clicked)
  local over = gfx.mouse_x >= x and gfx.mouse_x < x + w and gfx.mouse_y >= y and gfx.mouse_y < y + h
  if over then gfx.set(0.34, 0.34, 0.38, 1) else gfx.set(0.25, 0.25, 0.28, 1) end
  gfx.rect(x, y, w, h, 1)
  gfx.set(0.5, 0.5, 0.55, 1)
  gfx.rect(x, y, w, h, 0)
  local tw, th = gfx.measurestr(label)
  line(x + (w - tw) / 2, y + (h - th) / 2, label, COLORS.text)
  return over and clicked
end

local OWNER_TEXT = { mine = "mia", free = "libera", wait = "in attesa…" }

-- Scrive un testo su più righe; ritorna la y dopo l'ultima.
local function paragraph(y, text, c, inner, lh)
  for _, l in ipairs(wrap(text, inner)) do
    line(PAD, y, l, c)
    y = y + lh
  end
  return y
end

-- Pannello mostrato quando non c'è una sessione: avvio guidato.
local function draw_wizard(y, inner, lh, clicked)
  local bh = lh + 14
  refresh_info()

  if wiz.phase == "starting" then
    if info.stato == "errore" then
      wiz.phase, wiz.msg = "idle", "Non parte: " .. (info.errore or "errore sconosciuto") .. "."
      session_ended()
    elseif reaper.time_precise() - wiz.t0 > START_WAIT then
      wiz.phase = "idle"
      wiz.msg = "Il sidecar non si è fatto vivo. Dettagli nel file: " .. avvio.log_path(IO_DIR)
      avvio.request_stop(IO_DIR)
      session_ended()
    else
      line(PAD, y, "Avvio la sessione…", COLORS.warn, inner)
      return
    end
  elseif wiz.ours and wiz.phase == "idle" and info.stato == "errore" and not wiz.msg then
    -- era partito e si è fermato da solo (es. password sbagliata)
    wiz.msg = "Sessione chiusa: " .. (info.errore or "errore sconosciuto") .. "."
    wiz.ours = false
  end

  if wiz.phase == "taking" then
    local kv = avvio.read_kv(IO_DIR .. "/" .. avvio.PRESA_FILE)
    if kv.stato == "fatto" then
      wiz.phase = "starting_temp"
      open_temp(kv)
      return
    elseif kv.stato == "errore" then
      wiz.phase, wiz.take = "idle", nil
      wiz.msg = "Non sono riuscito a prendere il progetto: " .. (kv.errore or "errore sconosciuto") .. "."
    elseif kv.stato == nil and reaper.time_precise() - wiz.t0 > TAKE_WAIT then
      wiz.phase, wiz.take = "idle", nil
      wiz.msg = "La presa del progetto non è partita. Dettagli nel file: "
        .. avvio.log_path(IO_DIR):gsub("sidecar%.log$", "presa.log")
    else
      local fatti, totale = tonumber(kv.fatti or "0") or 0, tonumber(kv.totale or "0") or 0
      line(PAD, y, "Ricevo il progetto del collega…", COLORS.warn, inner)
      y = y + lh + 4
      if totale > 0 then
        line(PAD, y, "File audio: " .. fatti .. " di " .. totale, COLORS.text, inner)
        local bw = inner
        y = y + lh + 4
        color(COLORS.dim)
        gfx.rect(PAD, y, bw, 6, 0)
        color(COLORS.good)
        gfx.rect(PAD, y, math.floor(bw * fatti / totale), 6, 1)
      end
      return
    end
  end

  if wiz.phase == "checking" or wiz.phase == "cleaning" then
    local kv = avvio.read_kv(IO_DIR .. "/" .. avvio.PULIZIA_FILE)
    if kv.stato then
      cleanup_result(kv)
    elseif reaper.time_precise() - wiz.t0 > TAKE_WAIT then
      wiz.phase, wiz.clean = "idle", nil
      wiz.msg = "Il controllo della cartella temporanea non ha risposto: la cartella resta."
    else
      line(PAD, y, wiz.phase == "checking" and "Controllo la cartella temporanea…"
        or "Elimino la cartella temporanea…", COLORS.warn, inner)
      return
    end
  end

  if wiz.phase == "nopython" then
    line(PAD, y, "Manca Python", COLORS.bad, inner)
    y = y + lh + 4
    y = paragraph(y, "JBG_Collab ha bisogno di Python (gratuito). Scaricalo dal sito ufficiale, "
      .. "installalo come un programma qualsiasi, poi premi Riprova. Se l'hai appena installato e non "
      .. "lo trova ancora, chiudi e riapri REAPER.", COLORS.text, inner, lh) + 8
    if button(PAD, y, inner, bh, "Apri il sito di Python", clicked) then avvio.open_url(avvio.DOWNLOAD_URL) end
    y = y + bh + 8
    if button(PAD, y, inner, bh, "Riprova", clicked) then wiz.phase = "idle" end
    return
  end

  if wiz.phase == "searching" then
    local found, err = avvio.read_sessions(IO_DIR)
    if found then
      wiz.phase, wiz.found = "list", found
      if err then wiz.msg = "Ricerca non riuscita: " .. err .. "." end
    elseif reaper.time_precise() - wiz.t0 > SEARCH_WAIT then
      wiz.phase, wiz.found = "list", {}
      wiz.msg = "La ricerca non ha risposto. Dettagli nel file: " .. avvio.log_path(IO_DIR)
    else
      line(PAD, y, "Cerco le sessioni aperte sulla rete…", COLORS.warn, inner)
      return
    end
  end

  if wiz.phase == "list" then
    local found = wiz.found
    if #found == 0 then
      line(PAD, y, "Nessuna sessione trovata", COLORS.warn, inner)
      y = y + lh + 4
      y = paragraph(y, "Il collega deve aver premuto \"Apri una sessione\" ed essere sulla stessa rete. "
        .. "Se il suo computer chiede di permettere a Python le connessioni, deve rispondere Consenti.",
        COLORS.dim, inner, lh) + 8
    else
      line(PAD, y, "Sessioni aperte sulla rete (" .. #found .. ")", COLORS.good, inner)
      y = y + lh + 4
      for i = 1, math.min(#found, 6) do
        local f = found[i]
        local label = (f.session ~= "" and f.session or "(senza nome)") .. "  —  di " .. f.name
        if f.busy then label = label .. "  (occupata)" end
        if button(PAD, y, inner, bh, fit(label, inner - 12), clicked) then join_found(f) end
        y = y + bh + 6
      end
      y = y + 6
    end
    local half = math.floor((inner - 8) / 2)
    if button(PAD, y, half, bh, "Cerca di nuovo", clicked) then start_search() end
    if button(PAD + half + 8, y, half, bh, "Indietro", clicked) then wiz.phase, wiz.msg = "idle", nil end
    y = y + bh + 8
    if button(PAD, y, inner, bh, "Scrivi l'indirizzo a mano", clicked) then ask_join_manual() end
    y = y + bh + 12
    if wiz.msg then paragraph(y, wiz.msg, COLORS.bad, inner, lh) end
    return
  end

  line(PAD, y, "Nessuna sessione aperta", COLORS.warn, inner)
  y = y + lh + 4
  y = paragraph(y, "Uno dei due apre la sessione e sceglie una password; l'altro entra: la sessione viene "
    .. "trovata da sola sulla rete, serve solo la password.", COLORS.dim, inner, lh) + 8
  if button(PAD, y, inner, bh, "Apri una sessione", clicked) then ask_host() end
  y = y + bh + 8
  if button(PAD, y, inner, bh, "Entra nella sessione del collega", clicked) then start_search() end
  y = y + bh + 12
  if wiz.msg then y = paragraph(y, wiz.msg, COLORS.bad, inner, lh) + 8 end

  -- P7: cartelle temporanee rimaste da sessioni vecchie
  refresh_leftovers()
  local radice = reaper.GetExtState(SECTION, "temp_root")
  if #leftovers > 0 then
    line(PAD, y, "Cartelle temporanee rimaste (" .. #leftovers .. ")", COLORS.warn, inner)
    y = y + lh + 4
    for i = 1, math.min(#leftovers, 4) do
      local c = leftovers[i]
      if button(PAD, y, inner, bh, fit("Controlla ed elimina: " .. temporaneo.nome(c), inner - 12), clicked) then
        start_cleanup(c, radice, true)
      end
      y = y + bh + 6
    end
    y = y + 6
  end
  if radice ~= "" then
    if button(PAD, y, inner, bh, "Cambia cartella dei temporanei", clicked) then choose_temp_root() end
    y = y + bh + 4
    line(PAD, y, fit(radice, inner), COLORS.dim, inner)
  end
end

local function draw()
  local w, h = gfx.w, gfx.h
  gfx.set(0.13, 0.13, 0.14, 1)
  gfx.rect(0, 0, w, h, 1)
  gfx.setfont(1, "Arial", 15)
  local lh = gfx.texth + 4
  local inner = w - 2 * PAD
  local y = PAD

  local down = (gfx.mouse_cap & 1) == 1
  local clicked = down and not mouse_was_down
  mouse_was_down = down

  -- sempre in cima: su quale progetto lavora lo script
  line(PAD, y, "Progetto: " .. (PROJ_NAME or "nessuno") .. (temp and "  (temporaneo)" or "")
    .. "   -   versione " .. VERSION, COLORS.dim, inner)
  y = y + lh
  -- spunta "Colore personale": acceso = il colore delle tracce resta solo tuo
  local on = chunk.personal_color
  color(COLORS.text)
  gfx.rect(PAD, y + 3, lh - 8, lh - 8, on and 1 or 0)
  line(PAD + lh, y, "Colore personale (i colori delle tracce restano tuoi)", on and COLORS.text or COLORS.dim, inner - lh)
  if clicked and gfx.mouse_y >= y and gfx.mouse_y < y + lh and gfx.mouse_x >= PAD and gfx.mouse_x < PAD + inner then
    if core then core:set_personal_color(not on) else chunk.personal_color = not on end
    reaper.SetExtState(SECTION, "personal_color", chunk.personal_color and "1" or "0", true)
    clicked = false
  end
  y = y + lh + 4

  -- senza sessione: avvio guidato al posto dell'elenco
  if not sidecar_active() then
    draw_wizard(y, inner, lh, clicked)
    gfx.update()
    return
  end
  wiz.phase, wiz.msg = "idle", nil
  refresh_info()

  -- riga 1: chi sono, e (per chi ha aperto) cosa dare al collega
  line(PAD, y, "Sessione aperta" .. (core.me ~= "" and ("  (tu sei " .. core.me .. ")") or ""), COLORS.good, inner)
  y = y + lh
  -- chi è l'owner della sessione (chi l'ha aperta) e chi il client
  do
    local s = core.session
    local me = core.me ~= "" and core.me or "tu"
    local peer = s.peer ~= "" and s.peer or "(nessuno ancora)"
    local host = s.role == "host" or (s.role == "" and info.ruolo == "host")
    local text
    if host then
      text = "Owner: " .. me .. " (tu)    Client: " .. peer
    else
      text = "Owner: " .. peer .. "    Client: " .. me .. " (tu)"
    end
    line(PAD, y, text, COLORS.text, inner)
    y = y + lh
  end
  local mancano = tonumber(info.mancano or "0") or 0
  if mancano > 0 then
    line(PAD, y, (info.ruolo == "host" and "File audio del collega in arrivo: " or "File audio tuoi da mandare: ")
      .. mancano, COLORS.warn, inner)
    y = y + lh
  end
  if info.stato == "attivo" and info.ruolo == "host" then
    line(PAD, y, "Nome: " .. (info.sessione or "?") .. "   (indirizzo " .. (info.ip or "?") .. ")", COLORS.text, inner)
    y = y + lh
    if (info.codice or "") ~= "" then
      line(PAD, y, "Codice da dire al collega: " .. info.codice, COLORS.text, inner)
    else
      line(PAD, y, "Password: quella che hai scelto tu", COLORS.dim, inner)
    end
    y = y + lh
  elseif info.stato == "attivo" and info.ruolo == "join" then
    -- stesse righe dell'owner: nome della sessione (lo manda l'host) e il suo indirizzo
    local nome = core.session.name ~= "" and core.session.name or "?"
    line(PAD, y, "Nome: " .. nome .. "   (indirizzo " .. (info.ip or "?") .. ")", COLORS.text, inner)
    y = y + lh
    line(PAD, y, "Password: quella che ti ha dato l'owner", COLORS.dim, inner)
    y = y + lh
  end

  -- riga 2: sessione
  local s = core.session
  if s.state == "connected" then
    line(PAD, y, "Sessione: collegato con " .. (s.peer ~= "" and s.peer or "il collega"), COLORS.good, inner)
  elseif s.state == "lost" then
    -- ben visibile: finché dura, le modifiche non arrivano al collega
    color(COLORS.bad)
    gfx.rect(PAD, y, inner, 2 * lh + 4, 0)
    line(PAD + 6, y + 2, "NON SEI COLLEGATO con " .. (s.peer ~= "" and s.peer or "il collega"), COLORS.bad, inner - 12)
    y = y + lh
    line(PAD + 6, y + 2, "Le modifiche non arrivano. Riprovo da solo a collegarmi…", COLORS.bad, inner - 12)
    y = y + 4
  else
    line(PAD, y, "Sessione: in attesa del collega", COLORS.warn, inner)
  end
  y = y + lh
  if core.recording then
    line(PAD, y, "Stai registrando: gli aggiornamenti aspettano lo stop.", COLORS.warn, inner)
    y = y + lh
  end
  y = y + 4

  -- in basso: pulsanti e avvisi (si calcola prima quanto spazio prendono)
  local bh = lh + 10
  local notices = core.notices
  local notes_h = (#notices > 0) and ((#notices + 1) * lh + 4) or 0
  local list_bottom = h - PAD - bh - 8 - notes_h

  -- elenco delle tracce
  local rows = core:rows()
  line(PAD, y, "Tracce (" .. #rows .. ")", COLORS.dim, inner)
  -- P9: "Ascolto normale" toglie tutti i mute/solo locali (compare solo se ce ne sono)
  local altered = false
  for _, r in ipairs(rows) do if r.altered then altered = true break end end
  if altered then
    local bw2 = 130
    if button(w - PAD - bw2, y - 2, bw2, lh, "Ascolto normale", clicked) then
      core:clear_local_all()
      clicked = false
    end
  end
  y = y + lh
  -- traccia sotto il mouse in REAPER: la sua riga si illumina
  local hover = tracks.under_mouse(proj)
  local visible = math.max(1, math.floor((list_bottom - y) / lh))
  local max_scroll = math.max(0, #rows - visible)
  if gfx.mouse_wheel ~= 0 then
    scroll = scroll - (gfx.mouse_wheel > 0 and 3 or -3)
    gfx.mouse_wheel = 0
  end
  if scroll > max_scroll then scroll = max_scroll end
  if scroll < 0 then scroll = 0 end
  local owner_w = math.floor(inner * 0.30)
  local sb = lh - 4            -- lato dei pulsanti S e M
  local tools_w = 2 * sb + 6   -- spazio per S e M
  for i = scroll + 1, math.min(#rows, scroll + visible) do
    local r = rows[i]
    local c = COLORS[r.kind] or COLORS.free
    if r.altered then
      -- ascolto locale: alone ciano sulla riga
      gfx.set(0.08, 0.30, 0.35, 1)
      gfx.rect(PAD - 4, y, inner + 8, lh, 1)
    end
    if hover == r.guid then
      gfx.set(1, 1, 1, 0.12)
      gfx.rect(PAD - 4, y, inner + 8, lh, 1)
      color(COLORS.text)
      gfx.rect(PAD - 4, y, inner + 8, lh, 0)
    end
    color(c)
    gfx.rect(PAD, y + 3, 8, lh - 8, 1)
    line(PAD + 14, y, string.format("%d. %s", i, r.name ~= "" and r.name or "(senza nome)"),
      r.altered and COLORS.cyan or COLORS.text, inner - 14 - owner_w - tools_w - 12)
    -- S e M solo per me sulle tracce del collega (P9)
    if r.kind == "peer" then
      local bx = w - PAD - owner_w - tools_w - 6
      local function small(x0, label, on, oncol)
        if on then color(oncol) gfx.rect(x0, y + 2, sb, sb, 1) end
        color(COLORS.dim)
        gfx.rect(x0, y + 2, sb, sb, 0)
        gfx.setfont(1, "Arial", 12)
        local tw, th = gfx.measurestr(label)
        gfx.x, gfx.y = x0 + (sb - tw) / 2, y + 2 + (sb - th) / 2
        gfx.set(on and 0.1 or 0.85, on and 0.1 or 0.85, on and 0.1 or 0.85, 1)
        gfx.drawstr(label)
        gfx.setfont(1, "Arial", 15)
        return clicked and gfx.mouse_x >= x0 and gfx.mouse_x < x0 + sb
          and gfx.mouse_y >= y + 2 and gfx.mouse_y < y + 2 + sb
      end
      if small(bx, "S", r.solo, COLORS.solo) then core:toggle_solo(r.guid) clicked = false end
      if small(bx + sb + 6, "M", r.lmute, COLORS.cyan) then core:set_local_mute(r.guid, not r.lmute) clicked = false end
    end
    local who = OWNER_TEXT[r.kind] or ("di " .. (r.owner ~= "" and r.owner or "?"))
    line(w - PAD - owner_w, y, who, c, owner_w)
    y = y + lh
  end
  if #rows > visible then
    line(PAD, list_bottom - 2, string.format("(rotella del mouse: %d-%d di %d)", scroll + 1,
      math.min(#rows, scroll + visible), #rows), COLORS.dim, inner)
  end

  -- avvisi
  if #notices > 0 then
    local ny = h - PAD - bh - 8 - notes_h + lh
    line(PAD, ny, "Avvisi", COLORS.dim, inner)
    ny = ny + lh
    for _, n in ipairs(notices) do
      local c = COLORS.text
      if n.level == "warn" then c = COLORS.warn elseif n.level == "error" then c = COLORS.bad end
      line(PAD, ny, n.time .. "  " .. n.text, c, inner)
      ny = ny + lh
    end
  end

  -- pulsanti
  local bw = math.floor((inner - 16) / 3)
  local by = h - PAD - bh
  if button(PAD, by, bw, bh, "Checkout", clicked) then core:claim_selected() end
  if button(PAD + bw + 8, by, bw, bh, "Rilascia", clicked) then core:release_selected() end
  if button(PAD + 2 * (bw + 8), by, bw, bh, "Chiudi sessione", clicked) then close_session() end

  gfx.update()
end

---------------------------------------------------------------------------
-- Ciclo e chiusura
---------------------------------------------------------------------------

-- `window` = chiusa la finestra (non REAPER che si chiude): il progetto temporaneo si salva e la
-- sua scheda si chiude; la cartella resta e si ritrova fra le "Cartelle temporanee rimaste".
local function shutdown(window)
  if closed then return end
  closed = true
  local p, path = proj, rpp
  pcall(avvio.request_stop, IO_DIR) -- chiusa la finestra, si chiude anche il sidecar
  unbind()
  if temp and p then
    local tab = find_tab(p, path)
    if tab then
      pcall(reaper.Main_SaveProject, tab, false)
      if window == true then
        reaper.SelectProjectInstance(tab)
        reaper.Main_OnCommand(40860, 0)
      end
    end
  end
  temp = nil
  reaper.DeleteExtState(SECTION, "alive", false)
  gfx.quit()
end

-- Il progetto di partenza è ancora aperto con lo stesso file?
-- Non basta ValidatePtr: chiudendo l'ultima scheda REAPER riusa lo stesso puntatore per un
-- progetto nuovo "Untitled" (visto nella prova del 2026-11-17). Si cerca quindi la scheda con
-- questo puntatore e si confronta il percorso del file con quello dell'avvio.
local last_proj_check = 0
local function project_still_open()
  if not proj then return true end
  if not reaper.ValidatePtr(proj, "ReaProject*") then return false, "chiuso" end
  local i = 0
  while true do
    local p, path = reaper.EnumProjects(i)
    if not p then return false, "chiuso" end
    if p == proj then
      if path ~= rpp then return false, "cambiato" end
      return true
    end
    i = i + 1
  end
end

local function loop()
  if closed then return end
  -- il progetto è stato chiuso o è diventato un altro file: ci si ferma
  local tnow = reaper.time_precise()
  if tnow - last_proj_check >= 0.5 then
    last_proj_check = tnow
    local still = project_still_open()
    if not still then
      avvio.request_stop(IO_DIR)
      session_ended()
      was_active, ended_at = false, nil
      wiz.ours = false
      reaper.ShowMessageBox("Il progetto della sessione è stato chiuso o salvato con un altro nome.\n"
        .. "La sessione è chiusa: le tracce sono di nuovo libere per il collega.", TITLE, 0)
    end
  end

  if core then
    local ok, err = pcall(core.step, core)
    if not ok then core:notice("error", "Errore interno: " .. tostring(err)) end
  end

  -- ExtState (PROTOCOL §6.1): `alive` ogni secondo, `cmd` letto, eseguito e cancellato
  local t = os.time()
  if t ~= last_alive then
    last_alive = t
    reaper.SetExtState(SECTION, "alive", tostring(t), false)
  end
  local cmd = reaper.GetExtState(SECTION, "cmd")
  if cmd ~= "" then
    reaper.DeleteExtState(SECTION, "cmd", false)
    if not core then
      -- nessuna sessione: comando ignorato
    elseif cmd == "claim" then
      pcall(core.claim_selected, core)
    elseif cmd == "release" then
      pcall(core.release_selected, core)
    end
  end

  -- la sessione si è fermata senza che l'abbia chiusa io: perché?
  local active = sidecar_active()
  if was_active and not active then
    ended_at = tnow
    session_ended() -- si torna a "nessun progetto" (RECORD_PATH com'era; temporaneo: pulizia)
  end
  was_active = active
  if ended_at then
    if active or tnow - ended_at > ENDED_WAIT then
      ended_at = nil
    else
      local inf = avvio.read_info(IO_DIR)
      if inf.stato == "errore" and (inf.errore or "") ~= "" then
        ended_at = nil
        reaper.ShowMessageBox("Sessione chiusa: " .. inf.errore .. ".\n\n"
          .. "Le tracce restano come sono, ma non si aggiornano più.\n"
          .. "Per lavorare ancora insieme bisogna aprire una sessione nuova.", TITLE, 0)
      end
    end
  end

  local drawn, draw_err = pcall(draw)
  if not drawn and draw_err ~= last_draw_err then
    last_draw_err = draw_err
    if core then core:notice("error", "Errore nella finestra: " .. tostring(draw_err))
    else wiz.msg = "Errore nella finestra: " .. tostring(draw_err) end
  end
  if gfx.getchar() < 0 then
    shutdown(true) -- finestra chiusa
    return
  end
  reaper.defer(loop)
end

gfx.init(TITLE .. " " .. VERSION, 440, 560)
reaper.SetExtState(SECTION, "alive", tostring(os.time()), false)
last_alive = os.time()
reaper.DeleteExtState(SECTION, "cmd", false)
reaper.atexit(shutdown)
loop()
