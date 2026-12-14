# automatic-sidecar

Start [Sidecar](https://support.apple.com/en-us/102597) automatically when you plug your iPad into your Mac over USB, and stop it cleanly when you unplug.

macOS has no setting or Shortcuts action for this. `auto-sidecar` is a tiny background agent that listens for an iPad on USB and asks macOS to start or stop Sidecar.

## Requirements

- A Mac and iPad that support Sidecar, signed in to the same Apple Account
- Xcode Command Line Tools (`xcode-select --install`) to compile

Tested on macOS 27.2.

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

The agent listens for macOS events. It schedules short checks after a failed connection, a display wake, or an unplug. It doesn't poll in the background.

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

That log message doesn't tell the agent which iPad is plugged in. When several iPads are visible or a name is configured, the agent waits for the USB flag on the specific device. SidecarRelay publishes this flag (bit `0x1000000`) and announces changes on the Darwin notification `user.uid.<uid>.com.apple.sidecar-relay.device-generation`. This can take a few extra seconds.

If the iPad doesn't answer (for example, while it's still waking up), the connect times out after 10 seconds with an alert on the Mac. The agent tries again on the next change to the iPad's status, or 5 seconds later if none comes first, up to 3 attempts per plug-in. Replugging gives the iPad three fresh attempts, even if an earlier request is still finishing.

### Resuming after a lock or display sleep

macOS normally resumes Sidecar itself. The agent checks for a session 3 seconds after the display wakes and again at 12 seconds to catch a slow timeout. If no session is active, it checks a short window of the Mac's Sidecar log for a failed wake attempt on the iPad it was managing. Sidecar can report "Connected" just before failing, so the agent treats video starting as evidence of a successful resume. A manual disconnect alone never triggers a retry.

After a confirmed failure the agent retries once, only if the same iPad is still plugged in and reachable over USB. If the USB link needs time to return, the agent listens for up to 30 seconds. Another session, a cable change, or a new sleep cancels the pending retry. The original macOS error alert may still appear.

### Unplugging cleanly

The agent remembers the iPad's identifier and checks it again just before disconnecting. If you switch to another iPad while the agent waits for wireless, the new session stays open. If you plug the cable back in after a disconnect request has gone out, the agent waits for the result and checks whether it needs to reconnect.

Disconnecting right after the cable is pulled leaves the iPad stuck on a "Connection lost" screen, and the next connect fails with an "Unable to Connect" alert on the Mac. The system logs (`log show --predicate 'process == "SidecarRelay" OR process == "SidecarDisplayAgent"'`) show why:

1. The Sidecar session runs over the USB cable's direct network link (`link type Direct`), not regular Wi-Fi (the session is flagged `NoiWiFi`).
2. A disconnect sent after the unplug goes out on that dead link and fails (`EADDRNOTAVAIL`), so the iPad never hears it.
3. A few seconds after the unplug, Sidecar's video stream times out (`RTCP Timeout`), and Sidecar reconnects on its own over AWDL, Apple's direct Wi-Fi link between devices.

So on unplug, the agent watches the log until the session is back up over wireless, and only then disconnects. The disconnect goes out over AWDL, the iPad receives it, and it ends the session and goes to sleep. Being back up means `SidecarDisplayAgent` has logged `=== Sidecar Connected ... [AWDL] ===` and then `AVCVideoStream-didStart`, once video is flowing to the iPad again. A disconnect sent between those two lines still leaves "Connection lost" on screen for a few seconds. This typically happens about 3.5 seconds after the unplug.

If the iPad is gone entirely (for example, unplugged while the Mac was asleep), Sidecar's reconnect fails and it logs `Reconnect Failed`; the agent disconnects right away. If none of these messages shows up within 10 seconds of the unplug (for example, if Apple rewords them), it disconnects anyway.

While the Mac's display is asleep, Sidecar pauses the session. When the display wakes, it logs `=== Display Wake: Reconnecting ===` and tries to resume over the cable; if the cable is gone, it gives up 10 seconds later with an error alert on the Mac. A paused session has no video on the iPad to leave on "Connection lost", so if the display is asleep at unplug (checked with `CGDisplayIsAsleep`), or Sidecar starts resuming after one, the agent disconnects right away. Disconnecting a session that isn't running skips Sidecar's cleanup. Part of that cleanup is changing the state of the Darwin notification `user.uid.<uid>.com.apple.sidecar-display-agent.connection-generation`, and Control Center only rereads which iPads are connected when that state changes. Without it, the Screen Mirroring icon stays lit. So after every unplug the agent changes that state itself, by flipping its top bit, which Sidecar never sets.

None of this is documented by Apple. Other tools that use the same API: [Ocasio-J/SidecarLauncher](https://github.com/Ocasio-J/SidecarLauncher) and [sezaakgun/SidecarLauncher](https://github.com/sezaakgun/SidecarLauncher).

## Caveats

`SidecarCore` is a private framework. A future macOS update could rename or change it and break this tool. Several signals are undocumented log messages (`rapportd`'s `DirectLink` discovery, and `SidecarDisplayAgent`'s connect, video-start and reconnect-failure lines) and a status bit, any of which Apple could change. If the plug-in signals change, Sidecar still starts once its own status catches up. If the unplug messages change, the agent falls back to disconnecting 10 seconds after the unplug. If Sidecar takes longer than that to move to wireless, the iPad may be left on "Connection lost" until it gives up on its own.

## Tests

Run `./tests/run.sh` on macOS. The tests simulate Sidecar devices, display sleep and wake, cable changes and log messages. The installer test uses a temporary home directory and a stand-in for `launchctl`, so your running agent and display sessions stay untouched.

## License

[MIT](LICENSE)
