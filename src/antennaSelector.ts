// === Claude origin ===
// Created/placed by Anthropic Claude Code at: 2026-11-30-200219
// Switches the external antenna selector when a preset is chosen.
// ====================
//
// The antenna selector: an external box that picks which of four antennas
// feeds the receivers, driven over a small HTTP API (docs/antenna-selector.md).
// A preset may name the input its station is received on; choosing that
// preset switches the box.
//
// The box hangs off one of possibly several computers, each running the same
// server, and only the one it is plugged into answers `"connected": true`. So
// every configured host is asked and the connected one is used — first in
// line next time.
//
// Fire-and-forget and latest-wins: a fast spin through the preset list asks
// for several inputs in a row, only the last of which matters, and a tune
// never waits for the box.
//
// Ported to Swift in native-app/Sources/AntennaSelector.swift; the two follow
// the same rules (antennaForPreset is the one to keep in step).

import { readFileSync } from 'fs';
import { join } from 'path';
import { log } from './log.js';

declare const __dirname: string;

export const ANTSEL_PORT = 8790;
/** Below this the selector is not in the signal path: medium and short wave
 *  come in on an antenna of their own, so a preset down there never switches. */
export const ANTSEL_MIN_HZ = 30_000_000;
const TIMEOUT_MS = 2_000;
/** Requests this close together are one: a mode change fires the Tune dial's
 *  own jump to a preset just before the caller's tune lands on another, and
 *  only the second is the user's choice. */
const SETTLE_MS = 100;

/** 1..4, or undefined for anything else. */
export function validAntenna(v: unknown): number | undefined {
  return typeof v === 'number' && Number.isInteger(v) && v >= 1 && v <= 4 ? v : undefined;
}

/** The input choosing this preset selects: its own, else the configured
 *  default (0 = none). Null leaves the box where it is. */
export function antennaForPreset(p: { freq: number; antenna?: number }, def: number): number | null {
  if (!(p.freq >= ANTSEL_MIN_HZ)) return null;
  return validAntenna(p.antenna) ?? validAntenna(def) ?? null;
}

/** "host", "host:port" or a URL, comma-separated; the port defaults to 8790. */
export function parseAntselHosts(s: string): string[] {
  return s.split(',').map(h => h.trim()).filter(Boolean).map((h) => {
    const u = h.includes('://') ? h : `http://${h}`;
    return u.split('://')[1].includes(':') ? u : `${u}:${ANTSEL_PORT}`;
  });
}

export interface AntselConfig { hosts: string[]; def: number }

/** config.json's `antselHosts` / `antselDefault`, read per call so an edit
 *  takes effect without a restart. DECK_RX_ANTSEL_HOSTS overrides the hosts.
 *  A sandboxed instance (DECK_RX_CONFIG_PATH, the test harness) never reaches
 *  the real box unless DECK_RX_ANTSEL_HOSTS names one on purpose — the same
 *  rule the sync client follows. */
export function antselConfig(): AntselConfig {
  const path = process.env.DECK_RX_CONFIG_PATH ?? join(__dirname, '..', 'config.json');
  let cfg: { antselHosts?: unknown; antselDefault?: unknown } = {};
  try { cfg = JSON.parse(readFileSync(path, 'utf-8')) as typeof cfg; } catch { /* no config yet */ }
  const env = process.env.DECK_RX_ANTSEL_HOSTS;
  let hosts: string[];
  if (env !== undefined) hosts = parseAntselHosts(env);
  else if (process.env.DECK_RX_CONFIG_PATH) hosts = [];
  else hosts = typeof cfg.antselHosts === 'string' ? parseAntselHosts(cfg.antselHosts) : [];
  return { hosts, def: validAntenna(cfg.antselDefault) ?? 0 };
}

async function request(url: string, body?: unknown): Promise<{ status: number; json: Record<string, unknown> | null }> {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), TIMEOUT_MS);
  try {
    const res = await fetch(url, body === undefined ? { signal: ctl.signal } : {
      method: 'POST', body: JSON.stringify(body), signal: ctl.signal,
      headers: { 'Content-Type': 'application/json' },
    });
    const json = await res.json().catch(() => null) as Record<string, unknown> | null;
    return { status: res.status, json };
  } finally {
    clearTimeout(timer);
  }
}

let wanted: { n: number; hosts: string[]; why: string } | null = null;
let draining: Promise<void> | null = null;
let lastHost: string | null = null;

/** Ask for input `n` on whichever host has the box. */
async function selectOnce(n: number, hosts: string[], why: string): Promise<void> {
  const order = lastHost && hosts.includes(lastHost) ? [lastHost, ...hosts.filter(h => h !== lastHost)] : hosts;
  const missed: string[] = [];
  for (const h of order) {
    let st;
    try { st = await request(`${h}/state`); } catch (e) { missed.push(`${h}: ${e}`); continue; }
    if (st.json?.connected !== true) { missed.push(`${h}: no box`); continue; }
    lastHost = h;
    // Already there: the front buttons and the other apps move it too.
    if (st.json.input === n) { log.info(`[antsel] ANT${n} for ${why}: already there (${h})`); return; }
    try {
      const r = await request(`${h}/select`, { input: n });
      if (r.status === 200) log.info(`[antsel] ANT${n} for ${why} (${h})`);
      else log.warn(`[antsel] ANT${n} for ${why}: ${h} answered HTTP ${r.status} ${String(r.json?.error ?? '')}`);
    } catch (e) {
      log.warn(`[antsel] ANT${n} for ${why}: ${h}: ${e}`);
    }
    return;
  }
  log.warn(`[antsel] ANT${n} for ${why}: no selector connected (${missed.join('; ')})`);
}

async function drain(): Promise<void> {
  while (wanted) {
    const w = wanted;
    wanted = null;
    await selectOnce(w.n, w.hosts, w.why);
  }
}

/** Switch the box for a preset just chosen. Returns at once; `why` names the
 *  preset in the log. Nothing happens without a configured host. */
export function selectAntennaForPreset(p: { name?: string; freq: number; antenna?: number }): void {
  const { hosts, def } = antselConfig();
  if (hosts.length === 0) return;
  const n = antennaForPreset(p, def);
  if (n === null) return;
  wanted = { n, hosts, why: p.name ?? `${p.freq} Hz` };
  if (!draining) {
    draining = new Promise<void>(r => setTimeout(r, SETTLE_MS)).then(drain).finally(() => { draining = null; });
  }
}

/** Resolves once every queued request has been sent. For tests. */
export async function antennaSelectorIdle(): Promise<void> {
  while (draining) await draining;
}

/** Forget the host that answered last. For tests. */
export function resetAntennaSelector(): void { lastHost = null; wanted = null; }
