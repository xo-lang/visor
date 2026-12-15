# VirtIO-VSOCK Peer Credit Flow Control (`buf_alloc` / `fwd_cnt`)

**Observed 2026-12-15 (`v0.3.61` → next)**

## Symptom
Dragging any file larger than ~190 KiB (e.g. a macOS PNG screenshot) from macOS onto the Fedora 45 Linux guest desktop created a `0 B` `<filename>.visor-part` file on `~/Desktop` and stalled permanently (also wedging the guest agent's length-prefixed JSON `FrameStream`).

## Root Cause
1. `virtio/vsock.xo` (`VirtioVsock.process_tx` / `flush_rx`) did not parse the guest's `buf_alloc` (header offset `36`) or `fwd_cnt` (header offset `40`) fields and blasted every host→guest `VSOCK_OP_RW` packet straight into the RX virtqueue without checking peer receive credit.
2. `VSOCK_MAX_RX_PAYLOAD` was `4000` bytes, but modern Linux kernels (6.1+, including Fedora 45 Linux 7.2) allocate 4 KiB `sk_buff` RX page fragments minus `sizeof(struct skb_shared_info)` (~320 B on ARM64), leaving only ~3,776 B total (~3,732 B payload) per RX descriptor. `write_rx_pkt()` wrote `hdr->len = 4000` into a ~3,776 B descriptor, truncating every full chunk and causing Linux `virtio_vsock` to drop every 4,000-byte packet as malformed while only delivering small frames (`FileBegin` and tail chunks `< 3,732` B).
3. `guest/proto/proto.xo` used `FILE_CHUNK_BYTES = 262144` (~350 KiB base64 JSON frame), and `vmm/machine.xo` drained up to 16 frames at once into `st.vsock.enqueue_rx`.

## Fix
1. **`virtio/vsock.xo`**:
   - Lowered `VSOCK_MAX_RX_PAYLOAD` to `2048` and added dynamic descriptor-capacity splitting inside `write_rx_pkt()` / `flush_rx()` so no `VSOCK_OP_RW` packet can ever exceed the guest's actual RX descriptor chain capacity.
   - Implemented OASIS VirtIO 1.2 Section 5.10.6.3 peer credit flow control per connection (`conn_peer_buf_alloc`, `conn_peer_fwd_cnt`, `conn_host_tx_cnt`, `conn_credit_req_sent`) with overflow-safe `u32` wrapping arithmetic. `flush_rx()` pauses `VSOCK_OP_RW` packets when `pkt.payload.len() > peer_free_space`, emits `VSOCK_OP_CREDIT_REQUEST` to prompt `VSOCK_OP_CREDIT_UPDATE`, lets non-RW control packets bypass stalled data connections (preventing head-of-line blocking), and resumes immediately inside `process_tx()` when the guest updates `fwd_cnt`.
2. **`vmm/machine.xo` & `vmm/control.xo`**: Backpressured `agent_ch.vsock_tx_ch` draining against `st.vsock.rx_pending_count() < 32`, added periodic credit-stall nudges (`reset_credit_req_flags()` every ~60 ms while `rx_pending > 0`), and added `ControlCmd.DropFile` + `vsock_diag` telemetry for automated drag-and-drop verification (verified 512 KiB `Screenshot...png` with `U+202F` byte-for-byte SHA-256 match on Fedora 45 Desktop).
3. **`guest/proto/proto.xo`**: Reduced `FILE_CHUNK_BYTES` from `262144` to `65536` (~87 KiB base64 JSON frame) for smooth progress HUD updates and low interleaved latency (100% wire-compatible with existing guest agents).
4. **`virtio/virtio_test.xo`**: Added `virtio-vsock enforces peer buf_alloc/fwd_cnt credit and avoids control HOL blocking`.
