# `visor sandbox exec` dropped its input

**Observed 2026-12-24** (Visor v0.3.84 and older)

**Symptom:** `echo hello | visor sandbox exec dev -- cat` printed nothing, with exit code 0. A 50 MB file piped to `sha256sum` gave the checksum of an empty file. With `--tty`, input that arrived while the terminal was still starting was lost: `echo exit | visor sandbox exec dev --tty -- sh` waited forever.

**Cause:** the command line never read its standard input without `--tty`, and sent an empty input. With `--tty`, `visor-sandboxd` ignored frames for a terminal session that it had not registered yet.

**Fix:** input is streamed to the command (ADR 0040), and frames for a starting terminal session are kept in order until it is ready.

**Found on the way:** `File.read_line` on a handle from `open_rw` makes one system call per byte (Xo 0.66.1, `file_read_line` in `std/native/llrt/fsops.xo`), because such a handle has no read buffer. In `visor-sandboxd` that limited input to 2.3 MB/s, with one guest CPU busy. It reads 64 KiB at a time now and cuts the lines itself (`LineBuf` in `guest/sandboxproto/proto.xo`).
