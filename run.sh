#!/bin/sh
# Boots the image in QEMU. Extra arguments go to QEMU.
# The agent uses the model server on this machine's port 8001 (10.0.2.2 inside QEMU): start
# ./model.sh or ./mock-model.py first, or set MODEL_URL to another OpenAI-compatible server.
set -eu
cd "$(dirname "$0")"
KERNEL_ARGS="root=/dev/vda rw rootwait console=ttyAMA0 quiet vt.global_cursor_default=0"
MODEL_ARG="ooze.model=${MODEL_URL:-http://10.0.2.2:8001/v1}"
exec qemu-system-aarch64 \
    -M virt -accel hvf -accel kvm -accel tcg -cpu max -smp 2 -m 1G \
    -kernel out/Image \
    -append "$KERNEL_ARGS $MODEL_ARG" \
    -drive file=out/rootfs.ext4,format=raw,if=none,id=root \
    -device virtio-blk-pci,drive=root \
    -device virtio-gpu-pci,xres=1280,yres=800 \
    -device virtio-keyboard-pci -device virtio-tablet-pci \
    -netdev user,id=net -device virtio-net-pci,netdev=net,romfile= \
    -serial stdio "$@"
