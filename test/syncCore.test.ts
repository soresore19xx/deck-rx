// Sync rules (src/syncCore.ts): two sides and a hub, in memory. The same cases
// run against the Swift port in native-app/Tests/main.swift.

import { describe, it, expect } from 'vitest';
import {
  Base, Snapshot, SyncRecord, HubStore, emptyHub, diffLocal, hubMerge, hubSince, applyRemote,
  presetsToSnapshot, snapshotToPresets, canon, PRESETS,
  PRESET_ANT, presetAntennasToSnapshot,
} from '../src/syncCore.js';

/** One device: its files (as a snapshot), what the hub confirmed, and when
 *  its files last changed. */
class Side {
  local: Snapshot = { [PRESETS]: {} };
  base: Base = {};
  seq = 0;
  mtime = 0;
  constructor(public hub: HubStore) {}
  edit(key: string, v: Snapshot[string][string] | null, at: number): void {
    if (v === null) delete this.local[PRESETS][key]; else this.local[PRESETS][key] = v;
    this.mtime = at;
  }
  sync(online = true): boolean {
    const first = this.seq === 0 && Object.keys(this.base).length === 0;
    const recs = diffLocal(this.local, this.base, { [PRESETS]: this.mtime }, first);
    if (!online) return false;
    const rejected = hubMerge(this.hub, recs);
    const answer = hubSince(this.hub, this.seq, rejected);
    this.seq = this.hub.seq;
    applyRemote(this.local, this.base, answer);
    return true;
  }
  get presets() { return this.local[PRESETS]; }
}

const st = (f: number, m = 2) => ({ frequency: f, bandwidth: 9000, mode: m });

describe('sync', () => {
  it('first syncs fill gaps and never override; both sides end with the union', () => {
    const hub = emptyHub();
    const a = new Side(hub), b = new Side(hub);
    a.edit('General::TBS', st(954_000), 100);
    a.edit('General::QR', st(1_134_000), 100);
    b.edit('General::QR', st(1_134_000, 3), 999);    // differs, but a first sync
    b.edit('General::YBC', st(918_000), 999);
    a.sync(); b.sync(); a.sync();
    expect(a.presets).toEqual(b.presets);
    expect(Object.keys(a.presets).sort()).toEqual(['General::QR', 'General::TBS', 'General::YBC']);
    expect(a.presets['General::QR']).toEqual(st(1_134_000));   // the first one there stands
  });

  it('an edit and a deletion travel; the deleted station does not come back', () => {
    const hub = emptyHub();
    const a = new Side(hub), b = new Side(hub);
    a.edit('General::TBS', st(954_000), 100);
    a.edit('General::LF', st(1_242_000), 100);
    a.sync(); b.sync();
    a.edit('General::TBS', { ...st(954_000), bandwidth: 6000 }, 200);
    a.edit('General::LF', null, 200);
    a.sync(); b.sync(); b.sync(); a.sync();
    expect(b.presets['General::TBS']).toEqual({ ...st(954_000), bandwidth: 6000 });
    expect(b.presets['General::LF']).toBeUndefined();
    expect(a.presets['General::LF']).toBeUndefined();
  });

  it('an edit made offline goes up on the next sync that reaches the hub', () => {
    const hub = emptyHub();
    const a = new Side(hub), b = new Side(hub);
    a.edit('General::TBS', st(954_000), 100);
    a.sync(); b.sync();
    b.edit('General::NHK', st(594_000), 300);
    expect(b.sync(false)).toBe(false);
    expect(b.sync(false)).toBe(false);
    b.sync(); a.sync();
    expect(a.presets['General::NHK']).toEqual(st(594_000));
  });

  it('two sides change the same station: the newer change wins on both', () => {
    const hub = emptyHub();
    const a = new Side(hub), b = new Side(hub);
    a.edit('General::TBS', st(954_000), 100);
    a.sync(); b.sync();
    a.edit('General::TBS', { ...st(954_000), mode: 3 }, 500);
    b.edit('General::TBS', { ...st(954_000), bandwidth: 4000 }, 400);   // older
    a.sync(); b.sync(); a.sync();
    expect(b.presets['General::TBS']).toEqual({ ...st(954_000), mode: 3 });
    expect(a.presets['General::TBS']).toEqual({ ...st(954_000), mode: 3 });
    // and b is settled: nothing left to send
    expect(diffLocal(b.local, b.base, { [PRESETS]: 400 }, false)).toEqual([]);
  });

  it('a collection this side does not keep is never sent back as a deletion', () => {
    // Solo and the iPad sync "mono"; the plugin keeps no such file.
    const local: Snapshot = { [PRESETS]: {} };
    const base: Base = {};
    applyRemote(local, base, [{ c: 'mono', k: '79500000', v: 1, t: 900, s: 1 }]);
    expect(diffLocal({ [PRESETS]: {} }, base, { [PRESETS]: 1000 }, false)).toEqual([]);
  });

  it('a turned-down side is told what stands even when it already pulled it', () => {
    const hub = emptyHub();
    hubMerge(hub, [{ c: PRESETS, k: 'General::X', v: st(1), t: 900 }]);
    const late: SyncRecord[] = [{ c: PRESETS, k: 'General::X', v: st(2), t: 100 }];
    const rejected = hubMerge(hub, late);
    expect(rejected).toEqual([{ c: PRESETS, k: 'General::X' }]);
    expect(hubSince(hub, hub.seq, rejected)).toEqual([
      { c: PRESETS, k: 'General::X', v: st(1), t: 900, s: 1 },
    ]);
  });

  it('presets file round trip keeps other lists and their other fields', () => {
    const file = { lists: {
      General: { showOnWaterfall: true, bookmarks: { 'FM BAYFM': { frequency: 78_000_000, bandwidth: 200_000, mode: 1 } } },
      Other: { bookmarks: {} },
    } };
    const snap = presetsToSnapshot(file);
    expect(Object.keys(snap)).toEqual(['General::FM BAYFM']);
    snap['Other::SW NHK'] = { frequency: 9_750_000, bandwidth: 9000, mode: 2 };
    const back = snapshotToPresets(snap, file) as unknown as typeof file & { lists: { Other: { bookmarks: Record<string, unknown> } } };
    expect(back.lists.General.showOnWaterfall).toBe(true);
    expect(back.lists.Other.bookmarks['SW NHK']).toEqual({ frequency: 9_750_000, bandwidth: 9000, mode: 2 });
  });

  it('antennas sync as their own collection; the preset record does not carry them', () => {
    const file = { lists: { General: { bookmarks: {
      'FM TOKYO FM (CATV)': { frequency: 80_400_000, bandwidth: 200_000, mode: 1, antenna: 2 },
      'FM J-WAVE': { frequency: 81_300_000, bandwidth: 200_000, mode: 1 },
      'FM bad': { frequency: 82_000_000, bandwidth: 200_000, mode: 1, antenna: 7 },
    } } } };
    // The preset record is what it was before antennas existed, so adding one
    // changes nothing a side that predates them would see.
    expect(presetsToSnapshot(file)['General::FM TOKYO FM (CATV)'])
      .toEqual({ frequency: 80_400_000, bandwidth: 200_000, mode: 1 });
    expect(presetAntennasToSnapshot(file)).toEqual({ 'General::FM TOKYO FM (CATV)': 2 });
    // Written back: the file's own antennas are kept unless `ant` says otherwise.
    const kept = snapshotToPresets(presetsToSnapshot(file), file) as typeof file;
    expect(kept.lists.General.bookmarks['FM TOKYO FM (CATV)']).toMatchObject({ antenna: 2 });
    const moved = snapshotToPresets(presetsToSnapshot(file), file,
      { 'General::FM J-WAVE': 4 }) as unknown as { lists: { General: { bookmarks: Record<string, { antenna?: number }> } } };
    expect(moved.lists.General.bookmarks['FM J-WAVE'].antenna).toBe(4);
    expect(moved.lists.General.bookmarks['FM TOKYO FM (CATV)'].antenna).toBeUndefined();
  });

  it('a side new to antennas sends them at t 0, so a base it pulled while older is not a deletion', () => {
    // Another device set an antenna; this one, still on a version without
    // them, pulled the record into its base with nothing in its file.
    const hub = emptyHub();
    hubMerge(hub, [{ c: PRESET_ANT, k: 'General::FM TOKYO FM (CATV)', v: 2, t: 500 }]);
    const local: Snapshot = { [PRESETS]: {} };
    const base: Base = {};
    applyRemote(local, base, hubSince(hub, 0));
    // Upgraded: the file has no antenna, its mtime is newer than the record.
    const now: Snapshot = { [PRESETS]: {}, [PRESET_ANT]: {} };
    const recs = diffLocal(now, base, { [PRESETS]: 900, [PRESET_ANT]: 0 }, false);
    expect(recs).toEqual([{ c: PRESET_ANT, k: 'General::FM TOKYO FM (CATV)', v: null, t: 0 }]);
    const rejected = hubMerge(hub, recs);
    expect(hub.recs[PRESET_ANT]['General::FM TOKYO FM (CATV)'].v).toBe(2);
    applyRemote(now, base, hubSince(hub, hub.seq, rejected));
    expect(now[PRESET_ANT]).toEqual({ 'General::FM TOKYO FM (CATV)': 2 });
    // At the file's own time the same deletion would have won — why t 0.
    const hub2 = emptyHub();
    hubMerge(hub2, [{ c: PRESET_ANT, k: 'General::FM TOKYO FM (CATV)', v: 2, t: 500 }]);
    hubMerge(hub2, [{ c: PRESET_ANT, k: 'General::FM TOKYO FM (CATV)', v: null, t: 900 }]);
    expect(hub2.recs[PRESET_ANT]['General::FM TOKYO FM (CATV)'].v).toBeNull();
  });

  it('canon ignores key order', () => {
    expect(canon({ a: 1, b: 2 })).toBe(canon({ b: 2, a: 1 }));
  });
});
