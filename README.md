# Single-GPU handoff for libvirt/QEMU

Small Linux helpers for a host with an iGPU (or another display GPU) and a discrete GPU that is handed to a Windows libvirt guest only when needed.

This is a sanitized, hardware-neutral extraction of a working setup. It does **not** include a Windows image, libvirt domain credentials, disk paths, notification integration, or personal USB device identifiers.

## What it does

1. Runs an optional pre-VM hook to stop host GPU consumers.
2. Refuses the handoff while NVIDIA device nodes are in use.
3. Detaches the configured GPU and its audio function to `vfio-pci`.
4. Starts or gracefully stops the named libvirt guest.
5. Rebinds the GPU to the host driver and runs an optional restore hook.

## Prerequisites

- IOMMU enabled in firmware and kernel command line.
- A host display path that does not rely on the guest GPU.
- libvirt/QEMU, `virsh`, NVIDIA driver (if applicable), and `vfio-pci` available.
- A Windows domain XML created for your own storage, firmware, and PCI topology.

## Configure

```bash
cp config.env.example config.env
$EDITOR config.env
```

Set `VM_NAME` and both functions in `GPU_DEVICES`; normally that is the GPU plus its HDMI/DP audio function. Hooks are deliberately optional so this repository does not impose a specific service manager or AI stack.

## Use

Run as root (or through `sudo`):

```bash
sudo VFIO_CONFIG=$PWD/config.env scripts/winvm_toggle_worker.sh on
sudo VFIO_CONFIG=$PWD/config.env scripts/winvm_toggle_worker.sh off
sudo VFIO_CONFIG=$PWD/config.env scripts/winvm_toggle_worker.sh status
```

`off` requests a clean guest shutdown and waits 120 seconds. It will only force a shutdown when `FORCE_OFF=1` is explicitly supplied.

## Optional USB hotplug

Copy the systemd/udev templates, replace the placeholder vendor/product IDs, then set `USB_ALLOWLIST` in `config.env`. The allowlist is intentional: unknown USB devices are never passed to the guest automatically.

## Safety notes

- Test with a local console and a recovery plan. A mistake can leave the guest GPU without a driver or display.
- Do not use this to conceal virtualization from software or anti-cheat systems.
- Keep guest disks and domain XML outside this repository.
