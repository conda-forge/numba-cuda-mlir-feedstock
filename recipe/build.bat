@echo off
setlocal enableextensions
:: SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
:: SPDX-License-Identifier: Apache-2.0
::
:: Windows analog of build.sh. Two steps, same as Linux:
::   1. build modern LLVM/MLIR + Python bindings from source via ci/build-llvm-modern.sh (MSVC, /MD, static)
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

:: win-arm64 has no llvmdev 7.1 (LLVM 7 predates Windows on Arm, and the legacy
:: path it feeds is only reached below sm_100, which no Arm Windows platform is).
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
set "LLVM_MODERN_BUILD=%BUILD_ROOT%"
set "LLVM_MODERN_INSTALL=%SRC_DIR%\llvm-modern-install"
set "MLIR_LIBS=%LLVM_MODERN_INSTALL%\python_packages\numba_cuda_mlir_mlir\numba_cuda_mlir\_mlir\_mlir_libs"
set "LLVM_C_OUT=%SRC_DIR%\llvm-c-install"

:: sccache speeds up local rebuilds when available on PATH; skip it in CI (cold cache,
:: and its daemon holds the work dir open which breaks cleanup). CI is forwarded via the
:: recipe's script env (rattler-build's isolation strips it otherwise); test the value,
:: not `defined`, since it may arrive as an empty string.
set "USE_SCCACHE=0"
if "%CI%"=="" (
    where sccache >nul 2>nul && (
        set "USE_SCCACHE=1"
        set "CMAKE_C_COMPILER_LAUNCHER=sccache"
        set "CMAKE_CXX_COMPILER_LAUNCHER=sccache"
    )
)

:: pin-python-executable.patch reads $ENV{Python_EXECUTABLE} in the wheel's cmake.
set "Python_EXECUTABLE=%PYTHON%"

:: Match conda-forge's dynamic MSVC CRT (/MD) instead of build-llvm-modern.sh's /MT.
set "LLVM_MODERN_CMAKE_ARGS=-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL"

:: On a free-threaded build ("t" ABI) tell FindPython to require that ABI, matching
:: build.sh. Fields are [pydebug;pymalloc;unicode;freethreading].
"%PYTHON%" -c "import sysconfig, sys; sys.exit(0 if 't' in (sysconfig.get_config_var('ABIFLAGS') or '') else 1)"
if not errorlevel 1 (
  set "LLVM_MODERN_CMAKE_ARGS=%LLVM_MODERN_CMAKE_ARGS% -DPython_FIND_ABI=OFF;OFF;OFF;ON -DPython3_FIND_ABI=OFF;OFF;OFF;ON"
  set "Python_FIND_ABI=OFF;OFF;OFF;ON"
)

echo ==============================================================
echo Step 1/3: Modern LLVM/MLIR + Python bindings
echo ==============================================================
:: Run upstream ci/build-llvm-modern.sh under MSYS2 bash (m2-bash + m2-coreutils).
:: Append Library\usr\bin to the END of PATH inside the subshell so m2-coreutils'
:: link.exe never shadows MSVC's link.exe while cygpath/nproc/cat/ls remain reachable.
set "MSYS2_BASH=%BUILD_PREFIX%\Library\usr\bin\bash.exe"
if not exist "%MSYS2_BASH%" set "MSYS2_BASH=bash.exe"
setlocal
set "PATH=%PATH%;%BUILD_PREFIX%\Library\usr\bin"
"%MSYS2_BASH%" "%SRC_DIR%\src\ci\build-llvm-modern.sh"
set "BUILD_LLVM_RC=%errorlevel%"
endlocal & if %BUILD_LLVM_RC% neq 0 exit /b %BUILD_LLVM_RC%

:: One aggregate must ship. A second carries its own copy of every dialect.
:: Counted in Python, not `dir | find`: on conda-forge CI, m2-findutils from the
:: base env puts GNU find ahead of find.exe, and it walks the whole drive.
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
