# A guest's numbers could end the VM or fill the host's memory

**Observed 2026-12-23** (unit tests against v0.3.78)

**Symptom:** a guest kernel that sends a malformed device request ended its VM process with `fault: integer overflow`, for example a disk sector or a free-page address near 2^64. A few descriptors of 4 GiB each had the host copy all of it, the balloon device remembered any page number it was told, and a chain that goes in circles ran as a request.

**Cause:** arithmetic in Xo faults on overflow and a fault ends the process, so every sum or product with a value from the guest is a way to end the VM. Each device also had its own loop over descriptors, with its own limits.

**Fix:** `virtio/pci.xo` has the one place that walks chains:

- `VirtQueue.read_chain` returns nothing for a chain longer than its queue.
- `read_chain_bytes` refuses more than a device's limit before it copies anything.
- `guest_addr` cuts addresses (descriptors, queues, GPU backing) to 2^62, where nothing is mapped and adding a length cannot overflow.
- `pop_avail` ignores a ring index that claims more chains than the queue holds.

Devices check sectors, block ranges, offsets and sizes before they multiply. `virtio/hostile_test.xo` plays such a guest.

**When you write device code:** compare before you compute (`n > size - off`, not `off + n > size`), and never size a buffer or a loop by a guest's number without a limit.

**Found on the way:** the virtio-blk config said 128 segments per request on a queue of 128, but a request needs two entries more. It says 126 now. It has had no effect so far, because `VIRTIO_BLK_F_SEG_MAX` is not offered: Linux then uses one segment per request (`/sys/block/vda/queue/max_segments` is 1). A SCSI read that failed or was off the medium reported success without data.
