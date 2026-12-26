# Roomcast

A macOS app that turns several speakers into one synced sound system: Bluetooth, headphone jack, built-in Mac speakers and HDMI. Place them on a room map, and each one gets its own channel and delay.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshot-dark.png">
  <img src="docs/screenshot.png" alt="Roomcast window with a room map of speakers and a settings card for each one">
</picture>

## Features

- **Room map.** Drag the speakers and yourself around. Position sets the left/right channel mix and the delay.
- **Rear channel.** A speaker placed behind you plays full bass and the ambience of the recording, with voices quieter and slightly later, so the front stays in front. You can also pick **Rear** by hand.
- **Any number of speakers.** Add or remove them during playback without interrupting the others.
- **Per-speaker controls.** Volume, channel, manual delay trim and a test tone for each speaker.
- **Automatic calibration.** Speakers play short signals in turn while the Mac's microphone measures their delay and volume.
- **Automatic volume.** On by default: louder and closer speakers are turned down, so all sound equally loud where you sit.
- **Voice on every speaker.** An iPhone or Mac microphone plays on top of the music.

## Requirements

- macOS 15 or later
- Xcode command line tools: `xcode-select --install`
- For the iPhone microphone: [Apple's Continuity Camera requirements](https://support.apple.com/en-us/102546). No app is needed on the phone.

Tested on an Apple silicon MacBook Air with two Harman Kardon Go + Play speakers and the built-in speakers. Intel Macs and HDMI output have not been tested yet.

## Install

```bash
git clone https://github.com/Liquell/Roomcast.git
cd Roomcast
./build.sh --install
```

This puts the app in `/Applications`. Without `--install`, the script builds a separate `Roomcast Test.app` in the project folder.

## Usage

1. Connect the speakers to your Mac as regular Bluetooth devices.
2. Open Roomcast and add speakers from the **Available** list with **Add**.
3. Click **Turn On** and allow system audio recording.
4. Arrange the speakers on the map roughly as they are in the room.
5. Put the Mac where you listen and click **Calibrate**. This needs microphone access.

macOS may ask for permissions again after a rebuild. This is expected: the app is signed locally, without a developer certificate.

## Microphone

Keep the iPhone near the Mac and click **Turn On** in the **Mic to speakers** card. Start at a low volume and keep the microphone away from the speakers to avoid feedback.

- **In sync:** the voice plays on all speakers at once, delayed to match the slowest one.
- **Fastest:** each speaker plays immediately, but Bluetooth lags behind the Mac speakers.

The delay cannot be removed completely. Approximate values from the test setup:

| Stage | Delay |
|---|---|
| iPhone to Mac, wireless | 100–125 ms |
| Roomcast | about 20 ms |
| Bluetooth to the speakers | about 220 ms |

The fastest option is the Mac's own microphone with speakers that are not connected over Bluetooth.

## How it works

1. A Core Audio process tap captures system audio and mutes the original.
2. The audio goes into a shared buffer tied to the Mac's clock.
3. Each speaker reads the buffer in its own stream with its own delay. A resampler smoothly compensates for different sample rates and clock drift, which keeps the tempo steady.
4. The microphone has a separate buffer that keeps the smallest margin that avoids dropouts.

All audio is processed on the Mac. The app does not use the network or save recordings.

| File | Contents |
|---|---|
| `Engine.swift` | Audio capture, speaker and microphone startup |
| `Timeline.swift` | Shared buffer and test signals |
| `SpeakerOutput.swift` | Resampler, delay, mix and volume |
| `Calibration.swift` | Delay and volume measurement with the microphone |
| `Speaker.swift` | Channels, delays and volume calculated from the layout |
| `Model.swift`, `Views.swift` | App state and interface |

## Testing

```bash
./build.sh
"./Roomcast Test.app/Contents/MacOS/Roomcast" --selftest
```

- `--selftest --live` also plays silence on the built-in speakers and any Harman Kardon speakers.
- `--mictest` checks the iPhone microphone and plays a few short signals on the Mac speakers. Run it through `open` so macOS can ask for permission:

```bash
open -n -W --stdout /tmp/roomcast-mic.txt "Roomcast Test.app" --args --mictest
cat /tmp/roomcast-mic.txt
```

## Known limitations

- Bluetooth delay can change after a speaker reconnects. If it does, calibrate again.
- The Mac's own speakers sit next to its microphone, so their volume is balanced by distance only. Adjust it with the slider if needed.
- Volume is measured at the current system volume. After a large change, calibrate again if the speakers no longer match.
- Do not run two copies of the app at once, because they interfere with each other.
- Bluetooth speaker microphones are hidden on purpose: using one switches the speaker to call mode, which sounds worse.
