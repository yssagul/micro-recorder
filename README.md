# micro-recorder

micro-recorder is a small menu bar app for macOS. The app records audio in high quality, from an input device or from the audio that the Mac plays through an output device. Click the icon to start a recording. Click the icon again to stop the recording and save the file.

## Features

- A dot in the menu bar shows the recording state.
- The dot is plain white when the app is idle.
- The dot is a white dot on a red square when the app records.
- Click the icon to start a recording. Click the icon again to stop the recording. The app saves the file automatically.
- The app records in mono or in stereo. The app selects the mode from the input device. The app does not force a downmix to mono.
- Option-click or right-click the icon to open the menu. The menu has these items: Input Source, System Output, Format, Quality, Processing, and Recordings Folder.
- The Input Source list shows the sample rate and the channel count for each device.
- The System Output list records what the Mac plays. Choose an output device, or choose Default Output to follow the current default. The app records the audio digitally, so it does not need a loopback driver. Use this to record a synth, a MIDI engine, or any other app. The app does not mute the device, so you still hear the audio.
- The Quality menu marks the tier that matches the device's own sample rate with the word "native".
- The Processing menu has two settings. Both settings are off by default:
  - **Normalize After Recording** — adjusts the peak level of the file to -1 dBFS
  - **Auto-Trim Silence (Start/End)** — removes silence from the start and the end of the file; does not change the middle of the file
- The app checks each recording for clipped audio. Clipped audio has a peak at or above approximately -0.1 dBFS. If the app finds clipped audio, it sends a notification.
- The app blocks idle sleep during a recording. The app allows idle sleep again when the recording stops.
- The app has no dock icon and no preferences window. All settings are in the menu.
- The app is one Swift file. The app uses these frameworks: AppKit, AVFoundation, CoreMedia, IOKit, and UserNotifications. The app has no other dependencies and no Xcode project.
- The app runs inside a small `.app` bundle. The bundle is necessary for the microphone permission prompt. The build still uses plain `swiftc`, not Xcode.
- The app runs as a login item through a `launchd` LaunchAgent. The agent restarts the app if the app quits unexpectedly.

## Requirements

macOS 14.2 or later (System Output capture uses a Core Audio process tap) with the Swift toolchain. Install the toolchain with Xcode, or with the Xcode Command Line Tools:

```bash
xcode-select --install
```

## Install

```bash
cd micro-recorder
./install.sh
```

The script does these steps:
1. Builds the app.
2. Copies the app to `~/Applications/micro-recorder.app`.
3. Signs the app. This step stops macOS from asking for microphone access again after each rebuild.
4. Adds a `launchd` LaunchAgent. The agent starts the app at login and keeps it running.

The first recording from an input device triggers a request for microphone access. The first recording from System Output triggers a separate request for system audio access.

## Uninstall

```bash
./uninstall.sh
```

## Usage

| Action | Result |
|---|---|
| Click | Start or stop a recording |
| Option-click or right-click | Open the menu |

**Record system output:** open the menu and choose a device under **System Output**. Click the icon to record, and click it again to stop. The selection stays until you choose an input device again. The recording is always stereo. If the output device has more than two channels, the app mixes them down to stereo. The Quality menu sets the sample rate of the file, and the app resamples when it differs from the device.

If a System Output recording is silent, open System Settings > Privacy & Security > Screen & System Audio Recording. Enable micro-recorder in the System Audio Recording Only list, then restart the app.

The app saves recordings to `~/Documents/Recordings` by default. To change this folder, open the menu and click **Recordings Folder…**.

The app names each file with this pattern: `Recording YYYY-MM-DD at HH.MM.SS.<ext>`.

**Format and quality:**
- **WAV** — uncompressed audio at 24-bit; the largest files
- **ALAC** — Apple Lossless; the same quality as WAV, at approximately half the size
- **AAC** — lossy audio; the smallest files. The quality tiers set the bitrate: 128, 192, or 256 kbps.

**Processing (off by default):**
- **Normalize After Recording** — scans the file for its peak level, then raises or lowers the level to -1 dBFS. This step runs after the clip check, so a clipped recording is still reported before normalization can hide it.
- **Auto-Trim Silence (Start/End)** — finds the first and the last frame above a fixed silence threshold, then removes audio outside this range. A fully silent file stays unchanged.

Both settings run in one read pass through the file. A second pass runs only when a change is necessary. Both passes run on a background queue, not the main thread, so the app stays responsive.

**Clip detection:** the app scans each recording for samples at or above approximately -0.1 dBFS. If the app finds such a sample, it sends a system notification. The first notification triggers a permission request, the same as the microphone request.

To restart the app without a logout, run this command:

```bash
launchctl kickstart -k gui/$(id -u)/com.local.micro-recorder
```

## Building manually

```bash
swiftc -O Recorder.swift -o micro-recorder
./micro-recorder
```

This method skips the `.app` bundle, so the microphone prompt may not show the correct app name. Use `install.sh` for normal use.

## License

MIT — see [LICENSE](LICENSE).
