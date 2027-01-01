#!/usr/bin/env bash
# tune_apple_silicon.sh — Inspect & tune Apple Silicon memory, power, and MLX/oMLX kernels
set -euo pipefail

APPLY=false
RESERVE_GB=8

for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=true ;;
    --reserve-gb=*) RESERVE_GB="${arg#*=}" ;;
    -h|--help)
      echo "Usage: $0 [--apply] [--reserve-gb=8]"
      echo "  --apply          Apply recommended iogpu.wired_limit_mb via sudo sysctl"
      echo "  --reserve-gb=N   RAM in GB to reserve for macOS (default: 8)"
      exit 0
      ;;
  esac
done

echo "=== Apple Silicon Hardware & OS Check ==="
CHIP=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "Unknown")
MEM_BYTES=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
MEM_GB=$(( MEM_BYTES / 1024 / 1024 / 1024 ))
MEM_MB=$(( MEM_BYTES / 1024 / 1024 ))
OS_VER=$(sw_vers -productVersion 2>/dev/null || echo "Unknown")
WIRED_CUR=$(sysctl -n iogpu.wired_limit_mb 2>/dev/null || echo "N/A")

echo "Chip:             $CHIP"
echo "macOS Version:    $OS_VER"
echo "Unified RAM:      ${MEM_GB} GB (${MEM_MB} MB)"
echo "Current Wired Cap: ${WIRED_CUR} MB (0 = kernel default ~65-78%)"

RESERVE_MB=$(( RESERVE_GB * 1024 ))
REC_MB=$(( MEM_MB - RESERVE_MB ))
if [ "$REC_MB" -lt 4096 ]; then
  REC_MB=$(( MEM_MB * 75 / 100 ))
fi

echo "Recommended Cap:  ${REC_MB} MB (reserving ${RESERVE_GB} GB for macOS)"

if [ "$APPLY" = true ]; then
  echo ""
  echo "Applying: sudo sysctl iogpu.wired_limit_mb=${REC_MB}"
  sudo sysctl iogpu.wired_limit_mb="${REC_MB}"
  echo "Updated iogpu.wired_limit_mb: $(sysctl -n iogpu.wired_limit_mb)"
else
  echo "Dry-run: pass --apply to run 'sudo sysctl iogpu.wired_limit_mb=${REC_MB}'"
fi

echo ""
echo "=== Toolchain & Kernel Status ==="
if xcrun -f metal >/dev/null 2>&1; then
  echo "Metal Toolchain:  OK ($(xcrun -f metal))"
else
  echo "Metal Toolchain:  MISSING — run: xcodebuild -downloadComponent MetalToolchain"
fi

if command -v pmset >/dev/null 2>&1; then
  POWER_MODE=$(pmset -g | grep -E "powermode|lowpowermode" || true)
  echo "Power Mode:       ${POWER_MODE:-default (check System Settings -> Battery -> High Power Mode)}"
fi

python3 - << 'PYEOF' 2>/dev/null || echo "Python MLX check skipped (mlx not in active python3)"
import importlib.util
for pkg in ("mlx", "mlx_lm", "omlx", "pmetal"):
    found = importlib.util.find_spec(pkg) is not None
    print(f"Python package {pkg:10s}: {'INSTALLED' if found else 'not found'}")
try:
    from omlx.custom_kernels import native_kernel_status
    print("oMLX custom kernels:", native_kernel_status())
except Exception:
    pass
PYEOF
