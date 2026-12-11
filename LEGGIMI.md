# JBG ReaPack

Repository ReaPack con i pacchetti JBG.

| Pacchetto | Tipo | Dove finisce |
|---|---|---|
| JBG Bonkarround | effetto JSFX | Effects/JBG ReaPack/Effetti |
| JBG Collab | script Lua + sidecar Python | Scripts/JBG ReaPack/Collab |
| JBG Bonkvolver | plugin VST3 (Mac Apple Silicon) | UserPlugins/FX |
| JBG BonkAlign | plugin VST3 (Mac Apple Silicon) | UserPlugins/FX |

## Aggiungerlo in REAPER

Extensions > ReaPack > Import repositories... e incolla:

    https://github.com/JonahBGardose/JBG_ReaPack/raw/main/index.xml

Poi Extensions > ReaPack > Browse packages, cerca "JBG" e installa. Per i plugin riavvia REAPER.

## Pubblicare una versione nuova

1. Alza la versione nel progetto (Collab: `VERSIONE.txt`; plugin: versione nel CMakeLists, ricompila e installa il .vst3).
2. Da questa cartella:

        ./aggiorna.sh "cosa e' cambiato"
        git add -A && git commit -m "Aggiornamento"
        reapack-index --commit
        git push

`reapack-index` sta in `/opt/homebrew/lib/ruby/gems/4.0.0/bin` (serve anche `pandoc`, installato con Homebrew).
