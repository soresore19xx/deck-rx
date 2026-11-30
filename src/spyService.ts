import { log } from './log.js';
import {
  SpyClient, DeviceInfo, SyncInfo, IQPacket,
  SETTING_IQ_FORMAT, SETTING_IQ_FREQUENCY, SETTING_IQ_DECIMATION,
  SETTING_STREAMING_MODE, SETTING_GAIN, SETTING_IQ_DIGITAL_GAIN, SETTING_STREAMING_ENABLED,
  STREAM_MODE_IQ_ONLY, STREAM_FORMAT_INT16,
  computeDigitalGain,
} from './SpyClient.js';
import { RtlTcpClient } from './RtlTcpClient.js';
import {
  asIQSource, defaultPort, switchSource, fileAddress,
  type IQClient, type IQSource, type ServerAddress, type SourceAddrs,
} from './iqClient.js';
import {
  resolveDeviceSettings, adoptDeviceSettings, mergeProfileIntoConfig, deviceKey, iqChoices, iqRateFor,
  gainBand, withBandGain, RX_MODE, type DeviceProfile, type GainBand, type GainScope,
} from './deviceSettings.js';
import {
  Demodulator, AM_AGC_OFF_SCALE, SSB_GAIN, CW_GAIN,
  WFM_GAIN, WFM_STEREO_GAIN, NFM_GAIN, fmOutputScale,
} from './demodulator.js';
import { OutputLeveler, MODE_MAKEUP, softLimit, DEFAULT_LEVELER_CFG } from './audioLeveling.js';
import { Ifnr } from './ifnr.js';
import { AutoNotch } from './autoNotch.js';
import { IqNr, DemodMode } from './iqnr.js';
import { Channelizer, ChannelPlan, channelPlan } from './channel.js';
import { AudioOutput, FfmpegOutput, FileOutput, NaudiodonOutput, OutputErrorTag } from './AudioOutput.js';
import { readFile, writeFile, rename, stat } from 'fs/promises';
import { join } from 'path';
import { clearEibiCache, eibiEntryCount, getEibiPath, parseEibiText } from './eibi.js';
import {
  clearJpStationsCache, getJpStationsPath,
  jpStationCountAuto, jpStationCountForRegion, jpStationCountManual,
  isJpRegion,
  type JpRegion, type JpStation,
} from './japanStations.js';
import { scrapeJpStations } from './japanStationsScraper.js';
import { FftPipeline } from './fft.js';
import {
  measureChannel, nextGainToMeasure, channelLevels, pickGain, gainMemoryKey, type GainResult,
} from './gainSearch.js';
import { recallGain, rememberGain, forgetGain, saveGain, gainSource, autoGainFresh } from './gainMemory.js';

declare const __dirname: string;
// CONFIG_PATH defaults to the bundled config.json (sibling of bin/) for the
// production plugin instance. Overridable via DECK_RX_CONFIG_PATH so the
// integration-test harness can point at a sandboxed config without touching
// the user-edited production config.
const CONFIG_PATH = process.env.DECK_RX_CONFIG_PATH ?? join(__dirname, '..', 'config.json');

// Automatic RF gain (gainSearch.ts). A station is searched once it has been
// sat on for GAIN_DWELL_MS (VFO) or GAIN_JUMP_DELAY_MS (preset jump). Each
// step waits until the whole-band packet power jumps by GAIN_STEP_DB (at most
// GAIN_SETTLE_MS, plus GAIN_AFTER_STEP_MS so the FFT window is all new
// samples), then averages spectra for GAIN_MEASURE_MS.
// The first cut waited a flat 150 ms and measured 120: 2.1 s of silence per
// station, too long (user, 2026-10-08).
const GAIN_DWELL_MS = 1000;      // VFO: the dial has stopped
const GAIN_JUMP_DELAY_MS = 150;  // preset / jump: the retune has reached the server
const GAIN_SETTLE_MS = 150;
const GAIN_AFTER_STEP_MS = 15;
const GAIN_STEP_DB = 1.5;        // packet power jump that says the new gain has landed
const GAIN_MEASURE_MS = 60;
const GAIN_SEARCH_FFT = 4096;
/** Spectrum held this long after a search ends: the final gain's settling
 *  (the same 250 ms sendLiveGain mutes the audio for). */
const SPECTRUM_HOLD_TAIL_MS = 250;

export type DeemphasisOpt = 'off' | '50us' | '75us';

export interface FMOptions {
  deemphasis: DeemphasisOpt;
  ifnr: boolean;
  highPass: boolean;
  lowPass: boolean;
  stereo: boolean;
  // IF passband total channel width (Hz). JP FM broadcast spacing is 100
  // kHz (76.0 / 76.1 / 76.2 …), so the cycle (BW_CYCLE_FM in the dial
  // actions) includes 100 kHz and 90 kHz — narrow enough to suppress
  // the immediate-adjacent station ~−50 dB with 8th-order Butterworth.
  // The width also sets how much stereo survives: truncating the FM spectrum
  // distorts the discriminator output, and that distortion lands in L-R as
  // crosstalk. Channel separation measured on a full-deviation broadcast MPX
  // (L+R and L-R at 45% each, pilot 10%, 75 kHz peak), 1 kHz tone in one
  // channel, native-app/Tests measures the same way:
  //   250000 = full Carson for 75 kHz deviation (2 x (75 + 53)), 62 dB
  //   200000 = SDR++ default WFM IF, 36 dB
  //   150000 = light tightening, 30 dB
  //   110000 = stereo-just-fits, decent adjacent rejection, 11 dB - the
  //            image is gone well before the subcarrier is
  //   100000 = matches one JP channel, mono only past this point
  //    90000 = aggressive adjacent rejection (~-50 dB at 100 kHz neighbour)
  bandwidth: number;
}

const DEFAULT_FM_OPTIONS: FMOptions = {
  deemphasis: '50us',
  ifnr: false,
  highPass: true,
  lowPass: true,
  stereo: false,
  // 250 kHz: full Carson for a broadcast, 2 x (75 kHz deviation + 53 kHz of
  // MPX) = 256. SDR++ defaults to 200 and this followed it, which cost 25 dB of
  // stereo separation on a real signal — measured on a 75 kHz deviation MPX,
  // 200 kHz gives 34.1 dB where 250 gives 59.2. Copying another receiver's
  // default is not the same as checking it against the signal being received.
  bandwidth: 250000,
};

export interface AMOptions {
  bandwidth: number;   // Hz, 0 = no limit
  carrierAgc: boolean;
  agcAttack: number;   // 0..1 (per-sample IIR factor) — larger = faster
  agcDecay: number;    // 0..1
  sync: boolean;       // PLL-based synchronous AM detection (DSB)
  autoNotch: boolean;  // cut steady tones: heterodyne whistles, mains hum (autoNotch.ts)
  nr: boolean;         // audio noise reduction, the hiss between words (ifnr.ts)
  nrDepth: number;     // dB, the most the NR turns a bin down (6 / 9 / 12 / 15)
}

const DEFAULT_AM_OPTIONS: AMOptions = {
  bandwidth: 9000,
  carrierAgc: true,
  // SDR++ slider convention (matches dsp::demod::AM init args). Value =
  // attack rate in 1/τ_seconds, range 1..200 for attack and 1..20 for decay.
  // The applyAMOptions() bridge converts rate → per-sample α via α = rate / fs
  // (where fs is the AGC sample rate, our audio rate after decimation).
  agcAttack: 50,
  agcDecay: 5,
  sync: false,
  // Off until asked for, as in OnAir: it also takes a held note out of music.
  autoNotch: false,
  // Off too: on a weak station it dulls the treble along with the hiss.
  nr: false,
  // What it was before it could be chosen. Shallower leaves more hiss between
  // words and more of the treble: the top of the voice band sits closest to
  // the noise, so that is where a deep cut costs.
  nrDepth: 15,
};

export interface SSBOptions {
  // Audio passband width after Weaver up-mix. With f_off = bandwidthHz/2 the
  // demod produces a 0..bandwidthHz audio band — typical SSB voice 2.4 kHz,
  // CW narrow 500 Hz. Range 250..3000.
  bandwidthHz: number;
  // CW BFO pitch — the audible frequency the unmodulated carrier is shifted
  // to. Range 400..900 Hz. Ignored for USB/LSB (those use bandwidthHz/2 as
  // their Weaver f_off instead).
  bfoPitchHz: number;
  // USB / LSB only (CW's wanted signal IS a steady tone). autoNotch.ts.
  autoNotch: boolean;
  // Audio noise reduction, USB / LSB / CW (ifnr.ts), and its depth in dB.
  nr: boolean;
  nrDepth: number;
  // USB / LSB AGC (demodulator.ts SSB_AGC_SET_POINT). CW has its own, always on.
  agc: boolean;
}

const DEFAULT_SSB_OPTIONS: SSBOptions = {
  bandwidthHz: 2400,
  bfoPitchHz: 700,
  autoNotch: false,
  nr: false,
  nrDepth: 15,
  // Off, as before it existed: turning it on changes how loud SSB is.
  agc: false,
};

interface Config {
  host: string;
  port: number;
  /// Which protocol `host:port` speaks. SpyServer unless said otherwise, so
  /// every config written before rtl_tcp existed keeps working untouched.
  /// An RTL-SDR such as the Blog V4 can be served by either: SpyServer, like
  /// the HF+, or rtl_tcp, which exposes more of the dongle's own controls.
  /// See src/RtlTcpClient.ts.
  source?: IQSource;
  enabled?: boolean;      // master ON/OFF (user-toggled via 2-second long press on the Tune dial)
  audioEnabled?: boolean;
  demodMode?: number;     // 0=NFM 1=WFM 2=AM (last-used)
  lastFrequency?: number; // Hz; restored at startup
  iqDecimation?: number;  // SpyServer SETTING_IQ_DECIMATION stage offset
  audioDecimate?: number; // software decimation: audioRate = iqRate / audioDecimate
  gain?: number;          // legacy single-gain field (migrated to amGain on first load)
  amGain?: number;        // RF gain index used while in AM mode
  fmGain?: number;        // RF gain index used while in NFM/WFM (and other non-AM)
  /// Per-receiver overrides, keyed `deviceType:deviceSerial`. The four fields
  /// above are offsets, divisors and indices rather than absolute values, so
  /// they do not survive a change of frontend — see src/deviceSettings.ts.
  devices?: Record<string, DeviceProfile>;
  naudiodon?: { deviceId?: number; deviceName?: string };
  // ffmpeg sub-object now configures the icecast publish path only.
  // `mode === 'icecast'` selects FfmpegOutput; otherwise local audio goes
  // through NaudiodonOutput.
  ffmpeg?: {
    mode?: 'local' | 'icecast';
    icecastUrl?: string;
    icecastPassword?: string;
    bitrate?: string;
  };
  fm?: Partial<FMOptions>;
  am?: Partial<AMOptions>;
  ssb?: Partial<SSBOptions>;
  volume?: number;
  // Master loudness trim multiplied on top of the per-band makeup (default
  // 1.0, clamped 0.1..4). Rides the whole output up/down without re-tuning
  // individual bands. Independent of RF/demod gain.
  audioGain?: number;
  // Per-mode STATIC makeup override, keyed on demod mode index
  // (0=NFM 1=WFM 2=AM 3=DSB 4=USB 5=CW 6=LSB 7=RAW). Merged over the built-in
  // MODE_MAKEUP defaults, so you can fine-tune one band's level by ear without
  // a rebuild, e.g. {"1": 8} to bring WFM down. See audioLeveling.ts.
  audioMakeup?: Record<number, number>;
  // Opt-in for the adaptive output AGC (default false). false → static per-band
  // makeup only (no dynamic level motion — the default). true → the AGC also
  // tracks within-band signal-strength changes (audible level-riding).
  audioLeveling?: boolean;
  /** Choose the RF gain per station automatically (gainSearch.ts). Default on. */
  autoGain?: boolean;
  /// Sync hub(s), comma-separated "host[:port]" (docs/sync.md). Empty or
  /// absent: no sync.
  syncHubs?: string;
  /// Antenna selector host(s), comma-separated "host[:port]", and the input
  /// a preset without one of its own selects (0: none). Read by
  /// antennaSelector.ts (docs/antenna-selector.md).
  antselHosts?: string;
  antselDefault?: number;
  muted?: boolean;
  tuneMode?: 'preset' | 'vfo';
  tuneStepHz?: number;
  // Per-demod-mode last-used step. Keyed on the numeric mode index
  // (0=NFM, 1=WFM, 2=AM, 4=USB, 5=CW, 6=LSB). Restored on setDemodMode
  // so each band sticks to its own step preference.
  tuneStepByMode?: Record<number, number>;
  jpRegion?: JpRegion;    // Active region for JP DB lookup + Update Now scrape target
  // When true, plugin runs importFromSdrpp() once at startup to merge any
  // new bookmarks the user added to SDR++ since the last sync. Off by
  // default — user opts in via the PI checkbox so we don't silently mutate
  // deck-rx's presets.json on boot.
  autoSyncSdrpp?: boolean;
}

type SyncListener     = (s: SyncInfo) => void;
type ConnectListener  = () => void;
type OptionsListener  = (o: FMOptions) => void;
type AMOptionsListener = (o: AMOptions) => void;
type SSBOptionsListener = (o: SSBOptions) => void;
type DeviceListener   = (d: DeviceInfo) => void;
type EnabledListener  = (enabled: boolean) => void;
type GainListener     = (gain: number, maxGain: number) => void;
type DemodModeListener = (mode: number) => void;
type AudioStateListener = (running: boolean, deviceName: string) => void;
type ConnectionStateListener = (connected: boolean) => void;
export type TuneMode = 'preset' | 'vfo';
type TuneModeListener = (mode: TuneMode) => void;
type TuneStepListener = (stepHz: number) => void;
// Step values exposed in the dial cycler (mirrors PI dial-tune Step menu).
// Kept as the union of every mode's candidate steps so the PI dropdown can
// stay static; the dial cycler picks the mode-specific subset instead.
export const TUNE_STEP_VALUES: number[] = [
  10, 50, 100, 500, 1000, 5000, 9000, 10000, 12500,
  25000, 50000, 100000, 200000, 500000, 1000000,
];

// Per-mode subsets — Combo Band-column Mode/Step row + Tune dial cycler use
// these so the user only spins through values that make sense for the
// current band:
//   WFM   broadcast FM (76–108 MHz, 100 kHz spacing in Japan)
//   NFM   VHF/UHF business + amateur (12.5/25 kHz typical)
//   AM    MW (9k JP/EU, 10k Americas) + SW (5k or 1k) + 100 Hz fine
//   USB/LSB  HF SSB voice (100–500 Hz fine, 1k coarse)
//   CW    HF CW QSO (10–100 Hz fine for zero-beat, 500/1k for sweeping)
const TUNE_STEP_WFM = [10000, 25000, 50000, 100000, 200000, 500000, 1000000];
const TUNE_STEP_NFM = [1000, 5000, 9000, 10000, 12500, 25000, 50000, 100000];
const TUNE_STEP_AM  = [100, 1000, 5000, 9000, 10000, 25000];
const TUNE_STEP_SSB = [50, 100, 500, 1000, 5000, 10000];
const TUNE_STEP_CW  = [10, 50, 100, 500, 1000];

/**
 * The broadcast band a frequency sits in, as far as tuning steps care.
 *
 * Step was remembered per demod mode, which cannot tell medium wave from
 * short wave — both are AM. Tuning across 1.6 MHz therefore carried MW's
 * 9 kHz onto the 49 m band, where the channels are 5 kHz apart, and every
 * step landed between two stations.
 */
export type StepBand = 'mw' | 'sw' | 'vhf';
export function stepBandFor(hz: number): StepBand {
  if (hz < 1_800_000) return 'mw';        // long wave and medium wave
  if (hz < 30_000_000) return 'sw';       // everything else on HF
  return 'vhf';
}

/**
 * The step a band is channelised on, for when nothing has been chosen yet.
 *
 *   WFM  Japanese and European FM broadcast sits on a 100 kHz raster. The
 *        list started at 10 kHz, so a fresh install crawled across the band
 *        ten presses per station.
 *   NFM  VHF/UHF business and amateur: 12.5 kHz is the common narrow raster.
 *   AM   9 kHz on medium wave (JP/EU), 5 kHz on the short-wave broadcast
 *        bands.
 *
 * SSB and CW have no channel raster — what is right there is whatever the
 * operator is chasing — but they still need somewhere to start, or the step
 * is whatever the last mode's value snaps to. With WFM now sitting at
 * 100 kHz, that snap put USB at the top of its list, 10 kHz, which is a step
 * that cannot land on a voice signal at all.
 */
export function defaultTuneStepFor(mode: number, hz: number): number | null {
  switch (mode) {
    case 1: return 100_000;                                     // WFM
    case 0: return 12_500;                                      // NFM
    case 2: return stepBandFor(hz) === 'sw' ? 5_000 : 9_000;    // AM
    case 4: case 6: return 1_000;                               // USB / LSB
    case 5: return 100;                                         // CW
    default: return null;
  }
}

/**
 * Key the remembered step is filed under. AM is split by band; everything
 * else is one raster per mode, so the mode alone says it.
 */
export function tuneStepKey(mode: number, hz: number): string {
  return mode === 2 ? `2:${stepBandFor(hz)}` : String(mode);
}

export function tuneStepValuesForMode(mode: number): number[] {
  switch (mode) {
    case 1:                return TUNE_STEP_WFM;
    case 0:                return TUNE_STEP_NFM;
    case 2:                return TUNE_STEP_AM;
    case 4: case 6:        return TUNE_STEP_SSB;     // USB / LSB
    case 5:                return TUNE_STEP_CW;
    default:               return TUNE_STEP_VALUES;  // unknown → full list
  }
}

// Snap an arbitrary step value into the closest entry of the given list.
// Used at mode-change time so the persisted step from a previous mode (e.g.
// 1 MHz from WFM) snaps into the new mode's neighbourhood (e.g. 25 kHz on
// AM) instead of leaving the user with a step the band can't use.
export function snapTuneStepToList(stepHz: number, list: number[]): number {
  if (list.length === 0) return stepHz;
  if (list.includes(stepHz)) return stepHz;
  let best = list[0], bestDelta = Math.abs(stepHz - list[0]);
  for (const v of list) {
    const d = Math.abs(stepHz - v);
    if (d < bestDelta) { best = v; bestDelta = d; }
  }
  return best;
}

class SpyService {
  private client: IQClient = new SpyClient();
  /// The protocol `client` speaks. Set from the config on every connect, so a
  /// source change in the PI takes effect on the reconnect that follows it.
  private clientSource: IQSource = 'spyserver';
  private connected = false;
  private connecting = false;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private syncListeners    = new Set<SyncListener>();
  private connectListeners = new Set<ConnectListener>();
  private optionsListeners = new Set<OptionsListener>();
  private amOptionsListeners = new Set<AMOptionsListener>();
  private ssbOptionsListeners = new Set<SSBOptionsListener>();
  private deviceListeners  = new Set<DeviceListener>();
  private volumeListeners  = new Set<(v: number, muted: boolean) => void>();
  private enabledListeners = new Set<EnabledListener>();
  // Force-render watch: dump-lcd.sh touches /tmp/deck-rx-lcd-force to ask
  // every currently-attached dial to re-render once (so panels without an
  // auto-render timer — AM Options, FM Options, Combo, etc — produce SVG
  // dumps without the user having to physically rotate each dial). The
  // watcher polls every 250 ms, fires all listeners once, then removes
  // the flag so it's edge-triggered.
  private forceRenderListeners = new Set<() => void>();
  private forceRenderTimer: ReturnType<typeof setInterval> | null = null;
  // IQ stream subscribers — the FFT Display dial taps the raw IQ packet
  // here instead of re-implementing the SpyClient handshake. Buffer is the
  // raw int16 IQ packet body; subscribers MUST process it synchronously
  // (or copy) since the buffer is reused by the SpyClient for the next
  // packet. iqRate / freq are the current SpyServer baseband rate and the
  // VFO center frequency at the time of the packet.
  private iqStreamListeners = new Set<(iq: Buffer, iqRate: number, freq: number) => void>();
  // Master ON/OFF: when false, connect()/scheduleReconnect() are no-ops and
  // any active connection is torn down. Default true (existing users keep
  // current behavior); persisted to config so toggle survives restarts.
  private enabled = true;
  // Active JP region for station-name lookup. Default 関東 keeps the pre-region
  // behaviour for users upgrading; persisted to config so a switch in PI
  // survives restart. Listeners (Tune dial) re-render their header when this
  // changes so the new region's lookup result shows up immediately.
  private jpActiveRegion: JpRegion = 'kanto';
  private autoSyncSdrpp = false;
  // Audio recording tap state.
  private audioTapFd: number | null = null;       // open file descriptor while recording
  private audioTapPath = '';                       // current WAV path
  private audioTapBytes = 0;                       // bytes of PCM data written (for header finalisation)
  private audioTapRate = 0;
  private audioTapChannels = 0;
  // Throttle the flag-existence check — fs.existsSync per IQ packet would
  // make 50+ syscalls/s. Sample at most every 500 ms.
  private audioTapLastCheck = 0;
  private jpRegionListeners = new Set<(r: JpRegion) => void>();
  private fmOptions: FMOptions = { ...DEFAULT_FM_OPTIONS };
  private amOptions: AMOptions = { ...DEFAULT_AM_OPTIONS };
  private ssbOptions: SSBOptions = { ...DEFAULT_SSB_OPTIONS };
  private host = '';
  private port = 0;

  /** A fresh client for the source in force. Callers hookClient() after. */
  private makeClient(): IQClient {
    return this.clientSource === 'rtltcp' ? new RtlTcpClient() : new SpyClient();
  }
  private volume = 1.0;   // 0..1.0 (1.0 = full leveled output; trims down from there)
  // Output-stage loudness leveling (see audioLeveling.ts). Layered: per-mode
  // makeup → output AGC → soft limiter, applied to the final PCM before
  // audioOutput.write() so it covers BOTH the naudiodon and icecast paths.
  // Brings every demod mode to a common target loudness (radio audio sits
  // well below 0 dBFS at unity, so deck-rx was much quieter than other apps),
  // independent of RF/demod gain.
  private leveler = new OutputLeveler();
  // Per-band STATIC makeup gains (cfg.audioMakeup overrides per mode). This is
  // the default leveller — fixed per-band gain, no dynamic motion.
  private modeMakeup: Record<number, number> = { ...MODE_MAKEUP };
  // Master trim multiplied on top of the makeup, both static and AGC modes
  // (cfg.audioGain, default 1.0). Whole output rides up/down without re-tuning
  // individual bands.
  private audioGain = 1.0;
  // Opt-in for the adaptive output AGC layer (cfg.audioLeveling, default
  // FALSE). Off → static makeup × audioGain × volume + limiter (no dynamic
  // level motion). On → the AGC additionally tracks signal-strength changes.
  private audioLeveling = false;
  /** cfg.autoGain — see gainSearch.ts. */
  private autoGainEnabled = true;
  private muted = false;
  /** Volume / mute came from disk; from then on memory is the truth. */
  private volumeHydrated = false;
  private _currentFreq = 0;

  private deviceInfo: DeviceInfo | null = null;
  private deviceInfoWaiters: Array<(info: DeviceInfo) => void> = [];
  private lastSync: SyncInfo | null = null;
  /** Whether this client may steer the device. False means another client
   *  connected first: retunes are accepted here and dropped by the server, so
   *  nothing works and nothing says why. Optimistic until the first sync says
   *  otherwise, which is the state a lone client is in. */
  private canControl = true;
  private controlListeners: Array<(can: boolean) => void> = [];

  private audioOutput: AudioOutput | null = null;
  private currentAudioDeviceName: string = '';
  private demod = new Demodulator();
  // IF-domain NR — operates on the complex IQ stream before demodulation.
  // The audio-domain Ifnr instances are kept around for potential A/B
  // comparison but currently disabled in the iqListener path.
  private iqnr = new IqNr();
  private ifnrL = new Ifnr();
  private ifnrR = new Ifnr();
  private autoNotch = new AutoNotch();
  private audioNrOn = false;
  private audioRunning = false;
  private iqListener: ((p: IQPacket) => void) | null = null;
  private currentIQRate = 0;
  private currentAudioRate = 0;
  private currentDemodMode = 1; // 0=NFM 1=WFM 2=AM
  private currentAudioDecimate = 1;
  // The channel stage (src/channel.ts): what the detectors run at, and how
  // the IQ gets there for the mode in force.
  private channelizer = new Channelizer();
  private chPlan: ChannelPlan | null = null;
  private currentChannelRate = 0;
  // RSSI tracking: smoothed RMS power (dBFS, gain-compensated)
  private rssiSmoothed = -120; // dBFS, very low default
  // SNR tracking: derived from instantaneous power variance
  // (mean²/variance is high for stable carriers, low for noise-dominated signals)
  private snrSmoothed = 0;     // dB
  private muteUntil = 0;  // ms epoch — output silence until this time
  // Tracks whether the previous PCM buffer was muted, so we can apply a
  // short fade-out on mute entry and fade-in on mute lift. Without ramps,
  // the旧freq → 0 and 0 → 新freq amplitude steps at the queue boundary
  // (naudiodon side, ~145 ms after the spyService mute window) play out
  // as audible ボツッ clicks, especially on AM where the resetForRetune'd
  // AGC has not yet re-converged to the new carrier level.
  private lastBufferMuted = false;
  // Live RF gain control — held separately for AM and non-AM (FM/NFM/etc)
  // because the strong-signal IMD problem on the AM band requires lower gain
  // than is comfortable on FM. undefined means "not yet hydrated" — set to
  // maxGainIndex when deviceInfo arrives. currentDecStage is captured from
  // the most recent startAudio so set*Gain() can recompute digital gain.
  private amGain: number | undefined = undefined;
  private fmGain: number | undefined = undefined;
  // The per-receiver profiles as last read or written, so a retune that
  // crosses a band can pick up that band's gains without a disk read.
  private devices: Record<string, DeviceProfile> | undefined = undefined;
  private maxGain = 0;
  private currentDecStage = 0;
  private amGainListeners = new Set<GainListener>();
  private fmGainListeners = new Set<GainListener>();
  private demodModeListeners = new Set<DemodModeListener>();
  private audioStateListeners = new Set<AudioStateListener>();
  private connectionStateListeners = new Set<ConnectionStateListener>();
  // Output health: true when the icecast publish ffmpeg has failed 3× in
  // quick succession (auth error / network unreachable). Cleared once a
  // spawn survives long enough or the user toggles back to local output.
  private audioOutputBroken = false;
  private audioOutputErrorTag: OutputErrorTag | null = null;
  private audioOutputBrokenListeners = new Set<(broken: boolean, tag: OutputErrorTag | null) => void>();
  // Tune dial mode + VFO step: global so the FM/AM Options panels can adjust
  // them without per-dial PI configuration. Replaces the previously per-dial
  // settings.mode / settings.stepHz.
  private tuneMode: TuneMode = 'preset';
  private tuneStepHz: number = 9000;
  // Last-used step, filed under tuneStepKey(): the mode, except on AM where
  // medium wave and short wave keep their own. setDemodMode and setFrequency
  // save the active step under the outgoing key and restore the incoming
  // one, so WFM → AM goes back to 9 kHz instead of clamping 100 kHz into
  // AM's nearest value, and MW → 49 m goes to 5 kHz instead of carrying 9.
  // Keys are strings; a config written before the AM split has a bare "2",
  // which is read as the medium-wave entry it was.
  private tuneStepByMode: Record<string, number> = {};
  private tuneModeListeners = new Set<TuneModeListener>();
  private tuneStepListeners = new Set<TuneStepListener>();
  // Debounced SpyServer apply for rapid dial rotations.
  private gainApplyTimer: ReturnType<typeof setTimeout> | null = null;
  private pendingGainScope: 'am' | 'fm' | null = null;

  get currentFreq(): number { return this._currentFreq; }

  /** Resolves once the initial config load has populated startup-only
   *  fields (autoSyncSdrpp, jpActiveRegion). Plugin entry awaits this
   *  before deciding whether to run importFromSdrpp() at startup. */
  readonly ready: Promise<void>;

  constructor() {
    this.hookClient();
    this.startForceRenderWatcher();
    // Eagerly hydrate config so flags like autoSyncSdrpp are available
    // BEFORE the first connect().
    this.ready = this.loadConfig().then((cfg) => {
      if (typeof cfg.autoSyncSdrpp === 'boolean') this.autoSyncSdrpp = cfg.autoSyncSdrpp;
      if (isJpRegion(cfg.jpRegion)) this.jpActiveRegion = cfg.jpRegion;
    }).catch(() => { /* missing / unreadable config — fine, defaults apply */ });
  }

  private startForceRenderWatcher(): void {
    const FLAG = '/tmp/deck-rx-lcd-force';
    let fs: typeof import('fs') | null = null;
    try { fs = require('fs'); } catch { /* harness without fs — skip */ }
    if (!fs) return;
    this.forceRenderTimer = setInterval(() => {
      try {
        if (!fs!.existsSync(FLAG)) return;
        try { fs!.unlinkSync(FLAG); } catch { /* race or perms — fine */ }
        this.notifyForceRender();
      } catch { /* swallow */ }
    }, 250);
  }

  /** Ask every subscribed dial to re-render from live service state. Used by
   *  the /tmp/deck-rx-lcd-force flag above and by the control server, whose
   *  retunes would otherwise leave action-cached values stale on the LCD. */
  notifyForceRender(): void {
    for (const fn of this.forceRenderListeners) {
      try { fn(); } catch { /* listener errors don't break others */ }
    }
  }

  subscribeForceRender(fn: () => void): void { this.forceRenderListeners.add(fn); }
  unsubscribeForceRender(fn: () => void): void { this.forceRenderListeners.delete(fn); }

  /** Subscribe to the raw IQ packet stream. Used by the FFT Display dial.
   *  Buffer is reused by SpyClient between packets — subscribers must
   *  process synchronously or copy what they need before returning. */
  subscribeIqStream(fn: (iq: Buffer, iqRate: number, freq: number) => void): void {
    this.iqStreamListeners.add(fn);
  }
  unsubscribeIqStream(fn: (iq: Buffer, iqRate: number, freq: number) => void): void {
    this.iqStreamListeners.delete(fn);
  }

  private hookClient(): void {
    this.client.on('deviceInfo', (info: DeviceInfo) => {
      this.deviceInfo = info;
      log.info(`[spyService] deviceInfo type=${info.deviceType} maxRate=${info.maxSampleRate} stages=${info.decimationStages} minDec=${info.minIQDecimation} maxGain=${info.maxGainIndex} forcedFmt=${info.forcedIQFormat}`);
      this.maxGain = info.maxGainIndex;
      // First-time hydration: if no persisted gain, default to max. Then clamp.
      if (this.amGain === undefined) this.amGain = info.maxGainIndex;
      if (this.fmGain === undefined) this.fmGain = info.maxGainIndex;
      this.amGain = Math.max(0, Math.min(this.maxGain, this.amGain));
      this.fmGain = Math.max(0, Math.min(this.maxGain, this.fmGain));
      // The top-level values are whatever band was used last; the profile
      // knows this receiver's gains for the band actually tuned.
      this.applyBandGains(this._currentFreq);
      for (const fn of this.amGainListeners) fn(this.amGain, this.maxGain);
      for (const fn of this.fmGainListeners) fn(this.fmGain, this.maxGain);
      const waiters = this.deviceInfoWaiters.splice(0);
      for (const w of waiters) w(info);
      for (const fn of this.deviceListeners) fn(info);
    });
    this.client.on('sync', (s: SyncInfo) => {
      // Don't overwrite _currentFreq from server-reported iqCenterFreq:
      // the server's "current" freq is just an echo of our last setting.
      // After our setFrequency, the server-side initial sync still echoes
      // an older value, racing our config-restored _currentFreq.
      const hadControl = this.canControl;
      this.canControl = s.canControl;
      this.lastSync = s;
      log.info(`[spyService] sync canControl=${s.canControl} gain=${s.gain} iqFreq=${s.iqCenterFreq} min=${s.minIQCenterFreq} max=${s.maxIQCenterFreq}`);
      // Control arriving is the moment to go where we were told to be.
      // SpyServer gives it to the first client and drops everyone else's
      // retunes without a word, then promotes whoever is left when that one
      // goes — so this fires on its own, with no reconnect and no human. Until
      // it did, the plugin kept its own idea of the frequency, could finally
      // act on it, and never did: it sat demodulating the piece of band the
      // departed client had left the device on, which looks and sounds exactly
      // like a receiver that has stopped working. `_currentFreq` is that idea,
      // kept through the refusal because `setFrequency` records it before
      // sending rather than after.
      if (!hadControl && s.canControl && this._currentFreq > 0
          && s.iqCenterFreq !== this._currentFreq) {
        log.info(`[spyService] control regained — retuning to ${this._currentFreq} `
                 + `(device was on ${s.iqCenterFreq})`);
        this.setFrequency(this._currentFreq);
      }
      // A centre outside [minIQ, maxIQ] is dropped by the server without a
      // word and the stream stays where it was, so the dial reads one station
      // while another plays (the V4 with a 500 kHz minimum: 594 kHz played the
      // 810 kHz tuned before, 2026-09-26). The plugin has no offset mixer to
      // reach round it, so the least it owes is saying so. Checked against the
      // range, not against iqCenterFreq alone: the first sync after a retune
      // still echoes the old centre and would read as a refusal.
      if (s.canControl && this._currentFreq > 0 && s.maxIQCenterFreq > s.minIQCenterFreq
          && (this._currentFreq < s.minIQCenterFreq || this._currentFreq > s.maxIQCenterFreq)) {
        log.warn(`[spyService] server refuses centre ${this._currentFreq}: accepts `
                 + `${s.minIQCenterFreq}-${s.maxIQCenterFreq}, still on ${s.iqCenterFreq}`);
      }
      if (hadControl !== s.canControl) {
        for (const fn of this.controlListeners) fn(s.canControl);
      }
      for (const fn of this.syncListeners) fn(s);
    });
    this.client.on('error', (e: unknown) => {
      log.error(`[spyService] error: ${e}`);
      this.stopAudio().catch(() => {});
      this.scheduleReconnect();
    });
    this.client.on('disconnect', () => {
      log.warn('[spyService] disconnected');
      this.stopAudio().catch(() => {});
      this.scheduleReconnect();
    });
  }

  private waitForDeviceInfo(timeoutMs = 3000): Promise<DeviceInfo> {
    if (this.deviceInfo) return Promise.resolve(this.deviceInfo);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        const i = this.deviceInfoWaiters.indexOf(resolver);
        if (i >= 0) this.deviceInfoWaiters.splice(i, 1);
        reject(new Error('deviceInfo timeout'));
      }, timeoutMs);
      const resolver = (info: DeviceInfo) => { clearTimeout(timer); resolve(info); };
      this.deviceInfoWaiters.push(resolver);
    });
  }

  async connect(): Promise<void> {
    if (this.connected || this.connecting) return;
    this.connecting = true;
    try {
      const cfg = await this.loadConfig();
      // Hydrate enabled flag from config and bail if user has it OFF.
      // Done before any side-effects so a disabled plugin stays fully idle.
      if (typeof cfg.enabled === 'boolean') this.enabled = cfg.enabled;
      for (const fn of this.enabledListeners) fn(this.enabled);
      // Volume and mute: from disk once, before the disabled bail, and never
      // again. Re-reading them on every connect let a mute set less than the
      // 300 ms persist debounce before /power?toggle=1 come undone (a
      // remote power-on once played a station at 41 % into a room), and a plugin
      // started disabled sat at the default volume 1.0 until its first
      // connect — a mute in that window would have persisted 1.0.
      if (!this.volumeHydrated) {
        this.volumeHydrated = true;
        if (typeof cfg.volume === 'number') this.volume = Math.max(0, Math.min(1.0, cfg.volume));
        if (typeof cfg.muted  === 'boolean') this.muted  = cfg.muted;
        for (const fn of this.volumeListeners) fn(this.volume, this.muted);
      }
      if (!this.enabled) {
        log.info('[spyService] connect: disabled, staying offline');
        return;
      }
      // First connect: hydrate fmOptions from persisted config
      if (cfg.fm) {
        this.fmOptions = { ...DEFAULT_FM_OPTIONS, ...cfg.fm };
        for (const fn of this.optionsListeners) fn(this.fmOptions);
      }
      if (cfg.am) {
        this.amOptions = { ...DEFAULT_AM_OPTIONS, ...cfg.am };
        const clamp = (x: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, x));
        // Migrate pre-2026-05-04 configs that stored agcAttack/Decay as
        // per-sample α (always < 1) instead of SDR++ rate (1..200 / 1..20).
        // Convert α → rate = -fs · ln(1 − α) at our 57 kHz audio rate.
        const FS = 57000;
        if (this.amOptions.agcAttack < 1) {
          this.amOptions.agcAttack = -FS * Math.log(1 - this.amOptions.agcAttack);
        }
        if (this.amOptions.agcDecay < 1) {
          this.amOptions.agcDecay = -FS * Math.log(1 - this.amOptions.agcDecay);
        }
        this.amOptions.agcAttack = clamp(this.amOptions.agcAttack, 1, 200);
        this.amOptions.agcDecay  = clamp(this.amOptions.agcDecay,  1, 20);
        for (const fn of this.amOptionsListeners) fn(this.amOptions);
      }
      if (cfg.ssb) {
        this.ssbOptions = { ...DEFAULT_SSB_OPTIONS, ...cfg.ssb };
        this.ssbOptions.bandwidthHz = Math.max(250, Math.min(3000, this.ssbOptions.bandwidthHz));
        this.ssbOptions.bfoPitchHz  = Math.max(400, Math.min(900,  this.ssbOptions.bfoPitchHz));
        for (const fn of this.ssbOptionsListeners) fn(this.ssbOptions);
      }
      if (typeof cfg.audioGain === 'number') this.audioGain = Math.max(0.1, Math.min(4, cfg.audioGain));
      if (typeof cfg.audioLeveling === 'boolean') this.audioLeveling = cfg.audioLeveling;
      if (typeof cfg.autoGain === 'boolean') this.autoGainEnabled = cfg.autoGain;
      // Merge per-mode makeup overrides over the built-in defaults.
      this.modeMakeup = { ...MODE_MAKEUP };
      if (cfg.audioMakeup && typeof cfg.audioMakeup === 'object') {
        for (const [k, v] of Object.entries(cfg.audioMakeup)) {
          const n = Number(v);
          if (Number.isFinite(n) && n >= 0) this.modeMakeup[Number(k)] = n;
        }
      }
      // audioGain is applied as a master trim in the leveling stage (both
      // modes), so the AGC target itself stays fixed — no double-counting.
      this.leveler.configure({
        enabled: this.audioLeveling,
        targetRms: DEFAULT_LEVELER_CFG.targetRms,
      });
      // Restore last-used freq + mode so the radio is already on the right
      // station when audio starts (without depending on any dial firing first).
      // Only when nothing is live yet (fresh process / first connect): on a
      // mid-session reconnect the in-memory freq is fresher than the disk
      // value (the persist trails the last retune by its 500 ms debounce).
      if (this._currentFreq === 0 && typeof cfg.lastFrequency === 'number' && cfg.lastFrequency > 0) {
        this._currentFreq = cfg.lastFrequency;
      }
      if (typeof cfg.demodMode === 'number') {
        this.currentDemodMode = cfg.demodMode;
        // Notify subscribers so dials hydrate from the persisted mode at
        // startup. Without this, the Combo dial's local mirror of currentMode
        // stays at its default (1) until something triggers setDemodMode,
        // and the Opts column shows the wrong shape on first paint after a
        // restart.
        // configRestoreFire marks this fire as hydration, NOT a user band
        // change: the Tune dial's demodListener must skip its preset
        // auto-jump here, or it lands on the first matching-mode preset and
        // overwrites the lastFrequency restored just above (the "freq resets
        // to a fixed preset on every SD restart / reconnect" bug).
        this.configRestoreFire = true;
        try {
          for (const fn of this.demodModeListeners) fn(this.currentDemodMode);
        } finally {
          this.configRestoreFire = false;
        }
      }
      if (cfg.tuneMode === 'preset' || cfg.tuneMode === 'vfo') {
        this.tuneMode = cfg.tuneMode;
      }
      if (typeof cfg.tuneStepHz === 'number' && cfg.tuneStepHz > 0) {
        this.tuneStepHz = cfg.tuneStepHz;
      }
      if (cfg.tuneStepByMode && typeof cfg.tuneStepByMode === 'object') {
        for (const [k, v] of Object.entries(cfg.tuneStepByMode)) {
          const m = Number(k);
          if (Number.isFinite(m) && typeof v === 'number' && v > 0) {
            this.tuneStepByMode[m] = v;
          }
        }
      }
      if (isJpRegion(cfg.jpRegion)) {
        this.jpActiveRegion = cfg.jpRegion;
      }
      if (typeof cfg.autoSyncSdrpp === 'boolean') {
        this.autoSyncSdrpp = cfg.autoSyncSdrpp;
      }
      for (const fn of this.tuneModeListeners) fn(this.tuneMode);
      for (const fn of this.tuneStepListeners) fn(this.tuneStepHz);
      for (const fn of this.jpRegionListeners) fn(this.jpActiveRegion);
      // Hydrate per-mode gains. Legacy `cfg.gain` is migrated into `amGain`
      // (where IMD problems first surfaced) so the user keeps their tuned-down
      // value across the upgrade.
      if (typeof cfg.amGain === 'number') {
        this.amGain = Math.max(0, cfg.amGain);
      } else if (typeof cfg.gain === 'number') {
        this.amGain = Math.max(0, cfg.gain);
      }
      if (typeof cfg.fmGain === 'number') {
        this.fmGain = Math.max(0, cfg.fmGain);
      }
      this.devices = cfg.devices;
      this.host = cfg.host;
      this.port = cfg.port;
      // The source can change under us (PI edit, or a config written by hand).
      // Swapping the client here rather than in updateServerConfig keeps every
      // path that reconnects — including the 5-second retry loop — honest about
      // which protocol the endpoint speaks.
      const wantSource = asIQSource(cfg.source);
      if (wantSource !== this.clientSource) {
        log.info(`[spyService] source ${this.clientSource} -> ${wantSource}`);
        this.clientSource = wantSource;
        try { this.client.disconnect(); } catch { /* replacing it either way */ }
        this.client = this.makeClient();
        this.hookClient();
      }
      log.info(`[spyService] connecting ${cfg.host}:${cfg.port} (${wantSource})`);
      await this.client.connect(cfg.host, cfg.port);
      log.info('[spyService] tcp connected, awaiting deviceInfo');
      await this.waitForDeviceInfo(3000);
      this.setConnectedState(true);
      log.info('[spyService] handshake complete');
      for (const fn of this.connectListeners) fn();
      if (cfg.audioEnabled) {
        await this.startAudio(cfg).catch((e) =>
          log.error(`[spyService] startAudio failed: ${e}`)
        );
      }
    } catch (e) {
      log.error(`[spyService] connect failed: ${e}`);
      this.scheduleReconnect();
    } finally {
      this.connecting = false;
    }
  }

  private scheduleReconnect(): void {
    if (this.reconnectTimer) return;
    this.setConnectedState(false);
    this.deviceInfo = null;
    if (!this.enabled) return;  // do not reconnect when user has switched off
    this.reconnectTimer = setTimeout(async () => {
      this.reconnectTimer = null;
      this.client.disconnect();
      this.client = this.makeClient();
      this.hookClient();
      await this.connect();
    }, 5000);
  }

  // ── Master ON/OFF ─────────────────────────────────────────────────────
  isEnabled(): boolean { return this.enabled; }
  subscribeEnabled(fn: EnabledListener): void {
    this.enabledListeners.add(fn);
    fn(this.enabled);
  }
  unsubscribeEnabled(fn: EnabledListener): void { this.enabledListeners.delete(fn); }
  /** Toggle master ON/OFF. Persists, then connects or tears down. */
  async setEnabled(b: boolean): Promise<void> {
    const next = !!b;
    if (next === this.enabled) return;
    this.enabled = next;
    log.info(`[spyService] setEnabled ${next}`);
    for (const fn of this.enabledListeners) fn(this.enabled);
    // Await the persist BEFORE reconnect: connect() re-hydrates cfg.enabled
    // from disk, so a not-yet-flushed write would silently revert us to OFF.
    await this.persistField('enabled', this.enabled).catch(() => {});
    if (!next) {
      // Going OFF: cancel any pending reconnect, tear down audio + TCP.
      //
      // The device goes first, and nothing is allowed to come between the
      // decision and the socket. SpyServer gives control to the first client
      // and holds it until that client's socket goes, so a power-off that
      // leaves the socket up is a receiver that reads OFF everywhere while
      // still holding the radio away from everything else on the machine —
      // and that is what an `await stopAudio()` before the disconnect risked:
      // one rejection there and the disconnect below never ran.
      if (this.reconnectTimer) { clearTimeout(this.reconnectTimer); this.reconnectTimer = null; }
      try { this.client.disconnect(); } catch { /* the socket is going either way */ }
      await this.stopAudio().catch((e) => {
        log.warn(`[spyService] stopAudio during power-off: ${e instanceof Error ? e.message : String(e)}`);
      });
      this.setConnectedState(false);
      this.deviceInfo = null;
    } else {
      // Going ON: kick off a fresh connect (existing client already disconnected
      // or never opened — replace to drop any stale listeners cleanly).
      this.client = this.makeClient();
      this.hookClient();
      await this.connect();
    }
  }
  async toggleEnabled(): Promise<void> { await this.setEnabled(!this.enabled); }

  // ── RF Gain (per demod-mode) ─────────────────────────────────────────
  getAmGain(): number { return this.amGain ?? 0; }
  getFmGain(): number { return this.fmGain ?? 0; }
  getMaxGain(): number { return this.maxGain; }
  subscribeAmGain(fn: GainListener): void {
    this.amGainListeners.add(fn);
    fn(this.amGain ?? 0, this.maxGain);
  }
  unsubscribeAmGain(fn: GainListener): void { this.amGainListeners.delete(fn); }
  subscribeFmGain(fn: GainListener): void {
    this.fmGainListeners.add(fn);
    fn(this.fmGain ?? 0, this.maxGain);
  }
  unsubscribeFmGain(fn: GainListener): void { this.fmGainListeners.delete(fn); }
  /** Set the AM-mode gain. Live-applied if currently in AM and streaming. */
  async setAmGain(g: number): Promise<void> { await this.setGainInternal('am', g); }
  /** Set the FM-mode gain. Live-applied if currently in FM/NFM and streaming. */
  async setFmGain(g: number): Promise<void> { await this.setGainInternal('fm', g); }
  private async setGainInternal(scope: 'am' | 'fm', g: number): Promise<void> {
    if (this.maxGain <= 0) return;
    const clamped = Math.max(0, Math.min(this.maxGain, Math.round(g)));
    const prev = scope === 'am' ? this.amGain : this.fmGain;
    if (clamped === prev) return;
    if (scope === 'am') this.amGain = clamped; else this.fmGain = clamped;
    const listeners = scope === 'am' ? this.amGainListeners : this.fmGainListeners;
    for (const fn of listeners) fn(clamped, this.maxGain);
    // Only push to SpyServer if THIS scope matches the active demod mode.
    const isActive = scope === 'am' ? this.currentDemodMode === 2 : this.currentDemodMode !== 2;
    // A hand-set gain ends any search in progress — the user has decided.
    // With auto gain on it is for now only: the station keeps it when the
    // user saves it (saveStationGain), and the band's gain is not touched.
    if (isActive) {
      this.gainSearchToken++;
      if (this.gainDwellTimer) { clearTimeout(this.gainDwellTimer); this.gainDwellTimer = null; }
    }
    const temporary = isActive && this.autoGainEnabled;
    if (isActive && this.connected && this.audioRunning && this.deviceInfo) {
      // Changing LNA gain causes an IQ-amplitude step + SpyServer-side AGC
      // settling: without masking, a loud pop punches through. We mute for
      // long enough to cover both the debounce wait and the post-apply
      // settling. Debounce groups rapid dial ticks into one apply.
      this.muteUntil = Math.max(this.muteUntil, Date.now() + 200);
      this.demod.reset();
      this.pendingGainScope = scope;
      if (this.gainApplyTimer) clearTimeout(this.gainApplyTimer);
      this.gainApplyTimer = setTimeout(() => {
        this.gainApplyTimer = null;
        const sc = this.pendingGainScope;
        this.pendingGainScope = null;
        if (!sc || !this.deviceInfo) return;
        const finalGain = sc === 'am' ? this.amGain : this.fmGain;
        if (finalGain === undefined) return;
        const digitalGain = computeDigitalGain(
          this.deviceInfo.deviceType, finalGain, this.currentDecStage, this.deviceInfo.maxGainIndex,
        );
        // Re-mute + reset around the actual apply so the post-step transient
        // is masked even after the debounce window has elapsed.
        this.muteUntil = Math.max(this.muteUntil, Date.now() + 150);
        this.demod.reset();
        this.client.setSetting(SETTING_GAIN, finalGain);
        this.client.setSetting(SETTING_IQ_DIGITAL_GAIN, digitalGain);
        this.gainHwDirty = false;
        log.info(`[spyService] set${sc === 'am' ? 'Am' : 'Fm'}Gain ${finalGain} digitalGain=${digitalGain}`);
      }, 80);
    }
    if (temporary) return;
    // Into this receiver's slot for the band being listened to. The resolver
    // reads the profile before the top-level value, so writing only the top
    // level meant a gain changed while listening came back on the next connect.
    const info = this.deviceInfo;
    if (info) {
      const key = deviceKey(info.deviceType, info.deviceSerial);
      const band = gainBand(this.currentFreq);
      const prof = this.devices?.[key] ?? {};
      this.devices = { ...(this.devices ?? {}), [key]: {
        ...prof,
        ...(scope === 'am' ? { amGain: clamped } : { fmGain: clamped }),
        gains: withBandGain(prof.gains, band, scope, clamped),
      } };
      await this.persistBandGain(key, band, scope, clamped).catch(() => {});
    } else {
      await this.persistField(scope === 'am' ? 'amGain' : 'fmGain', clamped).catch(() => {});
    }
  }

  /**
   * Pick up the gains filed for the band `hz` falls in, and apply the live
   * one. Called when a retune crosses a band; a band with nothing filed yet
   * resolves to what is in force now, so crossing into it changes nothing.
   */
  private applyBandGains(hz: number): void {
    const info = this.deviceInfo;
    if (!info) return;
    const c = { amGain: this.amGain, fmGain: this.fmGain, devices: this.devices };
    const am = resolveDeviceSettings(info, c, RX_MODE.AM, hz).gainIndex;
    const fm = resolveDeviceSettings(info, c, RX_MODE.NFM, hz).gainIndex;
    const amMoved = am !== this.amGain, fmMoved = fm !== this.fmGain;
    if (!amMoved && !fmMoved) return;
    this.amGain = am;
    this.fmGain = fm;
    if (amMoved) for (const fn of this.amGainListeners) fn(am, this.maxGain);
    if (fmMoved) for (const fn of this.fmGainListeners) fn(fm, this.maxGain);
    const liveMoved = this.currentDemodMode === RX_MODE.AM ? amMoved : fmMoved;
    if (liveMoved) this.sendLiveGain(`band ${gainBand(hz)}`);
  }

  // ---- automatic RF gain (gainSearch.ts / gainMemory.ts) ----
  /** Bumped by every landing and every manual gain change; a search in
   *  progress checks it after each wait and gives up when it moved. */
  private gainSearchToken = 0;
  private gainDwellTimer: ReturnType<typeof setTimeout> | null = null;
  /** True while the device may hold a gain other than the live scope's
   *  value — during and after a search's test steps, or a fresh stream —
   *  so the next apply sends even when the number looks unchanged. */
  private gainHwDirty = false;
  private gainSearching = false;
  private spectrumHoldUntil = 0;

  /**
   * True while a gain search steps the level, and briefly after it while the
   * chosen gain settles. Spectrum displays keep their last frame meanwhile:
   * every test step moves the whole trace by its gain, and drawn live the
   * display swung up and down through each one (user, 2026-10-10). Displays
   * keep feeding their FFT window (push) so the first frame after the hold
   * holds no pre-search samples.
   */
  spectrumHeld(): boolean {
    return this.gainSearching || Date.now() < this.spectrumHoldUntil;
  }
  /** Whole-band power of the newest IQ packet (dBFS) and when it arrived. */
  private packetPowerDb = -120;
  private packetPowerAt = 0;

  /**
   * Wait until packets taken at the new gain arrive, or `maxMs`. Seen as the
   * whole-band packet power jumping by GAIN_STEP_DB from where it was when
   * the gain was sent — adjacent V4 indices differ by 2.5 dB or more. The
   * packet header's gain field was the first idea and does not move on the
   * V4: every step ran to the ceiling (2026-10-09 log, settle 150-158 ms).
   * The ceiling stays for steps the power cannot show (two indices deep in
   * overload can read alike).
   */
  private async waitForGainStep(since: number, baseDb: number, maxMs: number): Promise<boolean> {
    const until = since + maxMs;
    while (Date.now() < until) {
      if (this.packetPowerAt > since && Math.abs(this.packetPowerDb - baseDb) >= GAIN_STEP_DB) {
        await new Promise(r => setTimeout(r, GAIN_AFTER_STEP_MS));
        return true;
      }
      await new Promise(r => setTimeout(r, 3));
    }
    return false;
  }

  private gainKeyNow(): string | null {
    const info = this.deviceInfo;
    if (!info) return null;
    return gainMemoryKey(deviceKey(info.deviceType, info.deviceSerial),
                         this._currentFreq, this.currentDemodMode);
  }

  /** Make `g` the live mode's gain and send it if the device needs it. */
  private setLiveScopeGain(g: number, why: string): void {
    const v = Math.max(0, Math.min(this.maxGain, Math.round(g)));
    const isAm = this.currentDemodMode === RX_MODE.AM;
    if (v === (isAm ? this.amGain : this.fmGain) && !this.gainHwDirty) return;
    if (isAm) this.amGain = v; else this.fmGain = v;
    for (const fn of (isAm ? this.amGainListeners : this.fmGainListeners)) fn(v, this.maxGain);
    this.sendLiveGain(why);
  }

  /**
   * The receiver arrived somewhere (retune, mode change, stream start). Use
   * the gain remembered for this station; failing that, the band's gain now
   * and a search once the receiver has stayed put for a moment — so turning
   * the VFO through a band does not start a search at every step.
   */
  private onGainLanding(why: string, immediate = true): void {
    this.gainSearchToken++;
    if (this.gainSearching) this.gainHwDirty = true;
    if (this.gainDwellTimer) { clearTimeout(this.gainDwellTimer); this.gainDwellTimer = null; }
    const info = this.deviceInfo;
    const key = this.gainKeyNow();
    if (!info || !key || this.maxGain <= 0) return;
    // A gain the user saved for this station holds whether auto is on or not.
    if (gainSource(key) === 'saved') {
      this.setLiveScopeGain(recallGain(key)!, `saved (${why})`);
      return;
    }
    if (!this.autoGainEnabled) {
      // Leaving a saved station must not carry its gain along.
      this.setLiveScopeGain(this.bandGainNow(info), `band (${why})`);
      return;
    }
    const known = recallGain(key);
    const searchable = measureChannel(this.currentDemodMode) !== null
      && this.connected && this.audioRunning && this.canControl;
    // A remembered gain that is old, or from the rule before f3898dc, is
    // measured again — reception does not stand still. Used as it is only
    // when there is no searching now.
    if (known !== undefined && (autoGainFresh(key) || !searchable)) {
      this.setLiveScopeGain(known, `remembered (${why})`);
      return;
    }
    if (immediate && searchable) {
      // Silent from the switch to the result. Letting the band's gain play
      // for the dwell first gave "a burst of sound, silence, then the
      // settled sound" on every new preset (user, 2026-10-09).
      // Started after GAIN_JUMP_DELAY_MS, not at once: the retune itself is
      // debounced on its way to the server, and a search begun now would
      // measure the old station's IQ.
      this.muteUntil = Math.max(this.muteUntil,
        Date.now() + GAIN_JUMP_DELAY_MS + GAIN_SETTLE_MS + GAIN_MEASURE_MS + 100);
      this.gainDwellTimer = setTimeout(() => {
        this.gainDwellTimer = null;
        this.runGainSearch().catch((e) => log.warn(`[spyService] gain search: ${e}`));
      }, GAIN_JUMP_DELAY_MS);
      return;
    }
    // Unknown (or stale) station under a turning dial: leave the previous
    // station's gain behind (it may be a weak station's high gain, the one
    // that overloads on a strong one) and search once the dial has stopped.
    this.setLiveScopeGain(known ?? this.bandGainNow(info),
                          known !== undefined ? `remembered, stale (${why})` : `band (${why})`);
    if (!searchable) return;
    this.gainDwellTimer = setTimeout(() => {
      this.gainDwellTimer = null;
      this.runGainSearch().catch((e) => log.warn(`[spyService] gain search: ${e}`));
    }, GAIN_DWELL_MS);
  }

  /** The gain filed for the band being listened to (the pre-auto rule). */
  private bandGainNow(info: DeviceInfo): number {
    return resolveDeviceSettings(info,
      { amGain: this.amGain, fmGain: this.fmGain, devices: this.devices },
      this.currentDemodMode, this._currentFreq).gainIndex;
  }

  /** Forget this station's gain and search again now. */
  researchGain(): boolean {
    const key = this.gainKeyNow();
    if (!key) return false;
    forgetGain(key);
    this.gainSearchToken++;
    this.runGainSearch().catch((e) => log.warn(`[spyService] gain search: ${e}`));
    return true;
  }

  isAutoGain(): boolean { return this.autoGainEnabled; }
  setAutoGain(on: boolean): void {
    if (on === this.autoGainEnabled) return;
    this.autoGainEnabled = on;
    this.persistField('autoGain', on).catch(() => {});
    if (on) this.onGainLanding('auto on');
    else { this.gainSearchToken++; if (this.gainDwellTimer) { clearTimeout(this.gainDwellTimer); this.gainDwellTimer = null; } }
    this.notifyForceRender();
  }

  /** Where the station's gain comes from: saved by the user, chosen by the
   *  search, or neither (the band's gain). */
  stationGainSource(): 'saved' | 'auto' | null {
    const key = this.gainKeyNow();
    return key ? gainSource(key) ?? null : null;
  }

  /** Keep the gain in force as this station's (preset's) own. */
  saveStationGain(): boolean {
    const key = this.gainKeyNow();
    if (!key || this.maxGain <= 0) return false;
    const g = this.currentDemodMode === RX_MODE.AM ? this.amGain : this.fmGain;
    if (g === undefined) return false;
    saveGain(key, g);
    log.info(`[spyService] saved gain ${g} for ${key}`);
    this.notifyForceRender();
    return true;
  }

  /** Drop the station's saved (and auto) gain: search again with auto on,
   *  the band's gain with it off. */
  clearStationGain(): boolean {
    const key = this.gainKeyNow();
    const info = this.deviceInfo;
    if (!key || !info) return false;
    forgetGain(key);
    log.info(`[spyService] cleared gain for ${key}`);
    if (this.autoGainEnabled) this.researchGain();
    else this.setLiveScopeGain(this.bandGainNow(info), 'band (cleared)');
    this.notifyForceRender();
    return true;
  }

  /**
   * Try gains on the station the receiver sits on and keep the best C/N
   * (gainSearch.ts). Coarse pass over the whole range, then the midpoints
   * either side of the winner. Audio is muted throughout: each step is a
   * level jump and a pop.
   */
  private async runGainSearch(): Promise<void> {
    const token = this.gainSearchToken;
    const info = this.deviceInfo;
    const key = this.gainKeyNow();
    const mode = this.currentDemodMode;
    if (!info || !key || this.maxGain <= 0 || !measureChannel(mode)) return;
    if (!this.connected || !this.audioRunning || !this.canControl) {
      log.info(`[spyService] gain search skipped: connected=${this.connected} audio=${this.audioRunning} control=${this.canControl}`);
      return;
    }
    const freq = this._currentFreq;
    const fft = new FftPipeline(GAIN_SEARCH_FFT);
    let acc: Float64Array | null = null;
    let frames = 0;
    // Overload check alongside C/N: the largest |I|/|Q| and how many samples
    // sit within 0.1 dB of int16 full scale during the measurement.
    let peak = 0, nearFull = 0, samples = 0;
    const tap = (iq: Buffer): void => {
      fft.push(iq);
      if (!acc) return;                         // settling: keep the window filling
      for (let i = 0; i + 1 < iq.length; i += 2) {
        const v = Math.abs(iq.readInt16LE(i));
        if (v > peak) peak = v;
        if (v >= 32390) nearFull++;
      }
      samples += iq.length >> 1;
      const b = fft.processLatest(0);
      if (!b) return;
      for (let i = 0; i < b.length; i++) acc[i] += Math.pow(10, b[i] / 10);
      frames++;
    };
    const stale = () => token !== this.gainSearchToken || !this.audioRunning;
    const results: GainResult[] = [];
    const overload: string[] = [];
    const settleMs: string[] = [];   // "*" = ran to the ceiling
    const startedAt = Date.now();
    const measure = async (g: number): Promise<boolean> => {
      if (stale()) return false;
      const digital = computeDigitalGain(info.deviceType, g, this.currentDecStage, info.maxGainIndex);
      this.gainHwDirty = true;
      this.muteUntil = Math.max(this.muteUntil, Date.now() + GAIN_SETTLE_MS + GAIN_MEASURE_MS + 100);
      const sentAt = Date.now();
      const baseDb = this.packetPowerDb;
      this.client.setSetting(SETTING_GAIN, g);
      this.client.setSetting(SETTING_IQ_DIGITAL_GAIN, digital);
      acc = null; frames = 0;
      // The first step may not change the gain at all (it can equal the one
      // in force): nothing to wait for then but the ceiling.
      const seen = await this.waitForGainStep(sentAt, baseDb, GAIN_SETTLE_MS);
      if (stale()) return false;
      settleMs.push(`${Date.now() - sentAt}${seen ? '' : '*'}`);
      acc = new Float64Array(GAIN_SEARCH_FFT); frames = 0;
      peak = 0; nearFull = 0; samples = 0;
      await new Promise(r => setTimeout(r, GAIN_MEASURE_MS));
      if (stale()) return false;
      const sum = acc as Float64Array | null;
      acc = null;
      if (!sum || frames < 2) return true;
      const avg = new Float32Array(sum.length);
      for (let i = 0; i < sum.length; i++) avg[i] = 10 * Math.log10(sum[i] / frames + 1e-30);
      const lv = channelLevels(avg, this.currentIQRate, 0, mode);
      const peakDb = peak > 0 ? 20 * Math.log10(peak / 32767) : -120;
      if (lv) results.push({ gain: g, cn: lv.cn, peakDb, signalDb: lv.signalDb, floorDb: lv.floorDb });
      overload.push(`${g}:${peakDb.toFixed(1)}/${(nearFull / Math.max(1, samples) * 100).toFixed(2)}%`);
      return true;
    };
    this.gainSearching = true;
    this.subscribeIqStream(tap);
    try {
      const measured: number[] = [];
      for (let g = nextGainToMeasure(this.maxGain, measured, results); g !== null;
           g = nextGainToMeasure(this.maxGain, measured, results)) {
        measured.push(g);
        if (!(await measure(g))) return;
      }
      const best = pickGain(results);
      if (best === null) {
        // Nothing on the channel to judge by: file nothing.
        const t = results.map(r => `${r.gain}:${r.cn.toFixed(1)}`).join(' ');
        log.info(`[spyService] gain search ${freq} mode=${mode}: no station to judge (C/N dB ${t}) — band gain`);
        // Not the gain in force before the search: on a preset jump that is
        // the previous station's, maybe a weak station's high one.
        this.setLiveScopeGain(this.bandGainNow(info), 'band (no station)');
        return;
      }
      rememberGain(key, best);
      const table = [...results].sort((a, b) => a.gain - b.gain)
        .map(r => `${r.gain}:${r.cn.toFixed(1)}`).join(' ');
      const levels = [...results].sort((a, b) => a.gain - b.gain)
        .map(r => `${r.gain}:${r.signalDb!.toFixed(1)}/${r.floorDb!.toFixed(1)}`).join(' ');
      log.info(`[spyService] gain search ${freq} mode=${mode} → ${best}  (C/N dB ${table})` +
               `  sig/floor dBFS ${levels}` +
               `  ${Date.now() - startedAt} ms, settle ${settleMs.join('/')}` +
               `  peak dBFS/full ${overload.join(' ')}`);
      this.setLiveScopeGain(best, 'auto');
    } finally {
      this.unsubscribeIqStream(tap);
      this.gainSearching = false;
      this.spectrumHoldUntil = Date.now() + SPECTRUM_HOLD_TAIL_MS;
      // Abandoned by a retune: that landing already sent its own gain (dirty
      // made sure). Abandoned by a stop: nothing to restore.
      if (!stale() && this.gainHwDirty) this.sendLiveGain('search end');
    }
  }

  /** Send the gain the current demod mode uses, muting over the step. */
  private sendLiveGain(why: string): void {
    if (!this.connected || !this.audioRunning || !this.deviceInfo) return;
    // The LNA step plus SpyServer-side AGC settling is the loudest pop in
    // the system.
    this.muteUntil = Math.max(this.muteUntil, Date.now() + 250);
    const isAm = this.currentDemodMode === RX_MODE.AM;
    const g = (isAm ? this.amGain : this.fmGain) ?? this.deviceInfo.maxGainIndex;
    const digitalGain = computeDigitalGain(
      this.deviceInfo.deviceType, g, this.currentDecStage, this.deviceInfo.maxGainIndex,
    );
    this.client.setSetting(SETTING_GAIN, g);
    this.client.setSetting(SETTING_IQ_DIGITAL_GAIN, digitalGain);
    this.gainHwDirty = false;
    log.info(`[spyService] ${why}→gain ${isAm ? 'AM' : 'FM'} ${g} digitalGain=${digitalGain}`);
  }

  private freqDebounceTimer: ReturnType<typeof setTimeout> | null = null;
  private pendingFreq = 0;
  private persistFreqTimer: ReturnType<typeof setTimeout> | null = null;
  setFrequency(hz: number, opts: { smooth?: boolean } = {}): void {
    const bandChanged = gainBand(hz) !== gainBand(this._currentFreq);
    this._currentFreq = hz;
    if (bandChanged) this.applyBandGains(hz);
    // A jump (preset, band push, knob preset step) searches at once; a VFO
    // turn waits until the dial has stopped.
    this.onGainLanding('tune', !opts.smooth);
    this.applyStepForBand(hz);
    // Two retune flavours:
    //   smooth=false (default) — preset PUSH, band fallback, connect
    //     seed: one big freq jump. 100 ms mute + resetForRetune() so
    //     the atan2 phase wrap / AM AGC level step / sync PLL drag is
    //     hidden under mute and the demod re-converges fresh.
    //   smooth=true non-AM — pure pass-through.
    //   smooth=true AM — 200 ms mute (no demod state reset). AM sync
    //     mode produces a long phase-error noise burst on retune as
    //     the PLL re-locks; gate snap (commit 510ed2a) alone wasn't
    //     enough. A direct mute on the audio output covers the full
    //     re-lock window. PLL phase / freq state stay intact so the
    //     PLL adapts fast — by the time mute lifts the new carrier is
    //     locked and audio is clean. Cascade retunes stack the mute
    //     window so under rapid dial the user hears silence until
    //     they stop, then audio resumes on the final freq.
    if (!opts.smooth) {
      // AM: the resetForRetune() zeros amDc / amAgcAmp / amSyncPhase,
      // and the carrier AGC needs ~150–200 ms to re-converge to the
      // new station's level. 100 ms (the FM/WFM value) left a residual
      // level step audible as ボツッ; 200 ms covers the AGC settle.
      const muteMs = this.currentDemodMode === 2 ? 200 : 100;
      this.muteUntil = Math.max(this.muteUntil, Date.now() + muteMs);
      this.demod.resetForRetune();
      // Another station, other whistles, another noise floor.
      this.autoNotch.reset();
      this.ifnrL.reset();
    } else if (this.currentDemodMode === 2) {
      // 200 ms matches the AM sync PLL's pull-in at wn=150 Hz (see
      // setAmSync). Earlier 400 ms covered a slower 80 Hz PLL;
      // bumping wn allows the mute window to halve.
      this.muteUntil = Math.max(this.muteUntil, Date.now() + 200);
    }
    this.pendingFreq = hz;
    if (this.freqDebounceTimer) clearTimeout(this.freqDebounceTimer);
    this.freqDebounceTimer = setTimeout(() => {
      this.freqDebounceTimer = null;
      this.client.setFrequency(this.pendingFreq);
      log.info(`[spyService] sentFreq ${this.pendingFreq}`);
    }, 50);
    // Persist (debounced 500 ms) so next startup restores the same freq + mode
    if (this.persistFreqTimer) clearTimeout(this.persistFreqTimer);
    this.persistFreqTimer = setTimeout(() => {
      this.persistFreqTimer = null;
      this.persistFields({
        lastFrequency: hz,
        demodMode: this.currentDemodMode,
      }).catch(() => {});
    }, 500);
  }
  // Serialise config writes to prevent races (parallel persistField calls
  // would race on read-modify-write and corrupt the JSON file).
  private configWriteChain: Promise<void> = Promise.resolve();
  private persistField(key: string, value: unknown): Promise<void> {
    const next = this.configWriteChain.then(async () => {
      const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
      const cfg = JSON.parse(raw) as Record<string, unknown>;
      cfg[key] = value;
      await writeFile(CONFIG_PATH, JSON.stringify(cfg, null, 2));
    });
    this.configWriteChain = next.catch(() => {});
    return next;
  }
  private persistFields(updates: Record<string, unknown>): Promise<void> {
    const next = this.configWriteChain.then(async () => {
      const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
      const cfg = JSON.parse(raw) as Record<string, unknown>;
      Object.assign(cfg, updates);
      await writeFile(CONFIG_PATH, JSON.stringify(cfg, null, 2));
    });
    this.configWriteChain = next.catch(() => {});
    return next;
  }
  /** One receiver's profile, merged into the map instead of replacing it.
   *
   *  `persistFields` assigns whole top-level values, so passing `devices`
   *  through it would write this process's copy over the file's — and the
   *  first version of this feature did exactly that with a bare writeFile.
   *  Measured on the deck 2026-09-21: connect to the V4, file `3:00000000`,
   *  reconnect to the HF+, and the V4's profile was gone. Merge at the key. */
  /** One band's gain, merged into the profile on disk. Everything else in the
   *  profile — other bands, decimation — is read from the file, not from this
   *  process's copy, for the same reason as persistDeviceProfile. */
  private persistBandGain(key: string, band: GainBand, scope: GainScope,
                          value: number): Promise<void> {
    const next = this.configWriteChain.then(async () => {
      const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
      const cfg = JSON.parse(raw) as Record<string, unknown>;
      const devices = cfg.devices as Record<string, DeviceProfile> | undefined;
      const prof: DeviceProfile = { ...(devices?.[key] ?? {}) };
      prof.gains = withBandGain(prof.gains, band, scope, value);
      if (scope === 'am') prof.amGain = value; else prof.fmGain = value;
      mergeProfileIntoConfig(cfg, key, prof, scope === 'am' ? { amGain: value } : { fmGain: value });
      await writeFile(CONFIG_PATH, JSON.stringify(cfg, null, 2));
    });
    this.configWriteChain = next.catch(() => {});
    return next;
  }
  private persistDeviceProfile(key: string, profile: DeviceProfile,
                               top: Record<string, unknown>): Promise<void> {
    const next = this.configWriteChain.then(async () => {
      const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
      const cfg = JSON.parse(raw) as Record<string, unknown>;
      mergeProfileIntoConfig(cfg, key, profile, top);
      await writeFile(CONFIG_PATH, JSON.stringify(cfg, null, 2));
    });
    this.configWriteChain = next.catch(() => {});
    return next;
  }

  /**
   * The IQ widths the connected receiver offers (deviceSettings.iqChoices),
   * the one the stream runs at, and the one filed for this receiver (null:
   * none, the resolver picks). Empty before a receiver has reported in.
   */
  getIqChoices(): { choices: { offset: number; rateHz: number }[]; currentHz: number;
                    chosen: number | null } {
    const info = this.deviceInfo;
    if (!info) return { choices: [], currentHz: 0, chosen: null };
    const key = deviceKey(info.deviceType, info.deviceSerial);
    const chosen = this.devices?.[key]?.iqDecimation;
    return { choices: iqChoices(info), currentHz: this.currentIQRate,
             chosen: typeof chosen === 'number' ? chosen : null };
  }

  /**
   * Take a line of the IQ menu: filed in this receiver's profile (which the
   * resolver reads before the top-level value), then the stream restarted if
   * the rate it resolves to has moved. A width narrower than the mode needs is
   * kept on file and overridden for that mode by the resolver, as before.
   * The Swift app's LocalRadio.chooseIq does the same.
   */
  async setIqDecimation(offset: number): Promise<boolean> {
    const info = this.deviceInfo;
    if (!info || !iqChoices(info).some(c => c.offset === offset)) return false;
    const key = deviceKey(info.deviceType, info.deviceSerial);
    this.devices = { ...(this.devices ?? {}), [key]: { ...(this.devices?.[key] ?? {}), iqDecimation: offset } };
    await this.persistIqDecimation(key, offset);
    log.info(`[spyService] IQ width for ${key}: offset ${offset} (${iqRateFor(info, offset)} S/s)`);
    await this.restartIfRateChanged();
    return true;
  }

  /** The profile's `iqDecimation`, merged into the file's profile as
   *  persistBandGain merges a gain: the rest of the profile is the file's. */
  private persistIqDecimation(key: string, offset: number): Promise<void> {
    const next = this.configWriteChain.then(async () => {
      const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
      const cfg = JSON.parse(raw) as Record<string, unknown>;
      const devices = cfg.devices as Record<string, DeviceProfile> | undefined;
      const prof: DeviceProfile = { ...(devices?.[key] ?? {}), iqDecimation: offset };
      mergeProfileIntoConfig(cfg, key, prof, { iqDecimation: offset });
      await writeFile(CONFIG_PATH, JSON.stringify(cfg, null, 2));
    });
    this.configWriteChain = next.catch(() => {});
    return next;
  }

  getFMOptions(): FMOptions { return { ...this.fmOptions }; }

  async setFMOption<K extends keyof FMOptions>(key: K, value: FMOptions[K]): Promise<void> {
    this.fmOptions = { ...this.fmOptions, [key]: value };
    this.applyChannelPlan();   // the FM bandwidth sets the WFM channel too
    for (const fn of this.optionsListeners) fn(this.fmOptions);
    // Persist: read raw without applying side effects, merge fm only
    const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
    const cfg = JSON.parse(raw) as Record<string, unknown>;
    cfg.fm = { ...this.fmOptions };
    await writeFile(CONFIG_PATH, JSON.stringify(cfg, null, 2));
  }

  /** Narrow FM's IF width. It had none of its own and took the broadcast
   *  one: a 250 kHz IF on a 12.5 kHz channel, so a station 25 kHz off came
   *  straight through (native-app quality bench, 2026-10-25). 12.5 kHz is
   *  SDR++'s NFM default. */
  static readonly NFM_BANDWIDTH_HZ = 12_500;

  /** The IF width of the FM detector in use: broadcast for WFM, narrow for
   *  NFM and DSB. */
  private fmFamilyBandwidth(): number {
    const m = this.currentDemodMode;
    return m === 0 || m === 3 ? SpyService.NFM_BANDWIDTH_HZ : this.fmOptions.bandwidth;
  }

  /** Cuts the mode's channel out of the stream (src/channel.ts) and sets
   *  every detector filter up at the channel's rate. Runs when a stream
   *  starts, when the mode changes, and when a bandwidth changes. */
  private applyChannelPlan(): void {
    if (this.currentIQRate > 0) {
      this.chPlan = channelPlan(this.currentIQRate, this.currentAudioDecimate, this.currentDemodMode,
                                this.fmFamilyBandwidth(), this.amOptions.bandwidth, this.ssbOptions.bandwidthHz);
      this.channelizer.configure(this.currentIQRate, this.chPlan);
      this.currentChannelRate = this.chPlan.channelRate;
      log.info(`[spyService] channel: mode ${this.currentDemodMode} iqRate=${this.currentIQRate} ` +
               `-> ${Math.round(this.currentChannelRate)} (/${this.chPlan.decimation}, ` +
               `${this.channelizer.tapCount} taps), audio /${this.chPlan.audioDecimation}`);
      this.demod.setStereo(this.currentChannelRate);
    }
    this.iqnr.setMode(this.currentDemodMode as DemodMode, this.currentChannelRate);
    this.applyFMOptions();
    this.applyAMOptions();
    this.applySsbOptions();
  }

  private applyFMOptions(): void {
    const fm = this.fmOptions;
    // De-emphasis: 0 disables (sets alpha=1 → passthrough)
    const tau = fm.deemphasis === '50us' ? 50e-6 : fm.deemphasis === '75us' ? 75e-6 : 0;
    if (tau > 0 && this.currentAudioRate > 0) {
      this.demod.setDeemphasis(this.currentAudioRate, tau);
    } else {
      this.demod.setDeemphasis(this.currentAudioRate || 48000, 0);
    }
    // Audio HPF/LPF on/off
    if (this.currentAudioRate > 0) {
      this.demod.setAudioFilters(
        this.currentAudioRate,
        fm.lowPass  ? 15000 : this.currentAudioRate * 0.45,
        fm.highPass ? 30    : 0,
      );
    }
    // IF passband — half the channel bandwidth becomes the LPF cutoff on
    // the complex IQ stream before the discriminator. 200 kHz channel →
    // 100 kHz cutoff; 150 kHz → 75 kHz; etc.
    // At the channel rate (src/channel.ts), with the width of the FM detector
    // in use: the broadcast one for WFM, the narrow one for NFM and DSB.
    if (this.currentChannelRate > 0) {
      const bw = this.fmFamilyBandwidth();
      this.demod.setWfmIfBandwidth(this.currentChannelRate, bw / 2, this.currentDemodMode === 1);
      log.info(`[spyService] setWfmIfBandwidth channelRate=${this.currentChannelRate} bw=${bw} cutoff=${bw / 2}`);
    } else {
      log.warn(`[spyService] applyFMOptions: channel rate unknown, skipping setWfmIfBandwidth`);
    }
    log.info(`[spyService] applyFMOptions ${JSON.stringify(fm)}`);
  }

  subscribeOptions(fn: OptionsListener): void   {
    this.optionsListeners.add(fn);
    fn(this.fmOptions);  // replay current to late subscribers
  }
  unsubscribeOptions(fn: OptionsListener): void { this.optionsListeners.delete(fn); }

  // ── AM options ────────────────────────────────────────────────────────
  getAMOptions(): AMOptions { return { ...this.amOptions }; }
  async setAMOption<K extends keyof AMOptions>(key: K, value: AMOptions[K]): Promise<void> {
    this.amOptions = { ...this.amOptions, [key]: value };
    this.applyChannelPlan();   // the AM bandwidth sets the AM channel too
    for (const fn of this.amOptionsListeners) fn(this.amOptions);
    const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
    const cfg = JSON.parse(raw) as Record<string, unknown>;
    cfg.am = { ...this.amOptions };
    await writeFile(CONFIG_PATH, JSON.stringify(cfg, null, 2));
  }
  subscribeAMOptions(fn: AMOptionsListener): void {
    this.amOptionsListeners.add(fn);
    fn(this.amOptions);
  }
  unsubscribeAMOptions(fn: AMOptionsListener): void { this.amOptionsListeners.delete(fn); }

  getSSBOptions(): SSBOptions { return { ...this.ssbOptions }; }
  async setSSBOption<K extends keyof SSBOptions>(key: K, value: SSBOptions[K]): Promise<void> {
    this.ssbOptions = { ...this.ssbOptions, [key]: value };
    // Re-setup the demodulator with the new value if SSB / CW is the active mode.
    this.applyChannelPlan();   // the SSB bandwidth sets the SSB channel too
    for (const fn of this.ssbOptionsListeners) fn(this.ssbOptions);
    const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
    const cfg = JSON.parse(raw) as Record<string, unknown>;
    cfg.ssb = { ...this.ssbOptions };
    await writeFile(CONFIG_PATH, JSON.stringify(cfg, null, 2));
  }
  subscribeSSBOptions(fn: SSBOptionsListener): void {
    this.ssbOptionsListeners.add(fn);
    fn(this.ssbOptions);
  }
  unsubscribeSSBOptions(fn: SSBOptionsListener): void { this.ssbOptionsListeners.delete(fn); }
  private applySsbOptions(): void {
    if (this.currentChannelRate <= 0 || this.currentAudioRate <= 0) return;
    const m = this.currentDemodMode;
    if (m === 4 || m === 6) {
      // USB / LSB — Weaver f_off = bandwidth / 2 (so audio band 0..bandwidth)
      this.demod.setupSsb(this.currentChannelRate, this.currentAudioRate, this.ssbOptions.bandwidthHz / 2);
    } else if (m === 5) {
      // CW — BFO pitch directly + AGC defaults. Attack ≈ 30 Hz (~33 ms
      // time constant) catches new stations quickly; decay ≈ 2 Hz
      // (~500 ms) keeps the gain up across the key-up gaps in CW
      // telegraphy so it doesn't pump on every dot/dash pause.
      this.demod.setupCw(this.currentChannelRate, this.currentAudioRate, this.ssbOptions.bfoPitchHz);
      const fs = this.currentAudioRate;
      this.demod.setCwAgc(true, 30 / fs, 2 / fs);
    }
    log.info(`[spyService] applySsbOptions ${JSON.stringify(this.ssbOptions)}`);
  }

  private applyAMOptions(): void {
    const am = this.amOptions;
    if (this.currentAudioRate > 0) {
      this.demod.setAmBandwidth(this.currentAudioRate, am.bandwidth, this.currentChannelRate);
    }
    // Convert SDR++ rate (per-second) → per-sample α at our audio rate. The
    // demod operates the AGC at the decimated audio rate (carrierAmp is
    // sampled in pass 2 of processAM at i += decimate).
    const fs = this.currentAudioRate > 0 ? this.currentAudioRate : 57000;
    const attackAlpha = am.agcAttack / fs;
    const decayAlpha  = am.agcDecay  / fs;
    this.demod.setAmAgc(am.carrierAgc, attackAlpha, decayAlpha);
    this.demod.setAmSync(am.sync, fs);
    log.info(`[spyService] applyAMOptions ${JSON.stringify(am)}`);
  }

  subscribeDevice(fn: DeviceListener): void   {
    this.deviceListeners.add(fn);
    if (this.deviceInfo) fn(this.deviceInfo);
  }
  unsubscribeDevice(fn: DeviceListener): void { this.deviceListeners.delete(fn); }

  getDeviceInfo(): DeviceInfo | null { return this.deviceInfo; }
  getServerAddress(): { host: string; port: number } { return { host: this.host, port: this.port }; }
  getCurrentIQRate(): number { return this.currentIQRate; }
  /** Active audio output target ("DX7s", "default", "icecast", "naudiodon#N", or empty if not yet started). */
  getAudioDeviceName(): string { return this.currentAudioDeviceName; }
  /** Which sink the audio is going to: the local device, or an icecast mount.
   *  Reported so a front-end can say where the sound actually is. */
  getAudioSink(): 'local' | 'icecast' {
    return this.audioOutput instanceof FfmpegOutput ? 'icecast' : 'local';
  }

  /** Decimation stages in force — the IQ rate is maxSampleRate >> this. */
  getDecStage(): number { return this.currentDecStage; }
  /** Dropped output buffers, when the local sink is the one running. */
  getAudioDrops(): number {
    const out = this.audioOutput as { getDropCount?: () => number } | null;
    return out?.getDropCount?.() ?? 0;
  }
  /** Subscribe to audio start/stop events. The callback fires immediately
   *  with the current state (replay), then on every subsequent change. */
  subscribeAudioState(fn: AudioStateListener): void {
    this.audioStateListeners.add(fn);
    fn(this.audioRunning, this.currentAudioDeviceName);
  }
  unsubscribeAudioState(fn: AudioStateListener): void { this.audioStateListeners.delete(fn); }
  /** Whether the audio sink (icecast publish ffmpeg) is in repeated-failure
   *  state — currently only meaningful for icecast mode. */
  isAudioOutputBroken(): boolean { return this.audioOutputBroken; }
  getAudioOutputErrorTag(): OutputErrorTag | null { return this.audioOutputErrorTag; }
  subscribeAudioOutputState(fn: (broken: boolean, tag: OutputErrorTag | null) => void): void {
    this.audioOutputBrokenListeners.add(fn);
    fn(this.audioOutputBroken, this.audioOutputErrorTag);
  }
  unsubscribeAudioOutputState(fn: (broken: boolean, tag: OutputErrorTag | null) => void): void {
    this.audioOutputBrokenListeners.delete(fn);
  }
  /** WFM pilot power (smoothed). Use with a threshold to detect stereo broadcasts. */
  getPilotPower(): number { return this.demod.getPilotPower(); }
  getPllLocked(): boolean { return this.demod.getPllLocked(); }
  getStereoBadgeLock(): boolean { return this.demod.getStereoBadgeLock(); }
  /** Smoothed signal level in dBFS, gain-compensated. Range typically -120..0. */
  getRssiDbfs(): number { return this.rssiSmoothed; }
  /** Smoothed SNR estimate in dB, derived from instantaneous power variance. */
  getSnrDb(): number { return this.snrSmoothed; }

  // ── Volume / Mute ─────────────────────────────────────────────────────
  private persistVolumeTimer: ReturnType<typeof setTimeout> | null = null;
  getVolume(): number { return this.volume; }
  isMuted(): boolean { return this.muted; }
  /** Apply immediately; persist on disk debounced (300ms). */
  setVolume(v: number): void {
    // Quantize to 1 % increments. Float multiplication earlier in the
    // chain (e.g. setVolume(101 / 100) → 1.0099999999999998) would
    // round-trip back to 101 % once but to 100 % the next call,
    // showing the user '99 / 101' jitter around the unity mark.
    const clamped = Math.max(0, Math.min(1.0, v));
    this.volume = Math.round(clamped * 100) / 100;
    for (const fn of this.volumeListeners) fn(this.volume, this.muted);
    this.schedulePersistVolume();
  }
  setMuted(m: boolean): void {
    this.muted = !!m;
    for (const fn of this.volumeListeners) fn(this.volume, this.muted);
    this.schedulePersistVolume();
  }
  subscribeVolume(fn: (v: number, muted: boolean) => void): void {
    this.volumeListeners.add(fn);
    fn(this.volume, this.muted);
  }
  unsubscribeVolume(fn: (v: number, muted: boolean) => void): void {
    this.volumeListeners.delete(fn);
  }
  private schedulePersistVolume(): void {
    if (this.persistVolumeTimer) clearTimeout(this.persistVolumeTimer);
    this.persistVolumeTimer = setTimeout(() => {
      this.persistVolumeTimer = null;
      this.persistVolumeNow().catch(() => {});
    }, 300);
  }
  private async persistVolumeNow(): Promise<void> {
    await this.persistFields({ volume: this.volume, muted: this.muted });
  }

  getTuneMode(): TuneMode { return this.tuneMode; }
  getTuneStepHz(): number { return this.tuneStepHz; }
  subscribeTuneMode(fn: TuneModeListener): void {
    this.tuneModeListeners.add(fn);
    fn(this.tuneMode);
  }
  unsubscribeTuneMode(fn: TuneModeListener): void { this.tuneModeListeners.delete(fn); }
  subscribeTuneStep(fn: TuneStepListener): void {
    this.tuneStepListeners.add(fn);
    fn(this.tuneStepHz);
  }
  unsubscribeTuneStep(fn: TuneStepListener): void { this.tuneStepListeners.delete(fn); }
  setTuneMode(mode: TuneMode): void {
    if (this.tuneMode === mode) return;
    this.tuneMode = mode;
    for (const fn of this.tuneModeListeners) fn(mode);
    this.persistField('tuneMode', mode).catch(() => {});
  }
  /// The step key the receiver is currently on, so a retune can tell when it
  /// has crossed into a band with a different raster.
  private stepKey = '';

  /**
   * The step to use for a mode and frequency: what was last chosen there, or
   * the band's own raster, or — for SSB and CW, which have no raster — the
   * current step snapped into the mode's list.
   */
  private stepFor(mode: number, hz: number): number {
    const list = tuneStepValuesForMode(mode);
    const key = tuneStepKey(mode, hz);
    let remembered = this.tuneStepByMode[key];
    // A config written before AM was split by band has a bare "2". That value
    // was chosen on medium wave, since that is where the old default sat.
    if (remembered === undefined && key === '2:mw') remembered = this.tuneStepByMode['2'];
    if (typeof remembered === 'number' && list.includes(remembered)) return remembered;
    const preferred = defaultTuneStepFor(mode, hz);
    if (preferred !== null && list.includes(preferred)) return preferred;
    return snapTuneStepToList(this.tuneStepHz, list);
  }

  /**
   * Move the step to the band's raster when a retune crosses into one. Only on
   * a crossing: inside a band the step is the user's to set, and re-applying a
   * default under every dial detent would fight them.
   */
  private applyStepForBand(hz: number): void {
    const key = tuneStepKey(this.currentDemodMode, hz);
    if (key === this.stepKey) return;
    if (this.stepKey) this.tuneStepByMode[this.stepKey] = this.tuneStepHz;
    this.stepKey = key;
    const next = this.stepFor(this.currentDemodMode, hz);
    if (next === this.tuneStepHz) return;
    this.tuneStepHz = next;
    log.info(`[spyService] step ${next} for ${key}`);
    for (const fn of this.tuneStepListeners) fn(next);
    this.persistField('tuneStepHz', next).catch(() => {});
    this.persistField('tuneStepByMode', this.tuneStepByMode).catch(() => {});
  }

  setTuneStepHz(hz: number): void {
    if (!(hz > 0) || this.tuneStepHz === hz) return;
    this.tuneStepHz = hz;
    // Remember under the current mode and band, so a round trip restores the
    // value the user explicitly picked here rather than a clamped version of
    // an unrelated one.
    this.tuneStepByMode[tuneStepKey(this.currentDemodMode, this._currentFreq)] = hz;
    this.stepKey = tuneStepKey(this.currentDemodMode, this._currentFreq);
    for (const fn of this.tuneStepListeners) fn(hz);
    this.persistField('tuneStepHz', hz).catch(() => {});
    this.persistField('tuneStepByMode', this.tuneStepByMode).catch(() => {});
  }

  getDemodMode(): number { return this.currentDemodMode; }
  // True only while connect()'s config-restore block is firing
  // demodModeListeners. Lets the Tune dial distinguish hydration from a
  // real (user-driven) mode change and skip its preset auto-jump — the
  // fire loop is synchronous, so a plain flag is race-free.
  private configRestoreFire = false;
  isConfigRestoreFire(): boolean { return this.configRestoreFire; }
  subscribeDemodMode(fn: DemodModeListener): void {
    this.demodModeListeners.add(fn);
    fn(this.currentDemodMode);
  }
  unsubscribeDemodMode(fn: DemodModeListener): void { this.demodModeListeners.delete(fn); }
  setDemodMode(mode: number): void {
    if (this.currentDemodMode === mode) return;
    const prevMode = this.currentDemodMode;
    // Remember the step the user had for the outgoing mode so a future
    // round trip restores it. Cheap and lets WFM 100 kHz / AM 9 kHz /
    // SSB 100 Hz / etc. each stay sticky per band.
    this.tuneStepByMode[tuneStepKey(prevMode, this._currentFreq)] = this.tuneStepHz;
    this.currentDemodMode = mode;
    this.muteUntil = Math.max(this.muteUntil, Date.now() + 100);
    this.demod.reset();
    // Each mode has a channel of its own (src/channel.ts); this also sets
    // the IF NR up at that channel's rate.
    this.applyChannelPlan();
    // Restore the step we last used in this mode, if known and still
    // valid for the mode's candidate list. Otherwise fall back to
    // snapping the previous step into the new mode's range.
    // Move the key with the mode, before the step is read for it. Without
    // this the key still named the outgoing band when the next retune ran, so
    // applyStepForBand filed the incoming mode's step under the band being
    // left — which is how short wave came to remember 100 kHz, a step from
    // FM that it had never been tuned with.
    this.stepKey = tuneStepKey(mode, this._currentFreq);
    const next = this.stepFor(mode, this._currentFreq);
    if (next !== this.tuneStepHz) {
      this.tuneStepHz = next;
      this.persistField('tuneStepHz', next).catch(() => {});
      for (const fn of this.tuneStepListeners) fn(this.tuneStepHz);
    }
    this.persistField('tuneStepByMode', this.tuneStepByMode).catch(() => {});
    // SSB / CW need the Weaver oscillator (and BFO for CW) re-tuned whenever
    // the active mode lands on 4 / 5 / 6. applySsbOptions is a no-op for
    // other modes.
    this.applySsbOptions();
    log.info(`[spyService] setDemodMode ${mode}`);
    this.persistField('demodMode', mode).catch(() => {});
    for (const fn of this.demodModeListeners) fn(mode);
    // If we crossed the AM ↔ non-AM boundary, the gain to send changes too.
    const wasAm = prevMode === 2;
    const isAm = mode === 2;
    // Extends the mode-change mute (set to +100 above) for the gain transient.
    if (wasAm !== isAm) this.sendLiveGain('mode');
    this.onGainLanding('mode');
    this.restartIfRateChanged().catch((e) =>
      log.error(`[spyService] rate change on mode switch: ${e}`));
  }

  /**
   * The IQ rate is resolved per mode (WFM needs 200 kS/s, the rest 96), but
   * only when a stream starts. Switching from AM to WFM on a connection that
   * came up in AM kept the AM rate: on the V4 that is 150 kS/s, too narrow for
   * a broadcast FM signal, and it was heard as a harsh buzz whatever the gain
   * (2026-09-24, iPad on the V4). Restart the stream when the mode now wants a
   * different rate; leave it alone when it does not.
   */
  private async restartIfRateChanged(): Promise<void> {
    const info = this.deviceInfo;
    if (!info || !this.connected || !this.audioRunning) return;
    const cfg = await this.loadConfig();
    const want = resolveDeviceSettings(
      info,
      { iqDecimation: cfg.iqDecimation, audioDecimate: cfg.audioDecimate,
        amGain: this.amGain, fmGain: this.fmGain, devices: cfg.devices },
      this.currentDemodMode, this.currentFreq || cfg.lastFrequency || 0);
    if (want.iqRate === this.currentIQRate) return;
    log.info(`[spyService] mode ${this.currentDemodMode} wants ${want.iqRate} S/s, ` +
             `stream is at ${this.currentIQRate}: restarting it`);
    await this.startAudio(cfg);
  }

  async startAudio(cfg?: Config): Promise<void> {
    if (this.audioRunning) await this.stopAudio();
    if (this.audioOutputBroken) {
      this.audioOutputBroken = false;
      this.audioOutputErrorTag = null;
      for (const fn of this.audioOutputBrokenListeners) fn(false, null);
    }
    if (!cfg) cfg = await this.loadConfig();
    if (!cfg.audioEnabled) return;
    if (!this.deviceInfo) {
      log.warn('[spyService] startAudio: no deviceInfo yet');
      return;
    }

    const info = this.deviceInfo;
    // SDR++ formula: actualRate = MaximumSampleRate / 2^decimationStage
    // Config provides decimation OFFSET from MinimumIQDecimation (matches SDR++ srId)
    // Default lowered from 2 → 1 (iqRate doubles from ~228 kHz to ~456 kHz on
    // Airspy HF+) so the Nyquist band sits well past the FM IF passband, and
    // far-adjacent stations no longer alias back into the user-visible
    // baseband. With iqRate=228 kHz an FM station 170 kHz off-tune used to
    // wrap to −58 kHz baseband (inside our IF LPF), so even the narrow BW
    // settings (90/100 kHz) couldn't suppress it — symptom was "switching BW
    // barely changes anything; 80 MHz tuned still leaks 80.17 MHz".
    //
    // All of that reasoning is about ONE receiver. These settings are offsets
    // and divisors, so the same stored numbers mean different rates on a
    // different frontend — resolveDeviceSettings corrects for the device that
    // actually answered, and files the result under its own key so switching
    // receivers is not a one-way trip. See src/deviceSettings.ts.
    const useAm = this.currentDemodMode === 2;
    const resolved = resolveDeviceSettings(
      info,
      { iqDecimation: cfg.iqDecimation, audioDecimate: cfg.audioDecimate,
        amGain: this.amGain, fmGain: this.fmGain, devices: cfg.devices },
      this.currentDemodMode,
      // The gain an 8 bit front end can stand depends on the band, not on the
      // demod mode: mediumwave saturates it and shortwave does not.
      this.currentFreq || cfg.lastFrequency || 0);
    const decStage = resolved.decStage;
    const iqRate = resolved.iqRate;
    const audioDecimate = resolved.audioDecimate;
    const audioRate = Math.round(iqRate / audioDecimate);
    // Do NOT overwrite currentDemodMode here — it has already been set by
    // connect-time hydration (cfg.demodMode) and may have been updated since
    // by setDemodMode() (e.g., from a connectListener pushing a preset's mode).
    this.currentAudioDecimate = audioDecimate;
    // The gain index for the current demod mode. AM uses amGain (typically
    // lowered to dodge IMD from strong MW stations), other modes use fmGain.
    // Both, for the band being tuned: the dial rows show both, and a mode
    // switch later must find the other scope's value for this band too.
    const gain = resolved.gainIndex;
    const tunedHz = this.currentFreq || cfg.lastFrequency || 0;
    const other = resolveDeviceSettings(
      info,
      { amGain: this.amGain, fmGain: this.fmGain, devices: cfg.devices },
      useAm ? RX_MODE.NFM : RX_MODE.AM, tunedHz).gainIndex;
    const [am, fm] = useAm ? [gain, other] : [other, gain];
    const amMoved = am !== this.amGain, fmMoved = fm !== this.fmGain;
    this.amGain = am;
    this.fmGain = fm;
    if (amMoved) for (const fn of this.amGainListeners) fn(am, this.maxGain);
    if (fmMoved) for (const fn of this.fmGainListeners) fn(fm, this.maxGain);
    this.currentDecStage = decStage;
    const channels = 2; // always stereo PCM (mono modes duplicate L=R)
    this.currentAudioRate = audioRate;
    this.currentIQRate = iqRate;
    // File what was USED under this receiver, so the next connection to it
    // restores rather than re-derives, and a different receiver is not handed
    // these numbers. Written out only the first time a receiver is seen: that
    // changes no setting the user touched, so nothing else would ever save it.
    {
      const key = deviceKey(info.deviceType, info.deviceSerial);
      const hadProfile = !!cfg.devices?.[key];
      adoptDeviceSettings(resolved, cfg, info, this.currentDemodMode, tunedHz);
      this.devices = cfg.devices;
      if (!hadProfile) {
        this.persistDeviceProfile(key, cfg.devices![key], {
          iqDecimation: cfg.iqDecimation, audioDecimate: cfg.audioDecimate,
          ...(useAm ? { amGain: cfg.amGain } : { fmGain: cfg.fmGain }),
        }).catch((e) =>
          log.error(`[spyService] could not store the profile for ${key}: ${e}`));
        log.info(`[spyService] new receiver ${key}: iqDecimation=${resolved.iqDecimationOffset} ` +
                 `iqRate=${iqRate} audioDecimate=${audioDecimate} gain=${gain}`);
      }
    }
    // The channel for the mode in force, then every detector filter at its
    // rate (stereo decode, FM/AM/SSB options).
    this.applyChannelPlan();

    log.info(`[spyService] startAudio decStage=${decStage} iqRate=${iqRate} audioRate=${audioRate} gain=${gain}`);

    // Build audio output. The engine is picked from the output mode, not a
    // separate setting: local → naudiodon, icecast → ffmpeg (the only path
    // that still implements icecast SOURCE + MP3 encode in-process).
    // Tests only: DECK_RX_AUDIO_FILE sends the PCM to a file and nothing to a
    // device (FileOutput).
    if (process.env.DECK_RX_AUDIO_FILE) {
      this.audioOutput = new FileOutput(process.env.DECK_RX_AUDIO_FILE);
    } else if (cfg.ffmpeg?.mode === 'icecast') {
      const ffOut = new FfmpegOutput({
        icecastUrl:      cfg.ffmpeg?.icecastUrl,
        icecastPassword: cfg.ffmpeg?.icecastPassword,
        bitrate:         cfg.ffmpeg?.bitrate,
      });
      ffOut.setStateChangeHandler((broken, info) => {
        if (this.audioOutputBroken === broken) return;
        this.audioOutputBroken = broken;
        this.audioOutputErrorTag = broken ? (info?.tag ?? 'Other') : null;
        if (broken) log.warn(`[spyService] audio output broken (${info?.tag}): ${info?.raw ?? '(no detail)'}`);
        else log.info('[spyService] audio output recovered');
        for (const fn of this.audioOutputBrokenListeners) fn(broken, this.audioOutputErrorTag);
      });
      this.audioOutput = ffOut;
      this.currentAudioDeviceName = 'icecast';
    } else {
      this.audioOutput = new NaudiodonOutput(cfg.naudiodon ?? {});
      // Surface the resolved name when we have one; falls back to id for old
      // configs that only set deviceId.
      this.currentAudioDeviceName = cfg.naudiodon?.deviceName
        || (cfg.naudiodon?.deviceId !== undefined ? `naudiodon#${cfg.naudiodon.deviceId}` : 'naudiodon default');
    }
    await this.audioOutput.start(audioRate, channels);
    this.demod.reset();
    this.currentIQRate = iqRate;
    this.iqnr.setMode(this.currentDemodMode as DemodMode, this.currentChannelRate);
    // Mute initial period to suppress device-startup pop and demodulator
    // transient (atan2 with near-zero prev I/Q, AM DC settling).
    this.muteUntil = Math.max(this.muteUntil, Date.now() + 500);

    // Attach IQ data listener BEFORE enabling streaming
    let iqCount = 0;
    let lastDiag = 0;
    // AM-mode spectrum probe: every 2 s log per-bin dBFS at fixed offsets so
    // we can see exactly which neighbour station is leaking through.
    let lastSpec = 0;
    // Wide-range spectrum probe (within ±Nyquist of IQ rate 228 kHz = ±114 kHz).
    // Includes potential alias offsets so we can spot signals folded back from
    // far-away strong stations (e.g. 954 kHz @ tune 1314 → folds to +96 kHz if
    // SpyServer's anti-alias is weak).
    const SPEC_OFFSETS = [
      -108000, -96000, -72000, -54000,
      -45000, -36000, -27000, -18000, -9000, 0, 9000, 18000, 27000, 36000, 45000,
      54000, 72000, 96000, 108000,
    ];
    this.iqListener = (p: IQPacket) => {
      if (iqCount < 3) { log.info(`[spyService] iqData fmt=${p.format} len=${p.body.length} gainDb=${p.gainDb}`); iqCount++; }
      // RSSI + SNR from IQ samples (INT16 LE: 4 bytes per I,Q pair).
      // Powers normalised to int16 full-scale to keep within JS double precision.
      //
      // For FM modes (WFM / NFM) the meanP is taken from the post-IF-LPF
      // power tracked inside the demodulator — otherwise strong neighbours
      // sitting in the SpyServer's ±228 kHz baseband (e.g. TBS 79.5 MHz
      // when the user is tuned to 79.7 MHz) contribute to the RSSI and
      // peg the S-meter on a supposedly empty channel. AM / SSB / CW
      // keep the raw-IQ measurement because their IF LPFs are narrower
      // and run inside processAM/SSB/CW; the WFM IF LPF is the relevant
      // one for FM modes here.
      if (p.format === 'int16') {
        const NORM = 32767 * 32767;
        const isFm = this.currentDemodMode === 0 || this.currentDemodMode === 1;
        let sumP = 0, sumP2 = 0;
        const N = p.body.length >> 2;
        for (let i = 0; i < N; i++) {
          const I = p.body.readInt16LE(i * 4);
          const Q = p.body.readInt16LE(i * 4 + 2);
          const power = (I * I + Q * Q) / NORM;  // 0..~2 typical
          sumP  += power;
          sumP2 += power * power;
        }
        const meanP  = isFm
          ? (this.demod.getWfmInBandMeanP() / NORM)
          : (sumP  / Math.max(1, N));
        const meanP2 = sumP2 / Math.max(1, N);
        // Whole-band power of this packet, for the gain search to see a gain
        // step land. Every station in the span together, so one AM station's
        // modulation barely moves it.
        const wideP = sumP / Math.max(1, N);
        this.packetPowerDb = wideP > 0 ? 10 * Math.log10(wideP) : -120;
        this.packetPowerAt = Date.now();
        // RSSI: RMS power → dBFS, gain-compensated
        const dbfs = meanP > 0 ? 10 * Math.log10(meanP) : -120;
        const corrected = dbfs - p.gainDb;
        this.rssiSmoothed = 0.9 * this.rssiSmoothed + 0.1 * corrected;
        // SNR: mean²/variance of instantaneous power. Pure carrier → very high,
        // pure noise → ~0 dB. Useful for FM (constant envelope); noisy for AM.
        const varP = Math.max(1e-9, meanP2 - meanP * meanP);
        const snrLin = (meanP * meanP) / varP;
        const snrDbRaw = 10 * Math.log10(snrLin);
        const snrDb = Math.max(-10, Math.min(60, snrDbRaw));
        this.snrSmoothed = 0.9 * this.snrSmoothed + 0.1 * snrDb;
      }
      // Fan out the raw IQ packet to stream subscribers (FFT Display dial).
      // Must run BEFORE the audioOutput early return so subscribers still
      // see packets when the audio path is being rebuilt mid-stream.
      if (this.iqStreamListeners.size > 0 && p.format === 'int16') {
        for (const fn of this.iqStreamListeners) {
          try { fn(p.body, this.currentIQRate, this._currentFreq); }
          catch (e) { log.warn(`[spyService] iqStream listener threw: ${e}`); }
        }
      }
      if (!this.audioOutput) return;
      // The channel first (src/channel.ts): the detectors run at its rate and
      // drop from there to the stream's fixed audio rate.
      const dec = this.chPlan?.audioDecimation ?? this.currentAudioDecimate;
      const channelBody = this.channelizer.process(p.body);
      // IF-domain NR — when enabled, run the channel through IqNr BEFORE
      // demodulation, where SDR++ runs its IF NR (on the VFO's output).
      // Output is a new Buffer of the same length / format that we feed into
      // the existing demod functions unchanged.
      const iqBody = this.fmOptions.ifnr ? this.iqnr.processBuffer(channelBody) : channelBody;
      // The RF gain is not a volume control any more. It used to be carried
      // into the audio as gain/maxGain so that the Gain row audibly did
      // something on FM, which is amplitude-invariant. That assumed one kind
      // of receiver: on the HF+ index 8 is "no attenuation" and it is usually
      // run there, so the ratio was 1. The V4's index is tuner gain on a
      // 29-step list, run low to stay out of overload, so the same ratio made
      // it quiet (3/29, about -20 dB) or silent at 0 (2026-09-25, Solo on the
      // V4 at FM gain 0: peak 0). Gain sets sensitivity per receiver;
      // loudness is the volume control's.
      // The FM detectors do follow the IQ rate, though: their output is the
      // phase step per sample, so it is scaled back to the reference rate
      // (fmOutputScale in demodulator.ts). SSB and CW are amplitudes and are
      // not scaled.
      const fmScale = fmOutputScale(this.currentChannelRate);
      let pcm: Int16Array;
      if (this.currentDemodMode === 2) {
        // Constants, not the gain ratio; why and how they were chosen is at
        // their definition in demodulator.ts (test/audioLevels.test.ts).
        pcm = this.demod.processAM(iqBody, dec, AM_AGC_OFF_SCALE);
      } else if (this.currentDemodMode === 1) {
        pcm = this.fmOptions.stereo
          ? this.demod.processWFMStereo(iqBody, dec, WFM_STEREO_GAIN * fmScale)
          : this.demod.processWFM(iqBody, dec, WFM_GAIN * fmScale);
      } else if (this.currentDemodMode === 4 || this.currentDemodMode === 6) {
        // USB (mode 4) / LSB (mode 6) — Weaver SSB demod. f_off = bandwidth/2
        // so the audio band ends up 0..bandwidth (default 2.4 kHz).
        this.demod.setupSsb(this.currentChannelRate, this.currentAudioRate, this.ssbOptions.bandwidthHz / 2);
        this.demod.setSsbAgc(this.ssbOptions.agc, this.currentAudioRate);
        pcm = this.demod.processSSB(iqBody, dec, this.currentDemodMode === 4 ? 'USB' : 'LSB', SSB_GAIN);
      } else if (this.currentDemodMode === 5) {
        // CW (mode 5) — direct frequency-shift by BFO (default 700 Hz).
        this.demod.setupCw(this.currentChannelRate, this.currentAudioRate, this.ssbOptions.bfoPitchHz);
        pcm = this.demod.processCW(iqBody, dec, CW_GAIN);
      } else if (this.currentDemodMode === 7) {
        // RAW is SDR++'s "no demodulation": the IQ itself goes out as audio,
        // for an external decoder. Nothing here consumes that, and a stand-in
        // detector (it used to fall to NFM) only made it sound like something
        // it is not, so it plays silence. Stereo-interleaved like the rest.
        pcm = new Int16Array(Math.floor((iqBody.length >> 2) / dec) * 2);
      } else {
        // NFM (mode 0) — also catches DSB (3), which has no detector of its
        // own and falls through to narrow FM.
        pcm = this.demod.processFM(iqBody, dec, NFM_GAIN * fmScale);
      }
      // Steady tones out of AM and SSB (not CW: its signal is one).
      const mode = this.currentDemodMode;
      const notch = (mode === 2 && this.amOptions.autoNotch)
        || ((mode === 4 || mode === 6) && this.ssbOptions.autoNotch);
      if (notch !== this.autoNotch.enabled) { this.autoNotch.reset(); this.autoNotch.enabled = notch; }
      if (notch) {
        this.autoNotch.configure(this.currentAudioRate);
        this.autoNotch.process(pcm, 2);
      }
      // Then the hiss (after the notches, so a whistle is not mistaken for
      // the noise floor of its bins). Mono: AM / SSB / CW carry L = R.
      const nrOn = (mode === 2 && this.amOptions.nr)
        || ((mode === 4 || mode === 5 || mode === 6) && this.ssbOptions.nr);
      if (nrOn !== this.audioNrOn) { this.ifnrL.reset(); this.audioNrOn = nrOn; }
      if (nrOn && this.currentAudioRate > 0) {
        this.ifnrL.configure(this.currentAudioRate);
        this.ifnrL.setMaxCutDb(mode === 2 ? this.amOptions.nrDepth : this.ssbOptions.nrDepth);
        const frames = pcm.length >> 1;
        const mono = new Float64Array(frames);
        for (let i = 0; i < frames; i++) mono[i] = pcm[2 * i];
        const y = this.ifnrL.process(mono);
        for (let i = 0; i < frames; i++) {
          const v = y[i];
          const s = v >= 32767 ? 32767 : v <= -32767 ? -32767 : Math.round(v);
          pcm[2 * i] = s; pcm[2 * i + 1] = s;
        }
      }
      // Diagnostic log every 3 s: detect silent output from DSP issues.
      const _now = Date.now();
      if (_now - lastDiag > 3000) {
        let pcmSumSq = 0;
        for (let i = 0; i < pcm.length; i++) pcmSumSq += pcm[i] * pcm[i];
        const pcmRms = Math.sqrt(pcmSumSq / Math.max(1, pcm.length));
        // IQ-side stats to distinguish "no input signal" vs "DSP killed it".
        let iqSumSq = 0;
        const N = p.body.length >> 2;
        for (let i = 0; i < N; i++) {
          const I = p.body.readInt16LE(i * 4);
          const Q = p.body.readInt16LE(i * 4 + 2);
          iqSumSq += I * I + Q * Q;
        }
        const iqRms = Math.sqrt(iqSumSq / Math.max(1, N));
        const pilotP = this.demod.getPilotPower();
        const ifd = this.demod.getAmDiag();
        const nrG = this.fmOptions.ifnr ? `nrG=${this.iqnr.getAvgGain().toFixed(3)}` : '';
        // pcmRms is the raw (pre-leveling) demod level. mkup is the static
        // per-band gain; lvlG is the optional AGC gain (1 when AGC off). The
        // output level ≈ pcmRms × mkup × lvlG × audioGain — read mkup to judge
        // whether a band needs its cfg.audioMakeup tweaked.
        const mkup = this.modeMakeup[this.currentDemodMode] ?? 1;
        log.info(`[spyService] diag mode=${this.currentDemodMode} pcmRms=${pcmRms.toFixed(0)} iqRms=${iqRms.toFixed(0)} pilotP=${pilotP.toFixed(4)} ifPre=${ifd.pre.toFixed(0)} ifPost=${ifd.post.toFixed(0)} mkup=${mkup.toFixed(2)} lvlG=${this.leveler.gain.toFixed(3)} ${nrG}`);
        lastDiag = _now;
      }
      // AM spectrum probe (only meaningful for AM mode). Emits two lines:
      //   spec/raw   — power per bin in the original IQ stream
      //   spec/filt  — same bins after passing through an independent copy of
      //                the IF LPF (16th-order Butterworth at am.bandwidth/2)
      // Bin-by-bin difference = effective LPF attenuation.
      if (this.currentDemodMode === 2 && _now - lastSpec > 2000 && this.currentIQRate > 0) {
        const raw  = this.demod.measureChannelPowers(p.body, this.currentIQRate, SPEC_OFFSETS);
        const filt = this.demod.measureFilteredChannelPowers(p.body, this.currentIQRate, this.amOptions.bandwidth, SPEC_OFFSETS);
        const prod = this.demod.measurePostIfChannelPowers(this.currentChannelRate, SPEC_OFFSETS);
        const fmt = (vals: number[]) => SPEC_OFFSETS.map((f, i) => {
          const k = f === 0 ? '  0k' : `${f >= 0 ? '+' : ''}${(f / 1000).toFixed(0)}k`.padStart(4);
          return `${k}=${vals[i].toFixed(0).padStart(4)}`;
        }).join(' ');
        const tuned = this._currentFreq;
        log.info(`[spyService] spec/raw  freq=${tuned} ${fmt(raw)}`);
        log.info(`[spyService] spec/filt freq=${tuned} ${fmt(filt)}`);
        log.info(`[spyService] spec/prod freq=${tuned} ${fmt(prod)}`);
        lastSpec = _now;
      }
      const muted = Date.now() < this.muteUntil || this.muted;
      // ── Output loudness leveling (see audioLeveling.ts) ────────────────
      // STATIC per-band makeup × master audioGain is the default leveller —
      // a fixed gain per band, NO dynamic motion (no pumping). The adaptive
      // AGC is opt-in (audioLeveling) and, when off, leveler.gain stays 1 so
      // the level gain below is just the static `sg`. The soft limiter (applied
      // per sample) is an instantaneous peak ceiling, not a slow AGC. User
      // `volume` (0..1.0) attenuates on top.
      const makeup = this.modeMakeup[this.currentDemodMode] ?? 1;
      const sg = makeup * this.audioGain;     // static per-band level gain
      const frames = channels > 0 ? pcm.length / channels : pcm.length;
      const dt = audioRate > 0 ? frames / audioRate : 0;
      const gainBefore = this.leveler.gain;   // 1 when the AGC is disabled
      // When the AGC is on: snap straight to target on the first unmuted buffer
      // (mute-lift / startup-mute end) so audio returns at full level at once;
      // normal buffers advance one step and ramp across the buffer (anti-zipper)
      // and are FROZEN while muted. All no-ops (gain stays 1) when AGC is off.
      const justUnmuted = !muted && this.lastBufferMuted;
      if (justUnmuted) this.leveler.snap(pcm, makeup);
      else if (!muted) this.leveler.observe(pcm, makeup, dt);
      const gainAfter = this.leveler.gain;
      const lgPrev = sg * (justUnmuted ? gainAfter : gainBefore);
      const lgNext = sg * gainAfter;
      const lgStep = pcm.length > 0 ? (lgNext - lgPrev) / pcm.length : 0;
      const vol = this.volume;
      // 8 ms ramp at the audioRate (channels-interleaved). Long enough to
      // hide the amplitude step at the mute boundary; short enough that
      // the listener doesn't notice a fade. naudiodon's ~145 ms cushion
      // (maxQueue=4) still delays the audible boundary, but with the
      // step itself ramped the boundary becomes a soft envelope instead
      // of a click.
      const FADE_MS = 8;
      const fadeFrames = Math.max(1, Math.floor(audioRate * FADE_MS / 1000));
      const fadeLen = Math.min(fadeFrames * channels, pcm.length);
      if (muted) {
        if (!this.lastBufferMuted) {
          // Fade-out at mute entry: ramp the head of this buffer from
          // 1 → 0 (applying level gain × volume), then zero the rest. The
          // previous buffer played at full level so the head continues
          // from there smoothly.
          for (let i = 0; i < fadeLen; i++) {
            const g = (1 - i / fadeLen) * vol * (lgPrev + lgStep * i);
            pcm[i] = softLimit(pcm[i] * g);
          }
          pcm.fill(0, fadeLen);
        } else {
          pcm.fill(0);
        }
      } else if (this.lastBufferMuted) {
        // Fade-in at mute lift: ramp the head from 0 → 1, full level after.
        for (let i = 0; i < fadeLen; i++) {
          const g = (i / fadeLen) * vol * (lgPrev + lgStep * i);
          pcm[i] = softLimit(pcm[i] * g);
        }
        for (let i = fadeLen; i < pcm.length; i++) {
          pcm[i] = softLimit(pcm[i] * vol * (lgPrev + lgStep * i));
        }
      } else {
        for (let i = 0; i < pcm.length; i++) {
          pcm[i] = softLimit(pcm[i] * vol * (lgPrev + lgStep * i));
        }
      }
      this.lastBufferMuted = muted;
      // Audio tap — file-flag-triggered, same pattern as the LCD-dump hook.
      // touch /tmp/deck-rx-audio-record to start; rm /tmp/deck-rx-audio-record
      // to stop. While the flag exists every PCM buffer is appended to a
      // single WAV file (path printed in the log) so the user can compare
      // the deck-rx output to a SDR++ recording of the same station.
      this.tapAudio(pcm, audioRate, channels);
      // muted is the same flag used above to drive the ramp; relay it
      // to the sink so its ASRC drift-control loop suspends observation
      // while we're feeding zero PCM (writableLength readings during
      // mute don't reflect crystal drift).
      this.audioOutput.write(pcm, muted);
    };
    this.client.on('iqData', this.iqListener);

    // SDR++ start sequence (main.cpp:120-141):
    //   IQ_FORMAT → IQ_DECIMATION → IQ_FREQUENCY → STREAMING_MODE → GAIN → IQ_DIGITAL_GAIN → STREAMING_ENABLED
    const freqHz = this._currentFreq > 0 ? this._currentFreq : 100_000_000;
    const digitalGain = computeDigitalGain(info.deviceType, gain, decStage, info.maxGainIndex);
    this.client.setSetting(SETTING_IQ_FORMAT,         STREAM_FORMAT_INT16);
    this.client.setSetting(SETTING_IQ_DECIMATION,     decStage);
    this.client.setSetting(SETTING_IQ_FREQUENCY,      freqHz);
    this.client.setSetting(SETTING_STREAMING_MODE,    STREAM_MODE_IQ_ONLY);
    this.client.setSetting(SETTING_GAIN,              gain);
    this.client.setSetting(SETTING_IQ_DIGITAL_GAIN,   digitalGain);
    this.client.setSetting(SETTING_STREAMING_ENABLED, 1);

    this.audioRunning = true;
    log.info(`[spyService] audio started mode=${this.currentDemodMode} iqRate=${iqRate} audioRate=${audioRate} freq=${freqHz} digitalGain=${digitalGain}`);
    for (const fn of this.audioStateListeners) fn(true, this.currentAudioDeviceName);
    // The stream came up on the band's gain; this station may have its own.
    this.gainHwDirty = true;
    this.onGainLanding('stream start');
  }

  async stopAudio(): Promise<void> {
    if (this.iqListener) {
      this.client.off('iqData', this.iqListener);
      this.iqListener = null;
    }
    try { this.client.stopStreaming(); } catch {}
    const out = this.audioOutput;
    this.audioOutput = null;
    if (out) { try { await out.stop(); } catch {} }
    const wasRunning = this.audioRunning;
    this.audioRunning = false;
    if (wasRunning) {
      for (const fn of this.audioStateListeners) fn(false, this.currentAudioDeviceName);
    }
  }

  isAudioRunning(): boolean { return this.audioRunning; }

  private async loadConfig(): Promise<Config> {
    const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
    const cfg = JSON.parse(raw) as Partial<Config>;
    return {
      host:          cfg.host          ?? '192.168.1.100',
      port:          cfg.port          ?? 8888,
      source:        asIQSource(cfg.source),
      enabled:       cfg.enabled       ?? true,
      audioEnabled:  cfg.audioEnabled  ?? false,
      demodMode:     cfg.demodMode     ?? 1,
      lastFrequency: cfg.lastFrequency,
      iqDecimation:  cfg.iqDecimation  ?? 1,
      audioDecimate: cfg.audioDecimate ?? 1,
      // Carried, not defaulted: this map is what makes a second receiver
      // possible. Dropping it here made every connection look like a first
      // one, and the write that follows a first one then wiped the other
      // receivers' profiles (measured on the deck 2026-09-21).
      devices:       cfg.devices,
      gain:          cfg.gain,
      amGain:        cfg.amGain,
      fmGain:        cfg.fmGain,
      naudiodon:     cfg.naudiodon,
      ffmpeg:        cfg.ffmpeg,
      fm:            cfg.fm,
      am:            cfg.am,
      volume:        cfg.volume,
      audioGain:     cfg.audioGain,
      audioMakeup:   cfg.audioMakeup,
      audioLeveling: cfg.audioLeveling,
      autoGain:      cfg.autoGain,
      muted:         cfg.muted,
      tuneMode:      cfg.tuneMode === 'preset' || cfg.tuneMode === 'vfo' ? cfg.tuneMode : undefined,
      tuneStepHz:    typeof cfg.tuneStepHz === 'number' && cfg.tuneStepHz > 0 ? cfg.tuneStepHz : undefined,
      jpRegion:      isJpRegion(cfg.jpRegion) ? cfg.jpRegion : undefined,
      autoSyncSdrpp: !!cfg.autoSyncSdrpp,
      // Read by syncClient.ts / antennaSelector.ts, not here; carried so a whole-config rewrite
      // (updateAudioConfig) does not drop them.
      syncHubs:      typeof cfg.syncHubs === 'string' ? cfg.syncHubs : undefined,
      antselHosts:   typeof cfg.antselHosts === 'string' ? cfg.antselHosts : undefined,
      antselDefault: typeof cfg.antselDefault === 'number' ? cfg.antselDefault : undefined,
    };
  }

  /** Audio output tap — when /tmp/deck-rx-audio-record exists, every PCM
   *  buffer is appended to a WAV file so the user can capture deck-rx's
   *  audio output for offline analysis (e.g. spectrum comparison with a
   *  SDR++ recording of the same station). The flag's existence is
   *  polled at 2 Hz; toggling the flag opens/closes the WAV cleanly with
   *  a finalised RIFF header.
   *
   *  This is intentionally not a per-listener pub/sub API — the file-flag
   *  pattern matches the existing LCD-dump hook, doesn't require any
   *  external Node script, and the user can scp the WAV elsewhere. */
  private tapAudio(pcm: Int16Array, rate: number, channels: number): void {
    const FLAG = '/tmp/deck-rx-audio-record';
    const now = Date.now();
    if (now - this.audioTapLastCheck > 500) {
      this.audioTapLastCheck = now;
      const fs = require('fs') as typeof import('fs');
      const wanted = fs.existsSync(FLAG);
      if (wanted && this.audioTapFd === null) {
        const ts = new Date().toISOString().replace(/[:T]/g, '-').replace(/\..+$/, '');
        const path = `/tmp/deck-rx-audio-${ts}.wav`;
        try {
          const fd = fs.openSync(path, 'w');
          // Reserve a 44-byte RIFF header; we patch in the data-chunk size
          // on close so the file is playable even mid-stream (some apps
          // will play it as-is and skip past the trailing silence).
          const stub = Buffer.alloc(44);
          stub.write('RIFF', 0);  stub.writeUInt32LE(36, 4);   stub.write('WAVE', 8);
          stub.write('fmt ', 12); stub.writeUInt32LE(16, 16);  stub.writeUInt16LE(1, 20);    // PCM
          stub.writeUInt16LE(channels, 22);
          stub.writeUInt32LE(rate, 24);
          stub.writeUInt32LE(rate * channels * 2, 28);
          stub.writeUInt16LE(channels * 2, 32); stub.writeUInt16LE(16, 34);
          stub.write('data', 36); stub.writeUInt32LE(0, 40);
          fs.writeSync(fd, stub);
          this.audioTapFd = fd;
          this.audioTapPath = path;
          this.audioTapBytes = 0;
          this.audioTapRate = rate;
          this.audioTapChannels = channels;
          log.info(`[spyService] audio tap → ${path} (${rate} Hz × ${channels} ch)`);
        } catch (e) {
          log.warn(`[spyService] audio tap open failed: ${e}`);
        }
      } else if (!wanted && this.audioTapFd !== null) {
        try {
          const fd = this.audioTapFd;
          const dataBytes = this.audioTapBytes;
          // Patch RIFF size and data-chunk size
          const sizes = Buffer.alloc(8);
          sizes.writeUInt32LE(36 + dataBytes, 0);  // file size − 8
          fs.writeSync(fd, sizes.slice(0, 4), 0, 4, 4);
          const dataSize = Buffer.alloc(4);
          dataSize.writeUInt32LE(dataBytes, 0);
          fs.writeSync(fd, dataSize, 0, 4, 40);
          fs.closeSync(fd);
          log.info(`[spyService] audio tap closed: ${this.audioTapPath} (${dataBytes} bytes)`);
        } catch { /* fd may already be gone */ }
        this.audioTapFd = null;
        this.audioTapPath = '';
        this.audioTapBytes = 0;
      }
    }
    if (this.audioTapFd !== null) {
      // Write the raw PCM bytes — pcm is an Int16Array, so its underlying
      // ArrayBuffer is the little-endian byte sequence WAV expects.
      try {
        const buf = Buffer.from(pcm.buffer, pcm.byteOffset, pcm.byteLength);
        const fs = require('fs') as typeof import('fs');
        fs.writeSync(this.audioTapFd, buf);
        this.audioTapBytes += buf.length;
      } catch { /* fd error — drop silently */ }
    }
  }

  isAutoSyncSdrpp(): boolean { return !!this.autoSyncSdrpp; }
  async setAutoSyncSdrpp(b: boolean): Promise<void> {
    this.autoSyncSdrpp = !!b;
    await this.persistField('autoSyncSdrpp', this.autoSyncSdrpp).catch(() => {});
  }

  async getAudioPersistedConfig(): Promise<{
    audioEnabled: boolean;
    deviceName: string;
    outputMode: 'local' | 'icecast';
    icecastUrl: string;
    icecastPassword: string;
    bitrate: string;
  }> {
    const cfg = await this.loadConfig();
    // Split any embedded password out of icecastUrl so the PI can hand the
    // URL (no creds) and password (masked field) separately. Migration: if
    // the user pasted icecast://u:pass@host/m before the split landed, we
    // pull the password out here and surface it as icecastPassword.
    const rawUrl = cfg.ffmpeg?.icecastUrl ?? '';
    const explicitPwd = cfg.ffmpeg?.icecastPassword ?? '';
    const m = rawUrl.match(/^(\w+:\/\/[^:@/]+):([^@]*)@(.*)$/);
    const urlClean = m ? `${m[1]}@${m[3]}` : rawUrl;
    const pwd = explicitPwd || (m ? m[2] : '');
    return {
      audioEnabled:    !!cfg.audioEnabled,
      deviceName:      cfg.naudiodon?.deviceName ?? 'default',
      outputMode:      (cfg.ffmpeg?.mode === 'icecast' ? 'icecast' : 'local'),
      icecastUrl:      urlClean,
      icecastPassword: pwd,
      bitrate:         cfg.ffmpeg?.bitrate ?? '128k',
    };
  }

  /** Persisted receiver endpoint (used by PI to populate the form fields). */
  async getServerConfigPersisted(): Promise<{ host: string; port: number; source: IQSource }> {
    const cfg = await this.loadConfig();
    return { host: cfg.host, port: cfg.port, source: asIQSource(cfg.source) };
  }

  /**
   * Persist a new SpyServer host/port and apply it live: tear down the current
   * client, replace it with a fresh one pointing at the new endpoint, and
   * reconnect (unless the master switch is OFF, in which case only the
   * persisted value is updated). Validates port is in 1..65535.
   *
   * A source change brings that source's own address back (`switchSource`),
   * and a typed host or port is filed as the address of the source in force
   * (`fileAddress`) — the SDR++ arrangement. Returns the address now in force,
   * so the Property Inspector can show what the source switch put there.
   */
  async updateServerConfig(
    { host, port, source }: { host?: string; port?: number; source?: string },
  ): Promise<ServerAddress | null> {
    const h = typeof host === 'string' && host.trim().length > 0 ? host.trim() : undefined;
    const p = typeof port === 'number' && port >= 1 && port <= 65535 ? port : undefined;
    const s = source === 'spyserver' || source === 'rtltcp' ? source : undefined;
    if (h === undefined && p === undefined && s === undefined) return null;
    let result: ServerAddress | null = null;
    const updates: Record<string, unknown> = {};
    const next = this.configWriteChain.then(async () => {
      const raw = await readFile(CONFIG_PATH, 'utf8').catch(() => '{}');
      const cfg = JSON.parse(raw) as Record<string, unknown>;
      const src = asIQSource(cfg.source);
      let cur: ServerAddress = {
        host: typeof cfg.host === 'string' ? cfg.host : '',
        port: typeof cfg.port === 'number' ? cfg.port : defaultPort(src),
        source: src,
        sourceAddrs: (cfg.sourceAddrs && typeof cfg.sourceAddrs === 'object')
          ? cfg.sourceAddrs as SourceAddrs : {},
      };
      if (s !== undefined && s !== cur.source) cur = switchSource(cur, s);
      if (h !== undefined || p !== undefined) cur = fileAddress(cur, h, p);
      Object.assign(cfg, cur);
      Object.assign(updates, cur);
      result = cur;
      await writeFile(CONFIG_PATH, JSON.stringify(cfg, null, 2));
    });
    this.configWriteChain = next.catch(() => {});
    await next;
    // Apply live: only re-establish if there was an active or pending connection.
    const wasActive = this.connected || this.connecting || !!this.reconnectTimer;
    if (this.reconnectTimer) { clearTimeout(this.reconnectTimer); this.reconnectTimer = null; }
    await this.stopAudio();
    try { this.client.disconnect(); } catch {}
    this.setConnectedState(false);
    this.connecting = false;
    this.deviceInfo = null;
    log.info(`[spyService] updateServerConfig ${JSON.stringify(updates)}`);
    if (wasActive && this.enabled) {
      this.client = this.makeClient();
      this.hookClient();
      await this.connect();
    }
    return result;
  }

  /**
   * Status of the locally cached EIBI database. PI populates the "Last update"
   * line from this on open. `when` is the file's mtime (null if no file yet).
   */
  async getEibiStatus(): Promise<{ when: string | null; count: number }> {
    try {
      const st = await stat(getEibiPath());
      return { when: st.mtime.toISOString(), count: eibiEntryCount() };
    } catch {
      return { when: null, count: 0 };
    }
  }

  /**
   * Pull the latest EIBI shortwave broadcaster schedule from upstream and
   * replace the in-bundle copy. Sequence: fetch → ISO-8859-1 → UTF-8 →
   * parse-validate (≥ 1000 entries) → backup current → atomic rename →
   * invalidate cache. Aborts non-destructively if any step fails.
   */
  async updateEibi(): Promise<{ ok: true; count: number; when: string } | { ok: false; error: string }> {
    const url = 'http://eibispace.de/dx/eibi.txt';
    const path = getEibiPath();
    try {
      const ctrl = new AbortController();
      const t = setTimeout(() => ctrl.abort(), 30000);
      let resp: Response;
      try {
        resp = await fetch(url, { signal: ctrl.signal });
      } finally {
        clearTimeout(t);
      }
      if (!resp.ok) return { ok: false, error: `HTTP ${resp.status}` };
      const buf = Buffer.from(await resp.arrayBuffer());
      if (buf.length < 100 * 1024) return { ok: false, error: `too small (${buf.length} bytes)` };
      const text = buf.toString('latin1');
      const parsed = parseEibiText(text);
      if (parsed.length < 1000) return { ok: false, error: `too few entries (${parsed.length})` };

      // Backup current file under CLAUDE.md's naming rule, then atomic-replace.
      const ts = new Date();
      const pad = (n: number) => String(n).padStart(2, '0');
      const stamp =
        `${ts.getFullYear()}-${pad(ts.getMonth() + 1)}-${pad(ts.getDate())}` +
        `-${pad(ts.getHours())}${pad(ts.getMinutes())}${pad(ts.getSeconds())}`;
      try { await rename(path, `${path}.${stamp}`); } catch { /* no prior file */ }
      const tmp = `${path}.tmp`;
      await writeFile(tmp, text, 'utf-8');
      await rename(tmp, path);
      clearEibiCache();
      const st = await stat(path);
      log.info(`[spyService] EIBI updated: ${parsed.length} entries (${buf.length} bytes)`);
      return { ok: true, count: parsed.length, when: st.mtime.toISOString() };
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      log.error(`[spyService] updateEibi failed: ${msg}`);
      return { ok: false, error: msg };
    }
  }

  /**
   * Status of the locally cached JP-stations DB for the currently-active
   * region. PI populates the "Last update" line from this. `count` is the
   * number of auto-scraped entries tagged with the active region;
   * `manualCount` is the region-independent hand-curated pool.
   */
  async getJpStationsStatus(): Promise<{
    when: string | null; count: number;
    region: JpRegion; manualCount: number; totalAuto: number;
  }> {
    try {
      const st = await stat(getJpStationsPath());
      return {
        when:        st.mtime.toISOString(),
        count:       jpStationCountForRegion(this.jpActiveRegion),
        region:      this.jpActiveRegion,
        manualCount: jpStationCountManual(),
        totalAuto:   jpStationCountAuto(),
      };
    } catch {
      return {
        when: null, count: 0,
        region: this.jpActiveRegion, manualCount: 0, totalAuto: 0,
      };
    }
  }

  /** Active JP DB region (PI dropdown). Used by lookups + Update Now. */
  getJpActiveRegion(): JpRegion { return this.jpActiveRegion; }

  /** Set the active JP region — persists to config and notifies listeners
   * so dials re-render their header lookup. No-op if unchanged.
   * Uses persistField (single-key chained write) instead of loadConfig
   * round-tripping; the latter would silently drop any field absent from
   * loadConfig's return shape (notably tuneMode / tuneStepHz, which were
   * being clobbered every time the user switched JP region). */
  async setJpActiveRegion(region: JpRegion): Promise<void> {
    if (this.jpActiveRegion === region) return;
    this.jpActiveRegion = region;
    await this.persistField('jpRegion', region).catch((e) =>
      log.error(`[spyService] persist jpRegion failed: ${e}`));
    for (const fn of this.jpRegionListeners) fn(region);
  }

  subscribeJpRegion(fn: (r: JpRegion) => void): void {
    this.jpRegionListeners.add(fn);
    fn(this.jpActiveRegion); // replay current value
  }
  unsubscribeJpRegion(fn: (r: JpRegion) => void): void {
    this.jpRegionListeners.delete(fn);
  }

  /**
   * Pull the latest 総合通信局 ラジオ放送 list for the active region, parse
   * it, and merge the result into `stations[]` — entries from OTHER regions
   * are preserved as-is, only this region's entries are replaced. This way
   * a 関東 user who switches to 近畿 to grab that area's stations doesn't
   * lose their 関東 entries on the way back. `manualStations` is also
   * preserved verbatim (hand-curated, region-independent). The previous
   * file is backed up as `.YYYY-MM-DD-HHMMSS`. The in-memory cache is
   * invalidated so the next lookupJpStation reads fresh data.
   */
  async updateJpStations(): Promise<{ ok: true; count: number; when: string; region: JpRegion } | { ok: false; error: string; region: JpRegion }> {
    const path = getJpStationsPath();
    const region = this.jpActiveRegion;
    try {
      const scraped = await scrapeJpStations(region);

      // Read current file: keep entries from OTHER regions + manualStations + _comment.
      let existingOther: JpStation[] = [];
      let manual: unknown = [];
      let comment: unknown = undefined;
      try {
        const cur = JSON.parse(await readFile(path, 'utf-8')) as { _comment?: unknown; stations?: JpStation[]; manualStations?: unknown };
        existingOther = (cur.stations ?? []).filter(s => s.region !== region);
        manual = cur.manualStations ?? [];
        comment = cur._comment;
      } catch { /* fresh file */ }

      const merged = [...existingOther, ...scraped].sort((a, b) => a.freqHz - b.freqHz);

      const next: Record<string, unknown> = {};
      if (comment !== undefined) next._comment = comment;
      next.stations       = merged;
      next.manualStations = manual;

      // Backup current file under CLAUDE.md's naming rule, then atomic-replace.
      const ts = new Date();
      const pad = (n: number) => String(n).padStart(2, '0');
      const stamp =
        `${ts.getFullYear()}-${pad(ts.getMonth() + 1)}-${pad(ts.getDate())}` +
        `-${pad(ts.getHours())}${pad(ts.getMinutes())}${pad(ts.getSeconds())}`;
      try { await rename(path, `${path}.${stamp}`); } catch { /* no prior file */ }
      const tmp = `${path}.tmp`;
      await writeFile(tmp, JSON.stringify(next, null, 2) + '\n', 'utf-8');
      await rename(tmp, path);
      clearJpStationsCache();
      const st = await stat(path);
      log.info(`[spyService] JP stations updated: region=${region}, ${scraped.length} new entries (total ${merged.length})`);
      return { ok: true, count: scraped.length, when: st.mtime.toISOString(), region };
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      log.error(`[spyService] updateJpStations failed: ${msg}`);
      return { ok: false, error: msg, region };
    }
  }

  async updateAudioConfig(updates: Partial<Config>): Promise<void> {
    const current = await this.loadConfig();
    const merged: Config = { ...current, ...updates,
      naudiodon: { ...current.naudiodon, ...(updates.naudiodon ?? {}) },
      ffmpeg:    { ...current.ffmpeg,    ...(updates.ffmpeg    ?? {}) },
    };
    await writeFile(CONFIG_PATH, JSON.stringify(merged, null, 2));
    if (this.audioRunning || merged.audioEnabled) {
      await this.stopAudio();
      if (merged.audioEnabled && this.connected) {
        await this.startAudio(merged).catch((e) =>
          log.error(`[spyService] restartAudio failed: ${e}`)
        );
      }
    }
  }

  subscribe(fn: SyncListener): void    {
    this.syncListeners.add(fn);
    if (this.lastSync) fn(this.lastSync);  // replay last for late subscribers
  }
  unsubscribe(fn: SyncListener): void  { this.syncListeners.delete(fn); }
  onConnect(fn: ConnectListener): void  {
    this.connectListeners.add(fn);
    if (this.connected) fn();              // replay if already connected
  }
  offConnect(fn: ConnectListener): void { this.connectListeners.delete(fn); }
  isConnected(): boolean { return this.connected; }
  /** False while another client owns the device. Worth showing: it is the
   *  difference between "the radio is broken" and "something else is holding
   *  it", and those look identical from a dial that does not say. */
  hasControl(): boolean { return this.canControl; }
  onControlChange(fn: (can: boolean) => void): void {
    this.controlListeners.push(fn);
    fn(this.canControl);   // replay for late subscribers, as the others do
  }
  /** Subscribe to TCP connection state changes (true=connected handshake done,
   *  false=disconnected). Replays current state immediately. */
  subscribeConnectionState(fn: ConnectionStateListener): void {
    this.connectionStateListeners.add(fn);
    fn(this.connected);
  }
  unsubscribeConnectionState(fn: ConnectionStateListener): void { this.connectionStateListeners.delete(fn); }
  private setConnectedState(connected: boolean): void {
    if (this.connected === connected) return;
    this.connected = connected;
    for (const fn of this.connectionStateListeners) fn(connected);
  }
}

export const spyService = new SpyService();
