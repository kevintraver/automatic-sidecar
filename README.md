# automatic-sidecar

Start [Sidecar](https://support.apple.com/en-us/102597) automatically when you plug your iPad into your Mac over USB, and stop it cleanly when you unplug.

macOS has no setting or Shortcuts action for this. `auto-sidecar` is a tiny background agent that listens for an iPad on USB and asks macOS to start or stop Sidecar.

## Requirements

- A Mac and iPad that support Sidecar, signed in to the same Apple Account
- Xcode Command Line Tools (`xcode-select --install`) to compile

Developed on macOS 27.2. The wake recovery tests use traces from macOS 27.3.

## Install

```sh
git clone https://github.com/kevintraver/automatic-sidecar.git
cd automatic-sidecar
./install.sh
```

This compiles `auto-sidecar` to `~/.local/bin/auto-sidecar` and installs a LaunchAgent (`com.kevintraver.auto-sidecar`) that runs it at login. Plug in your iPad and it becomes a display as soon as it's reachable over the cable, usually within about 6 seconds. Unplug it and, about 3.5 seconds later, Sidecar ends and the iPad goes to sleep. If the iPad is plugged in when you log in, including after a restart, Sidecar starts then.

To remove it:

```sh
./uninstall.sh
```

## Usage

The LaunchAgent runs `auto-sidecar watch`. You can also run it by hand:

```sh
auto-sidecar list          # list Sidecar-capable devices
auto-sidecar connect       # start Sidecar once and exit
auto-sidecar disconnect    # stop Sidecar once and exit
auto-sidecar watch         # watch the USB-C ports (what the LaunchAgent runs)
```

If you have more than one iPad, set `AUTO_SIDECAR_DEVICE` to the device name shown by `list`. For the LaunchAgent, add it under `EnvironmentVariables` in `~/Library/LaunchAgents/com.kevintraver.auto-sidecar.plist`, then run `./install.sh` to reload the agent. Reinstalling preserves that preference.

On unplug, the agent disconnects only the iPad it was managing. The manual `disconnect` command ends all Sidecar sessions and exits with status 1 if any disconnect fails. It exits with status 0 when nothing is connected.

Logs go to `~/Library/Logs/auto-sidecar.log`.

## How it works

The agent reacts to cable changes, Sidecar notifications, display power and screen unlock. It uses no timers, polling or historical log queries. macOS controls how quickly the iPad becomes reachable and how long its own connection attempts take.

### Detecting the cable

The Mac's USB-C port controller reads the identity of whatever is plugged in, over USB Power Delivery. Each port is an `IOAccessoryManager` service in IOKit, and an attached iPad shows up as `SOPMfgString = "iPad"` with `ConnectionActive = Yes`. The port can retain an old device name, so the agent also checks for USB2 or USB3 in `TransportsActive`. The agent registers for each port's general-interest notifications, which the kernel sends whenever the port's properties change, so it hears about a plug-in or unplug the moment it happens.

This is more reliable than watching the USB device list (the approach apps like [Stecker](https://apps.apple.com/us/app/stecker/id6447288587) use to run Shortcuts on device attach):

- `ConnectionActive` changes exactly once per plug-in and once per unplug. The iPad's USB device appears, disappears, and reappears while it enumerates.
- After a restart, macOS doesn't list an iPad that stayed plugged in as a USB device until it's replugged, but the port still reports it. So an iPad that's plugged in when the agent starts is handled like any other plug-in.

### Starting Sidecar

It calls the private `SidecarCore.framework`, the API behind Control Center's Screen Mirroring menu:

- `SidecarDisplayManager.sharedManager.devices` lists available iPads
- `connectToDevice:completion:` starts Sidecar
- `disconnectFromDevice:completion:` stops it

Sidecar can only run over the cable once `rapportd` has found the iPad on the cable's network link, a few seconds after plug-in. A connect sent earlier silently goes over wireless and takes several seconds longer. When a single iPad is visible and no name is configured, the agent can connect as soon as `rapportd` logs `Bonjour device changed ... DirectLink`.

That log message doesn't tell the agent which iPad is plugged in. When several iPads are visible or a name is configured, the agent waits for the USB flag (bit `0x1000000`) on the specific device. SidecarCore delivers `SidecarDevicesChangedNotification` and `SidecarDisplayManagerConnectedDevicesChangedNotification` after invalidating its cached lists. The agent reads those lists again on each relevant change.

A failed plug-in attempt needs a fresh readiness event to try again. For example, the USB flag might arrive during an early DirectLink attempt, or the cable link might drop and come back. Repeated reports of the same state do nothing. The agent makes at most three attempts per plug-in and starts no new connection while the display sleeps or the screen is locked.

### Resuming after a lock or display sleep

macOS owns the pause and resume. During a rapid wake it can start a new session before the old one finishes closing. On December 14, the new session reported “Connected” and then closed with Sidecar error `-101` before video started. SidecarCore's list notifications don't report the reason.

The agent keeps a filtered `log stream` open for `SidecarDisplayAgent` while managing a session. It matches the wake to the iPad's IDS label and the new session's UUID. An older session ending cannot trigger recovery. Successful video, a manual connect or disconnect, another active session, sleep or a cable change cancels recovery.

After an explicit error alert or reconnect failure **and** the matching session ending, the agent makes one recovery request as soon as the Mac is awake and unlocked, no session is active, and the same iPad is reachable over USB. It never substitutes a different iPad. The manual `disconnect` command also cancels pending requests when the session list is already empty. The first macOS error alert may still appear. See [the investigation notes](IMPOSSIBLE.md) for the evidence and hardware verification limits.

### Unplugging cleanly

The agent remembers the iPad's identifier and checks it again just before disconnecting. If you switch to another iPad while the agent waits for wireless, the new session stays open. If you plug the cable back in after a disconnect request has gone out, the agent waits for the result and checks whether it needs to reconnect.

A disconnect sent over the dead USB link never reaches the iPad and can leave it on “Connection lost”. Sidecar normally reconnects over AWDL, Apple's direct wireless link. The agent looks for the managed iPad's wireless connection and a successful `AVCVideoStream-didStart` before sending the disconnect. A configured display alone can precede the first frame. If the watcher restarts while a session is already wireless, it can read the transport from `configForDevice:`.

When the display sleeps, the session is paused and can be closed immediately on unplug. If the cable comes out just before sleep, Sidecar's own pause event lets the agent finish disconnecting even when macOS skips the workspace sleep notification. The agent also closes a session that starts to resume over a missing cable or reports a terminal reconnect failure. A paused session can skip the usual Screen Mirroring status update, so the agent invalidates the cached connection generation after a successful disconnect.

None of this is documented by Apple. Other tools that use the same API: [Ocasio-J/SidecarLauncher](https://github.com/Ocasio-J/SidecarLauncher) and [sezaakgun/SidecarLauncher](https://github.com/sezaakgun/SidecarLauncher).

## Caveats

`SidecarCore`, the USB status bit and the event formats are private to Apple. A macOS update can change them. If the session stream exits unexpectedly, the agent discards the partial wake and restarts the stream once. If it exits again, the native transport can still identify a wireless link on unplug, but it cannot confirm the first video frame. Missing failure evidence leaves wake recovery off. If the handoff events stop arriving, the agent has no timed disconnect fallback. You can still run `auto-sidecar disconnect` manually.

## Tests

Run `./tests/run.sh` on macOS. The suite replays the failed wake and healthy direct and wireless wakes with simulated devices. It varies the order of the failure, session end, native list updates and USB availability. It also checks user cancellation, cable races, stream loss, CLI exit codes and device selection. The installer test uses a temporary home directory and a stand-in for `launchctl`. These tests leave the running agent and display sessions untouched.

## License

[MIT](LICENSE)
