# IMPOSSIBLE.md

Empirical log of ambitious tasks the agent tried and failed to pass under real
verification. Re-run entries as checks, prompts, and models improve.

---

## [2026-12-14] Prevent the first Sidecar failure on rapid display wake

- **Status:** `OPEN`
- **Diagnosis:** `missing-check`
- **Model / Harness:** GPT-6.3 Astra in Codex, local macOS event replay and read-only framework inspection
- **Goal:** Avoid the first failed resume and verify recovery on a real Mac and iPad without delaying sleep or wake.
- **Prompt used:**
  > Fix the lock/unlock reconnect failure using native events, without timers or polling. Keep intentional disconnects and normal sleep intact.
- **Context:** Base `221dd0b`, `auto-sidecar.m`, macOS 27.3 build 26C5056a, wired iPad.
- **Failing check:** No verified way to intercept Apple's first resume. On December 14 at 14:42:13.901 Pacific, SidecarDisplayAgent began reconnecting before the old session ended at 14:42:14.014. At 14:42:14.341 SidecarRelay reported a read EOF. At .346 the agent logged error `-101` and a Direct connection. At .354 it recorded a session duration of 0.008 seconds and chose to close. At .355 it requested idle exit, logged the error alert and ended the new session. Video never started. The trace does not establish why the peer closed the link.
- **Next time, try:** Capture a rapid lock/unlock failure with this watcher installed. Check that the original session ends, exactly one recovery request follows, and video resumes on the same iPad. A normal wired unlock has passed. An intentional disconnect is covered in simulation.

### Evidence on this build

The arm64e disassembly of `/usr/libexec/SidecarDisplayAgent` shows Apple's wake handler calling its own reconnect routine at `0x10001EE40`. At `0x10001AF28`–`0x10001AF30` the configured-session path compares the duration with two seconds and branches to the closing path for a short session. These addresses are specific to this build. The watcher does not reproduce that threshold.

The SidecarCore display manager exposes device lists, configuration and completions for requests made by the caller. Its change notifications carry no session error. The session delegate belongs to the session owner. No pre-resume hook for a separate watcher was found. A display configuration can complete on both a healthy wake and the failed wake.

The recorded failure produced one recovery request in replay. Six recorded healthy wakes produced none. This verifies the decision to recover. A new failure on physical hardware and the cause of the original EOF remain unverified.

The physical unplug control passed on the Mac. The installed watcher observed the cable removal at 16:04:42.047 Pacific. SidecarDisplayAgent reported AWDL at 16:04:45.631937, successful video at 16:04:45.661363, the disconnect request at 16:04:45.662235 and the end of the session at 16:04:45.667978. The connected list was empty and the watcher released its stream. The iPad screen was not observed.

### Live lock and wake checks on December 14

- At 17:29 the screen locked and unlocked without display sleep. The wired session stayed active.
- At 17:31:12.223 the cable came out while Sidecar was paused. The watcher completed the disconnect at 17:31:12.230. No resume occurred on wake. Replugging established a new wired session on the same iPad.
- At 17:32:31.116 Sidecar paused with the cable still attached. The display woke at 17:32:40.192 and video started on the direct link at 17:32:40.561. The watcher recognized the resume and made no connection request. This wake followed a longer pause than the original failure.

The command-line observer received the lock and unlock notifications but neither workspace screen notification. Sidecar's own pause event was present. A regression test also covers a cable pull just before that event, which was not exercised on hardware.
