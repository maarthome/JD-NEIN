#!/usr/bin/env bash
# build-JD-NEIN.sh - build JEIN (the JD-990 tribute synth, formerly "JD-NEIN") on the dev Pi 5.
# Builds LV2, VST3, CLAP and the standalone app. Pi 5 (Cortex-A76) by default; the Pi 4 tree
# is built only on request. Build only - nothing is installed or copied to a device here;
# install-JD-NEIN.sh and deploy-JD-NEIN.sh do that.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET=JdNein          # the CMake target
PRODUCT=JEIN           # the product name, so the artefacts are JEIN.lv2, JEIN.vst3, ...
JOBS="${JOBS:-4}"
CONFIG=Release
FORMATS=""             # empty: the CMakeLists default (VST3, Standalone, LV2 on Linux; CLAP always)
JUCE_DIR="${JUCE_DIR:-}"
DO_PI5=1
DO_PI4=0
CLEAN=0
DO_DEPS=0
DO_TESTS=0
DO_SWAP=auto           # auto | 1 | 0
SWAP_GB="${SWAP_GB:-4}"
SWAP_FILE=/var/swap-jein-build
SWAP_ACTIVE=0

usage() {
    cat <<'USAGE'
build-JD-NEIN.sh - build JEIN (JD-NEIN) on the dev Pi 5, trixie / aarch64

Usage: ./build-JD-NEIN.sh [options]

Options:
  -?, -h, --help    Show this help and exit.
  --pi4             Also build a Pi 4 tree (Cortex-A72), for the PiPedal device.
  --pi4-only        Build only the Pi 4 tree, skip the Pi 5 tree.
  --lv2-only        Build the LV2 alone (quickest; same as --formats LV2).
  --formats LIST    Semicolon-separated JUCE formats, e.g. "LV2;VST3;Standalone".
                    Default: VST3, Standalone and LV2. The CLAP is always built.
  --debug           Build the Debug configuration instead of Release.
  --clean           Delete the build directory first and configure from scratch.
  --jobs N          Parallel compile jobs (default 4; the Pi 5 here has 4GB RAM).
                    Also honoured as an environment variable: JOBS=4 ./build-JD-NEIN.sh
  --juce DIR        Use an existing JUCE 8 checkout instead of fetching it from GitHub
                    (also: JUCE_DIR=/path/to/JUCE). Saves a long clone on every fresh tree.
  --deps            apt-install the build dependencies, then carry on.
  --tests           Also build and run the engine tests (tests/demo.c).
  --swap            Always add a temporary swap file for the build.
  --no-swap         Never add one (the default is: only when RAM + swap is under 8GB).

Build directories:
  build-pi5         Pi 5 build, -mcpu=cortex-a76   (pi-Stomp, Zynthian, this Pi)
  build-pi4         Pi 4 build, -mcpu=cortex-a72   (PiPedal)

Artefacts land in <build dir>/JdNein_artefacts/<config>/ as:
  LV2/JEIN.lv2, VST3/JEIN.vst3, CLAP/JEIN.clap, Standalone/JEIN

Notes for this Pi:
  - JUCE 8.0.15 and the CLAP extension are fetched from GitHub on the first configure of a
    tree; --juce DIR skips the JUCE clone.
  - JUCE links the Release build with LTO, which is the memory-hungry part: hence 4 jobs and
    the temporary swap file. The swap file is removed again when the script ends, also on
    error or Ctrl+C.
  - The LV2 manifest is written by loading the plugin once, so the build needs a display;
    xvfb-run provides a throwaway one (sudo apt install -y xvfb).

Installing on this Pi is install-JD-NEIN.sh; sending to the devices is deploy-JD-NEIN.sh.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        -\?|-h|--help) usage; exit 0 ;;
        --pi4)       DO_PI4=1 ;;
        --pi4-only)  DO_PI4=1; DO_PI5=0 ;;
        --lv2-only)  FORMATS="LV2" ;;
        --formats)   FORMATS="${2:?--formats needs a list}"; shift ;;
        --debug)     CONFIG=Debug ;;
        --clean)     CLEAN=1 ;;
        --jobs)      JOBS="${2:?--jobs needs a number}"; shift ;;
        --juce)      JUCE_DIR="${2:?--juce needs a directory}"; shift ;;
        --deps)      DO_DEPS=1 ;;
        --tests)     DO_TESTS=1 ;;
        --swap)      DO_SWAP=1 ;;
        --no-swap)   DO_SWAP=0 ;;
        *) echo "Unknown option: $1 (try -?)" >&2; exit 2 ;;
    esac
    shift
done

say()  { printf '\n==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }

bar() {
    local filled=$1 width=$2 i out=''
    for ((i = 0; i < width; i++)); do
        if ((i < filled)); then out+='#'; else out+='-'; fi
    done
    printf '%s' "$out"
}

progress() {
    local cur=$1 total=$2 label=$3 width=40
    local pct=$(( total > 0 ? cur * 100 / total : 0 ))
    local filled=$(( total > 0 ? cur * width / total : 0 ))
    printf '\r    %-9s [%s] %3d%%  %s/%s' "$label" "$(bar "$filled" "$width")" "$pct" "$cur" "$total"
}

install_deps() {
    say "Installing the build dependencies (sudo)"
    sudo apt-get update
    sudo apt-get install -y \
        build-essential cmake ninja-build git pkg-config ccache rsync xvfb \
        libasound2-dev libjack-jackd2-dev libx11-dev libxext-dev libxrandr-dev \
        libxinerama-dev libxcursor-dev libxcomposite-dev libxrender-dev \
        libfreetype-dev libfontconfig1-dev libgl1-mesa-dev
    note "WebKit is not needed: the plugin is built with JUCE_WEB_BROWSER=0."
}

check_tools() {
    local missing=()
    for t in cmake git pkg-config; do
        command -v "$t" >/dev/null 2>&1 || missing+=("$t")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo "Missing build tools: ${missing[*]}" >&2
        echo "Install them with: ./build-JD-NEIN.sh --deps" >&2
        exit 1
    fi
    command -v ninja   >/dev/null 2>&1 || note "ninja-build not found - falling back to make (slower)"
    command -v xvfb-run >/dev/null 2>&1 || \
        note "xvfb-run not found - the LV2 manifest step may fail; sudo apt install -y xvfb"
}

ensure_submodules() {
    if [ ! -e "$REPO/common/README.md" ] && [ -z "$(ls -A "$REPO/common" 2>/dev/null)" ]; then
        say "Fetching the swtd-common submodule"
        git -C "$REPO" submodule update --init --recursive
    fi
}

# A temporary swap file, because the LTO link of four plugin formats does not fit in 4GB.
drop_swap() {
    if [ "$SWAP_ACTIVE" = 1 ]; then
        printf '\n'
        say "Removing the temporary swap file"
        sudo swapoff "$SWAP_FILE" 2>/dev/null || true
        sudo rm -f "$SWAP_FILE" 2>/dev/null || true
        SWAP_ACTIVE=0
    fi
}
trap drop_swap EXIT INT TERM

add_swap() {
    local total_kb
    total_kb=$(awk '/^MemTotal:|^SwapTotal:/ {s += $2} END {print s}' /proc/meminfo)
    if [ "$DO_SWAP" = auto ]; then
        if [ "$total_kb" -ge 8000000 ]; then
            note "RAM + swap is $((total_kb / 1024)) MB - no extra swap needed"
            return 0
        fi
        note "RAM + swap is $((total_kb / 1024)) MB - adding ${SWAP_GB}GB of swap for the LTO link"
    fi
    [ -e "$SWAP_FILE" ] && { note "$SWAP_FILE already exists - leaving it alone"; return 0; }
    if ! sudo -n true 2>/dev/null; then
        note "sudo needs your password for the temporary swap file (--no-swap skips this)"
    fi
    if ! sudo fallocate -l "${SWAP_GB}G" "$SWAP_FILE" 2>/dev/null; then
        sudo dd if=/dev/zero of="$SWAP_FILE" bs=1M count=$((SWAP_GB * 1024)) status=none || {
            note "Could not create $SWAP_FILE - building without extra swap"; return 0; }
    fi
    sudo chmod 600 "$SWAP_FILE"
    sudo mkswap "$SWAP_FILE" >/dev/null
    sudo swapon "$SWAP_FILE"
    SWAP_ACTIVE=1
    note "Swap added: $SWAP_FILE (${SWAP_GB}GB), removed again when this script ends"
}

build_tree() {
    local dir="$REPO/$1" mcpu="$2" label="$3"
    local log="$dir/build-$label.log"

    if [ "$CLEAN" = 1 ]; then note "Removing $1"; rm -rf "$dir"; fi
    mkdir -p "$dir"

    local extra=()
    command -v ninja >/dev/null 2>&1 && extra+=( -G Ninja )
    if command -v ccache >/dev/null 2>&1; then
        extra+=( -DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache )
    fi
    if command -v ld.lld >/dev/null 2>&1; then
        extra+=( -DCMAKE_EXE_LINKER_FLAGS=-fuse-ld=lld
                 -DCMAKE_SHARED_LINKER_FLAGS=-fuse-ld=lld
                 -DCMAKE_MODULE_LINKER_FLAGS=-fuse-ld=lld )
    fi
    [ -n "$JUCE_DIR" ] && extra+=( "-DJN_JUCE_DIR=$JUCE_DIR" )
    [ -n "$FORMATS" ]  && extra+=( "-DJN_FORMATS=$FORMATS" )

    say "Configuring $label ($mcpu, $CONFIG) in $1"
    [ -n "$JUCE_DIR" ] && note "JUCE from $JUCE_DIR" || note "JUCE 8.0.15 comes from GitHub (first configure takes a while)"
    [ -n "$FORMATS" ]  && note "Formats: $FORMATS (+ CLAP)"
    cmake -S "$REPO" -B "$dir" \
        -DCMAKE_BUILD_TYPE="$CONFIG" \
        -DCMAKE_C_FLAGS="$mcpu" -DCMAKE_CXX_FLAGS="$mcpu" \
        "${extra[@]}" >"$dir/configure-$label.log" 2>&1 \
        || { echo "Configure failed - see $dir/configure-$label.log" >&2; tail -25 "$dir/configure-$label.log" >&2; exit 1; }
    note "Configured. Full log: $dir/configure-$label.log"

    # JUCE writes the LV2 manifest by loading the built plugin once, which wants a display.
    local runner=()
    if [ -z "${DISPLAY:-}" ] && command -v xvfb-run >/dev/null 2>&1; then runner=(xvfb-run -a); fi

    say "Building $label with $JOBS jobs - this takes a while on a Pi"
    note "Full log: $log"
    set +e
    "${runner[@]}" cmake --build "$dir" --config "$CONFIG" --parallel "$JOBS" 2>&1 \
        | tee "$log" \
        | while IFS= read -r line; do
              if [[ $line =~ ^\[([0-9]+)/([0-9]+)\] ]]; then
                  progress "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$label"
              elif [[ $line =~ ^\[\ *([0-9]+)%\] ]]; then
                  progress "${BASH_REMATCH[1]}" 100 "$label"
              fi
          done
    local rc=${PIPESTATUS[0]}
    set -e
    printf '\n'
    if [ "$rc" -ne 0 ]; then
        echo "Build of $label failed (exit $rc). Last lines of $log:" >&2
        tail -25 "$log" >&2
        exit "$rc"
    fi

    local art="$dir/${TARGET}_artefacts/$CONFIG"
    note "Done. Artefacts in $1/${TARGET}_artefacts/$CONFIG/"
    ls -1 "$art" 2>/dev/null | sed 's/^/      /'
    if [ -d "$art/LV2/$PRODUCT.lv2" ]; then
        note "LV2 bundle: $(ls -1 "$art/LV2/$PRODUCT.lv2" | tr '\n' ' ')"
    else
        note "WARNING: no $art/LV2/$PRODUCT.lv2 - was LV2 in the formats?"
    fi
}

run_tests() {
    say "Engine tests (tests/demo.c)"
    ( cd "$REPO/tests" && mkdir -p out \
      && cc -O2 -Wall -o demo demo.c ../dsp/jdn.c ../dsp/waves.c ../dsp/params.c \
            ../dsp/params_data.c ../dsp/presets.c ../dsp/fx.c ../dsp/syx.c -lm \
      && ./demo )
    note "Demo WAVs: tests/out/"
}

[ "$DO_DEPS" = 1 ] && install_deps
check_tools
ensure_submodules
[ "$DO_SWAP" = 0 ] || add_swap

START=$(date +%s)
[ "$DO_PI5" = 1 ] && build_tree build-pi5 "-mcpu=cortex-a76" pi5
[ "$DO_PI4" = 1 ] && build_tree build-pi4 "-mcpu=cortex-a72" pi4
[ "$DO_TESTS" = 1 ] && run_tests

ELAPSED=$(( $(date +%s) - START ))
say "Finished in $((ELAPSED / 60)) min $((ELAPSED % 60)) s"
note "Install on this Pi:   ./install-JD-NEIN.sh"
note "Send to the devices:  ./deploy-JD-NEIN.sh"
