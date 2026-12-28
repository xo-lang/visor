# `visor vm update-agent` Reported "guest agent disconnected" on Fedora

**Observed 2026-12-28** (Visor v0.3.91 and older, Fedora 45)

**Symptom:** `visor vm update-agent` ended after a second with "guest agent disconnected", although the new agent was installed and running. Debian was fine.

**Cause:** the Mac starts the update script in the background and waits for the word `started`. The agent reports a command as finished when its output is closed. The launcher was `printf ... && (setsid sh script) >/dev/null 2>&1 & echo started`: there the redirection belongs to the parentheses only. bash, which is `/bin/sh` on Fedora, RHEL, Arch and openSUSE, keeps one more shell for the `&&` list, and that shell holds the output open until the script ends. The script stops the agent first, so the answer never came. dash (Debian, Ubuntu) uses no extra shell.

**Fix:** the launcher writes the script in the foreground, and puts only the redirected parentheses in the background.

**Rule:** a command that leaves something running in the guest must redirect the whole background job, not a part of a list.
