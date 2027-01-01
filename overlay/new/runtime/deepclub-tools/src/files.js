// Restricted binary adapter adapted from desktop b9719c4 output.ts (MIT).
// DSH has readBytes but no binary mutation seam. Reserve via its real write
// gate, then fill only that exact empty inode. No caller-supplied output path.
import { constants } from 'node:fs';
import { lstat, open, realpath, unlink } from 'node:fs/promises';
import { basename, isAbsolute, join, resolve } from 'node:path';
import { randomUUID } from 'node:crypto';
import { check, fail } from './errors.js';
import { imageMime, LIMITS } from './client.js';
import { inspectImageDimensions, inspectMp4Metadata } from './media-inspect.js';

const same = (a, b) => a?.ino === b?.ino && a?.dev === b?.dev;
const ATTACHMENT_ID = /^sha256:[0-9a-f]{64}$/;

function pathMentioned(text, path) {
  const escaped = path.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return new RegExp('(?:^|[\\s@"\'`(<])' + escaped + '(?=$|[\\s"\'`)>，。;])').test(text);
}

/** Return the latest real user message's text and uploaded image attachments. */
export function latestUserMessage(session) {
  if (!session || typeof session.eventAt !== 'function') return { found: false, text: '', images: [] };
  for (let i = session.seq - 1; i >= (session.firstLiveSeq ?? 0); i -= 1) {
    const event = session.eventAt(i);
    if (event?.type === 'user/message' && event.data?.source?.kind === 'user') {
      const content = Array.isArray(event.data.content) ? event.data.content : [];
      const text = content.filter(b => b?.type === 'text' && typeof b.text === 'string').map(b => b.text).join('\n');
      const images = content
        .filter(b => b?.type === 'image' && b.attachment && typeof b.attachment.attachmentId === 'string')
        .map(b => b.attachment);
      return { found: true, text, images };
    }
  }
  return { found: false, text: '', images: [] };
}

export function latestUserText(session) {
  return latestUserMessage(session).text;
}

/**
 * Collect uploaded image attachments and successful DeepClub-generated images
 * from the current session (chronological, newest last).
 */
export function sessionMediaImages(session) {
  const refs = new Map();
  const generatedPaths = new Set();
  const items = [];
  if (!session || typeof session.eventAt !== 'function') return { items, refs, generatedPaths };
  const start = session.firstLiveSeq ?? 0;
  for (let i = start; i < session.seq; i += 1) {
    const event = session.eventAt(i);
    if (!event) continue;
    if (event.type === 'user/message' && event.data?.source?.kind === 'user') {
      const content = Array.isArray(event.data.content) ? event.data.content : [];
      for (const block of content) {
        if (block?.type !== 'image' || !block.attachment || typeof block.attachment.attachmentId !== 'string') continue;
        const ref = block.attachment;
        refs.set(ref.attachmentId, ref);
        items.push({
          source: 'uploaded',
          image: ref.attachmentId,
          eventSeq: i,
          mediaType: ref.mediaType ?? 'image/png',
          ...(typeof ref.name === 'string' && ref.name ? { name: ref.name } : {}),
          ...(Number.isInteger(ref.width) && ref.width > 0 ? { width: ref.width } : {}),
          ...(Number.isInteger(ref.height) && ref.height > 0 ? { height: ref.height } : {}),
        });
      }
    } else if (event.type === 'tool/result' && !event.data?.message?.isError) {
      const media = event.data?.meta?.['dsh-go/media'];
      if (!media || typeof media !== 'object' || media.kind !== 'image' || media.status !== 'done' || !Array.isArray(media.items)) continue;
      for (const file of media.items) {
        if (!file || typeof file !== 'object' || typeof file.path !== 'string' || !isAbsolute(file.path)) continue;
        if (typeof file.mime !== 'string' || !file.mime.startsWith('image/')) continue;
        generatedPaths.add(file.path);
        items.push({
          source: 'generated',
          image: file.path,
          eventSeq: i,
          mediaType: file.mime,
          ...(Number.isInteger(file.width) && file.width > 0 ? { width: file.width } : {}),
          ...(Number.isInteger(file.height) && file.height > 0 ? { height: file.height } : {}),
        });
      }
    }
  }
  return { items, refs, generatedPaths };
}

export async function createWorkspace(ctx, exec, validate) {
  const signal = exec.signal, session = exec.agent.session;
  await validate();
  const cwd = await ctx.workingDirectory.ensure(exec.agent, signal);
  if (!isAbsolute(cwd)) fail('permission');
  const root = await ctx.fs.resolve(cwd, { signal });
  const native = ctx.fs.processPath(root);
  if (!isAbsolute(native) || ctx.fs.processPathFromHostPath(native) !== native || await realpath(native) !== resolve(native)) fail('filesystem');
  const rootIdentity = await lstat(native);
  if (!rootIdentity.isDirectory() || rootIdentity.isSymbolicLink()) fail('filesystem');
  const initialPolicy = ctx.sandboxPolicy.resolve({ session });

  async function guard() {
    await validate();
    const policy = ctx.sandboxPolicy.resolve({ session });
    if (!['workspace-write', 'danger-full-access'].includes(policy.mode)
      || policy.mode !== initialPolicy.mode || policy.workspaceRoot !== initialPolicy.workspaceRoot
      || ctx.workingDirectory.get(session) !== cwd) fail('permission');
    if (ctx.fs.processPath(await ctx.fs.resolve(cwd, { signal })) !== native || await realpath(native) !== native
      || !same(await lstat(native), rootIdentity)) fail('filesystem');
    if (policy.mode === 'workspace-write') {
      const allowed = await ctx.fs.resolve(policy.workspaceRoot, { signal });
      if (!ctx.fs.contains(allowed, root)) fail('permission');
    }
    await validate();
    return policy;
  }
  async function removeOwned(path, identity) {
    // Cleanup never follows a replaced parent or deletes another inode.
    if (await realpath(native) !== native || !same(await lstat(native), rootIdentity)) fail('filesystem');
    const info = await lstat(path).catch(error => { if (error.code === 'ENOENT') return; throw error; });
    if (info === undefined) return;
    if (!info.isFile() || info.isSymbolicLink() || !same(info, identity)) fail('filesystem');
    await unlink(path);
  }
  async function reserve(extension) {
    const policy = await guard();
    const path = join(native, `deepclub-${randomUUID()}.${extension}`);
    const target = await ctx.fs.resolve(path, { signal });
    if (!ctx.fs.contains(root, target) || ctx.fs.processPath(target) !== path) fail('permission');
    const intent = await ctx.waterfall('fs/write-intent', target, exec, () => undefined);
    if (intent && intent.kind !== 'createIfAbsent') fail('permission');
    await guard();
    const writeText = (t, content, expected) => (ctx.fs.constructor?.name === 'LocalFileSystem'
      ? ctx.fs.writeText(t, content, expected, signal)
      : ctx.fs.writeText(t, content, expected, signal, policy));
    const outcome = await writeText(target, '', { kind: 'createIfAbsent' });
    const identity = await lstat(path);
    try {
      if (!identity.isFile() || identity.isSymbolicLink() || identity.size !== 0
        || (await ctx.fs.stat(target, signal))?.version !== outcome.version) fail('filesystem');
      await guard();
      return { path, target, identity };
    } catch (error) { await removeOwned(path, identity); throw error; }
  }
  await guard();
  return {
    cwd: native,
    guard,
    async preflight() { const row = await reserve('tmp'); await removeOwned(row.path, row.identity); },
    async references(paths, userTextOrOptions) {
      const opts = typeof userTextOrOptions === 'string'
        ? { userText: userTextOrOptions, sessionImages: { refs: new Map(), generatedPaths: new Set() }, attachments: undefined }
        : (userTextOrOptions ?? {});
      const userText = opts.userText ?? '';
      const sessionRefs = opts.sessionImages?.refs ?? new Map();
      const generatedPaths = opts.sessionImages?.generatedPaths ?? new Set();
      const attachments = opts.attachments;
      const images = [];
      let size = 0;
      for (const path of paths) {
        if (typeof path !== 'string' || !path.trim() || path.includes('\0')) fail('reference');
        if (ATTACHMENT_ID.test(path)) {
          const ref = sessionRefs.get(path);
          if (!ref || !attachments || typeof attachments.readImage !== 'function') fail('reference');
          await guard();
          let loaded;
          try { loaded = await attachments.readImage(ref, signal); } catch { fail('reference'); }
          const raw = loaded?.data;
          if (!(raw instanceof Uint8Array) || !raw.byteLength) fail('reference');
          const bytes = Buffer.from(raw);
          size += bytes.length;
          if (size > LIMITS.reference) fail('reference');
          let mime;
          try { mime = imageMime(bytes); } catch { fail('reference'); }
          const label = typeof ref.name === 'string' && ref.name.trim() ? ref.name.trim() : `相册图片 (${path.slice(0, 15)}…)`;
          const labelEn = typeof ref.name === 'string' && ref.name.trim() ? ref.name.trim() : `Gallery image (${path.slice(0, 15)}…)`;
          images.push({ kind: 'attachment', bytes, mime, path, label, labelEn });
          continue;
        }
        // Workspace path: must be either a DeepClub-generated image in THIS session
        // or explicitly named in the current user message. Never accepts URLs or guesses.
        const isGenerated = generatedPaths.has(path);
        if (!isAbsolute(path) || (!isGenerated && !pathMentioned(userText, path))) fail('reference');
        await guard();
        const target = await ctx.fs.resolve(path, { signal });
        if (!ctx.fs.contains(root, target) || (await ctx.fs.lstat(path, {}, signal))?.type !== 'file') fail('reference');
        const before = await ctx.fs.stat(target, signal);
        if (before?.type !== 'file') fail('reference');
        const bytes = Buffer.from(await ctx.fs.readBytes(target, signal, LIMITS.reference - size));
        if ((await ctx.fs.stat(target, signal))?.version !== before.version) fail('reference');
        size += bytes.length;
        if (!bytes.length || size > LIMITS.reference) fail('reference');
        let mime;
        try { mime = imageMime(bytes); } catch { fail('reference'); }
        images.push({
          kind: isGenerated ? 'generated' : 'workspace',
          bytes,
          mime,
          path,
          label: isGenerated ? `本会话生成图 ${basename(path)}` : path,
          labelEn: isGenerated ? `Session image ${basename(path)}` : path,
          target,
          version: before.version,
        });
      }
      return images;
    },
    async validateReferences(images) {
      await guard();
      for (const image of images) {
        if (image.kind === 'attachment') continue;
        const target = await ctx.fs.resolve(image.path, { signal });
        if (target.targetKey !== image.target.targetKey || (await ctx.fs.stat(target, signal))?.version !== image.version) fail('reference');
      }
    },
    async save(asset) {
      const extension = ({ 'image/png': 'png', 'image/jpeg': 'jpg', 'image/webp': 'webp', 'image/gif': 'gif', 'video/mp4': 'mp4' })[asset.mime];
      if (!extension || !(asset.bytes instanceof Uint8Array)) fail('response');
      const row = await reserve(extension);
      let done = false;
      try {
        await guard();
        const handle = await open(row.path, constants.O_WRONLY | constants.O_NOFOLLOW);
        try {
          const current = await handle.stat();
          if (!current.isFile() || current.size !== 0 || !same(current, row.identity)) fail('filesystem');
          await guard();
          await handle.writeFile(asset.bytes, { signal });
          await handle.sync();
          await guard();
          done = true;
        } finally { await handle.close(); }
      } finally { if (!done) await removeOwned(row.path, row.identity); }
      const extra = asset.mime === 'video/mp4'
        ? inspectMp4Metadata(asset.bytes)
        : (inspectImageDimensions(asset.bytes, asset.mime) ?? {});
      return { path: row.path, mime: asset.mime, bytes: asset.bytes.length, ...extra };
    },
    async saveJSON(value) {
      const policy = await guard();
      const path = join(native, `deepclub-${randomUUID()}.json`);
      const target = await ctx.fs.resolve(path, { signal });
      if (!ctx.fs.contains(root, target) || ctx.fs.processPath(target) !== path) fail('permission');
      const intent = await ctx.waterfall('fs/write-intent', target, exec, () => undefined);
      if (intent && intent.kind !== 'createIfAbsent') fail('permission');
      check(signal); await guard();
      const content = JSON.stringify(value);
      if (ctx.fs.constructor?.name === 'LocalFileSystem') {
        await ctx.fs.writeText(target, content, { kind: 'createIfAbsent' }, signal);
      } else {
        await ctx.fs.writeText(target, content, { kind: 'createIfAbsent' }, signal, policy);
      }
      return { path, mime: 'application/json', bytes: Buffer.byteLength(content) };
    },
  };
}
