# A guest could make the 3D renderer keep a pointer into unmapped host memory

**Observed 2026-12-21** (code review; the resolver behaviour was reproduced in a test, the crash was not)

**Symptom:** none in normal use. A guest that names an address in the GPU's shared-memory window as the backing of another resource, then unmaps the first one, leaves virglrenderer with a pointer to host memory that may hold something else by then.

**Cause:** `resolve_gpa` looked in guest RAM and then in the mapped GPU blobs. Its callers for `ATTACH_BACKING` and `CREATE_BLOB` keep the pointer, and blob memory goes away with the blob. Creating a resource with an id in use also unmapped and freed the new resource instead of the old one.

**Fix:** `resolve_gpa` answers for guest RAM only, which stays mapped as long as the VM. Code that copies at once uses `gpa_copy_out`, which holds the blob table locked during the copy. An id used again frees its old resource first (`virtio/gpu.xo`).
