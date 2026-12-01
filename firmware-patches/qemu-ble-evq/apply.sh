#!/usr/bin/env bash
# Apply the qemu-ble-evq overlay to the R2P2-ESP32 working copy and the
# picoruby submodule inside it. Working-copy only — never commit these.
# revert.sh undoes everything; a marker file makes both idempotent.
set -euo pipefail

RIG_DIR="$(cd "$(dirname "$0")" && pwd)"
HARNESS_ROOT="$(cd "$RIG_DIR/../.." && pwd)"
ESP32_REPO="${R2P2_ESP32_REPO:-$HARNESS_ROOT/vendor/R2P2-ESP32}"
SUBMODULE="$ESP32_REPO/components/picoruby-esp32/picoruby"
MARKER="$ESP32_REPO/.qemu-ble-evq-applied"

[ -d "$SUBMODULE" ] || { echo "picoruby submodule not found at $SUBMODULE" >&2; exit 1; }

if [ -f "$MARKER" ]; then
  if grep -qx complete "$MARKER"; then
    echo "[qemu-ble-evq] already applied ($MARKER)"
    exit 0
  fi
  echo "[qemu-ble-evq] $MARKER records an interrupted apply; run revert.sh first" >&2
  exit 1
fi

# r2p2-esp32-btstack-integration (R2P2-ESP32 #135) lags the NimBLE port in PR #427:
# it neither compiles the VM pump nor sets femtoruby up for BLE, so the link
# fails. r2p2-esp32.patch is cut against the caught-up tree. Once the branch
# carries the catch-up itself, it is skipped here rather than applied twice.
R2P2_PATCH="${EVQ_R2P2_PATCH:-r2p2-esp32.patch}"
RADIO_STUB="${EVQ_RADIO_STUB:-radio_stub.patch}"
CATCHUP=0
if [ "${EVQ_CATCHUP:-auto}" = "0" ]; then
  :
elif git -C "$ESP32_REPO" apply --check "$RIG_DIR/r2p2-esp32-catchup.patch" 2>/dev/null; then
  CATCHUP=1
elif ! git -C "$ESP32_REPO" apply -R --check "$RIG_DIR/r2p2-esp32-catchup.patch" 2>/dev/null; then
  echo "[qemu-ble-evq] r2p2-esp32-catchup.patch neither applies to nor is already in $ESP32_REPO" >&2
  exit 1
fi

undo_on_failure() {
  local status=$?
  trap - EXIT
  if [ "$status" -ne 0 ]; then
    echo "[qemu-ble-evq] apply failed with status $status; reverting what it applied" >&2
    bash "$RIG_DIR/revert.sh"
  fi
  exit "$status"
}

: > "$MARKER"
trap undo_on_failure EXIT

git -C "$SUBMODULE" apply --check --ignore-whitespace "$RIG_DIR/$RADIO_STUB"
if [ "$CATCHUP" = 1 ]; then
  git -C "$ESP32_REPO" apply "$RIG_DIR/r2p2-esp32-catchup.patch"
  echo catchup >> "$MARKER"
fi
git -C "$ESP32_REPO" apply --check "$RIG_DIR/$R2P2_PATCH"
git -C "$SUBMODULE" apply --ignore-whitespace "$RIG_DIR/$RADIO_STUB"
echo "stub $RADIO_STUB" >> "$MARKER"
git -C "$ESP32_REPO" apply "$RIG_DIR/$R2P2_PATCH"
echo "r2p2 $R2P2_PATCH" >> "$MARKER"

echo files >> "$MARKER"
cp "$RIG_DIR/rig_injector.c" "$ESP32_REPO/components/picoruby-esp32/rig_injector.c"
cp "$RIG_DIR/rig_nimble_stubs.c" "$ESP32_REPO/components/picoruby-esp32/rig_nimble_stubs.c"
cp "$RIG_DIR/sdkconfig.qemu_ble_evq" "$ESP32_REPO/sdkconfigs/qemu_ble_evq"
mkdir -p "$ESP32_REPO/storage/home"
cp "$RIG_DIR/rigapp.rb" "$ESP32_REPO/storage/home/app.rb"

# libmruby is a prebuilt archive; the gem sources just changed and the
# rig define appeared, so force a clean rake build (idf.py won't).
echo build >> "$MARKER"
rm -rf "$SUBMODULE/build/esp32-picoruby" "$SUBMODULE/build/esp32-femtoruby"

echo complete >> "$MARKER"
echo "[qemu-ble-evq] applied to $ESP32_REPO$([ "$CATCHUP" = 1 ] && echo " (+ catch-up)")"
