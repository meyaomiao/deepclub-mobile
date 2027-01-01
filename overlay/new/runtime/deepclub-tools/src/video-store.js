// Non-secret persistence for submitted background video tasks so an engine restart
// can resume polling via deepclub_resume_media(rid) without resubmitting a paid POST.
import { mkdir, open, readFile, rename, unlink } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { resolveDshHome } from '@deepseek-ai/dsh-home-paths';

const TTL_MS = 24 * 60 * 60 * 1000;
const MAX_RECORDS = 64;

export function createVideoStore(stateDir) {
  const dir = stateDir || join(resolveDshHome(), 'deepclub-tools');
  const filePath = join(dir, 'pending-videos.json');
  let queue = Promise.resolve();

  async function readRecords() {
    let raw;
    try {
      raw = await readFile(filePath, 'utf8');
    } catch (error) {
      if (error?.code === 'ENOENT') return {};
      return {};
    }
    try {
      const parsed = JSON.parse(raw);
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return {};
      const now = Date.now();
      const kept = {};
      for (const [rid, entry] of Object.entries(parsed)) {
        if (!entry || typeof entry !== 'object' || Array.isArray(entry)) continue;
        if (typeof entry.createdAt !== 'number' || now - entry.createdAt > TTL_MS) continue;
        kept[rid] = entry;
      }
      return kept;
    } catch {
      return {};
    }
  }

  async function writeRecords(records) {
    const entries = Object.entries(records)
      .sort((a, b) => (b[1].createdAt ?? 0) - (a[1].createdAt ?? 0))
      .slice(0, MAX_RECORDS);
    const trimmed = Object.fromEntries(entries);
    await mkdir(dirname(filePath), { recursive: true, mode: 0o700 });
    const temp = join(dirname(filePath), `.pending-videos-${randomUUID()}.tmp`);
    let handle;
    try {
      handle = await open(temp, 'wx', 0o600);
      await handle.writeFile(JSON.stringify(trimmed, null, 2), 'utf8');
      await handle.sync();
      await handle.close();
      handle = null;
      await rename(temp, filePath);
    } finally {
      await handle?.close();
      await unlink(temp).catch(() => {});
    }
  }

  const serialize = fn => {
    const run = queue.then(fn, fn);
    queue = run.then(() => {}, () => {});
    return run;
  };

  return {
    filePath,
    get(rid) {
      return serialize(async () => {
        const records = await readRecords();
        return records[rid] ?? null;
      });
    },
    save(record) {
      return serialize(async () => {
        const records = await readRecords();
        records[record.rid] = { ...record, createdAt: record.createdAt ?? Date.now() };
        await writeRecords(records);
      });
    },
    update(rid, patch) {
      return serialize(async () => {
        const records = await readRecords();
        if (!records[rid]) return;
        records[rid] = { ...records[rid], ...patch };
        await writeRecords(records);
      });
    },
    clear() {
      return serialize(async () => {
        await unlink(filePath).catch(() => {});
      });
    },
  };
}
