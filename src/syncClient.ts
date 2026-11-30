// The plugin's side of sync (rules in syncCore.ts, hub in syncHub.ts).
//
// Every SYNC_INTERVAL_MS: read the preset file and the gain memory, send what
// differs from what the hub last confirmed, fold in what the hub answers and
// write the files back if anything came in. The files stay the plugin's own
// and are its cache: with the hub out of reach nothing changes for the
// plugin, and an edit made meanwhile is still a difference next time.

import { readFileSync, writeFileSync, renameSync, mkdirSync, statSync } from 'fs';
import { dirname, join } from 'path';
import { log } from './log.js';
import {
  Base, Snapshot, SyncRecord, diffLocal, applyRemote,
  PRESETS, GAIN_AUTO, GAIN_SAVED, PRESET_ANT, presetsToSnapshot, snapshotToPresets,
  presetAntennasToSnapshot,
} from './syncCore.js';
import { getDeckRxPresetsPath, PresetFile } from './presets.js';
import { gainMaps, replaceGainMaps, gainMemoryMtime } from './gainMemory.js';
import { notifyPresetsChanged } from './presetList.js';

const SYNC_INTERVAL_MS = 30_000;
const SYNC_TIMEOUT_MS = 5_000;
declare const __dirname: string;
// The plugin's config.json, as spyService.ts finds it.
const CONFIG_PATH = process.env.DECK_RX_CONFIG_PATH ?? join(__dirname, '..', 'config.json');

// `antennas`: set once this side has synced the PRESET_ANT collection. Until
// then its antennas go up at t 0 — see syncOnce.
interface State { seq: number; base: Base; antennas?: boolean }

function statePath(): string {
  return process.env.DECK_RX_SYNC_STATE ?? join(dirname(getDeckRxPresetsPath()), 'sync-state.json');
}

function loadState(): State {
  try {
    const s = JSON.parse(readFileSync(statePath(), 'utf-8')) as State;
    if (typeof s.seq === 'number' && s.base) return s;
  } catch { /* first sync */ }
  return { seq: 0, base: {} };
}

function writeJson(path: string, v: unknown, indent: number): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(`${path}.tmp`, JSON.stringify(v, null, indent) + '\n', 'utf-8');
  renameSync(`${path}.tmp`, path);
}

function readPresets(): PresetFile | null {
  try { return JSON.parse(readFileSync(getDeckRxPresetsPath(), 'utf-8')) as PresetFile; }
  catch { return null; }
}

function mtime(path: string): number {
  try { return statSync(path).mtimeMs; } catch { return 0; }
}

/** "host", "host:port" or a URL, comma-separated; the port defaults to 8772. */
export function parseHubs(s: string): string[] {
  return s.split(',').map(h => h.trim()).filter(Boolean).map((h) => {
    const u = h.includes('://') ? h : `http://${h}`;
    return u.split('://')[1].includes(':') ? u : `${u}:8772`;
  });
}

/** DECK_RX_SYNC_HUBS if set, else config.json's `syncHubs`; none means no sync. */
function hubs(): string[] {
  const env = process.env.DECK_RX_SYNC_HUBS;
  if (env !== undefined) return parseHubs(env);
  try {
    const cfg = JSON.parse(readFileSync(CONFIG_PATH, 'utf-8')) as { syncHubs?: unknown };
    return typeof cfg.syncHubs === 'string' ? parseHubs(cfg.syncHubs) : [];
  } catch { return []; }
}

async function post(hub: string, body: unknown): Promise<{ seq: number; records: SyncRecord[] }> {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), SYNC_TIMEOUT_MS);
  try {
    const res = await fetch(`${hub}/sync`, {
      method: 'POST', body: JSON.stringify(body), signal: ctl.signal,
      headers: { 'Content-Type': 'application/json' },
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    return await res.json() as { seq: number; records: SyncRecord[] };
  } finally {
    clearTimeout(timer);
  }
}

let running = false;
let lastHub: string | null = null;
let lastError = '';

/** One round. Exported for tests; the timer calls it. */
export async function syncOnce(): Promise<'synced' | 'offline' | 'busy'> {
  if (running) return 'busy';
  running = true;
  try {
    const state = loadState();
    const presetFile = readPresets();
    const g = gainMaps();
    const local: Snapshot = {
      [PRESETS]: presetsToSnapshot(presetFile),
      [PRESET_ANT]: presetAntennasToSnapshot(presetFile),
      [GAIN_AUTO]: g.gains,
      [GAIN_SAVED]: g.saved,
    };
    const first = state.seq === 0 && Object.keys(state.base).length === 0;
    const gm = gainMemoryMtime();
    const presetsT = mtime(getDeckRxPresetsPath());
    // The first round that keeps antennas sends them at t 0, like a first
    // sync: a version without them may have pulled the collection into
    // `base` with nothing behind it in the file, and at the file's time
    // those would go up as deletions and win. At t 0 they are turned down
    // and the hub answers with what stands, which then lands in the file.
    const records = diffLocal(local, state.base,
      { [PRESETS]: presetsT, [PRESET_ANT]: state.antennas ? presetsT : 0, [GAIN_AUTO]: gm, [GAIN_SAVED]: gm }, first);
    const order = lastHub ? [lastHub, ...hubs().filter(h => h !== lastHub)] : hubs();
    let answer: { seq: number; records: SyncRecord[] } | null = null;
    for (const hub of order) {
      try {
        answer = await post(hub, { since: state.seq, records, who: 'plugin' });
        lastHub = hub;
        break;
      } catch (e) {
        lastError = `${hub}: ${e}`;
      }
    }
    if (!answer) return 'offline';
    const changed = applyRemote(local, state.base, answer.records);
    if (changed.has(PRESETS) || changed.has(PRESET_ANT)) {
      // Re-read just before writing so an edit made during the round trip is
      // kept: only the keys the hub sent are taken from `local`.
      const fresh = readPresets();
      const freshSnap = presetsToSnapshot(fresh);
      const freshAnt = presetAntennasToSnapshot(fresh);
      for (const r of answer.records) {
        const m = r.c === PRESETS ? freshSnap : r.c === PRESET_ANT ? freshAnt : null;
        if (!m) continue;
        if (r.v === null) delete m[r.k]; else m[r.k] = r.v;
      }
      writeJson(getDeckRxPresetsPath(), snapshotToPresets(freshSnap, fresh ?? presetFile, freshAnt), 2);
      notifyPresetsChanged();
    }
    if (changed.has(GAIN_AUTO) || changed.has(GAIN_SAVED)) {
      // Same care as the presets: a search may have filed a gain meanwhile.
      const fresh = gainMaps();
      for (const r of answer.records) {
        const m = r.c === GAIN_AUTO ? fresh.gains : r.c === GAIN_SAVED ? fresh.saved : null;
        if (!m) continue;
        if (typeof r.v === 'number') m[r.k] = r.v; else delete m[r.k];
      }
      replaceGainMaps(fresh.gains, fresh.saved);
    }
    writeJson(statePath(), { seq: answer.seq, base: state.base, antennas: true }, 0);
    if (records.length > 0 || changed.size > 0) {
      log.info(`[sync] ${lastHub}: sent ${records.length}, took in ${[...changed].join(',') || 'nothing'} (seq ${answer.seq})`);
    }
    return 'synced';
  } finally {
    running = false;
  }
}

let wasOffline = false;
export function startSync(): void {
  // Harness instances run sandboxed via DECK_RX_CONFIG_PATH and must never
  // reach the real hub; an explicit DECK_RX_SYNC_HUBS opts one back in.
  if (process.env.DECK_RX_CONFIG_PATH && process.env.DECK_RX_SYNC_HUBS === undefined) {
    log.info('[sync] sandboxed instance — sync disabled');
    return;
  }
  if (hubs().length === 0) { log.info('[sync] no hub configured — sync disabled'); return; }
  const tick = () => {
    syncOnce().then((r) => {
      if (r === 'offline' && !wasOffline) log.warn(`[sync] hub out of reach, working from the local files (${lastError})`);
      if (r === 'synced' && wasOffline) log.info('[sync] hub reachable again');
      if (r !== 'busy') wasOffline = r === 'offline';
    }).catch((e) => log.warn(`[sync] ${e}`));
  };
  setTimeout(tick, 3_000);
  setInterval(tick, SYNC_INTERVAL_MS).unref?.();
}
