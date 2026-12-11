-- JBG_Collab_Checkout.lua — Checkout tracce selezionate (JBG_Collab)

local function main()
    -- 1. Leggi e convertilo
    local alive = tonumber(reaper.GetExtState("JBG_Collab", "alive"))

    -- 2. Verifica che JBG_Collab sia attivo e recente
    if not alive or os.time() - alive > 3 then
        reaper.ShowMessageBox("JBG_Collab non è attivo.\nAvvia prima lo script JBG_Collab.", "JBG_Collab", 0)
        return
    end

    -- 3. Verifica che ci siano tracce selezionate
    if reaper.CountSelectedTracks(0) == 0 then
        reaper.ShowMessageBox("Seleziona almeno una traccia.", "JBG_Collab", 0)
        return
    end

    -- 4. Invia l'ordine di checkout allo script principale
    reaper.SetExtState("JBG_Collab", "cmd", "claim", false)
end

main()
