# Security Policy

## Scope

Visor is a user-space ARM64 virtual machine monitor (VMM) built on macOS `Hypervisor.framework`. Security-relevant areas include:

- **Guest-to-host isolation:** VirtIO device emulation (VirtIO-FS path confinement, VirtIO-BLK/SCSI/GPU/Net descriptor validation, xHCI TRB bounds checking), MMIO/VM-exit handlers, and direct kernel/snapshot parsers.
- **Host ↔ Guest integration:** Clipboard/OpenURL bridge (`10.0.2.2:5500`) and shared-folder HTTP/WebDAV bridge (`10.0.2.2:5501`), including URL scheme validation and path traversal prevention.
- **Control & UI IPC:** Loopback JSON control server (`--control-addr`) and `bin/visor-ui` shared-memory / pipe protocols.

## Reporting a Vulnerability

Please **do not** report security vulnerabilities through public GitHub issues.

Instead, report them privately via GitHub's **Security → Advisories → Report a vulnerability** workflow on `xo-lang/visor` (or by contacting the maintainer directly). Please include:

- A clear description of the issue and affected component/files.
- Steps to reproduce (minimal guest payload, CLI flags, or config).
- Impact assessment (e.g., host crash, out-of-bounds read/write, path traversal, privilege/sandbox escape).

We will acknowledge reports promptly and coordinate a fix before public disclosure.
