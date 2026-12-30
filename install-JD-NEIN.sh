#!/usr/bin/env bash
# install-JD-NEIN.sh - install the built JEIN (JD-NEIN) into this Pi 5's own plugin folders.
# Local install only; sending to pi-Stomp, Zynthian and PiPedal is deploy-JD-NEIN.sh.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET=JdNein
PRODUCT=JEIN
BUILD_DIR="$REPO/build-pi5"
CONFIG=Release
FORMATS="lv2,vst3,clap,app"

usage() {
    cat <<'USAGE'
install-JD-NEIN.sh - install JEIN (JD-NEIN) on the dev Pi 5 itself

Usage: ./install-JD-NEIN.sh [options]

Options:
  -?, -h, --help    Show this help and exit.
  --formats LIST    Comma-separated: lv2,vst3,clap,app (default: all four).
  --debug           Install from the Debug build instead of Release.
  --build-dir DIR   Build directory to install from (default: build-pi5).

Where it installs on this Pi:
  LV2         ~/.lv2/JEIN.lv2
  VST3        ~/.vst3/JEIN.vst3
  CLAP        ~/.clap/JEIN.clap
  Standalone  ~/.local/bin/jein

Locally built plugins stay in the home folder; nothing is written to /usr/lib/lv2.
Patches and settings of the plugin itself live in ~/Documents/JEIN (upstream's own folder)
and are never touched here.
Build first with ./build-JD-NEIN.sh
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        -\?|-h|--help) usage; exit 0 ;;
        --formats)   FORMATS="${2:?--formats needs a list}"; shift ;;
        --debug)     CONFIG=Debug ;;
        --build-dir) BUILD_DIR="$REPO/${2:?--build-dir needs a directory}"; shift ;;
        *) echo "Unknown option: $1 (try -?)" >&2; exit 2 ;;
    esac
    shift
done

say()  { printf '\n==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }

ART="$BUILD_DIR/${TARGET}_artefacts/$CONFIG"
if [ ! -d "$ART" ]; then
    echo "No build found at $ART" >&2
    echo "Build it first: ./build-JD-NEIN.sh" >&2
    exit 1
fi

wants() { case ",$FORMATS," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

installed=0
total=0
for f in lv2 vst3 clap app; do wants "$f" && total=$((total + 1)) || true; done

step() {
    installed=$((installed + 1))
    printf '    [%d/%d] %s\n' "$installed" "$total" "$1"
}

say "Installing $PRODUCT ($CONFIG) from $(basename "$BUILD_DIR")"

if wants lv2; then
    step "LV2  -> ~/.lv2/$PRODUCT.lv2"
    if [ -d "$ART/LV2/$PRODUCT.lv2" ]; then
        mkdir -p "$HOME/.lv2"
        rm -rf "$HOME/.lv2/$PRODUCT.lv2"
        cp -r "$ART/LV2/$PRODUCT.lv2" "$HOME/.lv2/"
    else
        note "      not built - skipped (build without --formats, or with LV2 in the list)"
    fi
fi

if wants vst3; then
    step "VST3 -> ~/.vst3/$PRODUCT.vst3"
    if [ -d "$ART/VST3/$PRODUCT.vst3" ]; then
        mkdir -p "$HOME/.vst3"
        rm -rf "$HOME/.vst3/$PRODUCT.vst3"
        cp -r "$ART/VST3/$PRODUCT.vst3" "$HOME/.vst3/"
    else
        note "      not built - skipped"
    fi
fi

if wants clap; then
    step "CLAP -> ~/.clap/$PRODUCT.clap"
    if [ -e "$ART/CLAP/$PRODUCT.clap" ]; then
        mkdir -p "$HOME/.clap"
        rm -rf "$HOME/.clap/$PRODUCT.clap"
        cp -r "$ART/CLAP/$PRODUCT.clap" "$HOME/.clap/"
    else
        note "      not built - skipped"
    fi
fi

if wants app; then
    step "App  -> ~/.local/bin/jein"
    if [ -f "$ART/Standalone/$PRODUCT" ]; then
        mkdir -p "$HOME/.local/bin"
        cp "$ART/Standalone/$PRODUCT" "$HOME/.local/bin/jein"
        chmod +x "$HOME/.local/bin/jein"
    else
        note "      not built - skipped"
    fi
fi

say "Installed"
if wants lv2 && command -v lv2ls >/dev/null 2>&1; then
    note "lv2ls says:"
    lv2ls | grep -i -e jein -e jd-nein | sed 's/^/      /' || note "      (not listed - check ~/.lv2/$PRODUCT.lv2)"
fi
note "Run the app with: jein   (if ~/.local/bin is on your PATH)"
note "The X11 panel needs a display: over ssh use -X, or run it on the Pi's own screen."
