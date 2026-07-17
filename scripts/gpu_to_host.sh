#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CONFIG_FILE="${VFIO_CONFIG:-$DIR/config.env}"
[[ -r "$CONFIG_FILE" ]] && source "$CONFIG_FILE"
read -r -a GPU_DEVS <<< "${GPU_DEVICES:-}"
LOG_PREFIX='[gpu_to_host]'

log() { echo "$LOG_PREFIX $*"; }

unbind_current() {
  local dev="$1"
  if [[ -L "/sys/bus/pci/devices/$dev/driver" ]]; then
    echo "$dev" > "/sys/bus/pci/devices/$dev/driver/unbind"
  fi
}

restore_one() {
  local dev="$1"
  log "restoring $dev to host driver"
  unbind_current "$dev"
  echo '' > "/sys/bus/pci/devices/$dev/driver_override"
  echo "$dev" > /sys/bus/pci/drivers_probe
}

main() {
  if [[ $EUID -ne 0 ]]; then
    echo "run as root" >&2
    exit 1
  fi
  ((${#GPU_DEVS[@]})) || { echo "set GPU_DEVICES in $CONFIG_FILE" >&2; exit 2; }

  modprobe snd_hda_intel || true
  modprobe nvidia || true
  modprobe nvidia_modeset || true
  modprobe nvidia_uvm || true
  modprobe nvidia_drm || true

  for dev in "${GPU_DEVS[@]}"; do
    restore_one "$dev"
  done

  if [[ -n "${POST_HOST_HOOK:-}" ]]; then
    log "running post-host hook"
    bash -lc "$POST_HOST_HOOK"
  fi

  log "result"
  for dev in "${GPU_DEVS[@]}"; do
    lspci -nnk -s "${dev#0000:}"
    echo
  done
}

main "$@"
