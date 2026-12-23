#!/bin/sh
# Tests the code, then builds out/Image and out/rootfs.ext4. Replacing rootfs.ext4
# erases the saved session and the pinned screen.
# Downloads and build state stay in the ooze-build Docker volume.
set -eu
cd "$(dirname "$0")"
mkdir -p out
docker build -t ooze-build - < Dockerfile
docker run --rm -v "$PWD:/src" -v ooze-build:/build ooze-build sh -euc '
    rm -rf /build/test
    cp -R /src/app /build/test
    (cd /build/test && zig build test --cache-dir /build/zig-cache --summary failures)
    make O=/build/output BR2_EXTERNAL=/src/buildroot ooze_defconfig
    make O=/build/output ooze-rebuild
    make O=/build/output
    cp --sparse=never /build/output/images/Image /build/output/images/rootfs.ext4 /src/out/
'
ls -lh out
