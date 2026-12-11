#!/bin/bash
# aggiorna.sh — copia le ultime versioni dai progetti dentro questo repo ReaPack
# e scrive le intestazioni (@description, @version, ...) che ReaPack legge.
#
# Uso:  ./aggiorna.sh "cosa e' cambiato"
# Poi:  git add -A && git commit -m "..."  →  reapack-index --commit  →  git push
#
# Versioni:
#   Collab  → dal file VERSIONE.txt del progetto JBG_Collab
#   Plugin  → da Info.plist del .vst3 compilato in build-plugin (CFBundleShortVersionString)
# ReaPack aggiorna solo se la versione cresce: alzala nel progetto prima di lanciare questo.

set -euo pipefail
cd "$(dirname "$0")"

NOTE="${1:-Aggiornamento}"
WS="$HOME/Desktop/AI_Workspace"

# ---------------------------------------------------------------- Collab (script Lua + sidecar Python)
SRC="$WS/JBG_Collab"
DST="Collab"
VER="$(tr -d '[:space:]' < "$SRC/VERSIONE.txt")"

rm -rf "$DST"
mkdir -p "$DST/lib" "$DST/sidecar/jbg_collab"
cp "$SRC"/reaper/JBG_Collab_Checkout.lua "$SRC"/reaper/JBG_Collab_Rilascia.lua "$DST/"
cp "$SRC"/reaper/lib/*.lua "$DST/lib/"
cp "$SRC"/sidecar/avvia.py "$DST/sidecar/"
cp "$SRC"/sidecar/jbg_collab/*.py "$DST/sidecar/jbg_collab/"

{
  cat <<EOF
-- @description JBG Collab
-- @author JBG
-- @version $VER
-- @changelog $NOTE
-- @about
--   Lavorare in due sullo stesso progetto REAPER sulla stessa rete locale.
--   Serve Python 3 (sul Mac di solito c'e' gia').
-- @provides
--   [main] JBG_Collab_Checkout.lua
--   [main] JBG_Collab_Rilascia.lua
--   lib/*.lua
--   sidecar/avvia.py
--   sidecar/jbg_collab/*.py

EOF
  cat "$SRC/reaper/JBG_Collab.lua"
} > "$DST/JBG_Collab.lua"
echo "Collab $VER copiato"

# ---------------------------------------------------------------- Bonkarround (JSFX)
SRC="$WS/JBG_Bonkarround/src"
DST="Effetti"
BVER="0.1.0"   # alzala qui quando pubblichi una versione nuova di Bonkarround

rm -rf "$DST"
mkdir -p "$DST"
cp "$SRC"/*.jsfx-inc "$DST/"
{
  cat <<EOF
// @description JBG Bonkarround (delay multicanale a 8 tap)
// @author JBG
// @version $BVER
// @changelog $NOTE
// @about
//   Delay multicanale: 8 echi posizionati nello spazio surround (fino a 7.1).
// @provides
//   *.jsfx-inc

EOF
  cat "$SRC/JBG_MultiSlap.jsfx"
} > "$DST/JBG_Bonkarround.jsfx"
echo "Bonkarround $BVER copiato"

# ---------------------------------------------------------------- Plugin VST3 (finiscono in UserPlugins/FX)
plugin() {   # $1 = nome del plugin (come il .vst3), $2 = descrizione breve
  local NAME="$1" ABOUT="$2"
  local P="${NAME#JBG }"   # "JBG Bonkvolver" -> "Bonkvolver"
  local BUNDLE="$WS/JBG_$P/build-plugin/plugin/JBG_${P}_artefacts/Release/VST3/$NAME.vst3"
  local CAT="Plugin"
  local V
  V="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$BUNDLE/Contents/Info.plist")"

  mkdir -p "$CAT/FX"
  rm -rf "$CAT/FX/$NAME.vst3"
  cp -R "$BUNDLE" "$CAT/FX/"
  find "$CAT/FX/$NAME.vst3" -name .DS_Store -delete

  {
    echo "@description $NAME (VST3, Mac Apple Silicon)"
    echo "@author JBG"
    echo "@version $V"
    echo "@changelog $NOTE"
    echo "@about"
    echo "  $ABOUT"
    echo "  Viene installato in UserPlugins/FX: dopo l'installazione riavvia REAPER."
    echo "@provides"
    (cd "$CAT" && find "FX/$NAME.vst3" -type f | sort | sed 's/^/  [darwin-arm64] /')
  } > "$CAT/$NAME.ext"
  echo "$NAME $V copiato"
}

plugin "JBG Bonkvolver" "Riverbero a convoluzione multicanale (da mono a 7.1)."
plugin "JBG BonkAlign"  "Tiene in fase piu' microfoni sulla stessa sorgente, anche quando si muovono."
