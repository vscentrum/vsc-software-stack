#!/bin/bash

set -euo pipefail

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

export OMP_NUM_THREADS=2
export OMP_DYNAMIC=FALSE
export OPENBLAS_NUM_THREADS=1
export MKL_NUM_THREADS=1
export DBCSR_RUN_ON_GPU=1

workdir=$(mktemp -d)
cd "$workdir"

echo "Working directory: $workdir"

echo
echo "=== 1. Module and GPU information ==="

module list

test "$EBVERSIONCP2K" = "2025.2"
test "$EBVERSIONDBCSR" = "2.8.0"
test "$EBVERSIONCUDA" = "12.8.0"

echo "EBROOTCP2K: $EBROOTCP2K"
echo "EBROOTDBCSR: $EBROOTDBCSR"
echo "EBROOTCUDA: $EBROOTCUDA"
echo "CP2K_DATA_DIR: $CP2K_DATA_DIR"
echo "CUDA_VISIBLE_DEVICES: ${CUDA_VISIBLE_DEVICES:-unset}"

nvidia-smi --query-gpu=name,compute_cap,memory.total,compute_mode --format=csv

for cmd in cmake pkg-config mpicc mpicxx mpifort mpiexec; do
    command -v "$cmd" >/dev/null || fail "Missing command: $cmd"
done

[[ "$(command -v cp2k.psmp)" -ef "$EBROOTCP2K/bin/cp2k.psmp" ]] \
    || fail "Incorrect CP2K executable"

[[ "$CP2K_DATA_DIR" -ef "$EBROOTCP2K/data" ]] \
    || fail "Incorrect CP2K_DATA_DIR"

echo
echo "=== 2. CP2K version and feature flags ==="

mpiexec -n 1 --bind-to none cp2k.psmp --version | tee version.out

grep -q 'CP2K version 2025.2' version.out \
    || fail "Incorrect CP2K version"

flags=$(sed -n 's/.*cp2kflags://p' version.out)

required_flags=(
    omp
    libint
    fftw3
    libxc
    parallel
    scalapack
    plumed2
    sirius
    libvori
    libbqb
    hdf5
    dbcsr_acc
    offload_cuda
)

if [[ $(uname -m) == x86_64 ]]; then
    required_flags+=(xsmm)
fi

for flag in "${required_flags[@]}"; do
    grep -qw "$flag" <<< "$flags" || fail "Missing feature: $flag"
    echo "PASS: $flag"
done

for flag in no_offload_grid no_offload_dbm no_offload_pw; do
    if grep -qw "$flag" <<< "$flags"; then
        fail "Disabled GPU feature: $flag"
    fi
done

echo "PASS: CUDA acceleration features enabled"

echo
echo "=== 3. Installed files ==="

required_files=(
    lib/libcp2k.so
    include/cp2k/libcp2k.h
    lib/cmake/cp2k/cp2kConfig.cmake
    lib/cmake/cp2k/cp2kConfigVersion.cmake
    lib/cmake/cp2k/cp2kTargets.cmake
    lib/pkgconfig/libcp2k.pc
    data/BASIS_SET
    data/POTENTIAL
    data/BASIS_MOLOPT
    data/GTH_POTENTIALS
    tests/do_regtest.py
    tests/TEST_DIRS
)

for path in "${required_files[@]}"; do
    test -s "$EBROOTCP2K/$path" || fail "Missing file: $path"
    echo "PASS: $path"
done

echo
echo "=== 4. Installed executables ==="

executables=(
    cp2k
    dbm_miniapp
    grid_miniapp
    grid_unittest
    graph
    dumpdcd
    xyz2dcd
    libcp2k_unittest
    memory_utilities_unittest
    parallel_rng_types_unittest
    nequip_unittest
    dbt_unittest
    dbt_tas_unittest
    gx_ac_unittest
)

for exe in "${executables[@]}"; do
    path="$EBROOTCP2K/bin/$exe.psmp"

    test -x "$path" || fail "Missing executable: $exe.psmp"

    linkage=$(ldd "$path" 2>&1)

    if grep -q 'not found' <<< "$linkage"; then
        echo "$linkage"
        fail "Unresolved libraries in $exe.psmp"
    fi

    echo "PASS: $exe.psmp"
done

echo
echo "=== 5. Shared library linkage ==="

linkage=$(ldd -r "$EBROOTCP2K/lib/libcp2k.so" 2>&1)
echo "$linkage"

if grep -Ei 'not found|undefined symbol' <<< "$linkage"; then
    fail "Unresolved libraries or symbols in libcp2k.so"
fi

check_library() {
    local library="$1"
    shift
    local path root libdir

    path=$(awk -v name="$library" \
        '$1 ~ ("^" name "\\.so(\\.|$)") && $2 == "=>" {print $3; exit}' \
        <<< "$linkage")

    [[ -n "$path" && -f "$path" ]] || fail "Missing library: $library"

    for root in "$@"; do
        for libdir in lib lib64 targets/"$(uname -m)"-linux/lib; do
            if [[ "$path" -ef "$root/$libdir/$(basename "$path")" ]]; then
                echo "PASS: $library -> $path"
                return 0
            fi
        done
    done

    fail "$library resolved outside expected dependencies: $path"
}

check_library libdbcsr "$EBROOTDBCSR"
check_library libflexiblas "$EBROOTFLEXIBLAS"
check_library libscalapack "$EBROOTSCALAPACK"
check_library libmpi "$EBROOTOPENMPI"
check_library libint2 "$EBROOTLIBINT"
check_library libxc "$EBROOTLIBXC"
check_library libxcf03 "$EBROOTLIBXC"
check_library libfftw3 "$EBROOTFFTW" "$EBROOTFFTWMPI"
check_library libfftw3_omp "$EBROOTFFTW"
check_library libplumed "$EBROOTPLUMED"
check_library libsirius "$EBROOTSIRIUS"
check_library libhdf5 "$EBROOTHDF5"
check_library libhdf5_fortran "$EBROOTHDF5"

if [[ $(uname -m) == x86_64 ]]; then
    check_library libxsmm "$EBROOTLIBXSMM"
fi

echo
echo "=== 6. CUDA library linkage ==="

check_library libcudart "$EBROOTCUDA"
check_library libcublas "$EBROOTCUDA"
check_library libcufft "$EBROOTCUDA"
check_library libnvrtc "$EBROOTCUDA"

grep -E 'libcuda\.so' <<< "$linkage" \
    || fail "Missing CUDA driver library"

echo
echo "=== 7. Compiled CUDA device code ==="

gpu_cc=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader | head -n 1)
cp2k_arch="sm_${gpu_cc//./}"

# DBCSR uses the A100 GPU tuning profile for both 8.0 and 8.6.
dbcsr_arch="$cp2k_arch"

if [[ "$gpu_cc" == "8.6" ]]; then
    dbcsr_arch="sm_80"
fi

echo "Expected CP2K architecture: $cp2k_arch"
echo "Expected DBCSR architecture: $dbcsr_arch"

"$EBROOTCUDA/bin/cuobjdump" --list-elf \
    "$EBROOTCP2K/lib/libcp2k.so" | tee cp2k-cubin.out

"$EBROOTCUDA/bin/cuobjdump" --list-elf \
    "$EBROOTDBCSR/lib/libdbcsr.so" | tee dbcsr-cubin.out

"$EBROOTCUDA/bin/cuobjdump" --list-ptx \
    "$EBROOTCP2K/lib/libcp2k.so"

"$EBROOTCUDA/bin/cuobjdump" --list-ptx \
    "$EBROOTDBCSR/lib/libdbcsr.so"

grep -q "${cp2k_arch}\.cubin" cp2k-cubin.out \
    || fail "Missing $cp2k_arch device code in CP2K"

grep -q "${dbcsr_arch}\.cubin" dbcsr-cubin.out \
    || fail "Missing $dbcsr_arch device code in DBCSR"

echo "PASS: Native CUDA device code"

echo
echo "=== 8. Numerical correctness ==="

cp "$EBROOTCP2K/tests/QS/regtest-gpw-1/H2.inp" .

check_energy() {
    local output="$1"
    local energy

    energy=$(awk '/Total energy:/ {e=$3} END {print e}' "$output")

    [[ -n "$energy" ]] || fail "Energy not found in $output"

    python - "$energy" <<'PY'
import math
import sys

reference = -1.06345574964568
energy = float(sys.argv[1])
error = abs(energy - reference)

print(f"Calculated energy: {energy:.14f}")
print(f"Reference energy:  {reference:.14f}")
print(f"Absolute error:    {error:.6e}")

if not math.isfinite(energy) or error > 1e-10:
    sys.exit("FAIL: Incorrect energy")

print("PASS: Numerical result")
PY
}

mpiexec -n 1 --bind-to none cp2k.psmp \
    -i H2.inp -o H2.out

check_energy H2.out

echo
echo "=== 9. Actual GPU GRID execution ==="

grep -A 15 'GRID STATISTICS' H2.out
grep 'flops total' H2.out || true

awk '
    $1 ~ /^[0-9]+$/ &&
    $2 ~ /^(collocate|integrate)$/ &&
    $4 == "GPU" &&
    $5 + 0 > 0 {
        count += $5
    }
    END {
        printf "GPU grid tasks: %d\n", count
        if (count <= 0) exit 1
    }
' H2.out || fail "No GPU grid tasks detected"

echo "PASS: Actual GPU GRID execution verified"

echo
echo "=== 10. GPU DBM miniapp ==="

mpiexec -n 1 --bind-to none dbm_miniapp.psmp 16x16x16 \
    | tee dbm.out

grep -Eq 'GPUs: [1-9][0-9]*' dbm.out \
    || fail "DBM miniapp did not detect a GPU"

grep -q 'GFLOP/s' dbm.out \
    || fail "DBM multiplication did not complete"

echo "PASS: GPU DBM multiplication"

echo
echo "=== 11. External C API ==="

cat > test_libcp2k.c <<'EOF'
#include <libcp2k.h>

int main(void)
{
    cp2k_init();
    cp2k_run_input("H2.inp", "__STD_OUT__");
    cp2k_finalize();

    return 0;
}
EOF

mpicc test_libcp2k.c \
    -I"$EBROOTCP2K/include/cp2k" \
    -L"$EBROOTCP2K/lib" \
    -Wl,-rpath,"$EBROOTCP2K/lib" \
    -lcp2k -o test_libcp2k

mpiexec -n 1 --bind-to none ./test_libcp2k \
    > H2-api.out 2>&1

check_energy H2-api.out

echo "PASS: External C API"

echo
echo "=== 12. pkg-config integration ==="

pkg-config --modversion libcp2k
pkg-config --cflags --libs libcp2k

echo "PASS: pkg-config integration"

echo
echo "=== 13. External CMake integration ==="

cat > CMakeLists.txt <<'EOF'
cmake_minimum_required(VERSION 3.24)

project(CP2KCUDASmokeTest LANGUAGES C CXX Fortran)

find_package(OpenMP REQUIRED)
find_package(cp2k CONFIG REQUIRED)

add_executable(test_cmake test_libcp2k.c)
target_link_libraries(test_cmake PRIVATE cp2k::cp2k)
EOF

cmake -S . -B build \
    -DCMAKE_C_COMPILER=mpicc \
    -DCMAKE_CXX_COMPILER=mpicxx \
    -DCMAKE_Fortran_COMPILER=mpifort \
    -Dcp2k_DIR="$EBROOTCP2K/lib/cmake/cp2k"

cmake --build build --parallel 2

mpiexec -n 1 --bind-to none ./build/test_cmake \
    > H2-cmake.out 2>&1

check_energy H2-cmake.out

echo "PASS: External CMake integration"

echo
echo "========================================"
echo "PASS: ALL CP2K CUDA SMOKE TESTS PASSED"
echo "========================================"
echo "Test files and output retained in: $workdir"
