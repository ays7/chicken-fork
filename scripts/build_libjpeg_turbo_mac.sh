#!/bin/bash
# ==============================================================================
# build_libjpeg_turbo_mac.sh
#
# Builds universal (arm64 + x86_64) static library for libjpeg-turbo
# for Chicken Fork on macOS (minimal libjpeg API with full NEON + SSE2/AVX2 SIMD).
#
# Output:
#   cotvnc/libjpeg-turbo/include/jconfig.h
#   cotvnc/libjpeg-turbo/include/jerror.h
#   cotvnc/libjpeg-turbo/include/jmorecfg.h
#   cotvnc/libjpeg-turbo/include/jpeglib.h
#   cotvnc/libjpeg-turbo/lib/libjpeg.a   (universal static library)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUTPUT_DIR="${OUTPUT_DIR:-${ROOT_DIR}/cotvnc/libjpeg-turbo}"
WORK_DIR="${WORK_DIR:-/tmp/chicken_jpeg_build}"

LIBJPEG_TURBO_VERSION="${LIBJPEG_TURBO_VERSION:-3.2.2}"
FORCE_REBUILD="${FORCE_REBUILD:-0}"

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-11.0}"

# Detect CMake
if [ -n "${CMAKE:-}" ] && [ -x "${CMAKE}" ]; then
    :
elif command -v cmake >/dev/null 2>&1; then
    CMAKE="$(command -v cmake)"
elif [ -x "/opt/homebrew/bin/cmake" ]; then
    CMAKE="/opt/homebrew/bin/cmake"
elif [ -x "/usr/local/bin/cmake" ]; then
    CMAKE="/usr/local/bin/cmake"
elif [ -x "/opt/local/bin/cmake" ]; then
    CMAKE="/opt/local/bin/cmake"
else
    echo "Error: cmake not found. Please install CMake (e.g. 'brew install cmake' or 'sudo port install cmake')." >&2
    exit 1
fi

# Detect NASM (preferred) or YASM for x86_64 SIMD assembly
ASM_COMPILER=""
for candidate in \
    /opt/local/bin/nasm \
    /opt/homebrew/bin/nasm \
    /usr/local/bin/nasm \
    "$(command -v nasm 2>/dev/null || true)" \
    /opt/local/bin/yasm \
    /opt/homebrew/bin/yasm \
    /usr/local/bin/yasm \
    "$(command -v yasm 2>/dev/null || true)"; do
    if [ -n "${candidate}" ] && [ -x "${candidate}" ]; then
        ASM_COMPILER="${candidate}"
        break
    fi
done

if [ -z "${ASM_COMPILER}" ]; then
    echo "Error: nasm (>= 2.13) or yasm is required to assemble x86_64 SIMD routines in libjpeg-turbo." >&2
    echo "Please install NASM (e.g. 'brew install nasm' or 'sudo port install nasm') and re-run." >&2
    exit 1
fi

echo "=============================================================================="
echo "libjpeg-turbo Universal Static Library Builder"
echo "libjpeg-turbo Version:      ${LIBJPEG_TURBO_VERSION}"
echo "CMake:                      ${CMAKE} ($("${CMAKE}" --version | head -n1))"
echo "x86_64 Assembler:           ${ASM_COMPILER}"
echo "Target output:              ${OUTPUT_DIR}"
echo "Working directory:          ${WORK_DIR}"
echo "macOS Deployment Target:    ${MACOSX_DEPLOYMENT_TARGET}"
echo "Force rebuild:              ${FORCE_REBUILD}"
echo "=============================================================================="

mkdir -p "${WORK_DIR}"
mkdir -p "${OUTPUT_DIR}/include"
mkdir -p "${OUTPUT_DIR}/lib"

# Check if library and headers already exist
if [ "${FORCE_REBUILD}" != "1" ] && [ "${FORCE_REBUILD}" != "true" ] && \
   [ -f "${OUTPUT_DIR}/lib/libjpeg.a" ] && \
   [ -f "${OUTPUT_DIR}/include/jconfig.h" ] && \
   [ -f "${OUTPUT_DIR}/include/jerror.h" ] && \
   [ -f "${OUTPUT_DIR}/include/jmorecfg.h" ] && \
   [ -f "${OUTPUT_DIR}/include/jpeglib.h" ]; then
    echo "Found existing libjpeg-turbo static library and headers in ${OUTPUT_DIR}."
    echo "Use FORCE_REBUILD=1 to force re-downloading and re-compiling libjpeg-turbo."
    lipo -info "${OUTPUT_DIR}/lib/libjpeg.a"
    exit 0
fi

JPEG_SRC_DIR="${WORK_DIR}/libjpeg-turbo-${LIBJPEG_TURBO_VERSION}"
JPEG_TAR="${WORK_DIR}/libjpeg-turbo-${LIBJPEG_TURBO_VERSION}.tar.gz"
JPEG_BUILD_ARM64="${WORK_DIR}/libjpeg-turbo-build-arm64"
JPEG_BUILD_X86_64="${WORK_DIR}/libjpeg-turbo-build-x86_64"
JPEG_INSTALL_ARM64="${WORK_DIR}/libjpeg-turbo-install-arm64"
JPEG_INSTALL_X86_64="${WORK_DIR}/libjpeg-turbo-install-x86_64"

# 1. Download libjpeg-turbo official release tarball
if [ ! -d "${JPEG_SRC_DIR}" ]; then
    if [ ! -f "${JPEG_TAR}" ]; then
        echo "Downloading libjpeg-turbo ${LIBJPEG_TURBO_VERSION}..."
        curl -fsSL \
            "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/${LIBJPEG_TURBO_VERSION}/libjpeg-turbo-${LIBJPEG_TURBO_VERSION}.tar.gz" \
            -o "${JPEG_TAR}"
    fi
    echo "Extracting libjpeg-turbo ${LIBJPEG_TURBO_VERSION}..."
    tar -xzf "${JPEG_TAR}" -C "${WORK_DIR}"
fi

NCPU="$(sysctl -n hw.ncpu)"

# 2. Build for Apple Silicon (arm64, NEON SIMD)
echo "Building libjpeg-turbo ${LIBJPEG_TURBO_VERSION} for arm64..."
rm -rf "${JPEG_BUILD_ARM64}" "${JPEG_INSTALL_ARM64}"
mkdir -p "${JPEG_BUILD_ARM64}"
pushd "${JPEG_BUILD_ARM64}" >/dev/null
"${CMAKE}" "${JPEG_SRC_DIR}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_SYSTEM_PROCESSOR=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET}" \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DENABLE_SHARED=OFF \
    -DENABLE_STATIC=ON \
    -DWITH_TURBOJPEG=OFF \
    -DWITH_TOOLS=OFF \
    -DWITH_TESTS=OFF \
    -DWITH_SIMD=ON \
    -DCMAKE_INSTALL_PREFIX="${JPEG_INSTALL_ARM64}"
make -j"${NCPU}"
make install
popd >/dev/null

# 3. Build for Intel (x86_64, SSE2/AVX2 SIMD via NASM/YASM)
echo "Building libjpeg-turbo ${LIBJPEG_TURBO_VERSION} for x86_64..."
rm -rf "${JPEG_BUILD_X86_64}" "${JPEG_INSTALL_X86_64}"
mkdir -p "${JPEG_BUILD_X86_64}"
pushd "${JPEG_BUILD_X86_64}" >/dev/null
"${CMAKE}" "${JPEG_SRC_DIR}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=x86_64 \
    -DCMAKE_SYSTEM_PROCESSOR=x86_64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET}" \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DCMAKE_ASM_NASM_COMPILER="${ASM_COMPILER}" \
    -DENABLE_SHARED=OFF \
    -DENABLE_STATIC=ON \
    -DWITH_TURBOJPEG=OFF \
    -DWITH_TOOLS=OFF \
    -DWITH_TESTS=OFF \
    -DWITH_SIMD=ON \
    -DCMAKE_INSTALL_PREFIX="${JPEG_INSTALL_X86_64}"
make -j"${NCPU}"
make install
popd >/dev/null

# 4. Verify headers are identical across architectures
echo "Verifying architecture-independent headers..."
diff -rq "${JPEG_INSTALL_ARM64}/include" "${JPEG_INSTALL_X86_64}/include"

# 5. Create Universal fat library and install minimal headers
echo "Installing minimal headers and Universal libjpeg.a into ${OUTPUT_DIR}..."
rm -rf "${OUTPUT_DIR}/include" "${OUTPUT_DIR}/lib"
mkdir -p "${OUTPUT_DIR}/include" "${OUTPUT_DIR}/lib"

for hdr in jconfig.h jerror.h jmorecfg.h jpeglib.h; do
    cp "${JPEG_INSTALL_ARM64}/include/${hdr}" "${OUTPUT_DIR}/include/${hdr}"
done

lipo -create \
    "${JPEG_INSTALL_ARM64}/lib/libjpeg.a" \
    "${JPEG_INSTALL_X86_64}/lib/libjpeg.a" \
    -output "${OUTPUT_DIR}/lib/libjpeg.a"

# 6. Verify SIMD symbols in both slices (avoid grep -q SIGPIPE under pipefail)
echo "Verifying SIMD symbols in arm64 and x86_64 slices..."
NEON_COUNT="$(nm -arch arm64 "${OUTPUT_DIR}/lib/libjpeg.a" 2>/dev/null | grep -c "jsimd_.*neon" || true)"
if [ "${NEON_COUNT}" -eq 0 ]; then
    echo "Error: Expected NEON SIMD symbols not found in arm64 slice of libjpeg.a" >&2
    exit 1
fi
SSE2_COUNT="$(nm -arch x86_64 "${OUTPUT_DIR}/lib/libjpeg.a" 2>/dev/null | grep -c "jsimd_.*sse2" || true)"
if [ "${SSE2_COUNT}" -eq 0 ]; then
    echo "Error: Expected SSE2 SIMD symbols not found in x86_64 slice of libjpeg.a" >&2
    exit 1
fi

echo "=============================================================================="
echo "Universal libjpeg-turbo ${LIBJPEG_TURBO_VERSION} static library successfully built!"
echo "Headers: ${OUTPUT_DIR}/include"
echo "Lib:     ${OUTPUT_DIR}/lib/libjpeg.a"
lipo -info "${OUTPUT_DIR}/lib/libjpeg.a"
echo "=============================================================================="
