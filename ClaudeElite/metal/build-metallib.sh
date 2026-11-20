#!/bin/bash
# Build mlx.metallib for in-process MLX inference.
#
# WHY THIS EXISTS: mlx-swift's Metal shaders are NOT compiled by SwiftPM
# (`swift build`) — only Xcode/xcodebuild or a manual metal compile can do it
# (see mlx-swift README: "SwiftPM (command line) cannot build the Metal
# shaders"). ClaudeElite builds via `swift build`, so we compile the metallib
# out-of-band here and deploy.sh colocates it next to the app binary
# (Contents/MacOS/mlx.metallib), which is the first path MLX's loader checks.
#
# mlx-swift uses the JIT build, so only the BASE kernel set is precompiled into
# the metallib; every other kernel is JIT-compiled at runtime from embedded
# source. The base set is the (unconditional) build_kernel() list in
# mlx/backend/metal/kernels/CMakeLists.txt.
#
# Requires the Metal Toolchain (Xcode 26 ships it as a separate component):
#   xcodebuild -downloadComponent MetalToolchain
#
# Re-run this whenever the pinned mlx-swift version changes.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MLXROOT="$PROJECT_DIR/.build/checkouts/mlx-swift/Source/Cmlx/mlx"
KERN="$MLXROOT/mlx/backend/metal/kernels"
OUT="$(mktemp -d)"

[ -d "$KERN" ] || { echo "FATAL: mlx-swift checkout not found. Run 'swift package resolve' first."; exit 1; }

FLAGS=(-x metal -Wall -fno-fast-math -Wno-c++17-extensions -Wno-c++20-extensions -mmacosx-version-min=14.0)
# fence needs Metal 3.2 (metal::thread_scope); compiled separately with -std=metal3.2.
BASE=(arg_reduce conv gemv layer_norm random rms_norm rope scaled_dot_product_attention)

echo "==> compiling base kernels…"
for k in "${BASE[@]}"; do
    xcrun -sdk macosx metal "${FLAGS[@]}" -c "$KERN/$k.metal" -I"$MLXROOT" -o "$OUT/$k.air"
    echo "   $k"
done
echo "==> compiling fence (metal3.2)…"
xcrun -sdk macosx metal -x metal -std=metal3.2 -fno-fast-math -Wno-c++17-extensions \
    -Wno-c++20-extensions -mmacosx-version-min=14.0 -c "$KERN/fence.metal" -I"$MLXROOT" -o "$OUT/fence.air"

echo "==> linking mlx.metallib…"
xcrun -sdk macosx metallib "$OUT"/*.air -o "$PROJECT_DIR/metal/mlx.metallib"
rm -rf "$OUT"
echo "✅ built $PROJECT_DIR/metal/mlx.metallib ($(ls -la "$PROJECT_DIR/metal/mlx.metallib" | awk '{print $5}') bytes)"
