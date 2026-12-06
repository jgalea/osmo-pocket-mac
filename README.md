<div align="center">

# osmo-pocket-mac

[![License](https://img.shields.io/badge/LICENSE-Apache--2.0-5C9E31?style=for-the-badge)](LICENSE)
[![Built by](https://img.shields.io/badge/BUILT%20BY-JEAN%20GALEA-8A2BE2?style=for-the-badge)](https://github.com/jgalea)

**Control a DJI Osmo Pocket from your Mac: status, recording, photos, modes, gimbal and clips, from Swift or the command line.**

</div>

`pocket` is an unofficial tool, not affiliated with or endorsed by DJI. Osmo and Osmo Pocket are trademarks of DJI. It pairs with the camera over Bluetooth, puts it on your home Wi-Fi, and talks to it over the network from then on. It has been tested on the Osmo Pocket 4. The protocol comes from [OpenCine](https://github.com/erik-sutton95/OpenCine).

## Install

Requires macOS 13+ and Swift 6.

```
swift build -c release
cp .build/release/pocket /usr/local/bin/
```

Store your Wi-Fi details once. The password prompt keeps it out of shell history:

```
security add-generic-password -s pocket-home-wifi -a '<your Wi-Fi name>' -w
```

Close DJI Mimo on any phone connected to the camera, switch the camera on, and run `pocket status`. The first run pairs over Bluetooth (when the camera shows a pairing prompt, tap accept straight away: an unanswered prompt closes on its own and the camera asks again next run), joins the camera to your network and caches its address. Only cameras advertising DJI's Bluetooth company ID are used. The first pairing asks you to confirm the camera's name and model (pass `--yes` when there's no terminal) and pins it; your Wi-Fi details are only ever sent to the pinned camera, and if several cameras are in range, `--name` picks one. Later runs skip Bluetooth and finish in under a second when the camera is idle.

## Commands

```
pocket status [--json]
pocket record [--seconds N] [--force]
pocket start [--force]
pocket stop
pocket clips [--json]
pocket photo [--keep-mode] [--json]
pocket mode [video|photo|slowmo|timelapse|hyperlapse|supernight] [--json]
pocket toggle [--json]
pocket recenter
pocket gimbal [follow|tilt-locked|fpv|direction-lock] [--json]
pocket download <clip name>... | --today | --all [--to DIR] [--json]
pocket import [--volume PATH] [--dest DIR] [--all] [--clear] [--eject] [--yes] [--json]
pocket delete <clip name>... [--yes] [--json]
pocket scan [--seconds N] [--json]
pocket wifi-restore
pocket forget
pocket wifi-forget
```

`--name TEXT` picks a camera by Bluetooth name, `--no-cache` forces a fresh lookup, `--yes` confirms pinning a camera, `forget` (or `wifi-forget`) clears the cached address and the pinned camera, `--verbose` prints progress to stderr.

```
$ pocket status --json
{
  "batteryPercent" : 79,
  "charging" : false,
  "host" : "camera.example",
  "isPhotoMode" : false,
  "isRecording" : false,
  "mode" : "Video",
  "model" : "Osmo Pocket 4",
  "recordElapsedSeconds" : 0,
  "storageFreeMB" : 109911,
  "storageTotalMB" : 109917
}
```

`status` shows the battery level and whether the camera is charging.

`photo` takes a still. From a video mode it switches to Photo, shoots, prints the new file and switches back; `--keep-mode` leaves the camera in Photo.

`mode` prints the capture mode and the modes you can switch to, and `mode NAME` switches and waits for the camera to confirm.

`toggle` starts recording on an idle camera and stops a recording one, which makes it a good fit for a single Stream Deck button. In Photo it takes a still.

`recenter` points the gimbal straight ahead, as the recenter button in DJI Mimo does. `gimbal` prints the gimbal mode, and `gimbal NAME` switches to Follow, Tilt Locked, FPV or Direction Lock.

`record` and `start` refuse a camera that is already recording or in a photo mode unless you pass `--force`. `wifi-restore` returns the camera to its own access point.

`download` copies clips into `--to DIR` (the current directory by default). The camera only serves files on its own Wi-Fi, so your Mac leaves the home network for the length of the transfer and is offline until it ends: `pocket` reads the camera's Wi-Fi name and password over Bluetooth, joins it, downloads, then rejoins the network named in `pocket-home-wifi`, also when a step fails or you press Ctrl-C. Run it from the home network. `--today` takes the files whose names carry today's date, `--all` everything in the camera's newest listing. Progress goes to stderr. Each file is written under a temporary name and moved into place once its size matches the camera's listing; a file already in `DIR` at that size is skipped, so a rerun picks up where the last one stopped. The camera stays on its own access point afterwards and the next command puts it back on your network.

`import` works over USB-C instead of Wi-Fi. Plugged in, the camera mounts as a drive; `pocket import` finds it under `/Volumes` by its contents (a `DCIM` folder holding `DJI_*` files), or takes `--volume PATH`, and zero or several matches stop with an error. Each clip not already on the Mac is copied to `~/Movies/Osmo/YYYY-MM-DD/` (the date in the file name, else the file's creation date; `--dest DIR` changes the root). MP4, JPG and DNG are copied; `--all` adds the `.LRF` and `.THM` sidecars. A copy counts only after its size and SHA-256 match the source. A file already there with the same size and SHA-256 is skipped, and a different file with the same name is left alone and reported as failed. `--clear` then deletes the verified sources from the camera after a y/N confirmation (`--yes` without a terminal), and never anything that failed to verify. `--eject` runs `diskutil eject` at the end. The exit code is 1 if any file failed.

`delete` takes exact clip names as `pocket clips` prints them, checks each against a fresh listing, asks for a y/N confirmation (or `--yes`), then lists the camera again and reports each clip as gone.

## Menu bar app

`Pocket Bar` puts the camera in your menu bar: a slashed camera icon when it can't be reached, a camera with the battery level when it's idle, and a red record dot with a running timer while it records. The menu has the camera's name, mode and battery, Start/Stop Recording, Take Photo, Recenter Gimbal, Video Mode, Photo Mode and Refresh. Errors show as plain lines in the menu.

```
Support/build-app.sh
open ".build/Pocket Bar.app"
```

The script builds a release binary, wraps it in `.build/Pocket Bar.app` with the Bluetooth and local-network usage descriptions macOS requires, and signs it ad hoc. The app has no Dock icon and never takes focus. It polls every few seconds while the camera answers and retries with a growing delay (up to two minutes) while it doesn't. Pair the camera once with `pocket status` first; Pocket Bar uses the same cached address and pinned camera.

## Library

```swift
import PocketKit

let camera = try await Pocket.connect()
let status = await camera.status()
try await camera.startRecording()
try await camera.stopRecording()
let clips = try await camera.clips()
let photo = try await camera.takePhoto()
try await camera.setMode(.video)
let state = try await camera.toggle()
try await camera.recenter()
try await camera.setGimbalMode(.follow)
let removed = try await camera.delete(["DJI_0001.MP4"])
camera.close()

let report = try await Pocket.download(.today, to: URL(fileURLWithPath: "clips"))
```

`Pocket.discover()` scans over Bluetooth, `Pocket.restoreWiFi()` and `Pocket.forgetWiFi()` undo the station setup. `Pocket.ConnectOptions` carries the name filter, cache location and a progress callback. Everything the library returns from the camera is reduced to printable ASCII.

## Notes

- The commands used are status, clip listing, download, delete, record start/stop, the photo shutter, capture mode, gimbal recenter and gimbal mode, and the Wi-Fi role.
- `mode` offers the capture modes in OpenCine's mode table; Live Photo shows when the camera is already in it.
- `delete` only sends a clip's handle when the listing names that clip exactly once and its handle is unique, following OpenCine's delete rule.
- Your Wi-Fi details are read from the Keychain into memory and sent to the camera over Bluetooth. The camera's own Wi-Fi password is read over Bluetooth and handed to macOS to join. Neither is printed or written to disk.
- macOS shows Wi-Fi network names to apps with Location Services access. Allow it for your terminal app so `download` finds the camera's network by name; the switch back home is checked by address either way.

## Licence

Apache-2.0. See [NOTICE](NOTICE) for OpenCine's attribution and the DJI trademark statement.
