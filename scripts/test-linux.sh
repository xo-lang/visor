#!/bin/sh
# The part of scripts/test.sh that needs no Mac: unit tests and guest builds, on Linux.
# Needs xo and clang. CI runs it for every pull request.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
export XO_CLANG="${XO_CLANG:-$(command -v clang)}"

echo "==> Guest agents (windows/arm64, linux/arm64)"
mkdir -p bin
xo build --targets=windows/arm64 -o bin/visor-agent ./guest/agent
xo build --targets=linux/arm64 -o bin/visor-agent-linux ./guest/agent-linux
xo build --targets=linux/arm64 -o bin/visor-sandboxd ./guest/sandboxd
file bin/visor-agent.exe | grep -q "Aarch64, for MS Windows"
file bin/visor-agent-linux | grep -q "ELF 64-bit.*ARM aarch64"
file bin/visor-sandboxd | grep -q "ELF 64-bit.*ARM aarch64"

echo "==> Unit tests without Mac libraries"
xo test ./board ./virtio ./tpm ./usb ./net ./guest/agent ./guest/agent-linux ./guest/agentops ./guest/sandboxproto ./guest/sandboxd
xo test --real ./guest/agentops

echo "==> Unit tests with stand-ins for the Mac libraries"
# On Linux only the C linker links a library given by its path. The effectful tests of vmm
# use the Mac's file functions, so they run on a Mac only.
./scripts/linux-stubs.sh
xo test --ld=cc ./vmm
xo test --ld=cc ./mcp ./cmd/visor
xo test --real --ld=cc ./storage
