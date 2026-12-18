# A bundle's folder name and its VM name can differ

**Observed 2026-12-17**

Cloning in Finder (or `cp -c -R "Windows 11 ARM64.visorvm" "Windows 11 Copy.visorvm"` plus renaming in the UI) leaves `Windows 11 Copy.visorvm` holding `"name": "Windows 11 - 3D"`. `visor vm list` shows the VM name, but `visor run "Windows 11 - 3D"` used to look only for a folder with that name and failed with "VM bundle not found".

- `load_vm_bundle` now falls back to `find_bundle_by_vm_name` (case-insensitive, an error when two bundles share the name), so either name works.
- `visor vm list` prints a note under a bundle whose folder name differs.
- A copied `vm.lock` file is harmless: the lock is an `flock` on the open file, not the file's existence.
