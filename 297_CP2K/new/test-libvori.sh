#!/bin/bash

set -euo pipefail

module load libvori/220621-GCCcore-14.2.0

echo "=== Checking libvori installation ==="
echo "EBROOTLIBVORI: $EBROOTLIBVORI"
echo "EBVERSIONLIBVORI: $EBVERSIONLIBVORI"

test "$EBVERSIONLIBVORI" = "220621"
test -s "$EBROOTLIBVORI/lib/libvori.a"

echo "PASS: Static library exists"

echo "=== Checking position-independent code ==="

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

g++ -shared -Wl,-z,text \
    -Wl,--whole-archive "$EBROOTLIBVORI/lib/libvori.a" \
    -Wl,--no-whole-archive \
    -o "$workdir/libvori_test.so"

echo "PASS: All static library objects linked into a shared library"

echo "=== Checking shared library ==="

file "$workdir/libvori_test.so"
ldd "$workdir/libvori_test.so"

echo "========================================"
echo "PASS: LIBVORI SMOKE TEST PASSED"
echo "========================================"