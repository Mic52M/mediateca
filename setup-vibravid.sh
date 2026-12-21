#!/bin/bash
# Installa o aggiorna VibraVid, il motore del pannello "Scarica".
# Lo lanciano install.sh e il pulsante "Aggiorna" dell'app (che non ha un
# terminale: qui non si fanno domande). Si può rieseguire quando si vuole.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
# Le app lanciate dal Dock non ereditano il PATH del terminale.
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"

bold()   { printf '\033[1m%s\033[0m\n' "$*"; }
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
red()    { printf '\033[31m%s\033[0m\n' "$*"; }

# Si usa il progetto originale, bloccato alla versione con cui Mediateca è
# stata provata: una più recente potrebbe cambiare l'output che l'app legge.
# Sta in ~/VibraVid, fuori da Documenti: se Documenti è su iCloud, macOS può
# togliere i file dal disco e VibraVid non partirebbe più.
VIBRAVID_DIR="${VIBRAVID_DIR:-$HOME/VibraVid}"
VIBRAVID_REPO="https://github.com/AstraeLabs/VibraVid.git"
VIBRAVID_COMMIT="ed6282fb013436d7326f0fbb4a5c045c5614fd29"   # v1.5.0, 2026-11-10

# ── Python ──────────────────────────────────────────────────────────────
# VibraVid richiede Python 3.10–3.14. Il python3 di Apple è il 3.9: non basta.
python_ok() {
    "$1" -c 'import sys; sys.exit(not ((3,10) <= sys.version_info[:2] <= (3,14)))' >/dev/null 2>&1
}
find_python() {
    local c p
    for c in python3.13 python3.12 python3.11 python3.14 python3.10 python3; do
        p="$(command -v "$c" 2>/dev/null)" || continue
        if python_ok "$p"; then echo "$p"; return 0; fi
    done
    return 1
}

VENV_PY="$VIBRAVID_DIR/venv/bin/python"
PYTHON=""
if ! python_ok "$VENV_PY"; then
    if ! PYTHON="$(find_python)"; then
        if command -v brew >/dev/null 2>&1; then
            bold "► Installo Python 3.13 (quello di macOS è troppo vecchio per VibraVid)…"
            brew install python@3.13
        fi
        if ! PYTHON="$(find_python)"; then
            red "✗ Serve Python 3.10 o più recente."
            echo "  Installa Homebrew (https://brew.sh), poi:  brew install python@3.13"
            exit 1
        fi
    fi
fi

# ── Codice ──────────────────────────────────────────────────────────────
# config.toml e login.toml sono tracciati da git: li mettiamo da parte e li
# rimettiamo, così le impostazioni dell'utente restano.
vibravid_checkout() {
    local tmp f; tmp="$(mktemp -d)"
    cp "$VIBRAVID_DIR/Conf/config.toml" "$VIBRAVID_DIR/Conf/login.toml" "$tmp/" 2>/dev/null || true
    git -C "$VIBRAVID_DIR" fetch --quiet --depth 1 "$VIBRAVID_REPO" "$VIBRAVID_COMMIT"
    git -C "$VIBRAVID_DIR" checkout --quiet --force -B main FETCH_HEAD
    for f in config.toml login.toml; do
        if [ -f "$tmp/$f" ]; then cp "$tmp/$f" "$VIBRAVID_DIR/Conf/$f"; fi
    done
    rm -rf "$tmp"
}

if ! git -C "$VIBRAVID_DIR" rev-parse --verify --quiet HEAD >/dev/null 2>&1 \
    || [ ! -d "$VIBRAVID_DIR/.git" ]; then
    # Prima installazione, o una precedente interrotta a metà.
    bold "► Scarico VibraVid (motore di download online)…"
    mkdir -p "$VIBRAVID_DIR"
    git -C "$VIBRAVID_DIR" init --quiet
    vibravid_checkout
    green "✓ VibraVid scaricato"
elif [ ! -f "$VIBRAVID_DIR/Conf/config.toml" ]; then
    # Vecchia versione (1.2.x), con la configurazione in JSON.
    yellow "► VibraVid è una versione vecchia: la aggiorno."
    stamp="$(date +%Y%m%d-%H%M%S)"
    if [ -d "$VIBRAVID_DIR/Conf" ]; then
        cp -R "$VIBRAVID_DIR/Conf" "$VIBRAVID_DIR/Conf.backup-$stamp"
        echo "  copia della vecchia configurazione: $VIBRAVID_DIR/Conf.backup-$stamp"
    fi
    git -C "$VIBRAVID_DIR" branch -f "backup-prima-dell-aggiornamento-$stamp" HEAD 2>/dev/null || true
    vibravid_checkout
    green "✓ VibraVid aggiornato (i video già scaricati non sono stati toccati)"
elif [ "$(git -C "$VIBRAVID_DIR" rev-parse HEAD)" != "$VIBRAVID_COMMIT" ]; then
    yellow "► Porto VibraVid alla versione provata con questa app"
    vibravid_checkout
else
    green "✓ VibraVid già presente in $VIBRAVID_DIR"
fi

# I video vanno in ~/Movies/Mediateca, anch'essa fuori da iCloud. Si cambia
# solo il valore di fabbrica, e solo se lì non c'è già qualcosa di scaricato.
if [ ! -d "$VIBRAVID_DIR/Video" ] && grep -q '^root_path = "Video"' "$VIBRAVID_DIR/Conf/config.toml"; then
    mkdir -p "$HOME/Movies/Mediateca"
    sed -i '' "s#^root_path = \"Video\"#root_path = \"$HOME/Movies/Mediateca\"#" "$VIBRAVID_DIR/Conf/config.toml"
fi

# Correzioni di Mediateca a VibraVid, in attesa che arrivino nel progetto
# originale (cartella patches/). Si applicano solo se non sono già presenti.
for p in "$REPO_DIR"/patches/vibravid-*.patch; do
    [ -f "$p" ] || continue
    if git -C "$VIBRAVID_DIR" apply --reverse --check "$p" 2>/dev/null; then
        continue
    elif git -C "$VIBRAVID_DIR" apply "$p"; then
        green "✓ correzione applicata a VibraVid: $(basename "$p")"
    else
        yellow "  correzione non applicabile (forse non serve più): $(basename "$p")"
    fi
done

# ── Ambiente Python ─────────────────────────────────────────────────────
if [ -n "$PYTHON" ]; then
    bold "► Creo l'ambiente Python di VibraVid (una volta sola, ~1-2 minuti)…"
    # --clear: rifà anche un ambiente creato in passato col Python di Apple.
    "$PYTHON" -m venv --clear "$VIBRAVID_DIR/venv"
    "$VENV_PY" -m pip install --quiet --upgrade pip
fi
# curl_cffi >= 0.15 non si importa con Python di conda/pyenv su macOS
# (symbol not found '_CFRelease'): si blocca alla 0.14.
"$VENV_PY" -m pip install --quiet --disable-pip-version-check \
    -r "$VIBRAVID_DIR/requirements.txt" "curl_cffi<0.15"
green "✓ Ambiente Python di VibraVid pronto"

# ── Domini dei siti ─────────────────────────────────────────────────────
# L'elenco incluso in Mediateca aggiunge i siti che mancano, senza cambiare gli
# indirizzi già presenti. A ogni avvio VibraVid lo aggiorna poi da internet.
"$VENV_PY" - "$REPO_DIR/defaults/domains.json" "$VIBRAVID_DIR/Conf/domains.json" <<'PY'
import json, os, sys
source, target = sys.argv[1:]
with open(source, encoding="utf-8") as f:
    merged = json.load(f)
try:
    with open(target, encoding="utf-8") as f:
        merged.update(json.load(f))
except (OSError, ValueError):
    pass
tmp = target + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(merged, f, indent=4, ensure_ascii=False)
os.replace(tmp, target)
print(f"  {len(merged)} siti in elenco")
PY
green "✓ Domini importati"
