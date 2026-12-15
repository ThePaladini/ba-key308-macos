# Software volume for fixed outputs (HDMI / DisplayPort)

Some monitors play audio over HDMI or DisplayPort but give macOS no way to change its loudness. The output has
no volume property, so the Sound settings slider is greyed out and the volume keys show a crossed-out speaker.
If the monitor also ignores DDC/CI and HDMI-CEC, the only remaining option is to change the audio itself
before it leaves the Mac. This feature does that.

Turn it on in the menu: **Software volume for fixed outputs (HDMI/DP)**. Needs macOS 14.2 or later.

## When it acts

The app looks at the **default output** (the one picked in Sound settings or in the menu bar's Sound menu).

| Output | What happens |
|---|---|
| Has its own volume (Mac speakers, USB/DisplayLink, Bluetooth, AirPlay…) | Nothing. The keys go to macOS as usual. |
| Fixed volume (HDMI/DisplayPort monitor, some interfaces) | The app routes that output's audio through its own volume, takes over the volume keys and shows its own volume indicator. |

"Has its own volume" means `kAudioDevicePropertyVolumeScalar` is **settable** (`AudioObjectIsPropertySettable`)
on the main element or on any output channel. Mute (`kAudioDevicePropertyMute`) is read and logged, but a
device that can only mute still gets the software volume.

The check runs again whenever the default output changes, its sample rate or channel layout changes, it
disappears, or the Mac wakes.

## How it works

```
apps ──► HDMI output ──X (muted by the tap)
           │
           └─► process tap ──► private aggregate device ──► IOProc × gain ──► HDMI output
```

1. **Process tap** (`CATapDescription`, `AudioHardwareCreateProcessTap`), private, with
   `muteBehavior = .muted`, so the original audio no longer plays. It excludes this app's own process,
   otherwise the app's output would be captured again (feedback).
   - Preferred: a tap of the **output device's stream** (`initExcludingProcesses:andDeviceUID:withStream:`).
     It only catches audio going to that monitor. Apps that send audio elsewhere (headphones picked inside a
     call app, for example) are left alone, and the tap has the monitor's own channel layout.
   - Fallback, if the system refuses that: the **global stereo** tap of every process
     (`initStereoGlobalTapButExcludeProcesses:`). The log says which one is in use.
2. **Private aggregate device**: the real output as its only sub-device (and clock), the tap in
   `kAudioAggregateDeviceTapListKey` with drift compensation on. `tapautostart` is off, because with it on
   `AudioDeviceStart` waits until some app plays audio.
3. **IOProc** (`Sources/SoftVolumeDSP`, plain C): copies the tap's channels to the output's, multiplied by the
   gain. Output channel *n* takes tap channel *n*, a mono tap feeds left and right, and channels with no
   source stay silent (a stereo tap on an 8-channel HDMI output doesn't spill into center/LFE).
   - The gain is a C11 `_Atomic float`, written by the main thread and read once per cycle. The callback
     doesn't allocate, lock or run Swift code.
   - Changes glide with a one-pole filter (15 ms time constant), so stepping the volume doesn't click.
   - Formats other than 32-bit float are refused at start (the HAL hands clients float in practice).
   - Then the **sound settings** below: bass cut, peak limiter, and a final clamp to ±1.0.

Both the tap and the aggregate are private to the process: if the app quits or crashes, macOS removes them
and the audio plays at fixed volume again. On a normal quit the app tears them down before exiting.

Starting and stopping run on a background serial queue. The first start shows the permission prompt, and
the main thread must stay free for the key event tap.

## Multi-output devices

A multi-output device (Audio MIDI Setup) has no volume of its own, so the app drives it. Two things that work for
a plain HDMI output fail there (measured on macOS 26.6 with an unmuted test tap):

- A **tap on the multi-output's UID** mutes the apps but delivers only zeros.
- An **aggregate nested in the app's aggregate** has no output streams, so there is nowhere to play the copy.

So for an aggregate or multi-output the app uses the **global stereo tap**, and builds its private aggregate from
the **real member devices**, keeping the configured clock and drift correction. For a multi-output, the callback
writes the same left/right to every member with one gain, so the knob moves them all together. Each member's
hardware volume is left as it is and sets the balance between them.

Because the tap is global, an app that plays to some other device is also routed to the multi-output meanwhile.

### Never leaving the Mac silent

The tap mutes the original audio, so any failure has to remove it:
- **Start:** the output streams must match the members, and the callback must run within 2 s. Otherwise the tap is
  removed and the start is retried, up to 3 times.
- **Callback stops running:** rebuilt after about 4 s.
- **Apps play but the tap has only delivered zeros for 8 s** (no permission, for example): the tap is removed, and
  the app tries again once nothing is playing.
- **Rebuilds** when the default output, its format or its members change, when a member is unplugged or comes back,
  and when coreaudiod restarts.

## Volume curve and keys

The level (0–1, what the slider and the indicator show) maps to loudness on a decibel scale: the top 15/16
is a straight line from −50 dB to 0 dB, and the last step fades to silence. Half way is −25 dB. Each key
press sounds like the same change.

| Key | Effect |
|---|---|
| Volume up / down (F11/F12, knob) | ±1/16, snapped to the grid like macOS (from 30 %, up goes to 6/16) |
| Shift+Option + volume | ±1/64 |
| Mute (F10, knob click) | Toggles silence and the previous level. Up/down also unmute. |
| Option + volume | Left to macOS (opens Sound settings) |

The keys arrive as `NSSystemDefined` events (subtype 8, key codes `NX_KEYTYPE_SOUND_UP` 0, `SOUND_DOWN` 1,
`MUTE` 7). An **active** `CGEventTap` swallows them only while the software volume is driving the output.
With Karabiner-Elements, the tap sees Karabiner's output, so the local "one knob click = one step" rule still
applies.

The level and mute state are saved **per output**, keyed by the Core Audio device UID, and restored when that
output comes back.

## Sound settings (menu → Sound)

Distortion at the monitor ("blown-out" sound) has three usual causes, and each setting handles one.

| Setting | Default | What it fixes |
|---|---|---|
| **Limiter (never clips)** | on | The system mix can go above 0 dBFS (two apps at once, loud mastering), and the DAC then clips. The limiter keeps the output under −1 dBFS: instant attack (no lookahead, so the ceiling is never crossed), 150 ms release, the same gain on every channel so the stereo image holds. |
| **Max volume** | Full (0 dB) | How loud 100 % is: 0, −3, −6, −9 or −12 dB. Monitor amplifiers often distort near full scale, and this gives them headroom. Steps and the indicator still go from 0 to 100 %. |
| **Bass cut** | Off | Small built-in speakers can't play deep bass and distort trying. A 2nd-order high-pass (Butterworth) below 80, 120 or 180 Hz. Pick the lowest one that sounds clean. |

| **Bass / Mid / Treble** | 0 dB | Tone, ±0.5 dB steps (−12…+6 dB): a bass shelf at 150 Hz, a wide mid peak (Q 0.8) centered on 500 Hz–2.5 kHz, a treble shelf at 5 kHz. A "nasal", boxy sound is excess midrange: lower Mid. The coefficients change without resetting the filters, so dragging a slider doesn't click. |

Order in the audio callback: volume → bass cut → bass → mid → treble → limiter → clamp. The limiter comes last,
so boosting a band can't clip.

### Presets

| Preset | Bass cut | Bass | Mid | Treble | Max volume |
|---|---|---|---|---|---|
| Flat | off | 0 | 0 | 0 | 0 dB |
| iMac 27" 2011 (A1312) | 180 Hz | 0 | −8 dB @ 500 Hz | +4 dB | 0 dB |
| Voice (calls, videos) | 120 Hz | −2 dB | −3 dB @ 800 Hz | +2 dB | 0 dB |

The iMac preset was **tuned by ear** on a 27" Mid 2011 (A1312) converted to a monitor (a converter board
drives the original speakers, so macOS's own speaker processing is gone). It is not a microphone measurement.
How it was found:
1. Six equal-level pink-noise bands (150 Hz–10 kHz): all audible, so both woofers and tweeters work; the
   **150 Hz** band sounded odd, which matches the cabinet resonance users report. Bass cut 180 Hz.
2. Speech sounded boxy, "like a hand over the mouth and nose". A/B rounds over real speech (a YouTube video):
   a mid cut at **500 Hz** beat 1 kHz, −8 dB / treble +4 beat −6 / +2, and −10 / +6 made no further difference,
   so the gentler one stayed.

No frequency response for these speakers is published. Background: the board schematic puts the
woofer/tweeter crossover near 924 Hz, and Linux users (no macOS processing) report a thin, boxy sound.

Changing any value afterwards shows "Custom".

All of these are global (they fix the monitor's speakers, not a source) and saved.

The menu also shows the last 5 seconds of levels: the input peak (above 0 dB the mix itself is clipping), how
much the limiter pulled down, and dropouts. When something clips or is limited, a `soft volume: in peak …` line
goes to the log every 5 s.

## Permissions

| Permission | Why | Without it |
|---|---|---|
| **System Audio Recording** (Privacy & Security → Screen & System Audio Recording) | Process taps | The tap delivers silence: the monitor goes quiet while the feature is active. Turn the feature off, or allow the app. |
| **Accessibility** | Swallowing key events (an active event tap) | The menu slider works; the keys do nothing on that output. The menu shows a button, and the tap starts by itself within 2 s of permission being granted. |

Input Monitoring, used by the key-press lighting effects, is not enough to *block* events.

## Limits

- Volume changes apply to audio sent to the default output. An app pinned to the same HDMI device directly is
  included (device-stream tap). With the global fallback, audio for other devices is caught too.
- macOS's own volume indicator and Control Center slider don't know about this volume. The app shows its own
  indicator.
- Latency: one aggregate IO cycle more than playing directly (a few milliseconds).

## Code

| File | Role |
|---|---|
| `Sources/SoftVolumeDSP/` | C render state + `SVIOProc` |
| `Sources/SoftVolume/SoftVolumeEngine.swift` | Tap, aggregate, IOProc lifecycle |
| `Sources/SoftVolume/CoreAudioDevices.swift` | Device queries (UID, rate, channels, volume settable), listeners |
| `Sources/SoftVolume/VolumeCurve.swift` | Level → gain, steps, mute (`VolumeState`) |
| `Sources/SoftVolume/MediaKeyInterceptor.swift` | Active event tap for the volume keys |
| `Sources/BAKeyMenu/SoftVolumeController.swift` | Watches the output, decides, persists, handles keys |
| `Sources/BAKeyMenu/VolumeHUD.swift` | On-screen indicator |
| `Sources/BAKeyMenu/SoftVolumeSection.swift` | Menu section |

Apple reference: *Capturing system audio with Core Audio taps*.
