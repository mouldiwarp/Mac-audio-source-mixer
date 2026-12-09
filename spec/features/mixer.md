# Mixer: strips, buses, routing

Status: Phase 2. Written 2026-11-06, revised 2026-12-02 (named outputs and the routing matrix). The ranges below are our design choices.

## Topology
- Up to **8 input strips**. Each strip has one **source**:
  - `device`: a hardware input device (an audio interface or a webcam mic), plus a channel pair (L, R). Picking the same channel twice gives a mono source.
  - `systemAudio`: all system audio, except the mixer's own output. It is captured with a process tap inside a private aggregate device clocked by Mixdeck's own feed device (the engine's clock), with drift compensation on the tap. No hardware interface is part of the aggregate. If that aggregate can't be made, a tap-only aggregate is tried, then one clocked by the default output. The tap's channels are the aggregate's last two inputs.
  - `app`: the audio of one or more running apps, chosen by bundle ID (Safari, Chrome, Music and so on).
- **6 outputs** (buses internally, in this order):
  - Out 1, Out 2, Out 3: hardware outputs (headphones, speakers). Each has an output device, or none.
  - Mic 1, Mic 2, Mic 3: virtual microphones. Other apps see them as "Mixdeck Mic 1", "Mixdeck Mic 2" and "Mixdeck Mic 3" (`virtual-devices.md`).
  - Each output has a name the user can change (empty restores the default above). The name is used in the mixer, routing matrix, recorder and plug-in windows. It does not change the device name other apps see.
- **Routing matrix:** one row per strip, one column per output. Each cell is an on/off pad; a strip's signal is added to every output whose pad is on. The matrix sits below the outputs, so strips carry no routing controls of their own.

## Strip controls
| Control | Range / values | Default |
|---|---|---|
| Gain | −60 … +12 dB (−60 dB means silent) | 0 dB |
| Pan | −1 (left) … +1 (right). Constant-power law, scaled so the centre is unity and capped at unity, so it acts as balance on stereo sources | 0 |
| Mono | on/off: (L+R)/2 to both sides, applied before pan | off |
| Mute | on/off | off |
| Solo | on/off. If any strip is soloed, the strips that are not soloed are silent on all buses | off |
| Routing | each of the 6 outputs on/off (routing matrix) | Mic 1 on, others off |

Signal order: source → mono → gain → pan → mute/solo → meter → routed outputs.

Double-clicking a fader (strip or bus) sets it to 0 dB. Double-clicking the pan control centres it. A double-click is two clicks without movement, within the system double-click interval.

## Output controls
| Control | Range | Default |
|---|---|---|
| Gain | −60 … +12 dB | 0 dB |
| Mute | on/off | off |
| Name | free text | "Out 1" … "Mic 3" |
| Device (Out 1–3 only) | any output device, or none | none |

An output meter shows the post-gain level. A soft clip is applied at ±1.0 on every output, so a hot mix does not wrap around.

## Clocks and drift
- The **master clock** is the virtual driver. One mix cycle runs per I/O cycle of the hidden feed device, at 48 kHz.
- Every source runs on its own device clock. A source's audio goes into a ring buffer. An **adaptive resampler** reads it at 48 kHz, correcting the rate so the ring stays near a target fill. The correction is limited to ±1000 ppm and changes slowly enough that the pitch change can't be heard.
- A hardware output (A bus) is the reverse: the mix goes into a ring, and an adaptive resampler feeds the device at its own rate.
- Sources at 44.1 kHz (or any rate) are converted by the same resampler.
- If a ring runs dry, the strip outputs silence until it refills. This counts as an underrun. If a ring overfills, the excess is dropped. Both are counted and shown.

## Meters
Peak level per strip (post-fader) and per bus, in dBFS, updated about 20 times a second.

## Persistence
- Settings are a JSON file at `~/Library/Application Support/Mixdeck/settings.json`. It is written on every change, debounced to 0.5 s, and loaded at launch.
- Devices are stored by UID and apps by bundle ID. A device missing at launch leaves its strip in place, marked "missing", and the strip reconnects when the device returns.
- **No file:** the app starts with defaults.
- **Unreadable or damaged file:** the app starts with defaults, but first renames the file to `settings.damaged-<YYYY-MM-DD-HHMMSS>.json` in the same folder, so the next save can't overwrite it. A notice says so and names the kept file.
- **Save fails** (disk full, permissions): a notice shows the reason. It clears by itself on the next successful save. The settings in memory stay as they are.

## Problems and notices
- **Engine state** (driver missing, engine can't start) is a fixed red banner at the top of the mixer window. It stays until the engine is running.
- **Everything else** that fails because of a user action or in the background (a shortcut, a scene, launch at login, saving settings, the recorder, a plug-in that can't restore its settings) is a **notice**: a banner under the engine banner, with a close button.
  - The same problem reported again doesn't add a second banner. It replaces the first one.
  - At most 4 notices are shown. Older ones are dropped.
  - Problems on one strip, bus or insert also stay next to that item (as before).
- Every notice and every error that is otherwise only counted (MIDI and OSC messages that don't match a control) is also written to the system log, subsystem `local.mixdeck.app`.

## App shell
- A mixer window with one column per strip and a bus section.
- A menu-bar item: show the mixer window, mute all B buses, and quit.
- Launch at login: an on/off setting.

## Permissions
- Device sources need Microphone permission.
- System and app sources need "System Audio Recording" permission. When either is missing, the app explains why and links to the right pane of System Settings.

## Acceptance (Phase 2)
1. A Scarlett or AXE IO mic, the webcam mic and YouTube in Safari, routed to Mic 1, are recorded for 60 minutes in a QuickTime screen recording with no clicks. Engine counters show 0 underruns and 0 drops after warm-up.
2. A voice strip routed only to Mic 1 and Out 1 is not heard on Mic 2.
3. The mixer's own Out 1 is not captured by its `systemAudio` strip, so there is no feedback.
4. Settings survive quitting and relaunching.
