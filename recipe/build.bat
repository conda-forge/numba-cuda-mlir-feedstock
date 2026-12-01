@echo off
setlocal enableextensions
:: SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
:: SPDX-License-Identifier: Apache-2.0
::
:: Windows analog of build.sh. Two steps, same as Linux:
::   1. build modern LLVM/MLIR + Python bindings from source (MSVC, /MD, static)
::   2. pip install the numba_cuda_mlir wheel
:: plus one Windows-only step Linux does not need:
::   1b.    synthesize LLVM-C.dll from conda llvmdev's static LLVM 7 libs, because
::          LLVM 7 cannot build LLVM-C.dll on Windows itself. This is the Windows
::          equivalent of Linux's libLLVM-7.so (which comes prebuilt from libllvm7.1).

set "PYTHON=%PREFIX%\python.exe"

:: conda-build layout vars (rattler-build normally sets these; default them
:: defensively so the LLVM-C synthesis can always find llvmdev's static libs).
if not defined LIBRARY_PREFIX set "LIBRARY_PREFIX=%PREFIX%\Library"
if not defined LIBRARY_LIB set "LIBRARY_LIB=%LIBRARY_PREFIX%\lib"

:: win-arm64 is missing two packages win-64 has, so two steps below are skipped
:: there: llvmdev 7.1 (LLVM 7 predates Windows on Arm, and the legacy path it
:: feeds is only reached below sm_100, which no Arm Windows platform is) and
:: sccache (local builds just run uncached).
:: The recipe forwards TARGET_PLATFORM; fall back to the host architecture so a
:: hand-run build outside rattler-build still picks the right branch.
set "WIN_ARM64="
if /i "%TARGET_PLATFORM%"=="win-arm64" set "WIN_ARM64=1"
if "%TARGET_PLATFORM%"=="" if /i "%PROCESSOR_ARCHITECTURE%"=="ARM64" set "WIN_ARM64=1"

if not defined PARALLEL set "PARALLEL=%CPU_COUNT%"
if not defined PARALLEL set "PARALLEL=%NUMBER_OF_PROCESSORS%"
if not defined PARALLEL set "PARALLEL=2"
echo Building with PARALLEL=%PARALLEL% compile jobs

set "BUILD_ROOT=%SRC_DIR%\_llvm_build"
set "LLVM_MODERN_SRC=%SRC_DIR%\llvm-modern-src"
set "LLVM_MODERN_INSTALL=%SRC_DIR%\llvm-modern-install"
set "MLIR_LIBS=%LLVM_MODERN_INSTALL%\python_packages\numba_cuda_mlir_mlir\numba_cuda_mlir\_mlir\_mlir_libs"
set "LLVM_C_OUT=%SRC_DIR%\llvm-c-install"

:: sccache speeds up local rebuilds; skip it in CI (cold cache, and its daemon holds
:: the work dir open which breaks cleanup). CI is forwarded via the recipe's script
:: env (rattler-build's isolation strips it otherwise); test the value, not `defined`,
:: since it may arrive as an empty string. setup.py reads these env vars for the wheel's
:: cmake; our own cmake calls pass them via %LAUNCHER_ARGS%.
set "LAUNCHER_ARGS="
if "%CI%"=="" if not defined WIN_ARM64 (
    where sccache >nul 2>nul || (echo ERROR: sccache not found & exit /b 1)
    set "CMAKE_C_COMPILER_LAUNCHER=sccache"
    set "CMAKE_CXX_COMPILER_LAUNCHER=sccache"
    set "LAUNCHER_ARGS=-DCMAKE_C_COMPILER_LAUNCHER=sccache -DCMAKE_CXX_COMPILER_LAUNCHER=sccache"
)

:: pin-python-executable.patch reads $ENV{Python_EXECUTABLE} in the wheel's cmake.
set "Python_EXECUTABLE=%PYTHON%"

:: On a free-threaded build ("t" ABI) tell FindPython to require that ABI, matching
:: build.sh. Fields are [pydebug;pymalloc;unicode;freethreading].
set "FIND_ABI_ARGS="
for /f "usebackq delims=" %%A in (`"%PYTHON%" -c "import sysconfig;print('t' if 't' in (sysconfig.get_config_var('ABIFLAGS') or '') else '')"`) do set "FT=%%A"
if "%FT%"=="t" (
  set "FIND_ABI_ARGS=-DPython_FIND_ABI=OFF;OFF;OFF;ON -DPython3_FIND_ABI=OFF;OFF;OFF;ON"
  set "Python_FIND_ABI=OFF;OFF;OFF;ON"
)

echo ==============================================================
echo Step 1/3: Modern LLVM/MLIR + Python bindings
echo ==============================================================
:: Build and install only the distribution components: our Python package plus
:: the libraries cext/ links. The first configure, unrestricted, writes that
:: list; the second restricts the build and the exported CMake package to it.
:: Without the restriction mlir/python's own package is built and installed
:: into the same MLIR_BINDINGS_PYTHON_INSTALL_PREFIX, and two aggregates each
:: carrying affine::AffineDialect abort the first Context with "Trying to
:: register different dialects for the same namespace". build.sh does the same.
set "DIST_COMPONENTS="
call :configure_llvm
if errorlevel 1 exit /b 1
:: Not `set /p`, which stops at 1023 characters. The list is ~3.2 KB and the
:: truncation lands mid-token, so cmake fails with "Specified distribution
:: component 'MLIRAffin' doesn't have an install target" rather than anything
:: that names the real problem. `for /f` reads up to cmd's 8191-character line
:: limit; the length check below catches the day that stops being enough.
for /f "usebackq delims=" %%L in ("%BUILD_ROOT%\numba_cuda_mlir_distribution_components.txt") do set "DIST_COMPONENTS=%%L"
if not defined DIST_COMPONENTS (
  echo ERROR: cext/mlir-python did not write numba_cuda_mlir_distribution_components.txt
  exit /b 1
)
"%PYTHON%" -c "import pathlib,sys; n=len(pathlib.Path(sys.argv[1]).read_text().strip()); sys.exit(0 if n<8000 else print(f'component list is {n} chars, too long for cmd') or 1)" "%BUILD_ROOT%\numba_cuda_mlir_distribution_components.txt"
if errorlevel 1 exit /b 1
call :configure_llvm
if errorlevel 1 exit /b 1

:: Stripping is a no-op for MSVC, but the target name is what carries the
:: component restriction; a plain cmake --install would install everything.
cmake --build "%BUILD_ROOT%" --target install-distribution-stripped -j %PARALLEL%
if errorlevel 1 exit /b 1
if "%CI%"=="" sccache --show-stats

:: One aggregate must ship. A second carries its own copy of every dialect.
:: Counted in Python rather than with `dir | find /c /v ""`: the build
:: environment installs m2-findutils, so `find` on PATH is GNU find, which reads
:: /c and /v as paths instead of options. MSYS maps /c to C:\, so that pipeline
:: recursively walks the drive and never returns.
"%PYTHON%" -c "import glob,os,sys; found=glob.glob(os.path.join(sys.argv[1],'*MLIRPythonCAPI*.dll')); print(*found or ['none'],sep='\n'); sys.exit(len(found)!=1)" "%MLIR_LIBS%"
if errorlevel 1 (
  echo ERROR: expected exactly 1 MLIRPythonCAPI DLL in %MLIR_LIBS%
  exit /b 1
)

if defined WIN_ARM64 goto skip_llvm7
echo ==============================================================
echo Step 2: Synthesize LLVM-C.dll from conda llvmdev static libs
echo ==============================================================
"%PYTHON%" "%RECIPE_DIR%\build_llvm_c_dll.py" --lib-dir "%LIBRARY_LIB%" --out-dir "%LLVM_C_OUT%" --dll-name LLVM-C
if errorlevel 1 exit /b 1
:skip_llvm7

echo ==============================================================
echo Step 3: numba_cuda_mlir wheel
echo ==============================================================
cd /d "%SRC_DIR%\src"
:: CUDA headers + dlpack come from the conda host env (Library prefix on Windows).
set "CUDAToolkit_ROOT=%LIBRARY_PREFIX%"
set "DLPACK_PATH=%LIBRARY_PREFIX%"
set "MLIR_DIR=%LLVM_MODERN_INSTALL%\lib\cmake\mlir"
:: setup.py._stage_libllvm7 bundles this DLL into numba_cuda_mlir\lib\ (keeps the
:: basename on Windows). At runtime CAPILoader LoadLibrary's it. No symlink step
:: (that is Linux-only). Left unset on win-arm64, where setup.py skips the
:: staging step anyway.
if not defined WIN_ARM64 set "LIBLLVM7=%LLVM_C_OUT%\LLVM-C.dll"
"%PYTHON%" -m pip install . --no-build-isolation --no-deps -vv
if errorlevel 1 exit /b 1

echo === Windows build complete ===

:: Stop the sccache daemon before rattler-build packages/cleans up. Under env
:: isolation rattler-build remaps HOME into the work dir, so sccache's cache lands
:: inside work\, and the running server keeps those files mapped -- which makes the
:: post-package cleanup fail to delete work\ with "Access is denied (os error 5)".
:: Unconditional and exit /b 0 so a missing server never fails the build.
sccache --stop-server >nul 2>nul
exit /b 0

:: Configure the LLVM build. Called twice: once to let cext/mlir-python write
:: the distribution component list, then again with DIST_COMPONENTS set so the
:: build and install are restricted to it. build.sh replays its cmake_args
:: array for the same reason.
:configure_llvm
cmake -G Ninja ^
  -S "%LLVM_MODERN_SRC%\llvm" ^
  -B "%BUILD_ROOT%" ^
  -DCMAKE_BUILD_TYPE=Release ^
  -DCMAKE_INSTALL_PREFIX="%LLVM_MODERN_INSTALL%" ^
  -DCMAKE_C_COMPILER=cl ^
  -DCMAKE_CXX_COMPILER=cl ^
  %LAUNCHER_ARGS% ^
  -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL ^
  -DLLVM_ENABLE_PROJECTS=mlir ^
  -DLLVM_TARGETS_TO_BUILD="NVPTX;Native" ^
  -DMLIR_ENABLE_EXECUTION_ENGINE=ON ^
  -DBUILD_SHARED_LIBS=OFF ^
  -DLLVM_ENABLE_PIC=ON ^
  -DLLVM_BUILD_TOOLS=OFF ^
  -DLLVM_BUILD_EXAMPLES=OFF ^
  -DLLVM_INCLUDE_TESTS=OFF ^
  -DLLVM_INCLUDE_BENCHMARKS=OFF ^
  -DLLVM_INCLUDE_DOCS=OFF ^
  -DLLVM_ENABLE_ZLIB=OFF ^
  -DLLVM_ENABLE_ZSTD=OFF ^
  -DMLIR_ENABLE_BINDINGS_PYTHON=ON ^
  -DMLIR_PYTHON_PACKAGE_PREFIX="numba_cuda_mlir._mlir" ^
  -DCMAKE_CXX_FLAGS="-DMLIR_PYTHON_PACKAGE_PREFIX=numba_cuda_mlir._mlir. -DMLIR_USE_FALLBACK_TYPE_IDS=1" ^
  -DMLIR_BINDINGS_PYTHON_INSTALL_PREFIX="python_packages/numba_cuda_mlir_mlir/numba_cuda_mlir/_mlir" ^
  -DMLIR_BINDINGS_PYTHON_NB_DOMAIN=numba_cuda_mlir ^
  -DMLIR_PYTHON_STUBGEN_ENABLED=OFF ^
  -DLLVM_EXTERNAL_PROJECTS=numba_cuda_mlir_python ^
  -DLLVM_EXTERNAL_NUMBA_CUDA_MLIR_PYTHON_SOURCE_DIR="%SRC_DIR%\src\cext\mlir-python" ^
  -DCMAKE_PLATFORM_NO_VERSIONED_SONAME=ON ^
  -DLLVM_DISTRIBUTION_COMPONENTS="%DIST_COMPONENTS%" ^
  -DPython_ROOT_DIR="%PREFIX%" ^
  -DPython_EXECUTABLE="%PYTHON%" ^
  -DPython_FIND_REGISTRY=NEVER ^
  -DPython3_ROOT_DIR="%PREFIX%" ^
  -DPython3_EXECUTABLE="%PYTHON%" ^
  -DPython3_FIND_REGISTRY=NEVER ^
  %FIND_ABI_ARGS%
exit /b %errorlevel%
