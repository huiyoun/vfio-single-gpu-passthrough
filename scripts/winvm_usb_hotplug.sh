#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CONFIG_FILE="${VFIO_CONFIG:-$DIR/config.env}"
[[ -r "$CONFIG_FILE" ]] && source "$CONFIG_FILE"
VM_NAME="${VM_NAME:-windows-vm}"
VIRSH="${VIRSH:-/usr/bin/virsh}"
LOG_DIR="${LOG_DIR:-/var/log/vfio-vm}"
LOG_FILE="${LOG_FILE:-$LOG_DIR/winvm-usb-hotplug.log}"
ACTION="${1:-attach}"
DEVICE_ID="${2:-}"
DRY_RUN="${WINVM_USB_HOTPLUG_DRY_RUN:-0}"

mkdir -p "$LOG_DIR"

log() {
  printf '[winvm_usb_hotplug] %s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2
}

usage() {
  cat <<'EOF'
Usage: winvm_usb_hotplug.sh attach <vid-pid>

Examples:
  winvm_usb_hotplug.sh attach 1234-abcd
  WINVM_USB_HOTPLUG_DRY_RUN=1 winvm_usb_hotplug.sh attach 1234-abcd
EOF
}

normalize_id() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/^0x//; s#[:/-]#-#g'
}

device_name() {
  printf 'allowlisted USB device %s' "$1"
}

is_allowed() {
  [[ " ${USB_ALLOWLIST:-} " == *" $1 "* ]]
}

vm_state() {
  "$VIRSH" domstate "$VM_NAME" 2>/dev/null || echo "missing"
}

active_vm_state() {
  case "$1" in
    running|paused|pmsuspended) return 0 ;;
    *) return 1 ;;
  esac
}

usb_xml() {
  local id="$1" vid pid
  vid="${id%-*}"
  pid="${id#*-}"
  cat <<EOF
<hostdev mode='subsystem' type='usb' managed='yes'>
  <source>
    <vendor id='0x$vid'/>
    <product id='0x$pid'/>
  </source>
</hostdev>
EOF
}

attach_device() {
  local id="$1" state name xml_file
  state="$(vm_state)"
  name="$(device_name "$id")"

  if ! active_vm_state "$state"; then
    log "skip $id ($name): VM state is $state"
    return 0
  fi

  xml_file="$(mktemp "/tmp/winvm-usb-$id.XXXXXX.xml")"
  trap 'rm -f "${xml_file:-}"' RETURN
  usb_xml "$id" > "$xml_file"

  log "reattaching $id ($name) to $VM_NAME; state=$state"
  if [[ "$DRY_RUN" == "1" ]]; then
    sed 's/^/[dry-run xml] /' "$xml_file" | tee -a "$LOG_FILE" >&2
    return 0
  fi

  # If libvirt still has the old bus/device instance after a physical unplug,
  # detach it first so the newly enumerated USB device can be attached cleanly.
  "$VIRSH" detach-device "$VM_NAME" "$xml_file" --live >>"$LOG_FILE" 2>&1 || true
  for attempt in 1 2 3 4 5; do
    sleep 0.75
    if "$VIRSH" attach-device "$VM_NAME" "$xml_file" --live >>"$LOG_FILE" 2>&1; then
      break
    fi
    if [[ "$attempt" == "5" ]]; then
      log "failed to attach $id ($name) after $attempt attempts"
      return 1
    fi
    log "attach retry $attempt for $id ($name)"
  done
  log "attached $id ($name)"
}

main() {
  if [[ "$ACTION" != "attach" || -z "$DEVICE_ID" ]]; then
    usage >&2
    exit 2
  fi

  local id
  id="$(normalize_id "$DEVICE_ID")"
  if ! is_allowed "$id"; then
    log "skip unknown USB id: $id"
    exit 0
  fi

  attach_device "$id"
}

main "$@"
