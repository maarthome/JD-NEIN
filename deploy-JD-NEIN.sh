#!/usr/bin/env bash
# deploy-JD-NEIN.sh - send the built JEIN (JD-NEIN) to the devices that can host it.
# Installing on the dev Pi 5 itself is install-JD-NEIN.sh.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET=JdNein
PRODUCT=JEIN
CONFIG=Release
DRY=0
RESTART=0

# Device table - this script is self-contained and carries its own.
#   name | ssh target | build tree | LV2 dir | CLAP dir (- for none) | needs sudo | service (- for none)
DEVICES=(
  "pistomp|pistomp@pistomp.local|build-pi5|/home/pistomp/.lv2|-|0|mod-ui"
  "zynthian|root@zynthian.local|build-pi5|/usr/local/lib/lv2|/usr/local/lib/clap|0|zynthian"
  "pipedal|pipedal@pipedal.local|build-pi4|/usr/lib/lv2|-|1|pipedald"
)

usage() {
    cat <<'USAGE'
deploy-JD-NEIN.sh - send JEIN (JD-NEIN) to the plugin devices

Usage: ./deploy-JD-NEIN.sh [options] [device ...]

With no device named, every device below is deployed to.

Options:
  -?, -h, --help   Show this help and exit.
  --debug          Deploy the Debug build instead of Release.
  --dry-run        Say what would be copied, copy nothing.
  --restart        Restart the host's service afterwards so it rescans the plugins
                   (pi-Stomp: mod-ui, Zynthian: zynthian, PiPedal: pipedald).

Devices and the paths used on each:
  pistomp    pistomp@pistomp.local     (Pi 5, built from build-pi5)
             LV2   /home/pistomp/.lv2
             Neural models and IRs live in /home/pistomp/data/user-files
  zynthian   root@zynthian.local       (Pi 5, built from build-pi5)
             LV2   /usr/local/lib/lv2
             CLAP  /usr/local/lib/clap
  pipedal    pipedal@pipedal.local     (Pi 4, built from build-pi4, copied with sudo)
             LV2   /usr/lib/lv2

The PiPedal is a Pi 4, so it needs the Cortex-A72 tree: ./build-JD-NEIN.sh --pi4
A Pi 5 binary would die with an illegal instruction there.

JEIN is a JUCE plugin with no control ports of its own, so the MOD UI and the Zynthian
control pages show it without a panel of knobs; its own X11 window is the way to edit it.
Patches the plugin writes stay on each device in ~/Documents/JEIN.

MOD-Desktop is not a deploy target. The dev Pi 5 itself is install-JD-NEIN.sh.
A device that cannot be reached is skipped, the rest still go, and the exit status is non-zero.
USAGE
}

WANTED=()
while [ $# -gt 0 ]; do
    case "$1" in
        -\?|-h|--help) usage; exit 0 ;;
        --debug)   CONFIG=Debug ;;
        --dry-run) DRY=1 ;;
        --restart) RESTART=1 ;;
        -*) echo "Unknown option: $1 (try -?)" >&2; exit 2 ;;
        *)  WANTED+=("$1") ;;
    esac
    shift
done

say()  { printf '\n==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }

SKIPPED=()
DONE=()

# Copies either a bundle directory (LV2) or a single file (the CLAP is one plain
# shared library on Linux, not a bundle - rsyncing it as a directory fails).
copy_item() {
    local src=$1 host=$2 dest=$3 needs_sudo=$4
    local name; name="$(basename "${src%/}")"
    local rp=()
    [ "$needs_sudo" = 1 ] && rp=(--rsync-path="sudo rsync")

    if [ "$DRY" = 1 ]; then
        note "[dry-run] copy $name -> $host:$dest/$name"
        return 0
    fi

    if [ "$needs_sudo" = 1 ]; then
        ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "sudo mkdir -p '$dest'"
    else
        ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "mkdir -p '$dest'"
    fi

    if [ -d "$src" ]; then
        rsync -a --delete "${rp[@]}" "${src%/}/" "$host:$dest/$name/"
    else
        rsync -a "${rp[@]}" "$src" "$host:$dest/$name"
    fi
}

restart_service() {
    local host=$1 service=$2 needs_sudo=$3
    [ "$service" = "-" ] && return 0
    if [ "$DRY" = 1 ]; then note "[dry-run] restart $service on $host"; return 0; fi
    note "restarting $service"
    if [ "$needs_sudo" = 1 ]; then
        ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "sudo systemctl restart $service" \
            || note "could not restart $service (carrying on)"
    else
        ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "systemctl restart $service" \
            || note "could not restart $service (carrying on)"
    fi
}

reachable() {
    ssh -o BatchMode=yes -o ConnectTimeout=5 "$1" true >/dev/null 2>&1
}

wanted_device() {
    if [ ${#WANTED[@]} -eq 0 ]; then return 0; fi
    local d
    for d in "${WANTED[@]}"; do
        if [ "$d" = "$1" ]; then return 0; fi
    done
    return 1
}

# Check the names given actually exist in the table.
if [ ${#WANTED[@]} -gt 0 ]; then
    for w in "${WANTED[@]}"; do
        found=0
        for row in "${DEVICES[@]}"; do
            if [ "${row%%|*}" = "$w" ]; then found=1; fi
        done
        if [ "$found" != 1 ]; then
            echo "Unknown device: $w (try -?)" >&2
            exit 2
        fi
    done
fi

if [ "$DRY" = 0 ] && ! command -v rsync >/dev/null 2>&1; then
    echo "rsync is needed. Install it: sudo apt install -y rsync" >&2
    exit 1
fi

step=0
for row in "${DEVICES[@]}"; do
    IFS='|' read -r name host tree lv2dir clapdir needs_sudo service <<<"$row"
    wanted_device "$name" || continue
    step=$((step + 1))

    say "[$step] $name ($host)"

    ART="$REPO/$tree/${TARGET}_artefacts/$CONFIG"
    if [ ! -d "$ART/LV2/$PRODUCT.lv2" ]; then
        note "SKIP: no $CONFIG LV2 build in $tree/"
        if [ "$tree" = build-pi4 ]; then
            note "      build it with: ./build-JD-NEIN.sh --pi4"
        else
            note "      build it with: ./build-JD-NEIN.sh"
        fi
        SKIPPED+=("$name (nothing built in $tree)")
        continue
    fi

    if ! reachable "$host"; then
        note "SKIP: cannot reach $host over ssh"
        SKIPPED+=("$name (unreachable)")
        continue
    fi

    note "LV2  -> $host:$lv2dir/$PRODUCT.lv2"
    copy_item "$ART/LV2/$PRODUCT.lv2" "$host" "$lv2dir" "$needs_sudo"

    if [ "$clapdir" != "-" ] && [ -e "$ART/CLAP/$PRODUCT.clap" ]; then
        note "CLAP -> $host:$clapdir/$PRODUCT.clap"
        copy_item "$ART/CLAP/$PRODUCT.clap" "$host" "$clapdir" "$needs_sudo"
    fi

    [ "$RESTART" = 1 ] && restart_service "$host" "$service" "$needs_sudo"

    DONE+=("$name")
    note "ok"
done

say "Summary"
if [ ${#DONE[@]} -gt 0 ]; then
    note "Deployed to: ${DONE[*]}"
else
    note "Deployed to: nothing"
fi

if [ ${#SKIPPED[@]} -gt 0 ]; then
    note "Skipped:"
    for s in "${SKIPPED[@]}"; do note "  - $s"; done
    exit 1
fi
exit 0
