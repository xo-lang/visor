# `visor sandbox exec ... | head` Did Not End, and Bytes on stderr Were Changed

**Observed 2026-12-24** (Visor v0.3.86 and older)

**Symptom:** `visor sandbox exec dev -- yes | head -n 1` printed its line and then hung. Separately, output on stderr that was not text came out with U+FFFD, also for a character that was split between two reads.

**Cause:** Xo programs do not end on SIGPIPE; `Stdio.write` returns an error, and the client ignored it. `Stdio.eprint` takes only text.

**Fix:** the client ends with exit code 141 when its reader is gone, and with a message and exit code 1 when the output cannot be written for another reason. stderr goes through `hv.write_stderr`, which takes bytes.
