#!/bin/sh
# Runs Visor unit tests, EL1 Hypervisor.framework probe, FDT dtc check, and
# (if EDK2 ARM64 UEFI firmware is installed) an end-to-end UEFI shell + PSCI shutdown test.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

echo "==> Unit tests (board, vmm, virtio, tpm, guest/agent)"
xo test ./board ./vmm ./virtio ./tpm ./guest/agent

echo "==> Build visor (darwin/arm64) + visor-agent (windows/arm64)"
./scripts/build.sh
file ./bin/visor-agent.exe | grep -q "Aarch64, for MS Windows"

echo "==> EL1 Hypervisor.framework probe + 2-vCPU SMP PSCI CPU_ON probe"
./bin/visor probe
./bin/visor smp-probe

if command -v dtc >/dev/null 2>&1; then
  echo "==> Validate FDT with dtc"
  DTC_ERR=$(./bin/visor fdt | dtc -I dtb -O dts -o /dev/null 2>&1)
  if [ -n "$DTC_ERR" ]; then
    echo "$DTC_ERR"
    exit 1
  fi
  echo "dtc validation OK (0 warnings)"
fi

FW=""
VARS=""
if [ -f /opt/homebrew/share/qemu/edk2-aarch64-code.fd ]; then
  FW=/opt/homebrew/share/qemu/edk2-aarch64-code.fd
  [ -f /opt/homebrew/share/qemu/edk2-arm-vars.fd ] && VARS=/opt/homebrew/share/qemu/edk2-arm-vars.fd
fi

if [ -n "$FW" ]; then
  echo "==> End-to-end EDK2 ARM64 UEFI + VirtIO-BLK FAT disk -> Shell> type fs0:\\HELLO.TXT -> PSCI SYSTEM_OFF"
  mkdir -p work/fat_src
  printf "Hello from VirtIO-BLK FAT disk inside Visor!\r\n" > work/fat_src/HELLO.TXT
  rm -f work/test-fat.img work/test-fat.img.cdr
  hdiutil create -size 4m -fs MS-DOS -volname VISORTEST -srcfolder work/fat_src -format UDTO -o work/test-fat.img >/dev/null 2>&1
  mv work/test-fat.img.cdr work/test-fat.img

  rm -f work/uefi-screen.png
  OUT=$(./bin/visor uefi --fw "$FW" ${VARS:+--vars "$VARS"} --disk work/test-fat.img --screenshot work/uefi-screen.png --width 1024 --height 768 --timeout-ms 15000 --send "$(printf 'dmem\rtype fs0:\\HELLO.TXT\rreset -s\r')" 2>&1)
  echo "$OUT" | grep -q "UEFI Interactive Shell"
  echo "$OUT" | grep -qE "ACPI 2\.0 Table[[:space:]]+00000000[1-9A-Fa-f]"
  echo "$OUT" | grep -q "Hello from VirtIO-BLK FAT disk inside Visor!"
  echo "$OUT" | grep -q "PSCI SYSTEM_OFF"
  echo "$OUT" | grep -q "saved screenshot work/uefi-screen.png"
  test -s work/uefi-screen.png
  echo "UEFI boot + ACPI 2.0 + VirtIO-BLK FAT + VirtIO-GPU 2D PNG + PSCI shutdown OK"
else
  echo "==> Skipping EDK2 UEFI boot test (edk2-aarch64-code.fd not found)"
fi
