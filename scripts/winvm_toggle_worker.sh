#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$DIR/.." && pwd)"
CONFIG_FILE="${VFIO_CONFIG:-$ROOT_DIR/config.env}"
[[ -r "$CONFIG_FILE" ]] && source "$CONFIG_FILE"
VM_NAME="${VM_NAME:-windows-vm}"
ACTION="${1:-status}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-120}"
LOG_PREFIX="[winvm_worker]"
read -r -a GPU_DEVS <<< "${GPU_DEVICES:-}"
LOCK_FILE="/tmp/vfio-vm-toggle.lock"
MODPROBE="${MODPROBE:-/usr/sbin/modprobe}"
SYSTEMCTL="${SYSTEMCTL:-/usr/bin/systemctl}"
HOST_RETURN_MODE="${HOST_RETURN_MODE:-host}"

log() { echo "$LOG_PREFIX $(date '+%F %T') $*"; }

run_hook() {
  local hook="$1" label="$2"
  [[ -n "$hook" ]] || return 0
  log "running $label hook"
  bash -lc "$hook"
}

vm_state() { virsh domstate "$VM_NAME" 2>/dev/null || echo "missing"; }

driver_of() {
  local dev="$1"
  if [[ -L "/sys/bus/pci/devices/$dev/driver" ]]; then
    readlink "/sys/bus/pci/devices/$dev/driver" | xargs basename
  else
    echo "no-driver"
  fi
}

nvidia_device_users() {
  local found=0 fd target pid comm
  shopt -s nullglob
  for fd in /proc/[0-9]*/fd/*; do
    target="$(readlink "$fd" 2>/dev/null || true)"
    case "$target" in
      /dev/nvidia*|/dev/dri/*)
        pid="${fd#/proc/}"; pid="${pid%%/*}"
        comm="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
        printf '%s\t%s\t%s\n' "$pid" "$comm" "$target"
        found=1
        ;;
    esac
  done
  return "$found"
}

run_root() {
  if [[ $EUID -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

safe_sysfs_write() {
  local value="$1" path="$2" label="$3"
  timeout 10s bash -c 'printf "%s" "$1" > "$2"' _ "$value" "$path" || {
    log "ERROR: sysfs write timed out/failed: $label ($path)"
    return 1
  }
}

safe_sysfs_write_root() {
  local value="$1" path="$2" label="$3"
  if [[ $EUID -eq 0 ]]; then
    safe_sysfs_write "$value" "$path" "$label"
  else
    timeout 10s sudo bash -c 'printf "%s" "$1" > "$2"' _ "$value" "$path" || {
      log "ERROR: root sysfs write timed out/failed: $label ($path)"
      return 1
    }
  fi
}

bind_dev_to_vfio() {
  local dev="$1" drv
  drv="$(driver_of "$dev")"
  log "binding $dev to vfio-pci (current=$drv)"
  if [[ "$drv" == "vfio-pci" ]]; then
    log "$dev already vfio-pci"
    return 0
  fi
  safe_sysfs_write_root "vfio-pci" "/sys/bus/pci/devices/$dev/driver_override" "$dev override vfio" || return 1
  drv="$(driver_of "$dev")"
  if [[ "$drv" != "no-driver" && -e "/sys/bus/pci/devices/$dev/driver/unbind" ]]; then
    safe_sysfs_write_root "$dev" "/sys/bus/pci/devices/$dev/driver/unbind" "$dev unbind $drv" || return 1
  fi
  safe_sysfs_write_root "$dev" "/sys/bus/pci/drivers_probe" "$dev drivers_probe" || return 1
  log "$dev driver=$(driver_of "$dev")"
}

restore_dev_to_host() {
  local dev="$1" drv
  log "restoring $dev to host driver (current=$(driver_of "$dev"))"
  drv="$(driver_of "$dev")"
  if [[ "$drv" != "no-driver" && -e "/sys/bus/pci/devices/$dev/driver/unbind" ]]; then
    safe_sysfs_write_root "$dev" "/sys/bus/pci/devices/$dev/driver/unbind" "$dev unbind $drv" || return 1
  fi
  safe_sysfs_write_root $'\n' "/sys/bus/pci/devices/$dev/driver_override" "$dev clear override" || return 1
  safe_sysfs_write_root "$dev" "/sys/bus/pci/drivers_probe" "$dev host drivers_probe" || return 1
  log "$dev driver=$(driver_of "$dev")"
}

unload_nvidia_stack() {
  log "stopping NVIDIA persistence daemon if active"
  run_root "$SYSTEMCTL" stop nvidia-persistenced.service 2>/dev/null || true

  log "checking NVIDIA device users"
  local users
  users="$(nvidia_device_users || true)"
  if [[ -n "$users" ]]; then
    log "ERROR: NVIDIA/DIR device still has users:"
    echo "$users"
    return 1
  fi

  log "unloading NVIDIA modules if possible"
  run_root "$MODPROBE" -r nvidia_uvm nvidia_drm nvidia_modeset nvidia 2>&1 || true
  if lsmod | awk '{print $1}' | grep -Eq '^nvidia(_|$)'; then
    log "ERROR: NVIDIA modules still loaded; refusing unsafe vfio detach"
    lsmod | grep '^nvidia' || true
    return 1
  fi
}

switch_to_vm_mode() {
  local state
  state="$(vm_state)"
  if [[ "$state" == "running" || "$state" == "paused" ]]; then
    log "$VM_NAME already $state"
    return 0
  fi
  if [[ "$state" == "pmsuspended" ]]; then
    log "waking $VM_NAME from pmsuspended"
    virsh dompmwakeup "$VM_NAME" || true
    sleep 5
    state="$(vm_state)"
    log "VM state=$state"
    if [[ "$state" == "running" || "$state" == "paused" ]]; then
      return 0
    fi
  fi
  [[ "$state" != "missing" ]] || { log "ERROR: VM not found: $VM_NAME"; return 1; }

  run_hook "${PRE_VM_HOOK:-}" "pre-VM"

  unload_nvidia_stack
  run_root "$MODPROBE" vfio-pci

  # Detach every configured PCI function (normally audio first, then VGA).
  local dev
  for dev in "${GPU_DEVS[@]}"; do
    bind_dev_to_vfio "$dev"
  done

  log "starting $VM_NAME"
  virsh start "$VM_NAME"
  sleep 5
  log "VM state=$(vm_state)"
}

wait_stopped() {
  local deadline=$((SECONDS + TIMEOUT_SECONDS))
  while (( SECONDS < deadline )); do
    case "$(vm_state)" in
      "shut off"|"missing") return 0 ;;
    esac
    sleep 2
  done
  return 1
}

switch_to_host_default() {
  local state
  state="$(vm_state)"
  if [[ "$state" != "shut off" && "$state" != "missing" ]]; then
    if [[ "$state" == "pmsuspended" ]]; then
      log "waking $VM_NAME from pmsuspended before shutdown"
      virsh dompmwakeup "$VM_NAME" || true
      sleep 3
      state="$(vm_state)"
    fi
    log "requesting graceful shutdown for $VM_NAME (state=$state)"
    virsh shutdown "$VM_NAME" || true
    if ! wait_stopped; then
      if [[ "${FORCE_OFF:-0}" == "1" ]]; then
        log "forcing VM power off"
        virsh destroy "$VM_NAME" || true
      else
        log "ERROR: VM did not stop within ${TIMEOUT_SECONDS}s; set FORCE_OFF=1 for hard poweroff"
        return 1
      fi
    fi
  fi

  log "restoring GPU to host/default mode (inline, timeout-protected)"
  # Important: clear vfio binding/overrides before loading NVIDIA, otherwise
  # NVRM refuses to probe because the GPU is still owned by vfio-pci.
  local dev
  for dev in "${GPU_DEVS[@]}"; do
    restore_dev_to_host "$dev" || true
  done
  run_root "$MODPROBE" snd_hda_intel || true
  run_root "$MODPROBE" nvidia || true
  run_root "$MODPROBE" nvidia_modeset || true
  run_root "$MODPROBE" nvidia_uvm || true
  run_root "$MODPROBE" nvidia_drm || true
  for dev in "${GPU_DEVS[@]}"; do
    safe_sysfs_write_root "$dev" "/sys/bus/pci/drivers_probe" "$dev host reprobe" || true
  done
  run_root "$SYSTEMCTL" start nvidia-persistenced.service 2>/dev/null || true
  run_hook "${POST_HOST_HOOK:-}" "post-host"
  log "VM state=$(vm_state)"
}

status() {
  echo "VM: $(vm_state)"
  for dev in "${GPU_DEVS[@]}"; do
    local override
    override="$(timeout 2s cat "/sys/bus/pci/devices/$dev/driver_override" 2>/dev/null || echo "timeout-or-unavailable")"
    echo "$dev driver=$(driver_of "$dev") override=$override"
  done
  echo "nvidia modules:"
  lsmod | grep '^nvidia' || true
}

main() {
  ((${#GPU_DEVS[@]})) || { echo "set GPU_DEVICES in $CONFIG_FILE" >&2; exit 2; }
  if [[ "$ACTION" == "status" ]]; then
    status
    return 0
  fi

  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "another winvm toggle is already running"
    exit 1
  fi

  case "$ACTION" in
    on|start) switch_to_vm_mode ;;
    off|stop) switch_to_host_default ;;
    recover|host) switch_to_host_default ;;
    status) status ;;
    *) echo "Usage: $0 {on|off|recover|status}" >&2; exit 2 ;;
  esac
}

main "$@"
