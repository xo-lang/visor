# After a restore, programs in the guest read a time 734 s ahead

**Observed 2026-12-23** (Visor v0.3.80, Debian sandbox with 4 CPUs)

**Symptom:** after `RestoreSnapshot`, `date` in the guest changed between the right time and 734 seconds later from one call to the next, while `/proc/uptime` was right. Programs that wait for a short time could hang: commands given 100 KB or more of input did not finish.

**Cause:** a snapshot reads the counter of each CPU one after the other, and the restore set each CPU's offset from its own reading at its own moment. The CPUs then differed by a little. Linux keeps the last count it saw on any CPU. The kernel ignores a count that is slightly older, but the code that programs use to read the time (the arm64 vDSO) does not: the small negative step wraps around to about 734 seconds.

**Fix:** `restore_vm_snapshot` in `storage/snapshot.xo` uses the latest saved count and one offset for all CPUs. This also repairs snapshots that exist already.

**Found on the way:** the offset was computed with a subtraction that faults when the Mac's counter is behind the guest's, as after a restart of the Mac. It wraps now.

**How to check:** `for c in 0 1 2 3; do taskset -c $c date +%s; done` in the guest after a restore prints the same time.
