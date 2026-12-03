# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Feed LLVM_DISTRIBUTION_COMPONENTS to the second configure through a cache
# script rather than -D. The list is a few kilobytes and cmd caps a command
# line at 8191 characters after expansion, which leaves it roughly 6 KB of
# headroom here; reading the file in CMake removes the ceiling.
file(READ "${CMAKE_BINARY_DIR}/numba_cuda_mlir_distribution_components.txt" _components)
string(STRIP "${_components}" _components)
# FORCE because the first configure already cached an empty list.
set(LLVM_DISTRIBUTION_COMPONENTS "${_components}" CACHE STRING "" FORCE)
