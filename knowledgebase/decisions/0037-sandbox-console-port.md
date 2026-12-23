# ADR 0037: Sandboxes Talk to the Mac over a virtio-console Port

- **Status:** Accepted (2026-12-23)
- **Changes:** ADR 0010 (its RPC channel; the `VSRPC` lines stay as they are)

## Context

`visor-sandboxd` sent command output over an emulated serial port (UART1, `/dev/ttyAMA1`). A guest writes that port one byte at a time and leaves the VM twice for each, so output came at about 75 KB/s: 20 MB took minutes.

## Decision

- A Linux sandbox gets the virtio-console device that desktop guests already have (ADR 0016), in the same PCI slot, with a port named `org.visor.sandbox.0`. The sandbox kernel has the driver built in, and the port needs no network, so `--net none` works as before.
- The boot script passes the port to `visor-sandboxd`, or `/dev/ttyAMA1` if the port does not appear within a second. A port can be open only once, so the daemon reads and writes through one handle.
- The Mac answers on the console port while the guest has it open, and on the serial port otherwise. A guest resumed from an older snapshot keeps using the serial port.
- Events carry up to 32 KiB of output instead of 4 KiB.

## Consequences

Measured on 2026-12-23 on an Apple Silicon Mac, `yes | head -c N` through `visor sandbox exec`:

| | Serial port (0.3.80) | Console port |
|---|---|---|
| Debian, 3 MB | 75 KB/s | 185 MB/s |
| Debian, 100 MB | not run | 363 MB/s |
| Alpine, 100 MB | not run | 250 MB/s |
| `exec -- true`, median of 40, three rounds, Debian and Alpine | 10.5 to 14.9 ms | 8.5 to 8.9 ms |
| Start | 0.39 to 0.48 s | 0.39 to 0.48 s |

- One line of events still serves all commands of a sandbox: a client that stops reading holds up the others once 256 of its events wait, as before.

## Alternatives

- vsock: the sandbox kernel has it only as a module, which its initramfs does not contain.
- A faster serial port: the guest's driver still writes single bytes.
- Shared guest memory with the serial port as a bell: more code on both sides for no gain over the existing device.
