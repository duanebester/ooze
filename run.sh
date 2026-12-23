#!/bin/sh
# Boots the image in QEMU. Extra arguments go to QEMU.
# The agent uses the model server on this machine's port 8001 (10.0.2.2 inside QEMU): start
# ./model.sh or ./mock-model.py first, or set MODEL_URL to another OpenAI-compatible server.
# SCALE is how many pixels each point has. It defaults to 2 on a Mac, for Retina screens; use
# SCALE=1 if the window is too big.
set -eu
cd "$(dirname "$0")"
case "$(uname)" in Darwin) SCALE=${SCALE:-2} ;; *) SCALE=${SCALE:-1} ;; esac
# The kernel hands an argument it does not know, such as GOOEY_SCALE, to init's environment.
SCALE_ARG="GOOEY_SCALE=$SCALE"
KERNEL_ARGS="root=/dev/vda rw rootwait console=ttyAMA0 quiet vt.global_cursor_default=0"
MODEL_ARG="ooze.model=${MODEL_URL:-http://10.0.2.2:8001/v1}"
exec qemu-system-aarch64 -name Ooze \
    -M virt -accel hvf -accel kvm -accel tcg -cpu max -smp 2 -m 1G \
    -kernel out/Image \
    -append "$KERNEL_ARGS $SCALE_ARG $MODEL_ARG" \
    -drive file=out/rootfs.ext4,format=raw,if=none,id=root \
    -device virtio-blk-pci,drive=root \
    -device virtio-gpu-pci,xres=$((1280 * SCALE)),yres=$((800 * SCALE)) \
    -device virtio-keyboard-pci -device virtio-tablet-pci \
    -netdev user,id=net -device virtio-net-pci,netdev=net,romfile= \
    -serial stdio "$@"
