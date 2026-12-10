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

workdir=$(mktemp -d)
cd "$workdir"

echo "Working directory: $workdir"

echo
echo "=== 1. Module and GPU information ==="

module list

test "$EBVERSIONDBCSR" = "2.8.0"
test "$EBVERSIONCUDA" = "12.8.0"

command -v cmake >/dev/null || fail "CMake not available"

echo "EBROOTDBCSR: $EBROOTDBCSR"
echo "EBROOTCUDA: $EBROOTCUDA"
echo "CUDA_VISIBLE_DEVICES: ${CUDA_VISIBLE_DEVICES:-unset}"

nvidia-smi --query-gpu=name,compute_cap,memory.total,compute_mode --format=csv

echo
echo "=== 2. Installed files ==="

required_files=(
    lib/libdbcsr.so
    lib/libdbcsr_c.so
    include/dbcsr_api.mod
    include/dbcsr_tensor_api.mod
    include/dbcsr.h
    include/dbcsr_tensor.h
    lib/cmake/dbcsr/DBCSRConfig.cmake
    lib/cmake/dbcsr/DBCSRConfigVersion.cmake
    lib/cmake/dbcsr/DBCSRTargets.cmake
)

for path in "${required_files[@]}"; do
    test -s "$EBROOTDBCSR/$path" || fail "Missing file: $path"
    echo "PASS: $path"
done

echo
echo "=== 3. Shared library linkage ==="

for library in libdbcsr.so libdbcsr_c.so; do
    linkage=$(ldd -r "$EBROOTDBCSR/lib/$library" 2>&1)
    echo "$linkage"

    if grep -Ei 'not found|undefined symbol' <<< "$linkage"; then
        fail "Unresolved libraries or symbols in $library"
    fi

    echo "PASS: $library"
done

linkage=$(ldd "$EBROOTDBCSR/lib/libdbcsr.so")

for library in libcuda libnvrtc libcublas libcudart; do
    grep -q "$library\.so" <<< "$linkage" || fail "Missing CUDA library: $library"
    echo "PASS: $library"
done

echo
echo "=== 4. CUDA device code ==="

"$EBROOTCUDA/bin/cuobjdump" --list-elf \
    "$EBROOTDBCSR/lib/libdbcsr.so"

echo
echo "=== 5. External Fortran application ==="

cat > test_dbcsr.f90 <<'EOF'
program test_dbcsr

    use mpi
    use dbcsr_api
    use, intrinsic :: ieee_arithmetic

    implicit none

    integer, parameter :: bs = 16
    integer, parameter :: nb = 64
    integer, parameter :: n = bs * nb

    type(dbcsr_type) :: a, b, c
    type(dbcsr_distribution_type) :: dist

    integer :: ierr, provided, nranks, group
    integer :: i, j, k, row, col
    integer :: dims(2) = [1, 1]

    integer, pointer :: row_dist(:), col_dist(:)
    integer, pointer :: row_sizes(:), col_sizes(:)

    logical :: periods(2) = [.true., .true.]
    logical :: found

    real(8), allocatable :: dense_a(:,:), dense_b(:,:), reference(:,:)
    real(8), pointer :: block(:,:)
    real(8) :: error, block_error

    call MPI_Init_thread(MPI_THREAD_FUNNELED, provided, ierr)
    call MPI_Comm_size(MPI_COMM_WORLD, nranks, ierr)

    if (nranks /= 1) error stop "This test requires one MPI rank"
    if (provided < MPI_THREAD_FUNNELED) error stop "Insufficient MPI threading support"

    call MPI_Cart_create(MPI_COMM_WORLD, 2, dims, periods, .false., group, ierr)

    call dbcsr_init_lib(MPI_COMM_WORLD)

    call dbcsr_print_config(6)

    allocate(row_dist(nb), col_dist(nb))
    allocate(row_sizes(nb), col_sizes(nb))

    row_dist = 0
    col_dist = 0
    row_sizes = bs
    col_sizes = bs

    call dbcsr_distribution_new(dist, group=group, &
                                row_dist=row_dist, col_dist=col_dist)

    call dbcsr_create(a, "A", dist, dbcsr_type_no_symmetry, &
                      row_sizes, col_sizes, data_type=dbcsr_type_real_8)

    call dbcsr_create(b, "B", dist, dbcsr_type_no_symmetry, &
                      row_sizes, col_sizes, data_type=dbcsr_type_real_8)

    call dbcsr_create(c, "C", dist, dbcsr_type_no_symmetry, &
                      row_sizes, col_sizes, data_type=dbcsr_type_real_8)

    allocate(dense_a(n,n), dense_b(n,n), reference(n,n))

    ! Generate deterministic matrices with non-uniform elements.
    do j = 1, n
        do i = 1, n
            dense_a(i,j) = real(mod(i + 2*j, 13) + 1, 8)
            dense_b(i,j) = real(mod(3*i + j, 17) + 1, 8)
        end do
    end do

    ! Populate all matrix blocks.
    do j = 1, nb
        do i = 1, nb

            row = (i - 1)*bs + 1
            col = (j - 1)*bs + 1

            call dbcsr_put_block(a, i, j, &
                                 dense_a(row:row+bs-1, col:col+bs-1))

            call dbcsr_put_block(b, i, j, &
                                 dense_b(row:row+bs-1, col:col+bs-1))

        end do
    end do

    call dbcsr_finalize(a)
    call dbcsr_finalize(b)
    call dbcsr_finalize(c)

    ! Calculate an independent reference using Fortran.
    reference = matmul(dense_a, dense_b)

    ! Repeat the multiplication to generate sufficient GPU workload.
    do k = 1, 3
        call dbcsr_multiply('N', 'N', 1.0d0, a, b, 0.0d0, c)
    end do

    ! Compare every element against the reference.
    error = 0.0d0

    do j = 1, nb
        do i = 1, nb

            nullify(block)

            call dbcsr_get_block_p(c, i, j, block, found=found)

            if (.not. found) error stop "Missing result block"
            if (.not. associated(block)) error stop "Invalid result block"

            if (.not. all(ieee_is_finite(block))) then
                error stop "Non-finite result"
            end if

            row = (i - 1)*bs + 1
            col = (j - 1)*bs + 1

            block_error = maxval(abs(block - &
                reference(row:row+bs-1, col:col+bs-1)))

            error = max(error, block_error)

        end do
    end do

    print *, "Matrix dimensions:", n, "x", n
    print *, "Maximum numerical error:", error

    if (error > 1.0d-10) error stop "Incorrect numerical result"

    call dbcsr_print_statistics(print_timers=.false.)

    call dbcsr_release(a)
    call dbcsr_release(b)
    call dbcsr_release(c)

    call dbcsr_distribution_release(dist)

    deallocate(row_dist, col_dist, row_sizes, col_sizes)
    deallocate(dense_a, dense_b, reference)

    call dbcsr_finalize_lib()

    call MPI_Comm_free(group, ierr)
    call MPI_Finalize(ierr)

    print *, "PASS: Numerical result"

end program test_dbcsr
EOF

echo
echo "=== 6. External CMake integration ==="

cat > CMakeLists.txt <<'EOF'
cmake_minimum_required(VERSION 3.24)

project(DBCSRCUDASmokeTest LANGUAGES C CXX Fortran)

find_package(MPI REQUIRED)
find_package(OpenMP REQUIRED)
find_package(CUDAToolkit REQUIRED)
find_package(DBCSR CONFIG REQUIRED)

add_executable(test_dbcsr test_dbcsr.f90)

target_link_libraries(test_dbcsr PRIVATE
    DBCSR::dbcsr
    MPI::MPI_Fortran
    OpenMP::OpenMP_Fortran
)
EOF

cmake -S . -B build \
    -DCMAKE_C_COMPILER=mpicc \
    -DCMAKE_CXX_COMPILER=mpicxx \
    -DCMAKE_Fortran_COMPILER=mpifort \
    -DDBCSR_DIR="$EBROOTDBCSR/lib/cmake/dbcsr"

cmake --build build --parallel 2

echo "PASS: External CMake application compiled"

echo
echo "=== 7. CPU-only numerical calculation ==="

export DBCSR_MM_DENSE=0

DBCSR_RUN_ON_GPU=0 \
    mpiexec -n 1 --bind-to none ./build/test_dbcsr > cpu.out 2>&1 \
    || { tail -n 50 cpu.out; fail "CPU calculation failed"; }

grep -E 'Matrix dimensions|Maximum numerical error|flops total|PASS:' cpu.out

grep -q 'PASS: Numerical result' cpu.out || fail "CPU numerical test failed"

echo
echo "=== 8. GPU-accelerated numerical calculation ==="

DBCSR_RUN_ON_GPU=1 \
    mpiexec -n 1 --bind-to none ./build/test_dbcsr > gpu.out 2>&1 \
    || { tail -n 50 gpu.out; fail "GPU calculation failed"; }

grep -E 'Matrix dimensions|Maximum numerical error|flops total|PASS:' gpu.out

grep -q 'PASS: Numerical result' gpu.out || fail "GPU numerical test failed"

echo
echo "=== 9. Verify actual GPU acceleration ==="

awk '
    /flops total/ {
        found = 1
        gsub(/%/, "", $NF)
        printf "CPU run: accelerator workload = %.1f%%\n", $NF
        if ($NF + 0 != 0) exit 1
    }
    END {
        if (!found) exit 1
    }
' cpu.out || fail "Unexpected accelerator usage in CPU run"

awk '
    /flops total/ {
        found = 1
        gsub(/%/, "", $NF)
        printf "GPU run: accelerator workload = %.1f%%\n", $NF
        if ($NF + 0 <= 0) exit 1
    }
    END {
        if (!found) exit 1
    }
' gpu.out || fail "No GPU acceleration detected"

echo "PASS: Actual GPU acceleration verified"

echo
echo "========================================"
echo "PASS: ALL DBCSR CUDA SMOKE TESTS PASSED"
echo "========================================"
echo "Test files and output retained in: $workdir"
