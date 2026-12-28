#!/usr/bin/env bash
# Copies the XScanner EA into every MT5 install inside the Wine prefix, removes the old XAUScalper
# files, then tries to compile the EA.
# Usage:  ./scripts/install.sh
set -euo pipefail

WINE="${WINE:-$HOME/wine-staging/bin/wine}"
export WINEPREFIX="${WINEPREFIX:-$HOME/.mt5}"
export WINEDEBUG=-all

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EA_SRC="$REPO_DIR/src/XScanner.mq5"

[ -x "$WINE" ]   || { echo "Wine not found at $WINE (set WINE=/path/to/wine)"; exit 1; }
[ -f "$EA_SRC" ] || { echo "Source not found: $EA_SRC"; exit 1; }

EDITOR_EXE="$(find "$WINEPREFIX/drive_c" -iname 'MetaEditor64.exe' 2>/dev/null | head -n1)"
[ -n "$EDITOR_EXE" ] || { echo "MetaEditor64.exe not found under $WINEPREFIX/drive_c"; exit 1; }

mapfile -t MQL5_DIRS < <(find "$WINEPREFIX/drive_c" -type d -path '*/MQL5/Experts' -printf '%h\n' 2>/dev/null)
[ "${#MQL5_DIRS[@]}" -gt 0 ] || { echo "No MQL5 folder found. Start MT5 once first."; exit 1; }

compile() {   # $1 = .mq5 file, $2 = MQL5 folder
  local src="$1" mql5="$2" base="${1%.mq5}"
  # keep the last compiled .ex5: under Wine the command-line compile usually fails, and deleting
  # it would make the EA disappear from MT5's Navigator until F7 is pressed
  local before=0
  [ -f "$base.ex5" ] && before=$(stat -c %Y "$base.ex5")
  rm -f "$base.log"
  local win_src win_mql5
  win_src="$("$WINE" winepath -w "$src" 2>/dev/null | tr -d '\r')"
  win_mql5="$("$WINE" winepath -w "$mql5" 2>/dev/null | tr -d '\r')"
  "$WINE" "$EDITOR_EXE" /compile:"$win_src" /inc:"$win_mql5" /log >/dev/null 2>&1 || true
  if [ -f "$base.ex5" ] && [ "$(stat -c %Y "$base.ex5")" -gt "$before" ]; then
    echo "    $(basename "$src"): compiled OK"
  else
    echo "    $(basename "$src"): NOT compiled here (the previous version stays in MT5). Open it in MetaEditor and press F7."
    if [ -f "$base.log" ]; then
      iconv -f UTF-16LE -t UTF-8 "$base.log" 2>/dev/null | grep -Ei 'error|warning|result' || true
    fi
  fi
}

for mql5 in "${MQL5_DIRS[@]}"; do
  echo "==> $mql5"
  # remove the retired XAUScalper files from this install
  rm -rf "$mql5/Include/XAUScalper" "$mql5/Experts/XAUScalper.mq5" "$mql5/Experts/XAUScalper.ex5"
  rm -f "$mql5/Profiles/Tester/structure_gold.set" "$mql5/Profiles/Tester/structure_btc.set"
  cp "$EA_SRC" "$mql5/Experts/XScanner.mq5"
  echo "    XScanner copied"
  compile "$mql5/Experts/XScanner.mq5" "$mql5"
done

echo
echo "Next: in MetaEditor, F7 on Experts/XScanner.mq5. Then attach XScanner to ONE chart per"
echo "account (any symbol). It scans every pair in its InpSymbols list."
