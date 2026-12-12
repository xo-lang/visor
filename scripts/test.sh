#!/bin/sh
# Runs Visor unit tests, EL1 Hypervisor.framework probe, FDT dtc check, and
# (if EDK2 ARM64 UEFI firmware is installed) an end-to-end UEFI shell + PSCI shutdown test.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

echo "==> Unit tests (board, vmm)"
xo test ./board ./vmm

echo "==> Build visor"
./scripts/build.sh

echo "==> EL1 Hypervisor.framework probe"
./bin/visor probe

if command -v dtc >/dev/null 2>&1; then
  echo "==> Validate FDT with dtc"
  ./bin/visor fdt | dtc -I dtb -O dts -o /dev/null
  echo "dtc validation OK"
fi

FW=""
VARS=""
if [ -f /opt/homebrew/share/qemu/edk2-aarch64-code.fd ]; then
  FW=/opt/homebrew/share/qemu/edk2-aarch64-code.fd
  [ -f /opt/homebrew/share/qemu/edk2-arm-vars.fd ] && VARS=/opt/homebrew/share/qemu/edk2-arm-vars.fd
fi

if [ -n "$FW" ]; then
  echo "==> End-to-end EDK2 ARM64 UEFI boot -> Shell> ver -> PSCI SYSTEM_OFF"
  OUT=$(./bin/visor uefi --fw "$FW" ${VARS:+--vars "$VARS"} --timeout-ms 15000 --send "$(printf 'ver\rreset -s\r')" 2>&1)
  echo "$OUT" | grep -q "UEFI Interactive Shell"
  echo "$OUT" | grep -q "PSCI SYSTEM_OFF"
  echo "UEFI boot + shell RX + PSCI shutdown OK"
else
  echo "==> Skipping EDK2 UEFI boot test (edk2-aarch64-code.fd not found)"
fi
