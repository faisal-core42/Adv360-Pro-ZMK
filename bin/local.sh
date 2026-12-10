#!/usr/bin/env bash
# Local (macOS) build + flash for the Advantage 360 Pro, Clique-compatible firmware.
#   bin/local.sh                 build left half, then flash it and reset Clique's stored keymap
#   bin/local.sh build [left|right]
#   bin/local.sh flash [left|right]
#   bin/local.sh reset           clear Studio keymap overrides on the left half, then verify
#   bin/local.sh verify          compare build/last-dump (live keymap) with config/adv360.keymap
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
DUMP_TOOL=${DUMP_TOOL:-$HOME/dev/adv360-layout-dump}
export ZEPHYR_SDK_INSTALL_DIR=${ZEPHYR_SDK_INSTALL_DIR:-$HOME/zephyr-sdk-0.16.8}
export PATH="$ROOT/.venv/bin:$PATH"
# Zephyr 3.5 predates CMake 4; these keep it happy.
export ZEPHYR_TOOLCHAIN_VARIANT=zephyr
export CMAKE_POLICY_VERSION_MINIMUM=3.5
export PYTHONWARNINGS=ignore::UserWarning
VOLUME=/Volumes/ADV360PRO

build() {
  local side=${1:-left}
  if [ -f config/private.dtsi ] && ! grep -q '#include "private.dtsi"' config/adv360.keymap; then
    echo "config/private.dtsi exists but config/adv360.keymap no longer includes it (Keymap Editor may have dropped it)." >&2
    echo "Re-add these lines at the end of config/adv360.keymap:" >&2
    printf '#if __has_include("private.dtsi")\n#include "private.dtsi"\n#endif\n' >&2
    exit 1
  fi
  local studio=()
  [ "$side" = left ] && studio=(-S studio-rpc-usb-uart -- -DZMK_CONFIG="$ROOT/config" -DCONFIG_ZMK_STUDIO=y)
  [ "$side" = right ] && studio=(-- -DZMK_CONFIG="$ROOT/config")
  (
    trap 'git checkout -q config/version.dtsi' EXIT
    bin/get_version_local.sh clique >/dev/null
    west build -p auto -s zmk/app -d "build/$side" -b "adv360_$side" "${studio[@]}"
  )
  mkdir -p firmware
  cp "build/$side/zephyr/zmk.uf2" "firmware/$side.uf2"
  echo "Built firmware/$side.uf2"
}

wait_for() {
  local secs=$1; shift
  for _ in $(seq "$secs"); do "$@" && return 0; sleep 1; done
  return 1
}

flash() {
  local side=${1:-left}
  local uf2="firmware/$side.uf2"
  [ -f "$uf2" ] || { echo "Missing $uf2, run: bin/local.sh build $side" >&2; exit 1; }
  echo "Put the $(echo "$side" | tr a-z A-Z) half into bootloader mode (Mod + its &bootloader key, or double-tap reset)..."
  wait_for 180 test -d "$VOLUME" || { echo "Timed out waiting for $VOLUME" >&2; exit 1; }
  sleep 3 # a copy issued the instant the volume mounts can be silently dropped
  # Success = the bootloader unmounts the volume and reboots; cp itself may error out when that happens.
  local attempt
  for attempt in 1 2 3; do
    cp -X "$uf2" "$VOLUME/" 2>/dev/null || true
    sync
    wait_for 20 bash -c "[ ! -d $VOLUME ]" && break
    echo "Volume still mounted, retrying copy ($attempt/3)..."
  done
  [ ! -d "$VOLUME" ] || { echo "Flash failed: $VOLUME never unmounted" >&2; exit 1; }
  echo "Flashed $uf2, waiting for the keyboard to restart..."
  [ "$side" = left ] || return 0
  wait_for 60 bash -c "ls /dev/cu.usbmodem* >/dev/null 2>&1" || { echo "Keyboard serial port didn't appear" >&2; exit 1; }

  reset
}

# Keymap overrides saved by Clique/Studio would mask the new keymap; clear them (BT pairings are kept).
reset() {
  [ -f "$DUMP_TOOL/dist/dump.mjs" ] || (cd "$DUMP_TOOL" && npm run -s build)
  sleep 5 # Studio RPC isn't ready immediately after boot
  local port
  port=$(ls /dev/cu.usbmodem* | head -1)
  echo "Resetting stored keymap..."
  rm -f "$ROOT/build/last-dump/layout-dump.json"
  node "$DUMP_TOOL/dist/dump.mjs" --reset-keymap "$port" "$ROOT/build/last-dump" 2>&1 |
    grep --line-buffered -v -E 'AbortError|DOMException|^\s+at ' || true
  [ -f "$ROOT/build/last-dump/layout-dump.json" ] || { echo "Keymap reset failed; retry with: bin/local.sh reset" >&2; exit 1; }
  verify
}

# Compare the keyboard's live bindings (from the post-reset dump) against config/adv360.keymap.
verify() {
  node "$DUMP_TOOL/src/to-keymap.mjs" "$ROOT/build/last-dump/layout-dump.json" "$ROOT/build/last-dump/live.keymap" >/dev/null 2>&1
  bindings() { awk '/bindings = <[[:space:]]*$/{f=1;l="";next} f&&/>;/{f=0;$0=l;$1=$1;print;next} f{l=l" "$0}' "$1"; }
  if diff <(bindings "$ROOT/config/adv360.keymap") <(bindings "$ROOT/build/last-dump/live.keymap") >/dev/null; then
    echo "Verified: keyboard keymap matches config/adv360.keymap"
  else
    echo "WARNING: live keymap differs from config/adv360.keymap (see build/last-dump/live.keymap)" >&2
    exit 1
  fi
}

case "${1:-all}" in
  build) build "${2:-left}" ;;
  flash) flash "${2:-left}" ;;
  reset) reset ;;
  verify) verify ;;
  all) build left && flash left ;;
  *) echo "usage: $0 [build|flash] [left|right]" >&2; exit 1 ;;
esac
