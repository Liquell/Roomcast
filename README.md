# Roomcast

A macOS app that turns several speakers into one synced sound system: Bluetooth, headphone jack, built-in Mac speakers and HDMI. Place them on a room map, and each one gets its own channel and delay.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshot-dark.png">
  <img src="docs/screenshot.png" alt="Roomcast window with a room map of speakers and a settings card for each one">
</picture>

## Features

- **Room map.** Drag the speakers and yourself around. Position sets the left/right channel mix and the delay.
- **Rear channel.** A speaker placed behind you plays both channels slightly later than the front ones, so the front stays in front. Sound shared by both channels is louder there than sound from one side, and nothing cancels out. You can also pick **Rear** by hand.
- **Deep bass.** Below 80 Hz the rear speaker leads and the others play at half level. When the bass comes clearly from the left or right, the speaker on that side plays it in full. Without a rear speaker they play all of it.
- **Any number of speakers.** Add or remove them during playback without interrupting the others.
- **Per-speaker controls.** Volume, channel, manual delay trim and a test tone for each speaker.
- **Automatic calibration.** Speakers play short signals in turn while the microphone of the Mac or an iPhone measures their delay and volume.
- **Automatic volume.** On by default: louder and closer speakers are turned down, so all sound equally loud where you sit. Identical speakers share one level and their sliders move together; click the link button next to a slider to set them separately.
- **Surround.** Plays 5.1, 7.1 and 7.1.4 channels on your speakers through the free BlackHole driver. See [Surround](#surround).
- **Sound settings.** Bass, voice and treble for all speakers and for each one, with Movie, Music and Night presets.
- **Night mode.** Quiet voices get louder and explosions quieter, equally on every speaker.
- **Room tuning.** Measures each seat with an iPhone or the Mac and tames the bass that the room makes boom. See [Room tuning](#room-tuning).
- **Keep in sync.** Experimental: meant to correct drifting speakers while something plays. See [Keep in sync](#keep-in-sync).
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
5. Put the Mac or an iPhone where you listen, choose which one next to **Calibrate** and click it. This needs microphone access.

macOS may ask for permissions again after a rebuild. This is expected: the app is signed locally, without a developer certificate.

## Surround

macOS gives regular outputs only stereo, so apps need a virtual device with more channels.

1. Install [BlackHole 16ch](https://github.com/ExistentialAudio/BlackHole): `brew install blackhole-16ch`, then restart the Mac.
2. Tick **Surround** under the map. Roomcast sets BlackHole up as a 7.1.4 speaker system and makes it the Mac's output. Your previous output returns when you turn Roomcast off.
3. Play something with more than two channels. The app shows what arrives: stereo, 5.1, 7.1 or 7.1.4.

| Channel | Where it plays with one rear speaker |
|---|---|
| Front left, front right | The speaker on that side |
| Centre | Both side speakers, raised for clear voices; the **Voice** slider changes only this channel |
| Side left, side right (7.1) | Mostly the speaker on that side, also the rear one |
| Rear left, rear right | The rear speaker; the one on that side adds a quiet hint of direction |
| Height | The nearest speakers, quieter |
| Subwoofer and bass below 80 Hz | Mostly the rear speaker, the side ones support it at half level, or in full when the bass is on their side |

With one rear speaker, rear channels are panned at constant power to 150° and side channels to 110°, the edges of [Dolby's 7.1 placement ranges](https://www.dolby.com/siteassets/about/support/guide/setup-guides/7.1.4-dolby-atmos-enabled-speaker-placement/sell-sheet-7.1.4-upfiring.pdf). This assumes the side speakers stand beside you and the rear one right behind.

With two or more rear speakers, the rear channels play only behind you. This is a fold-down of channels, not an Atmos renderer: height is not reproduced. Browsers usually play stereo, and then Surround changes little.

## Room tuning

1. Click **Tune room…** and put the iPhone where a listener's head would be. Without an iPhone, the Mac's microphone is used.
2. Click **Measure**. Each speaker plays a rising tone for 4 seconds.
3. Repeat for every seat, or for a few spots 30 cm apart if you listen alone, and click **Apply**.

Each speaker gets up to six filters between 35 and 300 Hz that lower peaks heard at most seats. Dips are not filled: sound cancelled by the room does not come back at a higher volume. Above that range the response changes from one head position to the next, so it is left alone. The result is compared with the speaker's own broad trend, so the microphone does not have to be calibrated. The reverberation time is shown for information; an equalizer cannot remove echo.

Tick **Room correction** on and off to compare.

## Keep in sync

Bluetooth delay can shift during a film. With **Keep in sync** on, each speaker adds its own very quiet noise that follows the loudness of the sound and hides under it. The Mac's microphone looks for those noises, and Roomcast is designed to correct a shift of more than 6 ms once two answers in a row agree, about 4.5 minutes after it happens. The delay changes gradually, by 2 ms per second, without a gap.

This is experimental and off by default. It works in a simulated room, but in the one real room tried so far it could not pick out the speakers reliably and made no corrections. Use **Calibrate** instead for now. The microphone stays on while this option is enabled. Leave the Mac where it was during calibration. The Mac's own speakers are not checked.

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
| `RoomMeasure.swift` | Room measurement and its filters |
| `Tone.swift` | Equalizer, presets and night mode |
| `AutoSync.swift` | Sync correction during playback |
| `Speaker.swift` | Channels, delays and volume calculated from the layout |
| `Surround.swift` | Channel fold-down and the BlackHole device |
| `Model.swift`, `Views.swift` | App state and interface |

## Testing

```bash
./build.sh
"./Roomcast Test.app/Contents/MacOS/Roomcast" --selftest
```

- `--selftest --live` also plays silence on the built-in speakers and any Harman Kardon speakers.
- `--log` prints the state of every speaker once a second.
- `--mictest` checks the iPhone microphone and plays a few short signals on the Mac speakers. Run it through `open` so macOS can ask for permission:

```bash
open -n -W --stdout /tmp/roomcast-mic.txt "Roomcast Test.app" --args --mictest
cat /tmp/roomcast-mic.txt
```

## Known limitations

- Bluetooth delay is never quite steady: on the test speakers it wanders by several ms over a minute or two, and by up to 20 ms in the first 15–20 seconds after turning on. Calibration waits for that and averages three rounds. If a speaker reconnects and sounds off, calibrate again.
- The Mac's own speakers sit next to its microphone, so their volume is balanced by distance only unless you calibrate with an iPhone. Adjust it with the slider if needed.
- Volume is measured at the current system volume. After a large change, calibrate again if the speakers no longer match.
- If the app crashes in Surround mode, the Mac's output stays on BlackHole and there is no sound. Open Roomcast again or choose another output.
- Do not run two copies of the app at once, because they interfere with each other.
- Bluetooth speaker microphones are hidden on purpose: using one switches the speaker to call mode, which sounds worse.
