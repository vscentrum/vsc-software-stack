#!/bin/bash

set -euo pipefail

# module load DBCSR/2.8.0-foss-2025a
# module load CMake/3.31.3-GCCcore-14.2.0

echo "=== DBCSR installation ==="
echo "EBROOTDBCSR: $EBROOTDBCSR"
echo "EBVERSIONDBCSR: $EBVERSIONDBCSR"

test "$EBVERSIONDBCSR" = "2.8.0"

echo "=== Checking installed files ==="

for file in \
    lib/libdbcsr.so \
    lib/libdbcsr_c.so \
    include/dbcsr_api.mod \
    include/dbcsr_tensor_api.mod \
    include/dbcsr.h \
    include/dbcsr_tensor.h \
    lib/cmake/dbcsr/DBCSRConfig.cmake \
    lib/cmake/dbcsr/DBCSRConfigVersion.cmake \
    lib/cmake/dbcsr/DBCSRTargets.cmake
do
    test -f "$EBROOTDBCSR/$file"
    echo "PASS: $file"
done

echo "=== Checking shared library dependencies ==="

for lib in libdbcsr.so libdbcsr_c.so; do
    dependencies=$(ldd "$EBROOTDBCSR/lib/$lib")
    echo "$dependencies"

    if grep -q 'not found' <<< "$dependencies"; then
        echo "FAIL: Unresolved dependencies in $lib"
        exit 1
    fi
done

dependencies=$(ldd "$EBROOTDBCSR/lib/libdbcsr.so")

grep -q 'libflexiblas.so' <<< "$dependencies"
grep -q 'libmpi.so' <<< "$dependencies"
grep -q 'libgomp.so' <<< "$dependencies"

echo "PASS: FlexiBLAS, MPI and OpenMP linkage"

echo "=== Creating external test project ==="

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
cd "$workdir"

cat > CMakeLists.txt <<'EOF'
cmake_minimum_required(VERSION 3.22)
project(DBCSRSmokeTest LANGUAGES C CXX Fortran)

find_package(DBCSR 2.8.0 EXACT CONFIG REQUIRED)
find_package(MPI REQUIRED)
find_package(OpenMP REQUIRED)

add_executable(test_dbcsr test_dbcsr.f90)
target_link_libraries(test_dbcsr PRIVATE
    DBCSR::dbcsr
    MPI::MPI_Fortran
    OpenMP::OpenMP_Fortran
)

add_executable(test_dbcsr_c test_dbcsr_c.cpp)
target_link_libraries(test_dbcsr_c PRIVATE
    DBCSR::dbcsr_c
    MPI::MPI_CXX
)
EOF

cat > test_dbcsr.f90 <<'EOF'
program test_dbcsr
    use mpi
    use omp_lib
    use dbcsr_api
    use, intrinsic :: ieee_arithmetic
    implicit none

    type(dbcsr_type) :: a, b, c
    type(dbcsr_distribution_type) :: dist

    integer :: ierr, rank, nranks, comm, provided
    integer :: dims(2), owner, mynode
    integer :: i, j, r, s, threads
    integer, pointer :: rows(:), cols(:)
    integer, pointer :: row_dist(:), col_dist(:)

    logical :: found, transposed
    logical :: periods(2) = .true.

    real(8) :: dense_a(8,8), dense_b(8,8)
    real(8) :: reference(8,8), actual(8,8), local(8,8)
    real(8) :: max_error
    real(8), pointer :: block(:,:)

    call MPI_Init_thread(MPI_THREAD_FUNNELED, provided, ierr)

    if (provided < MPI_THREAD_FUNNELED) then
        call MPI_Abort(MPI_COMM_WORLD, 1, ierr)
    end if

    call MPI_Comm_rank(MPI_COMM_WORLD, rank, ierr)
    call MPI_Comm_size(MPI_COMM_WORLD, nranks, ierr)

    !$omp parallel
    !$omp single
    threads = omp_get_num_threads()
    !$omp end single
    !$omp end parallel

    dims = 0
    call MPI_Dims_create(nranks, 2, dims, ierr)
    call MPI_Cart_create(MPI_COMM_WORLD, 2, dims, periods, .false., comm, ierr)

    call dbcsr_init_lib(MPI_COMM_WORLD)

    ! Four row and column blocks, each containing 2x2 elements.
    allocate(rows(4), cols(4), row_dist(4), col_dist(4))

    rows = 2
    cols = 2

    do i = 1, 4
        row_dist(i) = mod(i - 1, dims(1))
        col_dist(i) = mod(i - 1, dims(2))
    end do

    call dbcsr_distribution_new(dist, group=comm, &
        row_dist=row_dist, col_dist=col_dist, reuse_arrays=.true.)

    call dbcsr_distribution_get(dist, mynode=mynode)

    call dbcsr_create(a, "A", dist, dbcsr_type_no_symmetry, &
        rows, cols, data_type=dbcsr_type_real_8)

    call dbcsr_create(b, "B", dist, dbcsr_type_no_symmetry, &
        rows, cols, data_type=dbcsr_type_real_8)

    call dbcsr_create(c, "C", dist, dbcsr_type_no_symmetry, &
        rows, cols, data_type=dbcsr_type_real_8)

    ! Construct two deterministic block-sparse matrices.
    dense_a = 0.0d0
    dense_b = 0.0d0

    do i = 1, 4
        do j = 1, 4
            r = 2*i - 1
            s = 2*j - 1

            if (j == i .or. j == i + 1) then
                dense_a(r:r+1,s:s+1) = reshape( &
                    [real(i,8), 2.0d0, 3.0d0, real(j,8)], [2,2])
            end if

            if (j == i .or. j == i - 1) then
                dense_b(r:r+1,s:s+1) = reshape( &
                    [2.0d0, real(j,8), real(i,8), 4.0d0], [2,2])
            end if

            call dbcsr_get_stored_coordinates(a, i, j, owner)

            if (owner == mynode) then
                if (any(dense_a(r:r+1,s:s+1) /= 0.0d0)) then
                    call dbcsr_put_block(a, i, j, dense_a(r:r+1,s:s+1))
                end if

                if (any(dense_b(r:r+1,s:s+1) /= 0.0d0)) then
                    call dbcsr_put_block(b, i, j, dense_b(r:r+1,s:s+1))
                end if
            end if
        end do
    end do

    call dbcsr_finalize(a)
    call dbcsr_finalize(b)
    call dbcsr_finalize(c)

    ! Independent reference calculation using Fortran MATMUL.
    reference = matmul(dense_a, dense_b)

    ! Distributed sparse matrix multiplication using DBCSR.
    call dbcsr_multiply('N', 'N', 1.0d0, a, b, 0.0d0, c)

    ! Recover the distributed result.
    local = 0.0d0

    do i = 1, 4
        do j = 1, 4
            call dbcsr_get_stored_coordinates(c, i, j, owner)

            if (owner /= mynode) cycle

            call dbcsr_get_block_p(c, i, j, block, transposed, found)

            if (found) then
                r = 2*i - 1
                s = 2*j - 1

                if (transposed) then
                    local(r:r+1,s:s+1) = transpose(block)
                else
                    local(r:r+1,s:s+1) = block
                end if
            end if
        end do
    end do

    call MPI_Allreduce(local, actual, 64, MPI_DOUBLE_PRECISION, &
        MPI_SUM, MPI_COMM_WORLD, ierr)

    max_error = maxval(abs(actual - reference))

    if (.not. all(ieee_is_finite(actual)) .or. max_error > 1.0d-12) then
        print *, "FAIL: Incorrect matrix multiplication", max_error
        call MPI_Abort(MPI_COMM_WORLD, 1, ierr)
    end if

    if (rank == 0) then
        print *, "MPI ranks:", nranks
        print *, "OpenMP threads:", threads
        print *, "Maximum numerical error:", max_error
        print *, "PASS: DBCSR sparse matrix multiplication"
    end if

    call dbcsr_release(a)
    call dbcsr_release(b)
    call dbcsr_release(c)
    call dbcsr_distribution_release(dist)

    deallocate(rows, cols)

    call MPI_Comm_free(comm, ierr)
    call dbcsr_finalize_lib()
    call MPI_Finalize(ierr)
end program test_dbcsr
EOF

cat > test_dbcsr_c.cpp <<'EOF'
#include <mpi.h>
#include <dbcsr.h>
#include <iostream>

int main(int argc, char **argv)
{
    int rank, provided;

    MPI_Init_thread(&argc, &argv, MPI_THREAD_FUNNELED, &provided);

    if (provided < MPI_THREAD_FUNNELED)
        MPI_Abort(MPI_COMM_WORLD, 1);

    MPI_Comm_rank(MPI_COMM_WORLD, &rank);

    c_dbcsr_init_lib(MPI_COMM_WORLD, nullptr);
    c_dbcsr_finalize_lib();

    if (rank == 0)
        std::cout << "PASS: DBCSR C API" << std::endl;

    MPI_Finalize();

    return 0;
}
EOF

echo "=== Checking CMake package discovery and compilation ==="

cmake -S . -B build \
    -DCMAKE_C_COMPILER=mpicc \
    -DCMAKE_CXX_COMPILER=mpicxx \
    -DCMAKE_Fortran_COMPILER=mpifort \
    -DDBCSR_DIR="$EBROOTDBCSR/lib/cmake/dbcsr"

cmake --build build -j 4

echo "PASS: External CMake project compiled successfully"

export OMP_DYNAMIC=FALSE
export OPENBLAS_NUM_THREADS=1

echo "=== Testing Fortran API: 1 MPI rank, 1 OpenMP thread ==="
OMP_NUM_THREADS=1 mpirun -np 1 ./build/test_dbcsr

echo "=== Testing Fortran API: 2 MPI ranks, 2 OpenMP threads ==="
OMP_NUM_THREADS=2 mpirun -np 2 ./build/test_dbcsr

echo "=== Testing Fortran API: 4 MPI ranks, 1 OpenMP thread ==="
OMP_NUM_THREADS=1 mpirun -np 4 ./build/test_dbcsr

echo "=== Testing Fortran API: 4 MPI ranks, 2 OpenMP threads ==="
OMP_NUM_THREADS=2 mpirun -np 4 ./build/test_dbcsr

echo "=== Testing C API ==="
OMP_NUM_THREADS=2 mpirun -np 2 ./build/test_dbcsr_c

echo "========================================"
echo "PASS: ALL DBCSR SMOKE TESTS PASSED"
echo "========================================"
