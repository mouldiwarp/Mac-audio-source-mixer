# Plug-in inserts and level balance

Status: Phase 5 (owner-selected subset). Written 2026-11-06. This is our own design.

## 1. Plug-in inserts (Audio Units)
- **Format:** Audio Unit effects, v2 and v3: types `aufx` (effect) and `aumf` (music effect). These are the formats in which IK Multimedia, Waves, FabFilter, Apple and others ship on macOS.
- **VST/VST3 is not hosted.** Vendors that ship both formats also ship AU, so AU covers them.
- **Slots:** each strip and each bus has **4 insert slots**, processed in order. Each slot can be bypassed, edited or removed.
  - **Strip:** source → mono → voice chain (denoiser … compressor) → **inserts** → fader → limiter → pan → buses.
  - **Bus:** bus sum → parametric EQ → **inserts** → bus gain → limiter → mode → soft clip.
- **Audio format:** 48 kHz, stereo, 32-bit float. A plug-in that does not accept stereo in and out cannot be added, and the UI says why.
- **Editing:** the plug-in's own window, if it has one. Otherwise a generic window with a slider for each parameter.
- **Persistence:** the plug-in's identity (type, subtype, manufacturer), its name, the bypass flag, and its full state.
  - The state is saved when the plug-in window closes, at quit, and with every settings save.
  - A plug-in that is no longer installed leaves its slot marked "missing" and passes audio through unchanged.
  - If the saved state is damaged (it can't be decoded), the plug-in loads with its own defaults and a notice says so (`mixer.md`, Problems and notices). The saved state is kept in the settings (not replaced by the defaults) until the user opens the plug-in's window.
  - A plug-in that fails while loading leaves its slot marked "failed" with the reason, and passes audio through unchanged.
- **Real-time safety:** a plug-in renders on the mixer's audio thread.
  - If it returns an error, the slot passes audio through unchanged for that cycle, and the error is counted and shown.
  - Plug-in latency is shown in the slot. It is not compensated, so other strips are not delayed to match.
- **Diagnostics:** `Strip[i].Insert[k]` (read-only) returns the slot's name, status, render-error count and bypass state.
- **Scenes do not include inserts.** Scene loading never adds, removes or reconfigures plug-ins.
- **Licensing:** plug-ins that need activation (for example through IK Product Manager) must be activated as usual. The app only loads what macOS reports as installed.

## 2. Level balance
- **Purpose:** make two or more strips equally loud with one click, then let the owner fine-tune. It is a one-shot measurement; §3 Auto level is the continuous alternative.
- **Selection:** each strip has a **Balance** toggle (⚖). Balancing needs 2 or more selected strips that have a source.
- **Measurement:**
  - **Where:** pre-fader, after the voice chain and inserts, so the fader alone sets the result.
  - **What:** integrated loudness per ITU-R BS.1770 (K-weighted, 400 ms blocks, absolute gate −70 LUFS, relative gate −10 LU), over a chosen window.
  - **Window:** 3–30 s, default 8 s. The owner speaks or plays normally while it measures.
  - A strip with nothing above the absolute gate is reported as "no signal" and left unchanged.
- **Result:**
  - **Target:** the mean of the selected strips' current post-fader loudness (pre-fader loudness plus fader gain), so the overall level stays about the same.
  - **Each strip's fader:** set to `target − measured + trim`, clamped to −60 … +12 dB. A clamped strip is flagged.
  - The previous fader values can be restored with **Undo** until the next balance.
- **Trim:**
  - Each selected strip has −1 dB / +1 dB buttons. Each press moves the fader by exactly 1 dB and adds ±1 to the strip's trim.
  - The trim is shown as, for example, "+2 dB", and it is held: re-running the balance re-applies each strip's trim on top of the new equal-loudness value.
  - **Reset trims** sets all trims to 0. It does not move the faders.
  - Trims range from −24 to +24 dB.
- **Persistence:** the selection and the trims are saved.
- **Control paths** (`control-and-recording.md` §3):
  - `Strip[i].Balance` (0/1, selection);
  - `Strip[i].Trim` (−24 … 24 dB; setting it moves the fader by the difference);
  - `Balance.Run` (set 1 to start a measurement using the current window; set only).

## 3. Auto level (continuous balance)
Written 2026-12-09 at the owner's request: keep two or more strips evenly mixed in real time. It complements §2 and does not replace it.
- **Switch:** **Auto level** in the balance panel, off by default. While it is on, every strip marked ⚖ that has a source is levelled. One-shot measuring (§2) is unavailable while Auto level is on.
- **Where:** the auto gain is applied with the fader, after the voice chain and inserts. It measures the same pre-fader signal as §2. So the gate, compressor and plug-ins hear the source unchanged.
- **What it aims for:** each levelled strip's pre-fader loudness is brought to a common **target** (−30 … −12 LUFS, default −20). With equal faders the strips are then equally loud, so the fader is a relative mix control.
  - **Turning Auto level on** sets each levelled strip's fader to its trim (§2), so the strips start equal and the trims stay on top. Turning it off leaves the faders where they are, and the auto gain returns to 0 dB at the same speed it moves.
  - Trim buttons keep working: they move the fader by 1 dB as before.
- **Loudness estimate:** BS.1770 K-weighted 100 ms blocks (the same meter as §2). The estimate is a running mean-square average of open-gate blocks with a time constant set by **Speed**.
- **Gate:** a 100 ms block opens the gate when every block of the last 400 ms is at or above the **gate** level (−70 … −20 LUFS, default −50). While the gate is closed the estimate and the gain **hold**, so pauses, silence and background noise are never turned up. The strip shows "hold" while it is gated.
- **Gain:** `target − estimate`, limited to ± **range** (3 … 24 dB, default 12). The gain moves towards that value no faster than Speed allows, ramped per sample, so changes are not heard as steps.
- **Speed:**

  | Speed | Estimate time constant | Gain slew |
  | --- | --- | --- |
  | Slow | 6 s | 1 dB/s |
  | Normal (default) | 3 s | 2 dB/s |
  | Fast | 1 s | 6 dB/s |

- **Start:** when a strip starts being levelled (switch on, strip marked, or source attached), its estimate starts from its first open-gate 400 ms and its gain from 0 dB.
- **Display:** each levelled strip shows its current auto gain (e.g. "auto +3.5 dB"), or "hold" while gated.
- **Persistence:** the switch, target, gate, range and speed are saved.
- **Control paths:** `Balance.Auto` (0/1), `Balance.Target` (−30 … −12), `Balance.Gate` (−70 … −20), `Balance.Range` (3 … 24), `Balance.Speed` (0 slow, 1 normal, 2 fast); `Strip[i].AutoGain` (read-only, dB).

## Acceptance (Phase 5 subset)
1. An IK Multimedia AU (or any AU effect) loads on a strip, shows its own window, processes audio heard on Mic 1, bypasses cleanly, and comes back with the same settings after a relaunch.
2. A failing or missing plug-in never interrupts the mix: the slot passes audio through.
3. Offline: the loudness meter reads a 1 kHz sine at −20 dBFS (both channels) as −20.0 ± 0.2 LUFS, and its gating ignores silence.
4. Two strips with a 10 dB level difference come out within 0.5 LU of each other after a balance. Trims of +2 and −1 dB survive a re-balance.
5. Offline: two strips 10 dB apart, both levelled, read within 1 LU of the target (and of each other) after 15 s at Normal speed.
6. Offline: a strip that falls silent, or drops below the gate, keeps its gain unchanged for as long as it stays below.
7. Offline: the auto gain never exceeds ± range, and never changes faster than the Speed's slew.
