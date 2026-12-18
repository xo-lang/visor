# virtio-fs ignored chmod and could not create links

**Observed 2026-12-17.** Fixed by ADR 0020.

- Every file was reported as 0666 and every folder as 0777. `chmod` returned success but `SETATTR` only handled size, so `chmod +x script.sh && ./script.sh` failed with "permission denied" or "not found", and execute bits set on the host were not visible in the guest either.
- `ln -s` failed with "Function not implemented": `FUSE_SYMLINK` and `FUSE_READLINK` were not handled.
- `npm install` (`node_modules/.bin` links), `./configure` and `git clone` of a repository that contains links all depend on these.

**Fix:**

- Attributes carry the host's execute bits and `S_IFLNK`. `SETATTR` with a mode sets only the execute bits on the host. The guest thinks the file is 0666, so its `chmod +x` arrives as 0777; passing that through would make the host file world-writable.
- `FUSE_READLINK` and `FUSE_SYMLINK` are implemented on the confined backend.
