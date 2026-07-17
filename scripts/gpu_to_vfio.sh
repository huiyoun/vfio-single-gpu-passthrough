#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CONFIG_FILE="${VFIO_CONFIG:-$DIR/config.env}"
[[ -r "$CONFIG_FILE" ]] && source "$CONFIG_FILE"
read -r -a GPU_DEVS <<< "${GPU_DEVICES:-}"
LOG_PREFIX='[gpu_to_vfio]'

log() { echo "$LOG_PREFIX $*"; }

wait_for_gpu_idle() {
  for _ in $(seq 1 15); do
    if ! nvidia-smi --query-compute-apps=pid --format=csv,noheader 2>/dev/null | grep -q '[0-9]'; then
      return 0
    fi
    sleep 1
  done
  return 1
}

bind_one() {
  local dev="$1"
  log "binding $dev to vfio-pci"
  echo vfio-pci > "/sys/bus/pci/devices/$dev/driver_override"
  if [[ -L "/sys/bus/pci/devices/$dev/driver" ]]; then
    echo "$dev" > "/sys/bus/pci/devices/$dev/driver/unbind"
  fi
  echo "$dev" > /sys/bus/pci/drivers_probe
}

main() {
  if [[ $EUID -ne 0 ]]; then
    echo "run as root" >&2
    exit 1
  fi
  ((${#GPU_DEVS[@]})) || { echo "set GPU_DEVICES in $CONFIG_FILE" >&2; exit 2; }

  if ! wait_for_gpu_idle; then
    log "GPU still busy; not detaching"
    log "hint: switch gateway to CPU mode first with scripts/vfio/gateway_cpu_mode.sh"
    nvidia-smi || true
    exit 1
  fi

  modprobe vfio-pci

  for dev in "${GPU_DEVS[@]}"; do
    bind_one "$dev"
  done

  log "result"
  for dev in "${GPU_DEVS[@]}"; do
    lspci -nnk -s "${dev#0000:}"
    echo
  done
}

main "$@"
