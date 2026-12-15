# VirtIO-VSOCK Peer Credit Flow Control (`buf_alloc` / `fwd_cnt`)

**Observed 2026-12-15 (`v0.3.61` → next)**

## Symptom
Dragging any file larger than ~190 KiB (e.g. a macOS PNG screenshot) from macOS onto the Fedora 45 Linux guest desktop created a `0 B` `<filename>.visor-part` file on `~/Desktop` and stalled permanently (also wedging the guest agent's length-prefixed JSON `FrameStream`).

## Root Cause
1. `virtio/vsock.xo` (`VirtioVsock.process_tx` / `flush_rx`) did not parse the guest's `buf_alloc` (header offset `36`) or `fwd_cnt` (header offset `40`) fields and blasted every host→guest `VSOCK_OP_RW` packet straight into the RX virtqueue without checking peer receive credit.
2. `guest/proto/proto.xo` used `FILE_CHUNK_BYTES = 262144` (~350 KiB base64 JSON frame), and `vmm/machine.xo` drained up to 16 frames at once into `st.vsock.enqueue_rx`.
3. Linux `vmw_vsock_virtio_transport_common` gives each `AF_VSOCK` stream socket a default 256 KiB `buf_alloc` and **silently drops** `VSOCK_OP_RW` packets whose `rx_bytes + len > buf_alloc` in `virtio_transport_recv_enqueue()`. `FileBegin` (~100 B) succeeded and created the `0 B` `.visor-part` file, then the first `FileChunk` (~350 KiB) overflowed `buf_alloc`, dropping its tail bytes + `FileEnd` and leaving `visor-agent-linux`'s `FrameStream` waiting forever.

## Fix
1. **`virtio/vsock.xo`**: Implemented OASIS VirtIO 1.2 Section 5.10.6.3 peer credit flow control per connection (`conn_peer_buf_alloc`, `conn_peer_fwd_cnt`, `conn_host_tx_cnt`, `conn_credit_req_sent`) with overflow-safe `u32` wrapping arithmetic. `flush_rx()` pauses `VSOCK_OP_RW` packets when `pkt.payload.len() > peer_free_space`, emits `VSOCK_OP_CREDIT_REQUEST` to prompt `VSOCK_OP_CREDIT_UPDATE`, lets non-RW control packets bypass stalled data connections (preventing head-of-line blocking), and resumes immediately inside `process_tx()` when the guest updates `fwd_cnt`.
2. **`vmm/machine.xo`**: Backpressured `agent_ch.vsock_tx_ch` draining against `st.vsock.rx_pending_count() < 32` and added periodic credit-stall nudges (`reset_credit_req_flags()` every ~60 ms while `rx_pending > 0`) so even sub-threshold guest reads always make forward progress.
3. **`guest/proto/proto.xo`**: Reduced `FILE_CHUNK_BYTES` from `262144` to `65536` (~87 KiB base64 JSON frame) for smooth progress HUD updates and low interleaved latency (100% wire-compatible with existing guest agents).
4. **`virtio/virtio_test.xo`**: Added `virtio-vsock enforces peer buf_alloc/fwd_cnt credit and avoids control HOL blocking`.
