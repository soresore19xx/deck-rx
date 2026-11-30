// === Claude origin ===
// Created/placed by Anthropic Claude Code at: 2026-11-30-200219
// The antenna selector client (src/antennaSelector.ts) against fake servers.
// ====================
//
// The rule cases (antennaForPreset, parseAntselHosts) also run against the
// Swift port in native-app/Tests/main.swift.

import { describe, it, expect, beforeEach, afterEach } from 'vitest';
import http from 'http';
import { mkdtempSync, writeFileSync, readFileSync, rmSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';
import {
  antennaForPreset, parseAntselHosts, selectAntennaForPreset, antennaSelectorIdle, resetAntennaSelector,
} from '../src/antennaSelector.js';
import { setPresetAntenna, loadDeckRxPresets } from '../src/presets.js';

describe('antennaForPreset', () => {
  it('below 30 MHz the selector is not in the path: never switch', () => {
    expect(antennaForPreset({ freq: 954_000, antenna: 2 }, 4)).toBeNull();
    expect(antennaForPreset({ freq: 29_999_999 }, 4)).toBeNull();
  });
  it("the preset's own input wins over the default", () => {
    expect(antennaForPreset({ freq: 80_400_000, antenna: 2 }, 4)).toBe(2);
  });
  it('without one the default is used; default 0 leaves the box alone', () => {
    expect(antennaForPreset({ freq: 80_000_000 }, 4)).toBe(4);
    expect(antennaForPreset({ freq: 80_000_000 }, 0)).toBeNull();
  });
  it('an out-of-range input counts as none', () => {
    expect(antennaForPreset({ freq: 80_000_000, antenna: 5 }, 4)).toBe(4);
    expect(antennaForPreset({ freq: 80_000_000, antenna: 0 }, 0)).toBeNull();
  });
});

describe('parseAntselHosts', () => {
  it('empty is none; a bare host gets http and 8790; a port or a URL is kept', () => {
    expect(parseAntselHosts(' , ')).toEqual([]);
    expect(parseAntselHosts('box.local')).toEqual(['http://box.local:8790']);
    expect(parseAntselHosts('10.0.0.5:9000, http://h:8790')).toEqual(['http://10.0.0.5:9000', 'http://h:8790']);
  });
});

/** A fake selector server: `connected` and `input` as /state reports them,
 *  and every request it saw. */
interface Fake { url: string; connected: boolean; input: number; seen: string[]; close(): Promise<void> }
async function fake(connected: boolean, input: number): Promise<Fake> {
  const f = { connected, input, seen: [] as string[] } as Fake;
  const srv = http.createServer((req, res) => {
    let body = '';
    req.on('data', (c) => { body += c; });
    req.on('end', () => {
      f.seen.push(`${req.method} ${req.url}${body ? ' ' + body : ''}`);
      if (req.method === 'POST' && req.url === '/select') {
        f.input = (JSON.parse(body) as { input: number }).input;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ connected: f.connected, input: f.connected ? f.input : null }));
    });
  });
  await new Promise<void>(r => srv.listen(0, '127.0.0.1', () => r()));
  f.url = `127.0.0.1:${(srv.address() as { port: number }).port}`;
  f.close = () => new Promise<void>(r => srv.close(() => r()));
  return f;
}

describe('selectAntennaForPreset', () => {
  let dir: string;
  let fakes: Fake[] = [];
  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), 'antsel-'));
    writeFileSync(join(dir, 'config.json'), JSON.stringify({ antselDefault: 4 }));
    process.env.DECK_RX_CONFIG_PATH = join(dir, 'config.json');
    resetAntennaSelector();
  });
  afterEach(async () => {
    for (const f of fakes) await f.close();
    fakes = [];
    delete process.env.DECK_RX_ANTSEL_HOSTS;
    delete process.env.DECK_RX_CONFIG_PATH;
    rmSync(dir, { recursive: true, force: true });
  });

  it('asks every host and switches the one that has the box', async () => {
    const away = await fake(false, 0), home = await fake(true, 4);
    fakes = [away, home];
    process.env.DECK_RX_ANTSEL_HOSTS = `${away.url}, ${home.url}`;
    selectAntennaForPreset({ name: 'FM TOKYO FM (CATV)', freq: 80_400_000, antenna: 2 });
    await antennaSelectorIdle();
    expect(away.seen).toEqual(['GET /state']);
    expect(home.seen).toEqual(['GET /state', 'POST /select {"input":2}']);
  });

  it('a preset without an input selects the default', async () => {
    const home = await fake(true, 2);
    fakes = [home];
    process.env.DECK_RX_ANTSEL_HOSTS = home.url;
    selectAntennaForPreset({ name: 'FM J-WAVE', freq: 81_300_000 });
    await antennaSelectorIdle();
    expect(home.input).toBe(4);
  });

  it('already on the input: nothing is sent', async () => {
    const home = await fake(true, 2);
    fakes = [home];
    process.env.DECK_RX_ANTSEL_HOSTS = home.url;
    selectAntennaForPreset({ freq: 80_400_000, antenna: 2 });
    await antennaSelectorIdle();
    expect(home.seen).toEqual(['GET /state']);
  });

  it('a quick run of choices sends only the last', async () => {
    const home = await fake(true, 1);
    fakes = [home];
    process.env.DECK_RX_ANTSEL_HOSTS = home.url;
    selectAntennaForPreset({ freq: 80_400_000, antenna: 2 });
    selectAntennaForPreset({ freq: 81_600_000, antenna: 3 });
    selectAntennaForPreset({ freq: 79_100_000, antenna: 2 });
    await antennaSelectorIdle();
    expect(home.seen).toEqual(['GET /state', 'POST /select {"input":2}']);
  });

  it('medium wave, or no host configured: the box is never asked', async () => {
    const home = await fake(true, 1);
    fakes = [home];
    process.env.DECK_RX_ANTSEL_HOSTS = home.url;
    selectAntennaForPreset({ freq: 954_000, antenna: 2 });
    await antennaSelectorIdle();
    delete process.env.DECK_RX_ANTSEL_HOSTS;   // sandboxed (DECK_RX_CONFIG_PATH): no hosts
    selectAntennaForPreset({ freq: 80_400_000, antenna: 2 });
    await antennaSelectorIdle();
    expect(home.seen).toEqual([]);
  });

  it('no host has the box: nothing is switched and nothing throws', async () => {
    const away = await fake(false, 0);
    fakes = [away];
    process.env.DECK_RX_ANTSEL_HOSTS = `${away.url}, 127.0.0.1:1`;
    selectAntennaForPreset({ freq: 80_400_000, antenna: 2 });
    await antennaSelectorIdle();
    expect(away.seen).toEqual(['GET /state']);
  });
});

describe('setPresetAntenna', () => {
  let dir: string;
  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), 'antsel-presets-'));
    process.env.DECK_RX_PRESETS_PATH = join(dir, 'presets.json');
    writeFileSync(process.env.DECK_RX_PRESETS_PATH, JSON.stringify({ lists: { General: { bookmarks: {
      'FM TOKYO FM': { frequency: 80_000_000, bandwidth: 200_000, mode: 1 },
      'MW TBS': { frequency: 954_000, bandwidth: 9000, mode: 2 },
    } } } }));
  });
  afterEach(() => {
    delete process.env.DECK_RX_PRESETS_PATH;
    rmSync(dir, { recursive: true, force: true });
  });

  it('sets and clears the input of a named FM preset', async () => {
    expect(await setPresetAntenna('FM TOKYO FM', 2)).toBe(true);
    expect((await loadDeckRxPresets()).lists.General.bookmarks['FM TOKYO FM'].antenna).toBe(2);
    expect(await setPresetAntenna('FM TOKYO FM', null)).toBe(true);
    const raw = JSON.parse(readFileSync(process.env.DECK_RX_PRESETS_PATH!, 'utf-8'));
    expect(raw.lists.General.bookmarks['FM TOKYO FM']).toEqual({ frequency: 80_000_000, bandwidth: 200_000, mode: 1 });
  });

  it('refuses medium wave, an unknown name and an out-of-range input', async () => {
    expect(await setPresetAntenna('MW TBS', 2)).toBe(false);
    expect(await setPresetAntenna('nope', 2)).toBe(false);
    expect(await setPresetAntenna('FM TOKYO FM', 5)).toBe(false);
  });
});
