#!/bin/sh
# Runs Visor unit tests, darwin/arm64 + windows/arm64 builds, EL1 + 2-vCPU SMP probes,
# sparse disk creation, FDT dtc validation, and end-to-end EDK2 UEFI boot verification.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

echo "==> Build visor (darwin/arm64) + visor-agent (windows/arm64, linux/arm64) + visor-sandboxd (linux/arm64)"
./scripts/build.sh
file ./bin/visor-agent.exe | grep -q "Aarch64, for MS Windows"
file ./bin/visor-agent-linux | grep -q "ELF 64-bit.*ARM aarch64"
file ./bin/visor-sandboxd | grep -q "ELF 64-bit.*ARM aarch64"

echo "==> Unit tests (board, vmm, mcp, virtio, tpm, usb, net, storage, guest/agent, guest/agent-linux, guest/agentops, guest/sandboxproto, guest/sandboxd)"
xo test ./board ./vmm ./virtio ./tpm ./usb ./net ./storage ./guest/agent ./guest/agent-linux ./guest/agentops ./guest/sandboxproto ./guest/sandboxd
xo test ./mcp ./cmd/visor

echo "==> Effectful tests (real processes, files, clocks: guest exec/put/get, guest ops tracker, ephemeral clones)"
xo test --real ./guest/agentops ./vmm ./storage

if [ -f "$root/work/virgl/lib/libvirglrenderer.1.dylib" ]; then
  echo "==> 3D renderer tests (VirGL ANGLE Metal, Venus KosmicKrisp, Neptune DXMT, pixel verify, leak check)"
  VISOR_VIRGL_DIR="$root/work/virgl/lib" xo test -v ./hv/...
fi

echo "==> Released guest memory is clean and not mapped twice"
./scripts/test-reclaim.sh

echo "==> Visor ends when the VM stops during a command"
mkdir -p work
xo build -o work/exec-at-stop ./tests/exec-at-stop
./work/exec-at-stop
rm -f work/exec-at-stop

echo "==> EL1 Hypervisor.framework probe + 2-vCPU SMP PSCI CPU_ON + live VM snapshot/restore + HostNat probes"
./bin/visor probe
./bin/visor smp-probe
rm -rf work/snap-test
./bin/visor snapshot-probe work/snap-test
rm -rf work/snap-test
./bin/visor net-probe

echo "==> Sparse disk creation + APFS clonefile CoW clone test (64 GiB)"
mkdir -p work
rm -f work/sparse64.img work/sparse64-clone.img
./bin/visor create-disk work/sparse64.img 64
./bin/visor clone-disk work/sparse64.img work/sparse64-clone.img
test -f work/sparse64-clone.img
rm -f work/sparse64.img work/sparse64-clone.img

echo "==> .visorvm bundle CLI lifecycle (create, list, clone, delete)"
rm -rf work/test-vm-lib
./bin/visor vm create "Smoke Linux" --dir work/test-vm-lib --preset linux-direct --cpus 2 --ram-mb 512 --disk-gb 2 --headless --no-gpu >/dev/null
./bin/visor vm list --dir work/test-vm-lib | grep -q "Smoke Linux"
./bin/visor vm clone "Smoke Linux" "Smoke Clone" --dir work/test-vm-lib >/dev/null
./bin/visor vm list --dir work/test-vm-lib | grep -q "Smoke Clone"
./bin/visor vm delete "Smoke Linux" --dir work/test-vm-lib >/dev/null
./bin/visor vm delete "Smoke Clone" --dir work/test-vm-lib >/dev/null
rm -rf work/test-vm-lib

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
  echo "==> End-to-end EDK2 ARM64 UEFI + 4-vCPU SMP + ACPI 2.0 + VirtIO-BLK/SCSI/FS/GPU 2D"
  mkdir -p work/fat_src work/cd_src work/share_src
  printf "Hello from VirtIO-BLK FAT disk inside Visor!\r\n" > work/fat_src/HELLO.TXT
  printf "Hello from VirtIO-SCSI UDF CD-ROM inside Visor!\r\n" > work/cd_src/CDROM.TXT
  printf "Hello from Mac host via VirtIO-FS!\r\n" > work/share_src/HOST.TXT
  rm -f work/test-fat.img work/test-fat.img.cdr work/test-cd.iso work/uefi-screen.png
  hdiutil create -size 4m -fs MS-DOS -volname VISORTEST -srcfolder work/fat_src -format UDTO -o work/test-fat.img >/dev/null 2>&1
  mv work/test-fat.img.cdr work/test-fat.img
  hdiutil makehybrid -udf -iso -joliet -default-volume-name VISORCD -o work/test-cd.iso work/cd_src >/dev/null 2>&1

  OUT=$(./bin/visor uefi --cpus 4 --audio --fw "$FW" ${VARS:+--vars "$VARS"} --disk work/test-fat.img --cdrom work/test-cd.iso --share work/share_src:visor:ro --screenshot work/uefi-screen.png --width 1024 --height 768 --timeout-ms 25000 --send "$(printf 'dmem\rtype fs0:\\HELLO.TXT\rtype fs1:\\CDROM.TXT\rtype fs2:\\HOST.TXT\rreset -s\r')" 2>&1)
  echo "$OUT" | grep -q "PSCI SYSTEM_OFF" || { echo "$OUT" | tail -40; echo "UEFI: the guest did not finish within the time limit"; exit 1; }
  echo "$OUT" | grep -q "CPUs=4"
  echo "$OUT" | grep -q "UEFI Interactive Shell"
  echo "$OUT" | grep -qE "ACPI 2\.0 Table[[:space:]]+00000000[1-9A-Fa-f]"
  echo "$OUT" | grep -q "Hello from VirtIO-BLK FAT disk inside Visor!"
  echo "$OUT" | grep -q "Hello from VirtIO-SCSI UDF CD-ROM inside Visor!"
  echo "$OUT" | grep -q "Hello from Mac host via VirtIO-FS!"
  echo "$OUT" | grep -q "PSCI SYSTEM_OFF"
  echo "$OUT" | grep -q "saved screenshot work/uefi-screen.png"
  test -s work/uefi-screen.png
  echo "UEFI boot + 4-vCPU SMP + ACPI 2.0 + VirtIO-BLK/SCSI/FS + VirtIO-GPU PNG + PSCI OK"
else
  echo "==> Skipping EDK2 UEFI boot test (edk2-aarch64-code.fd not found)"
fi
