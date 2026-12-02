# Virtual devices

Status: Phase 2 (three virtual mics). Written 2026-11-06, revised for Phase 2 the same day.

## Purpose
Give any macOS app that accepts a microphone (Zoom, Meet, Teams, OBS, QuickTime) a microphone whose sound is a mix produced by the mixer app.

## Devices
| Device | Direction | Visible in device lists | Who uses it |
|---|---|---|---|
| `Mixdeck Mic 1`, `Mixdeck Mic 2`, `Mixdeck Mic 3` | input, stereo | yes | conferencing and recording apps select one as their microphone |
| `Mixdeck Feed` | output, 6 channels | no (hidden) | the mixer app plays all three mic mixes into it: channels 1–2 go to Mic 1, 3–4 to Mic 2, 5–6 to Mic 3 |

- UIDs are stable: `MixerB1_Input_UID`, `MixerB2_Input_UID`, `MixerB3_Input_UID` and `Mixdeck_Feed_UID`. The app finds the hidden feed device by UID. The mic UIDs keep their original spelling on purpose: apps remember a chosen microphone by UID, so renaming the devices (driver version 2) does not change anyone's selection.
- One feed device for all buses means the app writes all three buses in one I/O cycle, on one clock.
- Format: 32-bit float, interleaved (2 channels per mic, 6 on the feed), 48 000 Hz. The rate is fixed in Phase 1. Requests to set 48 000 Hz succeed, and any other rate is refused.
- Neither device can be the system default output. `Mixdeck Mic 1` may be chosen as the default input.
- Transport type: virtual.

## Behavior
- Audio written to a channel pair of `Mixdeck Feed` is heard on the matching mic after a fixed delay. All devices share one clock, so no drift is possible between them.
- If nothing has written audio for a moment (the app is not running, has quit or has crashed), the mics output silence. It never repeats old audio.
- Several apps may record from the same mic at once, and all of them get the same audio.
- The driver contains no DSP and no mixing, apart from what Core Audio itself does when several clients write to the feed device.
- The driver never blocks on its real-time path: no locks, allocations or system calls there.

## Buffer
- The driver holds a ring of 65 536 six-channel frames, about 1.37 s at 48 kHz, indexed by sample time.
- A frame is readable when it was written within the last ring length. Anything else reads as silence.

## Acceptance (Phase 1)
1. QuickTime "New Audio Recording" and Zoom list `Mixdeck Mic 1` and record from it. `Mixdeck Feed` does not appear in their speaker lists.
2. A test tone written by the app is recorded intact.
3. Quitting or killing the app gives silence on `Mixdeck Mic 1` within 0.1 s. coreaudiod does not hang.
4. Path latency, hardware input to `Mixdeck Mic 1`, is at most 20 ms at a 256-frame buffer. The driver part is measured with a loopback test (impulse into the feed, detected on the input).

## Acceptance (Phase 2 additions)
5. "Mixdeck Mic 1", "Mixdeck Mic 2" and "Mixdeck Mic 3" each carry only their own channel pair of the feed.

## Out of scope
Rates other than 48 kHz, and "virtual input" devices that other apps play into (system and app audio are captured with process taps instead; see `mixer.md`).
