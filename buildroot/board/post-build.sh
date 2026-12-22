#!/bin/sh
# Removes files that packages install but nothing in the image uses.
set -eu
cd "$1/usr"
rm -f lib/libgfortran.so* lib/libgomp.so* lib/libstdc++.so* \
    lib/libharfbuzz-gpu.so* lib/libharfbuzz-raster.so* \
    lib/libharfbuzz-subset.so* lib/libharfbuzz-vector.so* \
    share/fonts/dejavu/*Oblique.ttf share/fonts/dejavu/*ExtraLight.ttf
