#!/usr/bin/env bash
# Start the isolated Windows development VM on the Ubuntu QEMU/KVM host.
# The guest uses its own disk and firmware state.
set -euo pipefail

VM_DIR=${1:-${VM_DIR:-"$HOME/zvukopis-port/windows-vm"}}
ISO=${2:-${WINDOWS_ISO:-"$VM_DIR/windows11-24h2.iso"}}
PID_FILE="$VM_DIR/qemu.pid"
MONITOR="$VM_DIR/monitor.sock"
TPM_SOCKET="$VM_DIR/tpm/swtpm.sock"

if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
    printf 'VM is already running (PID %s)\n' "$(cat "$PID_FILE")"
    exit 0
fi
for tool in qemu-system-x86_64 qemu-img swtpm; do
    command -v "$tool" >/dev/null
done
[[ -r "$ISO" ]]
[[ -r /usr/share/OVMF/OVMF_CODE_4M.secboot.fd ]]
[[ -r /usr/share/OVMF/OVMF_VARS_4M.ms.fd ]]

mkdir -p "$VM_DIR/tpm"
if [[ -f "$VM_DIR/swtpm.pid" ]] && kill -0 "$(cat "$VM_DIR/swtpm.pid")" 2>/dev/null; then
    kill "$(cat "$VM_DIR/swtpm.pid")"
    sleep 1
fi
if [[ ! -f "$VM_DIR/system.qcow2" ]]; then
    qemu-img create -f qcow2 "$VM_DIR/system.qcow2" 120G
fi
if [[ ! -f "$VM_DIR/OVMF_VARS.fd" ]]; then
    cp /usr/share/OVMF/OVMF_VARS_4M.ms.fd "$VM_DIR/OVMF_VARS.fd"
fi
rm -f "$MONITOR" "$TPM_SOCKET"
swtpm socket --tpm2 --tpmstate "dir=$VM_DIR/tpm" \
    --ctrl "type=unixio,path=$TPM_SOCKET" --daemon \
    --pid "file=$VM_DIR/swtpm.pid" --log "file=$VM_DIR/swtpm.log"

# Four GB is the Windows 11 minimum and leaves memory for the host's existing
# workloads. VNC is localhost-only; connect through an SSH tunnel.
QEMU_OPTIONS=()
if [[ ${VM_PAUSED:-0} == 1 ]]; then
    QEMU_OPTIONS+=(-S)
fi
if [[ ${VM_INSTALLED:-0} == 1 ]]; then
    QEMU_OPTIONS+=(-boot order=c,menu=off)
else
    QEMU_OPTIONS+=(-boot order=c,once=d,menu=on)
fi
qemu-system-x86_64 \
    "${QEMU_OPTIONS[@]}" \
    -name Zvukopis-Windows-QEMU \
    -machine q35,accel=kvm -cpu host -smp 4 -m 4096 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd \
    -drive if=pflash,format=raw,unit=1,file="$VM_DIR/OVMF_VARS.fd" \
    -chardev socket,id=tpm0,path="$TPM_SOCKET" \
    -tpmdev emulator,id=tpm0,chardev=tpm0 \
    -device tpm-crb,tpmdev=tpm0 \
    -drive file="$VM_DIR/system.qcow2",if=ide,format=qcow2 \
    -drive file="$ISO",media=cdrom,readonly=on \
    -device qemu-xhci -device usb-tablet \
    -audiodev none,id=playback -device intel-hda -device hda-output,audiodev=playback \
    -netdev user,id=net0 -device e1000e,netdev=net0 \
    -vga std -display none -vnc 127.0.0.1:90 \
    -monitor "unix:$MONITOR,server,nowait" \
    -D "$VM_DIR/qemu.log" -daemonize -pidfile "$PID_FILE"
printf 'VM started; VNC endpoint: 127.0.0.1:5990 (through SSH only)\n'
