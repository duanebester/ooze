#!/bin/sh
# Builds out/Image and out/rootfs.ext4. Replacing rootfs.ext4 erases the saved session.
# Downloads and build state stay in the ooze-build Docker volume.
set -eu
cd "$(dirname "$0")"
mkdir -p out
docker build -t ooze-build - < Dockerfile
docker run --rm -v "$PWD:/src" -v ooze-build:/build ooze-build sh -euc '
    make O=/build/output BR2_EXTERNAL=/src/buildroot ooze_defconfig
    make O=/build/output ooze-rebuild
    make O=/build/output
    cp --sparse=never /build/output/images/Image /build/output/images/rootfs.ext4 /src/out/
'
ls -lh out
