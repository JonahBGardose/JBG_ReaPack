-- JBG_Collab_Rilascia.lua — Rilascia tracce selezionate (JBG_Collab)
local function main()
    -- 1. Leggi lo stato "alive" e convertilo in numero
    local alive = tonumber(reaper.GetExtState("JBG_Collab", "alive"))

    -- 2. Se manca o è scaduto (> 3 secondi), avvisa ed esci
    if not alive or (os.time() - alive) > 3 then
        reaper.ShowMessageBox("JBG_Collab non è attivo.\nAvvia prima lo script JBG_Collab.", "JBG_Collab", 0)
        return
    end

    -- 3. Se non ci sono tracce selezionate, avvisa ed esci
    if reaper.CountSelectedTracks(0) == 0 then
        reaper.ShowMessageBox("Seleziona almeno una traccia.", "JBG_Collab", 0)
        return
    end

    -- 4. Altrimenti, invia l'ordine di rilascio allo script principale
    reaper.SetExtState("JBG_Collab", "cmd", "release", false)
end

main()
