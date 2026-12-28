# Ended processes piled up in long-running sandboxes

**Status:** Observed 2026-12-28 (v0.3.85 to v0.3.92).

## Symptom

`ps` in a sandbox that had run jobs for 19 hours showed 164 processes in state `Z`, all with parent 1. Each one keeps a process id, and there are 32768.

## Cause

`visor-sandboxd` was process 1. When a command ends before its children, they become children of process 1, which has to wait for them. The daemon waits only for the commands it started, and Xo has no call that waits for any child.

## Fix

The start script stays process 1 and runs `visor-sandboxd` in its foreground: a shell that waits for a command collects every other child too (checked with bash, dash and busybox). Not in the background: a shell has background commands ignore SIGINT, every command in the sandbox would inherit that, and Ctrl-C would do nothing.

Process 1 cannot be killed from inside, the daemon now can (`kill -9 -1`). The script starts it again. Its `ready` event carries its process id, so the Mac sees that it is a new one and ends the commands of the old one with exit code 137.
