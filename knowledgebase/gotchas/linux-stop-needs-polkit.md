# `visor vm stop` cut the power of a Linux VM without polkit

**Status:** Observed 2026-12-28 (Fedora 45 without a desktop, v0.3.92 and older).

## Symptom

`visor vm stop` took 120 s and ended with "the guest did not power off". With a user logged in on a desktop the same command took 2 s.

## Cause

The guest agent runs `systemctl poweroff` as a normal user. systemd asks polkit whether that is allowed. Small server installations have no polkit, and then only root may: "Call to PowerOff failed: Access denied". Visor asked the agent again every 13.5 s and never tried anything else.

## Fix

If the guest is still on 6 s after its agent was asked, Visor presses the virtual power button. systemd-logind powers off on it without asking for a permission. Then both take turns until the grace is over. **Shut Down** in the window's menu does the same when it is chosen a second time.
