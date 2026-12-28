#!/usr/bin/env bash
# Build libbudgie_transcribe.dylib: transcribe.cpp plus Budgie's flat C wrapper
# (tools/transcribe-shim/budgie_transcribe.c), used by Live+ mode.
#
# transcribe.cpp and its ggml are built as static libraries and force-loaded
# into one dylib that exports only the btc_* functions. Its ggml therefore
# never meets the separate ggml that parakeet.cpp's dylibs carry.
#
# Prerequisite: transcribe.cpp checked out at TranscribeCpp/ (see README).
# Output: TranscribeCpp/build-static/libbudgie_transcribe.dylib
set -euo pipefail
cd "$(dirname "$0")/.."

SRC="${TRANSCRIBE_SRC:-$(pwd)/TranscribeCpp}"
BUILD="${SRC}/build-static"
SHIM="$(pwd)/tools/transcribe-shim/budgie_transcribe.c"
OUT="${BUILD}/libbudgie_transcribe.dylib"

if [[ ! -f "${SRC}/include/transcribe.h" ]]; then
  echo "Missing transcribe.cpp checkout at ${SRC}" >&2
  echo "Run the README's transcribe.cpp step first." >&2
  exit 1
fi

# Upstream ggml-metal wakes a residency thread every 5 ms for as long as the
# process lives. Hex's fix (anomalyco/transcribe.cpp) lets it sleep once the
# keep-alive runs out, which matters for an app that runs all day.
PATCH="$(pwd)/tools/transcribe-shim/ggml-metal-idle-heartbeat.patch"
if git -C "${SRC}" apply --reverse --check "${PATCH}" 2>/dev/null; then
  : # already applied
else
  git -C "${SRC}" apply "${PATCH}"
  echo "Applied $(basename "${PATCH}")"
fi

# Portable CPU flags (the same M1 baseline parakeet.cpp uses) so the library
# runs on every Apple-silicon Mac; Metal shaders are embedded in the binary.
cmake -S "${SRC}" -B "${BUILD}" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DTRANSCRIBE_BUILD_TESTS=OFF \
  -DTRANSCRIBE_BUILD_EXAMPLES=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_NATIVE=OFF \
  -DGGML_CPU_ARM_ARCH=armv8.4-a+dotprod+fp16 >/dev/null
cmake --build "${BUILD}" -j"$(sysctl -n hw.ncpu)" --target transcribe transcribe-cli

FORCE_LOAD=()
while IFS= read -r archive; do
  FORCE_LOAD+=(-Wl,-force_load,"${archive}")
done < <(find "${BUILD}/src" "${BUILD}/ggml" \( -name 'libtranscribe.a' -o -name 'libggml*.a' \) | sort)

EXPORTS="$(mktemp)"
trap 'rm -f "${EXPORTS}"' EXIT
grep -E '^BTC_API ' "${SHIM}" | grep -oE 'btc_[a-z_]+\(' | tr -d '(' | sed 's/^/_/' > "${EXPORTS}"

xcrun clang++ -dynamiclib -arch arm64 -mmacosx-version-min=14.0 -O2 \
  -I"${SRC}/include" \
  "${FORCE_LOAD[@]}" \
  -Wl,-exported_symbols_list,"${EXPORTS}" \
  -framework Foundation -framework Metal -framework MetalKit -framework Accelerate \
  -lz \
  -install_name @rpath/libbudgie_transcribe.dylib \
  -o "${OUT}" \
  -x c "${SHIM}"

echo "Built ${OUT} ($(du -h "${OUT}" | cut -f1)); exports:"
nm -gU "${OUT}" | awk '{print "  " $3}'
