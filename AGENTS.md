# Istruzioni per gli agenti AI che lavorano su JBG_ReaPack

Repo **ReaPack pubblico** `JonahBGardose/JBG_ReaPack` con i tool di Jonah per REAPER. Creato il 2026-12-11.
Indirizzo per REAPER: `https://github.com/JonahBGardose/JBG_ReaPack/raw/main/index.xml`

## Cosa contiene
| Pacchetto | Cartella qui | Da dove viene | Versione presa da |
|---|---|---|---|
| JBG Collab (script Lua + sidecar Python) | `Collab/` | `AI_Workspace/JBG_Collab` (`reaper/`, `sidecar/`) | `VERSIONE.txt` del progetto |
| JBG Bonkarround (JSFX) | `Effetti/` | `AI_Workspace/JBG_Bonkarround/src` | `BVER` in `aggiorna.sh` |
| JBG Bonkvolver (VST3, arm64) | `Plugin/` | `JBG_Bonkvolver/build-plugin/.../Release/VST3` | `Info.plist` del `.vst3` |
| JBG BonkAlign (VST3, arm64) | `Plugin/` | `JBG_BonkAlign/build-plugin/.../Release/VST3` | `Info.plist` del `.vst3` |

Le cartelle `Collab/`, `Effetti/`, `Plugin/` sono **copie generate** da `aggiorna.sh`: non modificarle a mano
(le modifiche si fanno nei progetti). `index.xml` lo scrive solo `reapack-index`.

## L'utente
- **Jonah**, principiante con codice e terminale: rispondere in italiano, breve, spiegando ogni comando.
- Il repo è **pubblico**: ogni `git push` pubblica. Chiedere sempre prima. Niente dati di lavoro (Invader Studios),
  password o percorsi di progetti veri.

## Pubblicare una versione nuova
1. Alzare la versione nel progetto (vedi tabella) e, per i plugin, ricompilare (`build-plugin`).
2. Da questa cartella:
   ```bash
   export PATH=/opt/homebrew/opt/ruby/bin:/opt/homebrew/lib/ruby/gems/4.0.0/bin:$PATH
   ./aggiorna.sh "cosa e' cambiato"
   git add -A && git commit -m "..."
   reapack-index --check
   reapack-index --commit
   git push
   ```
   `reapack-index --check` controlla le intestazioni; `--commit` aggiorna `index.xml` e lo salva con un commit.
   ReaPack aggiorna gli utenti solo se la versione **cresce**. Una versione già pubblicata non si ripubblica con lo
   stesso numero.

## Strumenti
- `reapack-index` 1.2.6 (gem Ruby, Ruby di Homebrew) + `pandoc` (Homebrew, serve per `@about`).
- `.reapack-index.conf`: nome del repo e file da **non** indicizzare come pacchetti (librerie, moduli, bundle).
  Un file nuovo che non è un pacchetto va aggiunto lì con `--ignore`, altrimenti `--check` fallisce con "missing tag 'version'".

## Da sapere
- Dal 2026-12-11 sul Mac di Jonah i quattro tool si installano **solo da ReaPack**: le copie a mano
  (`Effects/JBG/JBG_MultiSlap.jsfx`, `Scripts/JBG/JBG_Collab`, i `.vst3` in `~/Library/Audio/Plug-Ins/VST3`) sono state tolte.
- I VST3 vanno in `UserPlugins/FX/` della cartella di REAPER (ReaPack non può scrivere in `~/Library/Audio/Plug-Ins`).
  Verificare alla prima installazione che REAPER li veda; se no, aggiungere la cartella in Preferences > Plug-ins > VST.
- Bonkvolver e BonkAlign usano JUCE: licenza (AGPLv3 o Starter) ancora da scegliere. BonkAlign 0.1.0 è incompleto.
- Bonkarround: nel repo il file si chiama `JBG_Bonkarround.jsfx`, nel progetto `JBG_MultiSlap.jsfx` (vedi l'`AGENTS.md` del progetto).
- Ogni progetto ha nel suo `AGENTS.md` una sezione "Distribuzione con ReaPack": se cambia qualcosa qui, aggiornarla.
