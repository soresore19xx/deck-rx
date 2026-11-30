# Deck RX — the Stream Deck + plugin

The original of the four: fourteen actions and the encoder dials, driving a remote SpyServer from the deck itself.

Part of [deck-rx](../README.md).

![all four LCD panels](lcd-combined.png)

Per-dial layouts and screenshots — Tune, Volume, Combo, FM, AM, SSB, Band
Select, Options and the FFT display — are in [dial-layouts.md](dial-layouts.md).

## Requirements

| | |
|---|---|
| OS | **macOS 11 or later**, tested on Apple silicon (Intel untested) — CoreAudio output via `naudiodon` (PortAudio binding), whose native module is rebuilt for the machine by `npm run rebuild-native` |
| Host app | **Elgato Stream Deck** app 7.1 or later (the manifest's minimum), with a Stream Deck **+** (the encoder + LCD model). Other Stream Deck models load the plugin but the dial / LCD actions only render usefully on the `+` |
| MacPorts | To build: `sudo port install portaudio libsamplerate`. `portaudio` (arm64) backs the `naudiodon` local-audio sink and `libsamplerate` the in-tree resampler; `npm run rebuild-native` builds both native modules against the Stream Deck app's own bundled Node and copies the two libraries into the plugin, so neither is needed at runtime. naudiodon doubles as the PI's output-device dropdown source (its `getDevices()` / `getHostAPIs()` query CoreAudio's HAL directly, so no separate `switchaudio-osx` install is needed). At runtime: `sudo port install ffmpeg` only if you plan to use the icecast publish path (ffmpeg hosts the MP3 encoder + icecast SOURCE client). |
| Remote SDR | Any SpyServer-compatible receiver, or an `rtl_tcp` server. Tested with an **Airspy HF+ Discovery** (HF 0.5–31 MHz + VHF 60–260 MHz, 31–60 MHz hardware gap) and an **RTL-SDR Blog V4**, each behind SpyServer on Linux (aarch64); see [docs/server-setup.md](server-setup.md) for the server side. Airspy R2 / Mini are expected to work but untested. |

Everything to install, per thing built, and the developer tools (Node, MacPorts `librsvg` / `ImageMagick7` / `sox` / `socat` for the dump and analysis scripts) are listed in [docs/build-install.md](build-install.md#what-to-install). The native receiver app additionally needs `swiftc` (Xcode Command Line Tools); `rsvg-convert` renders its icon from the plugin's own `imgs/icon-source.svg` when present, and without it the app falls back to the generic bundle icon.

## Features

| Item | Status |
|---|---|
| Volume | ✅ (0–100 % attenuator on the leveled output; full bar = full level) |
| Master ON/OFF (Dial PUSH) | ✅ (full UI dim while OFF, persisted) |
| Connection resilience | ✅ (TCP-connect timeout, app-level watchdog for cable-pull detection, full-dial dim + `LINK` indicator + `-----` freq while offline, auto-reconnect with state restore) |
| Server host / port via PI | ✅ (debounced live-apply: changing host/port tears down + reconnects without restart). The control endpoint's `/receiver?set=host\|port` answers 409 while reception is on, and reports `connected` so a front-end can lock its fields |
| FM Bandwidth | ✅ user-cycle 250 / 200 / 150 / 110 / 100 / 90 kHz (JP 100 kHz channel-spacing-aware). The width also decides how much stereo survives (the measured separation per width is in [architecture.md](architecture.md), "FM channel width and separation"); complex IF LPF on I/Q is a Blackman-windowed sinc FIR (linear phase, ~−74 dB stopband past cutoff). Replaced the earlier 8th-order Butterworth IIR, which only reached ~−24 dB at the narrowest cycle setting and let neighbour stations leak through the discriminator |
| AM/SW Bandwidth | ✅ (16th-order complex IF LPF on I/Q at half the channel width + 8th-order post-envelope LPF, **both** at half the width). The post-envelope filter used to be cut at the full channel width, which left the 4.5-9 kHz octave of a 9 kHz channel riding on the IF skirt alone — measured against SDR++ on 594 kHz that octave sat ~25 dB down where SDR++ was at −85. Halving it is worth 15 dB and is now in place. `Deck RX Solo` follows its own halving with a brick-wall FIR ([solo.md](solo.md#the-am-channel-filter)) that Node cannot afford, so above the transition Solo is still the quieter of the two |
| USB / LSB / CW | ✅ Weaver-method SSB demod (4th-order Butterworth audio LPF, ±f_off Q-flip for sideband select); CW = BFO direct-shift (default 700 Hz) + 4th-order Butterworth audio LPF at iqRate (anti-alias for the audio-rate decimation + audio band limit in one cascade). Sub-kHz display: when SSB/CW is the live demod, the 7-seg shows the floor kHz and the Hz remainder appears as a small `.XXX` next to the digit cluster |
| CW AGC | ✅ peak-follower normalisation of the BFO tone envelope. Setpoint 12000 (~37 % of Int16), max gain 5000, ~30 Hz attack / ~2 Hz decay so weak signals rise to a comfortable level without pumping during CW keying gaps. Mirrors AM Carrier AGC but with CW-specific time constants |
| Carrier AGC | ✅ (port of SDR++ `dsp::loop::AGC` + `dsp::demod::AM` CARRIER mode; tracks `\|IQ\|` with asymmetric attack/decay EWMA, applies gain to the complex IQ stream BEFORE envelope detection) |
| AGC Attack | ✅ (1–200, SDR++ slider convention = rate in 1/τ_seconds) |
| AGC Decay | ✅ (1–20) |
| AM Synchronous detection | ✅ 2nd-order PLL locks to the AM carrier (loop wn = 150 Hz, fast pull-in / minimal audio-band tracking); replaces envelope detection when AM Sync is ON; suppresses selective fading distortion. Lock gate mutes audio when the PLL loses lock; retune adds a 200 ms output mute (both VFO smooth and preset-jump) plus an 8 ms fade ramp at every mute boundary, so the PLL pull-in transient and the naudiodon-queue boundary amplitude step both stay inaudible |
| FM Stereo PLL (true phase lock) | ✅ (2nd-order Costas-style PLL locks VCO to 19 kHz pilot, loop bandwidth ≈ 50 Hz, damping = 1/√2, hysteretic lock detection so weak/intermittent pilots don't flap; STEREO badge shown only while pilot-locked AND user has stereo option enabled). 8th-order Butterworth audio LPF (4 cascaded biquads) at 15 kHz on both L+R and L−R recovery paths kills the 19 kHz pilot residue and 23-53 kHz DSB-SC subcarrier so they never reach the DAC. The 38 kHz reference is built from the phase the pilot was measured against rather than from the phase the loop has already advanced — one sample is 15° at 19 kHz on a 456 kHz stream, doubled to 30° at 38 kHz, which scaled L−R by cos 30°. It is also the **sine** of that doubled phase (`−2·sinV·cosV`), which the standard requires and which this decoder got wrong until 2026-09-12: `cos(2·phase)` is in quadrature with a real broadcast's subcarrier, so the coherent L−R was zero and every station came out mono. Separation on a standard-compliant composite: 0.0 dB before, 48 dB after. |
| Per-mode RF Gain (AM / FM separate) | ✅ (live-applied, debounced, pop-suppressed; sensitivity only — since 0ee600c it no longer doubles as a post-demod audio attenuator on FM, loudness is the Volume dial's) |
| Automatic RF gain per station | ✅ on landing on a station the plugin tries a handful of gain indices (coarse 0 6 12 18 24 29 on the V4, 0 2 4 6 8 on the HF+, lowest first and no higher than the step where the climb below stops, or the first step that overloads once a station has shown — a higher gain cannot change the choice — then the midpoints either side of the winner; on the V4 a medium-wave station takes three to five steps instead of seven or eight), reads the signal (the carrier for AM / DSB / CW, the channel mean otherwise) and the floor (median bin outside the channel) from one spectrum at each, and among the gains whose IQ peak stays at or below -6 dBFS climbs from the lowest, stopping at the first step where the floor rises by half the signal's rise or more, or the signal stops rising — from there the noise is the antenna's, and more gain only lifts the floor (the earlier rule, the lowest gain within 1 dB of the best C/N, chose 24-26 on medium wave where 6-12 did as well: one 60 ms read of an AM channel moves by decibels with the programme). The -6 dBFS line is there because C/N peaks on the step just under overload, which left the strong wide-FM stations 0.3-1.7 dB from full scale. When no gain shows a station (best C/N under 6 dB) nothing is filed and the band's gain is used. The result is remembered per receiver, channel and mode in `data/gain-memory.json`, so a station already heard comes back on its own gain with no search — for an hour: reception moves (medium wave between day and night, fading), so a remembered auto gain older than that, or one filed before this rule (it carries no measurement time), is searched again on the next landing. A gain that arrives by sync from another app is measured once on this one. With auto gain on, turning the Gain row is for the moment only; the Combo dial's **GSave** row (PUSH) keeps the gain in force as that station's own — a saved gain is applied on every visit, auto or not, and never searched over — and a long PUSH drops it (auto searches again). The **AutoG** row (PUSH) turns auto gain on and off. With auto gain off, the Gain row files the band's gain as before. A preset jump searches at once, muted from the switch (0.4-1 s on the V4's medium wave, up to 1.5 s for a weak FM station that needs a high gain); a VFO retune waits for 1 s of dwell. The spectrum (FFT dials and the feed to Deck RX.app) holds its last frame while the search steps the gain and for 250 ms after, rather than swinging with each test step. On by default; `autoGain: false` in `config.json` or `/autogain?auto=0` turns it off. |
| Master OFF releases the device | ✅ the Tune dial's 2 s long press tears the SpyServer connection down, and the socket goes first — `stopAudio()` used to be awaited ahead of it, so one rejection there left the receiver reading OFF everywhere while still holding the radio away from everything else on the machine. While OFF nothing dials out: `scheduleReconnect` returns early and `connect()` stays offline. The Tune LCD shows `-----` for the frequency, the same as a dropped link, with the header saying which of the two it is (`OFF` or `LINK`) |
| Shared device, control regained | ✅ SpyServer gives control to the first client and drops the others' retunes without a word; when that client leaves, whoever is left is promoted. The plugin acts on that edge — it keeps the frequency it was told to be on through every refusal and re-issues it the moment it may, logging `control regained — retuning to <hz>`. Without it the receiver sat on the band the departed client had left the device on, indistinguishable from a dead radio. While control is elsewhere the Tune dial's header reads **LISTEN ONLY** in place of the station name, so "the dial does nothing" has somewhere to be read |
| Frequency / mode persistence | ✅ debounced 500 ms write to `config.json`; on startup the stored freq + demod mode + tune step + per-mode tune step are restored before the first IQ packet. The restored freq wins over the Tune dial's connect-time preset seed (the seed runs only on a true first start, or when the stored freq isn't receivable on the connected device); the dial reconciles its preset slot onto the matching preset so the display shows the station actually playing |
| VFO step is per-mode | ✅ each demod mode (WFM / NFM / AM / USB / LSB / CW) remembers its last-used step value, so WFM 100 kHz / AM 9 kHz / SSB 100 Hz round-trip without manual re-selection |
| Preset / Step dial row | ✅ shared `Preset/Step` row: short PUSH enters edit (rotate wraps the step list), 1 s long PUSH toggles Preset ↔ VFO. Single row, two distinct controls |
| IFNR (IF Noise Reduction) | ✅ FM/NFM only (SDR++ FMIF tracking-filter port) |
| Auto station-name lookup | ✅ **Japan-area only** for the JP DB — region-switchable from the Tune dial PI across all 8 regions (関東 / 北海道 / 東北 / 東海 / 近畿 / 中国 / 九州 / 沖縄): 関東 + 沖縄 cover AM / FM / CFM together, the other 6 regions cover commercial FM via the 全国 FM 一覧 source; region-tagged manual overrides supported; the EIBI SW DB covers international shortwave (day / time / spur-aware); in-PI `Update Now` for both |
| Preset list | ✅ records come solely from the deck-rx-owned `data/presets.json` (the SDR++ `frequency_manager_config.json` mirror); the dial render-time station name is enriched from the JP DB / callsign DB for the active region but the preset *count* stays bound to the SDR++ file. PI button `Import bookmarks` re-syncs on demand (frequency-keyed dedup — re-importing collapses any pre-existing duplicate-frequency entries, preferring the JP DB CJK name); optional `Auto-sync on startup` checkbox runs the import once at every plugin launch |
| FFT Display dial | ✅ full-width 200×100 LCD encoder action showing the live IQ spectrum centered on the VFO. SDR++-style colour palette, configurable frame rate (1–120 fps) / smoothing factor / FFT size (256–65536; IQ kept across SpyServer packets, transform paced to the frame rate) / dB floor & ceiling via the PI. Dial rotate = zoom on the active axis (H = horizontal span, 26 step ladder 1×–32×; V = vertical dB range, 12 step ladder 0.4×–2.0×), long-press toggles between H and V mode, short-press resets the active axis. Pixel→bin map switches between max-hold (≥1 bin/pixel, peak preserving) and linear-interp (<1 bin/pixel, smooths the comb that high zoom would otherwise produce) |
| FFT Display dial (LCDX2) | ✅ companion action that adds an LCDX1 ↔ LCDX2 mode switch — place 2 of these on adjacent dials in the same row to span one continuous spectrum across both LCDs (no inner border drawn on the seam). LCDX2 Wide doubles the visible bandwidth (clamped to the IQ rate); LCDX2 Detail keeps the bandwidth but doubles per-Hz pixel density. PI dropdown selects single / wide / detail. Mutual-pairing check — 3-in-a-row makes all three fall back to single. Short LCD tap cycles LCDX1 / Wide / Detail; long LCD tap cycles fftSize forward (256/512/…/16384/32768/65536) — IQ samples are kept across SpyServer chunks and the transform is paced to the frame rate, so the larger sizes still drive an FFT each frame without a transform on every packet. All PI settings (dB floor/ceil, fps, smoothing, fftSize, lcdMode) auto-sync between paired panels. Bottom-right corner shows current `N<size>` for confirmation |
| FFT (LCDX2) control Button | ✅ companion key action for the LCDX2 dial — drives mode / fftSize / zoom / axis from a button when the paired LCDs are full of spectrum and on-LCD operation hints are obscured. Single PI dropdown picks the operation (cycle LCD mode, cycle FFT size, zoom in / out, reset H or V zoom, toggle H↔V axis); button title reflects the current dial state via an internal event bus (`Mode\nWide`, `FFT\nN2048`, `Axis\nH`, …). Place the same action multiple times to wire several buttons, each on a different op. |
| Volume Button | ✅ companion key action for the Volume dial — Vol Up / Vol Down / Mute toggle as buttons, useful on dial-less devices (Stream Deck XL) or when dial space is taken by FFT / LCDX2. **Hold-to-repeat**: recursive `setTimeout` loop guarded by an `isPressed` flag fires the first step immediately, then continues at ~12 steps/sec until released; auto-stops on min / max. **C-curve step** (low volume = big step, high = fine, GAMMA=1.5) ports the feel of a hardware volume knob — same pattern used in the standalone `stream-deck-volume` plugin. Mute toggles once per press (no repeat). Title shows live volume `%` and an `(M)` tag while muted. |
| Audio sink | ✅ Local output via `naudiodon` (PortAudio → CoreAudio HAL); optional icecast publish path (ffmpeg + MP3 + icecast SOURCE) auto-selected from `cfg.ffmpeg.mode`. Native bindings (`naudiodon`, `deck-rx-asrc`, `segfault-handler`) need an ABI-matched rebuild against the Stream Deck app's bundled Node — run `npm run rebuild-native` once after `npm install`. See [Audio path (long-running stability)](#audio-path-long-running-stability) for the libsamplerate ASRC + drift-compensation details. |
| Output loudness leveling | ✅ Single output stage (`src/audioLeveling.ts`) applied to the final PCM before the sink, so it covers **both** the naudiodon and icecast paths. **(1)** Static per-band makeup gains (`MODE_MAKEUP`, overridable per host via `cfg.audioMakeup`, e.g. `{"1": 8}` to bring WFM down) lift each demod mode to a common loudness — WFM/NFM/SSB are raw fixed-gain, AM/CW are demod-AGC'd to different setpoints, so without this the bands jump in level and deck-rx is much quieter than other apps. This is the **default** leveller: fixed per-band gain, **no dynamic motion / no pumping**. **(2)** An adaptive output AGC is **opt-in** (`cfg.audioLeveling: true`, default off) for also tracking within-band signal-strength changes — off by default because its dynamic level-riding is audible. **(3)** A soft-knee tanh limiter is an instantaneous peak ceiling so the static gain can run hot near full-scale without hard-clip distortion (peak-only, no breathing). `cfg.audioGain` (default `1.0`, clamped `0.1..4`) is a master trim on top of the makeup; the Volume dial (0–100%) attenuates further. Independent of RF / demod gain. The FM detectors' gains (`WFM_GAIN` / `WFM_STEREO_GAIN` / `NFM_GAIN`) are scaled by `iqRate / 456 kHz` (`fmOutputScale`), because the discriminator's output is the phase step per IQ sample: without it FM got louder at lower IQ rates (6-8 dB over AM at 228 kHz) and the makeup, set at 456 kHz, only held there. Unit-tested in `test/audioLeveling.test.ts` and `test/audioLevels.test.ts`. |
| External knob control | ✅ loopback HTTP endpoint on `127.0.0.1:8771` (`src/controlServer.ts`) so a hardware knob can tune, ride volume, mute, power and step presets on the receiver alongside the Stream Deck+ dials. Frequency stepping goes through the same `nextFreqForTicks()` the Tune dial uses and preset stepping through the same `nextPresetSlot()`, so the knob honours the active tune step, the device's receivable bands and the dial's preset-skipping rules. See [External knob control](#external-knob-control-http). |
| Native receiver app | ✅ `native-app/` builds two bundles from one source tree. `Deck RX.app` is a front-end over the plugin's receiver — preset table, live spectrum + waterfall, station / frequency / mode readout, S/N meters and a transport row — and the focus target a Stream Deck profile binds to, so the deck switches profile when the app comes to the front. `Deck RX Solo.app` is the same window with a receiver of its own. |
| iPadOS receiver | ✅ `native-app/build-ios.sh` builds the same sources for iPad, and the tablet receives on its own: SpyServer client, demodulators and audio all run there. The display is not a UIKit rewrite: `SpectrumView`, `FreqView` and `SignalMeter` are one file each, with the platform seams — view and font types, how a redraw is asked for, the drawing context, pointer versus touch — in `Platform.swift`. Spectrum and waterfall with station labels and a draggable split, seven-segment readout tuned by tapping a digit, preset list grouped by band, band jump, tune steps, mode, mute, S/N meters, a display rail (zoom, waterfall depth, dB ceiling and floor) and an options sheet holding the live demod's own settings. Installing on a device needs a development certificate and a provisioning profile; the script says what is missing and how. See [iPadOS receiver](ipad.md). |
| Standalone receiver | ✅ `Deck RX Solo.app` connects to SpyServer itself and needs no plugin, no Node and no native modules: SpyServer client, all six demods with FM stereo, audio, station names, presets, SDR++ import and the control endpoint are all in the app. Universal binary, macOS 12+ — verified on a 2015 Intel MacBook Air. Copy the `.app` and clear its quarantine attribute. See [Standalone receiver](solo.md). |
| Headless receiver | ✅ `bin/headless.js` runs the whole signal path — SpyServer client, demodulator, audio chain, control endpoint, status feed — with no Stream Deck involved. The core logs through `src/log.ts` instead of the SDK, so the plugin and the headless process share every module. Run it with the Node the native modules were built against. |
| Spectrum feed | ✅ binary FFT frames over a Unix socket (`/tmp/deck-rx-spectrum.sock`, `src/spectrumFeed.ts`) for a native front-end. Computes nothing while nobody is connected, and drops frames for a reader that falls behind rather than queueing them. See [Spectrum feed](native-app.md#spectrum-feed-native-front-end). |

## Audio path (long-running stability)

The local-output side of deck-rx took several iterations to make rock-solid over 12 h+ sessions. The short story: two free-running crystals (the SDR host's ADC clock vs. the local CoreAudio output device's DAC clock) drift ±10 to ±100 ppm apart, and any naive fixed-rate path either lets the PortAudio queue creep into multi-second delay or starves it into click/buzz. v3 ASRC (commit `0034b51`) closed the loop.

### The drift problem

- **Writer**: SpyServer streams INT16 IQ paced by the receiver's crystal (Airspy HF+ Discovery ⇒ 768 ksps), demodulated to PCM at e.g. 114 kHz (FM) / 24 kHz (AM) by the deck-rx demod chain.
- **Reader**: macOS pulls PCM from the PortAudio buffer paced by the output device's own crystal (e.g. a USB DAC at 96 kHz native).
- Over hours these crystals walk apart. Even 10 ppm = 1 sample per 100 000 frames = ~1 s of accumulated queue drift every ~3 h at 96 kHz. Audible delay creep was already noticeable inside a single soak.

### v3 architecture (current)

```
SpyServer IQ ─ demod ─ pre-ASRC LPF ─ libsamplerate ASRC ─ naudiodon (96 kHz native) ─ CoreAudio HAL
                       (4-stage biquad,                    ratio = deviceRate/srcRate ± 1 ppm
                        kills > 22 kHz)                    closed-loop on writableLength
```

- **Device-native rate open**: `naudiodon.AudioIO` is opened at the output device's `defaultSampleRate` (e.g. 96 kHz), not at the demod's source rate. This bypasses CoreAudio's internal resampler entirely — the resampling now happens in our ASRC with a knob we control.
- **libsamplerate ASRC** (`native/samplerate`, `deck-rx-asrc` native addon): `SincFastest` quality, channels=2, ratio = `deviceRate / srcRate` baseline (e.g. 96000 / 114000 ≈ 0.8421). Implemented as a small N-API wrapper over libsamplerate so the resampler runs in-process with zero JS bridging cost per sample.
- **Closed-loop ratio control** (`src/AudioOutput.ts::updateAsrcRatio`): every N tunes, sample PortAudio's `writableLength` (bytes still in the JS Writable backlog), EMA-smooth, and nudge the ratio ±5 ppm to keep the water level inside a 6000 ± 1500 byte band. A 1 ppm "restore" pull biases the ratio back toward `baseRatio` whenever the EMA is in-band, so the loop doesn't park itself off-axis.
- **Reader-stall absorb + clean resync** (`NaudiodonOutput.write`): a CoreAudio overload — a sibling realtime client on the same output device (RME DigiCheck NG, Rogue Amoeba ARK / Audio Hijack, …) blowing its IO deadline, logged as `HALS_OverloadMessage: Overload possibly due to client timeout` — stalls our device reader for a few hundred ms. The writer keeps producing, so the JS Writable backlog spikes. Two-stage response: (1) **absorb** the backlog up to `RESYNC_HIGH` (16384×16 ≈ 680 ms) with zero drops — long enough to ride out the measured ~250–630 ms stalls, after which the queue refills and the slow ASRC loop trims it back; (2) past `RESYNC_HIGH` (stacked stalls / a pathologically long one) do **one clean resync** — skip writes until the backlog drains to `RESYNC_LOW` (16384 ≈ 43 ms), then reset the resampler + control loop and resume, so the worst case is a single short gap instead of hundreds of per-packet drops scattered over tens of seconds with the ratio railed to its floor. The icecast publish path (`FfmpegOutput.write`) keeps the simpler `OVERFLOW_DROP` guard — it drops the current PCM buffer once the ffmpeg-stdin pipe backlog exceeds 1 MiB, so a stalled icecast sink (network blip / server down) can't grow the heap without bound while ffmpeg auto-respawns.
- **Pre-ASRC LPF**: a 4-stage cascaded biquad LPF runs on the L/R PCM *before* the resampler so any residual energy above 22 kHz can't alias when the ratio < 1 produces a slightly lower output rate.

### Pop / click suppression at retune

- **200 ms output mute** around every preset jump / VFO smooth-retune (was 100 ms — extended because the AM-Sync PLL needs the longer window to pull in cleanly).
- **8 ms fade ramp** at every mute boundary so neither the PLL transient nor the naudiodon queue boundary amplitude step is audible.
- **maxQueue = 8**: 8 PortAudio buffers of cushion at the device rate. An earlier build tried 4 to shave the user-visible retune latency (leaning on the ASRC for drift), but 8 is kept — the extra device-side slack lets a brief CoreAudio reader stall ride through before the JS-side reader-stall absorb (above) has to engage. The ASRC keeps the backlog centred either way.
- **Mute relay**: the demod-side mute flag is forwarded to `AudioOutput.write(pcm, muted)` so the ratio loop knows to skip its water-level observation during the deliberately-empty period — otherwise the loop would mistake the silence for an underrun and chase it.

### What we tried first (and what broke)

| Attempt | Setting | Result over 12 h |
|---|---|---|
| v0 (fixed-rate, single rate) | naudiodon opened at srcRate, no ASRC | Multi-second delay creep, eventually audible echo |
| v1 | `maxQueue 8→4`, fade ramp, AM mute 100→200 ms | Pops fixed at retune. But ~5 s delay still crept in over 6 h |
| v2 (aggressive ratio control without device-native) | STEP `5e-5`/tune, narrow band, no LPF | Delay eliminated, then underrun after ~12 h (ratio parked at 0.992400 in the dead-zone, started starving) |
| **v3 (current)** | Device-native rate + libsamplerate ASRC + 5e-6 STEP + 1e-6 restore pull | 24 h continuous AM preset cycle (594/693/810/954/1134 kHz) + FM with no pop / no buzz / no delay creep |

### Operational traps surfaced during development

These weren't audio-path bugs per se, but they masqueraded as one for several sessions:

- **Phantom SpyServer client from a second host's Stream Deck App**: any machine with the deck-rx plugin symlink will auto-connect to the configured SpyServer the moment the Stream Deck App is foreground-launched (or stays running headlessly). That second client contends for device control. Symptom: preset rotation arrives at the dial's 7-seg display but the audio stays on the previous frequency. Fix: quit the Stream Deck app on the other Mac. Any other Mac that ever had deck-rx installed is suspect.
- **Airspy HF+ has two SMA inputs**: HF 0.5–31 MHz and VHF 60–260 MHz. A misplaced antenna will make AM (or FM) completely silent with all the right diagnostics still passing on the other band. Quickest disambiguation: `airspyhf_rx -f 0.594 -m off -r /tmp/x.iq` from the SpyServer host bypasses the entire deck-rx stack in 30 s.
- **`writableLength` is bytes, not frames**: easy to misread when porting from PortAudio C examples that talk in frames. 16384 bytes at 16-bit stereo = 4096 frames = ~43 ms at 96 kHz. The thresholds in `updateAsrcRatio`, the `RESYNC_HIGH` / `RESYNC_LOW` reader-stall constants, and the icecast path's `OVERFLOW_DROP` are byte-counts on purpose, matching what `naudiodon` exposes.

### Reproducing the soak test

```sh
touch /tmp/deck-rx-audio-record         # enable the writer that drops 30 s of PCM
                                        # to /tmp/deck-rx-AM-<freq>.wav per preset
# In the Stream Deck +, cycle AM presets (594 / 693 / 810 / 954 / 1134) and let
# the receiver run continuously overnight.
ps -p $(cat /tmp/deck-rx.pid) -o etime,%cpu,rss   # process should still be < 200 MB after 24 h
sox /tmp/deck-rx-AM-594000.wav -n stat 2>&1       # rough spectral sanity check
```

## Presets on several devices

Optional, and off until it is asked for. The plugin keeps its presets and
per-station gains in its own files and needs nothing else to run. If you use
more than one deck-rx receiver — the plugin, Solo on another Mac, the iPad —
a small **sync hub** on any always-on Mac keeps those lists the same on all of
them: set `"syncHubs": "host"` in `config.json` and restart the plugin. With it empty, or the hub switched off or out of reach,
the plugin works exactly as it does alone; an edit made meanwhile goes up the next
time the hub answers. What the hub is, how to run one and what it carries:
[Sync](sync.md).

## Antenna per preset

Optional. With a remote-controlled antenna switch, a preset can name the
antenna its station is received on: set `"antselHosts": "host"` (and
`"antselDefault"`, the input for presets with none) in `config.json`, then pick
a station in the Tune dial's settings and its **Antenna**. Choosing the preset
from the dial, a preset key or the knob switches to it. See
[Antenna selector](antenna-selector.md).

## External knob control (HTTP)

The plugin listens on `127.0.0.1:8771` so an external hardware knob can drive the
receiver without a Stream Deck+ dial. It is bound to loopback with no auth —
the same trust level as any other local-only helper endpoint on this machine.
Sandboxed test instances (`DECK_RX_CONFIG_PATH`) keep it disabled unless
`DECK_RX_CONTROL_PORT` opts them in on a port of their own, so a test plugin can
never answer the knob in the running receiver's place.

| Endpoint | Effect |
|---|---|
| `GET /health` | `{"ok":true,"freq":<hz>,"volume":<0-1>,"muted":<bool>,"enabled":<bool>,"host":"<server>","port":<n>,"source":"spyserver"\|"rtltcp"}` — which receiver, not just whether one is on |
| `GET /tune?ticks=<±n>` | Relative tune, `n` × the receiver's current tune step, snapped to a receivable band |
| `GET /tune?hz=<n>` | Absolute tune (also band-snapped) |
| `GET /volume?d=<±n>` | Relative volume, 2 % per tick, clamped to 0–100 % |
| `GET /mute?toggle=1` | Flip mute |
| `GET /power?toggle=1` | Master ON/OFF — same as the Tune dial's long press |
| `GET /preset?d=<±1>` | Step the preset list one slot, skipping presets the connected device can't receive. `409` when there is nothing to land on (empty list / none receivable), so a dead control path isn't silently reported as success |
| `GET /autogain[?auto=0\|1][&research=1][&save=1][&clear=1]` | Read or switch the automatic per-station RF gain. `research=1` forgets the gain remembered for the station being heard and searches again; `save=1` keeps the gain in force as the station's own (the Combo dial's GSave PUSH); `clear=1` drops it (GSave long PUSH). `409` with no receiver connected. Answers `{"auto":<bool>,"station":"saved"\|"auto"\|null}` |
| `GET /mode[?m=<0-7>]` | Read or set the demod mode. A preset carries a mode with it, so a front-end that can only set a frequency lands on an FM channel while still demodulating AM — silence, not a station |
| `GET /receiver[?set=<name>&value=<v>][&action=importSdrpp]` | Receiver-wide settings: tune mode, JP region, audio device, output mode, SDR++ auto-sync, and the bookmark import as an action. Reports the region list and the machine's real audio devices, so a front-end never carries its own copy of either |
| `GET /options[?set=<name>&value=<v>]` | Read the demod's own settings (FM / AM / SSB groups plus RF gain), or change one by name — `fm.stereo`, `am.sync`, `ssb.bandwidth`, `gain`. Always answers with everything in force. Also `autoGain` (on/off) and `gainSave` (1 saves the station's gain, 0 drops it), and the answer carries `autoGain: {auto, station}` for a panel's rows. `gain` is one control over two stored values: it writes `amGain` in AM and `fmGain` in every other mode, which is the split the audio path itself makes — SSB and CW ride the FM value, so a gain set while listening to either has to move that one. The value is filed under the band being listened to (mw / hf / vhf), so it comes back when that band does |
| `GET /stations[?from=&to=]` | Broadcaster names for the frequencies a front-end labels on its spectrum, resolved through the same JP DB lookup that names the station in the header |
| `GET /volume?v=<0-1>` | Absolute volume — what a click on a volume bar means; `d=` stays for stepping |
| `GET /step[?hz=&d=±1]` | Read, set or cycle the VFO step. Answers with the step in force plus the ladder it cycles, so a front-end builds its menu from the receiver rather than hard-coding one |
| `GET /iq[?offset=<n>]` | The IQ width. Without a parameter, the menu: `{choices:[{offset,rateHz}], currentHz, chosen}` — the connected receiver's maximum halved, no wider than 1 MHz and no narrower than 100 kHz (the V4 over SpyServer: 600 / 300 / 150 kHz; the HF+: 912 / 456 / 228 / 114 kHz). `offset=` picks a line: filed in that receiver's profile, and the stream restarted when the rate moves. A width narrower than the mode needs stays on file and is overridden for that mode (WFM needs 200 kHz). `409` with no receiver, or for an offset not on the menu. The Tune dial's PI has the same menu as its **IQ rate** row, and Deck RX.app's IQ menu uses this endpoint; the status feed carries the menu as `iqChoices` |
| `GET /spectrum[?fft=&fps=&avg=]` | Read or change the spectrum feed's FFT size, framerate and averaging. Always answers with the values in force, clamped, so a caller never has to guess how its request was adjusted |

`/preset` and `/step` cover the knob's press-and-turn slots; `/step` is also what
lets a front-end fix a step too coarse for the band in use. Every applied request also triggers a dial re-render, so the
Stream Deck+ LCD follows a knob-driven retune instead of showing a stale
frequency — in preset mode too, where the dial switches to drawing the live
frequency once the knob walks the receiver off the selected preset, and adopts
another preset's slot when a retune lands exactly on it.

Any program that can make an HTTP request can be the client — a USB knob's
daemon, a script, a shortcut. deck-rx only publishes the endpoint; no client is
part of this repository.

## Headless receiver

The plugin is one front-end over the core, not the core itself. `bin/headless.js`
starts the same modules from a plain Node process:

```sh
"$HOME/Library/Application Support/com.elgato.StreamDeck/NodeJS/<version>/node" \
  com.hogehoge.deck-rx.sdPlugin/bin/headless.js
```

Use that Node (or whichever one `npm run rebuild-native` targeted) — `naudiodon`
and `deck-rx-asrc` are ABI-bound to it. The headless bundle sits next to the
plugin bundle so `config.json`, the preset store and the station DBs resolve to
the same files.

Only ONE of {plugin, headless} should own the receiver at a time: they would
otherwise both open the audio device and both try to answer on the control port.
The second one to start logs the clash and runs without a control endpoint.
`DECK_RX_HEADLESS_PID_FILE`, `DECK_RX_CONTROL_PORT`, `DECK_RX_STATUS_PATH` and
`DECK_RX_SPECTRUM_SOCKET` move it out of the way when both must run.
