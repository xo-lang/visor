# Sandbox Boot, `exec` Latency, Binary Size & Codebase Benchmarks

Measured on **2026-12-13** at commit `777bc2e` (`xo 0.60.0 darwin/arm64`) to provide reproducible sources for the quantitative figures cited in [WHY_VISOR.md](../../WHY_VISOR.md) and [MANUAL.md](../../MANUAL.md).

## Test Machine & Environment

| Property | Value |
| --- | --- |
| **Hardware** | Apple M5 Ultra (30 CPU cores, 96 GiB unified memory) |
| **OS** | macOS 27.2 (build `26B118`), APFS internal SSD |
| **Toolchain** | `xo 0.60.0` (`darwin/arm64`), Xcode CLT `clang` |
| **Visor commit** | `777bc2e` (`./scripts/build.sh` release build) |
| **Sandbox defaults** | `--cpus 4 --ram-mb 2048 --net none --no-dir` |

## 1. Ephemeral Cold Boot & Persistent `exec` Latency

### Setup (Warm Image Cache)

Base images were pre-cached once before timing (first-run downloads are network-bound and excluded from cached boot measurements):

```sh
./bin/visor sandbox pull alpine --root work/sb-bench
./bin/visor sandbox pull debian --root work/sb-bench
```

### Commands

1. **Ephemeral Alpine 3.25 ARM64 (cold VM boot + guest command + clean shutdown):**
   ```sh
   ./bin/visor sandbox --root work/sb-bench --image alpine --no-dir -- /bin/sh -c 'echo alpine-ok'
   ```
2. **Ephemeral Debian 12 (Bookworm, glibc 2.36) ARM64 (cold VM boot + guest command + clean shutdown):**
   ```sh
   ./bin/visor sandbox --root work/sb-bench --image debian --no-dir -- /bin/sh -c 'echo debian-ok'
   ```
3. **Persistent named Alpine sandbox `exec` round-trip (virtio-console RPC since ADR 0037):**
   ```sh
   ./bin/visor sandbox start bench --root work/sb-bench --image alpine --no-dir
   ./bin/visor sandbox exec bench --root work/sb-bench -- /bin/sh -c 'echo exec-ok'
   ./bin/visor sandbox stop bench --root work/sb-bench
   ./bin/visor sandbox rm bench --root work/sb-bench
   ```
4. **Full Alpine 3.25 live ISO direct kernel boot (`visor linux`) to `localhost login:`:**
   ```sh
   ./bin/visor linux --cpus 4 --ram-mb 1024 --no-gpu \
     --kernel work/sb-iso/vmlinuz-virt \
     --initrd work/sb-iso/initramfs-virt \
     --cdrom work/alpine-virt-aarch64.iso \
     --cmdline "console=ttyAMA0 earlycon=pl011,0x09000000" \
     --prompt "login:" --send "root\npoweroff\n" --timeout-ms 15000
   ```
   *(Timed from process spawn until `localhost login:` appeared on PL011 UART0, using the `boot/vmlinuz-virt` and `boot/initramfs-virt` extracted from `alpine-virt-aarch64.iso`.)*

### Results (3 Runs Each, Wall-Clock Time via `time.perf_counter()`)

| Workload | Run 1 | Run 2 | Run 3 | Mean | Range |
| --- | ---: | ---: | ---: | ---: | --- |
| Ephemeral Alpine 3.25 cold boot + `echo` + shutdown | `0.486 s` | `0.490 s` | `0.463 s` | **`0.480 s`** | `0.463–0.490 s` |
| Ephemeral Debian 12 cold boot + `echo` + shutdown | `0.741 s` | `0.749 s` | `0.706 s` | **`0.732 s`** | `0.706–0.749 s` |
| Persistent Alpine `visor sandbox exec` round-trip | `14.2 ms` | `16.0 ms` | `13.8 ms` | **`14.7 ms`** | `13.8–16.0 ms` |
| Full Alpine 3.25 live ISO (`visor linux`) to `login:` | `1.360 s` | `1.802 s` | `1.532 s` | **`1.565 s`** | `1.360–1.802 s` |

*(Note: an earlier single-run `time` check before the 3-run harness measured `0.510 s` for Alpine and `0.743 s` for Debian; all runs sit in the `~0.5–0.7 s` cached cold-boot band.)*

## 2. `v0.2.0` Release Artifact & Binary Sizes

Measured from the published `v0.2.0` GitHub release assets (`gh release view v0.2.0 --json assets`) and local build artifacts:

| Artifact | Size |
| --- | ---: |
| `Visor-v0.2.0-darwin-arm64.zip` (signed & notarized `Visor.app` download) | `5.95 MB` (`5,949,853 B`) |
| `visor-v0.2.0-darwin-arm64.tar.gz` (signed CLI + helper tarball download) | `5.96 MB` (`5,961,816 B`) |
| `bin/visor` (unpacked main CLI/VMM binary) | `9.2 MiB` (`9,672,648 B`) |
| `Visor.app` (unpacked app bundle including `visor-ui`, `visor-agent.exe`, `visor-sandboxd`) | `~16 MB` |

## 3. Codebase Language Share (at `777bc2e`)

Measured across tracked source files (`.xo`, `.c`, `.m`, `.h`):

```sh
git ls-files '*.xo' | xargs wc -l -c | tail -n 1
git ls-files '*.xo' '*.c' '*.m' '*.h' | xargs wc -l -c | tail -n 1
```

| Metric | `.xo` | All `.xo`/`.c`/`.m`/`.h` | `.xo` Share |
| --- | ---: | ---: | ---: |
| Lines | `22,703` | `27,170` | **`83.6%`** |
| Bytes | `766,151 B` | `922,574 B` | **`83.0%`** |
