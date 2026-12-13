# Windows 11 FADT Shutdown, VirtIO-GPU EDID, and NAT TCP Backpressure

- **Status:** `Observed 2026-12-12` (Live Windows 11 Pro ARM64 `10.0.26300.9457` Desktop)

## 1. Windows 11 UI "Shut down" Behaved Like a Restart (`FADT` `LOW_POWER_S0_IDLE_CAPABLE`)

- **Symptom:** Clicking **Start → Power → Shut down** inside Windows 11 appeared to restart/resume instead of cleanly powering off the VM, even though `shutdown /s /t 1` exited cleanly via `PSCI SYSTEM_OFF`.
- **Root Cause:** `board/acpi.xo` set `LOW_POWER_S0_IDLE_CAPABLE` (`bit 21`, Modern Standby S0ix) alongside `HW_REDUCED_ACPI` (`bit 20`) in the ACPI FADT flags. QEMU's ARM64 `virt` board sets only `HW_REDUCED_ACPI` (`1 << 20`).
- **Fix:** Removed bit 21 from FADT flags in `board/acpi.xo` (`b.write_le(1 << 20, 4)`). Verified live with Windows UI shutdown (`Win+X -> U -> U`) cleanly terminating via `PSCI SYSTEM_OFF` in 12 seconds.

## 2. `viogpudo.sys` Defaulted to `1024x768` Instead of Window Dimensions

- **Symptom:** Even when launched with `--width 1280 --height 800`, Windows `viogpudo.sys` stayed at `1024x768`, stretching slightly inside the `1280x800` macOS window.
- **Root Cause:** `virtio/gpu.xo` did not advertise `VIRTIO_GPU_F_EDID` (`bit 1`) or handle `GPU_CMD_GET_EDID` (`0x010a`), so Windows fell back to its generic `1024x768` default mode.
- **Fix:** Added `VIRTIO_GPU_F_EDID` and a valid 128-byte VESA EDID 1.4 generator (`build_edid_128`) in `virtio/gpu.xo` advertising `display_width x display_height @ 60 Hz` as Detailed Timing Descriptor #1. Verified Windows 11 boots directly into exact 1:1 `1280x800`.

## 3. Pure-Xo NAT Dropped TCP Segments on Multi-Megabyte Downloads

- **Symptom:** Downloading `visor-agent.exe` (`3.3 MiB`) over `http://10.0.2.2:5501/` stalled mid-transfer.
- **Root Cause:** `HostNat.spawn_tcp` in `net/nat.xo` used non-blocking `rx_ch.try_send(f)` into a 512-slot channel (~750 KiB), silently dropping TCP segments on any download larger than 512 segments.
- **Fix:** Changed `spawn_tcp`'s background reader task to blocking `rx_ch.send(f)` for automatic end-to-end TCP backpressure, bounded `drain_rx_max(room)` by `virtio-net`'s `rx_pending_len()` in `vmm/machine.xo`, and drained `rx_chan` in `HostNat.close()`. Verified `3.3 MiB` `visor-agent.exe` downloads cleanly inside Windows 11 with zero stalls.

## 4. YouTube / Multi-Stream Web Latency in Pure-Xo NAT (`2026-12-13`)

- **Symptom:** YouTube videos in Edge sat on the initial `0:00` buffering spinner before starting playback.
- **Root Cause:**
  1. Incoming host packets sat in `nat_router.rx_chan` until the VMM main loop polled every `8 ms`, adding `8–16 ms` to every sequential DNS/TLS/HTTP/CDN round trip.
  2. `send_udp` called `udp.dial()` synchronously on the vCPU exit path (holding `bus_mu`) and used `try_send` for UDP/QUIC replies, DNS replies, and TCP `SYN-ACK`/`RST`, causing silent drops on HTTP/3 (QUIC UDP:443) bursts and multi-second QUIC/SYN retries.
  3. `spawn_tcp` read only `1460 B` per syscall, lacked RFC 7323 TCP Window Scaling in `SYN-ACK` (capping Windows at 64 KiB unscaled window), and `spawn_dns` had no DNS cache.
- **Fix:**
  - Spawned a dedicated event-driven VirtIO-NET RX delivery fiber (`vmm/machine.xo`) blocking on `HostNat.recv_rx_batch(256)` (`<0.1 ms` wakeup latency), backed by a `512`-descriptor VirtIO-NET queue (`virtio/net.xo`) and `2048`-slot `rx_chan`.
  - Negotiated RFC 7323 TCP Window Scale (`wscale = 7`, 8 MiB host window) in `SYN-ACK`, batched TCP reads at `32 KiB` with coalesced `PSH` only on the final segment, switched DNS/SYN-ACK/RST/UDP replies to reliable `rx_ch.send`, made UDP dialing asynchronous via per-flow `udp_tx_chans`, and added an in-memory DNS cache (`dns_cache`) in `net/nat.xo`.
  - **TCP flow control + Fast Retransmit + RTO:** Tracked each flow's `guest_ack`, RFC 7323 scaled `guest_win`, and per-flow `unacked` segment ring (capped at `256 KiB` in-flight). `HostNat.spawn_tcp` paces `conn.read()` strictly within `guest_win - unacked_bytes` (waking via per-flow `win_chans` on guest ACKs), retransmits immediately on 3 duplicate ACKs (Fast Retransmit), and runs a periodic ~250–300 ms RTO + Zero-Window Probe tick (`tick_rto()`). This prevents fast 100+ Mbps CDN streams (such as YouTube `googlevideo.com` chunks) from overflowing Windows' TCP receive window and stalling mid-playback.
  - Added `./bin/visor net-probe` (host-side 4 MiB loopback TCP streaming benchmark with real guest ACKs and window pacing, no VM boot required): measured `4,194,304 B` (`2,946` Ethernet+IPv4+TCP frames) in `3 ms` (~`1,333 MiB/s`).
