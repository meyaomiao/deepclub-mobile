import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { mkdtemp, realpath, readFile, readdir, rm, writeFile, symlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { Context } from '@deepseek-ai/cordis';
import LocalFileSystem from '@deepseek-ai/dsh-fs-local';
import AgentRegistry from '@deepseek-ai/dsh-agent';
import SessionProjections from '@deepseek-ai/dsh-session-projection';
import LocalJobs from '@deepseek-ai/dsh-jobs-local';
import { buildSessionHeader, checkSessionLog } from '@deepseek-ai/dsh-session';
import { ArraySessionData, SessionDataService } from '@deepseek-ai/dsh-session-data';
import { Session } from '@deepseek-ai/dsh-session-store';
import { Config, inject, name, installDeepclubTools } from '../src/index.js';
import { selectRequest, baseURL } from '../src/config.js';
import { safeURL, isPublic, filterPublicAddresses } from '../src/client.js';

function assertLosslessJson(value, path = '$') {
  if (value === null || typeof value === 'string' || typeof value === 'boolean') return;
  if (typeof value === 'number') {
    assert.ok(Number.isFinite(value), `${path} must be a finite number`);
    return;
  }
  if (Array.isArray(value)) {
    value.forEach((item, index) => assertLosslessJson(item, `${path}[${index}]`));
    return;
  }
  assert.equal(typeof value, 'object', `${path} must be lossless JSON (got ${typeof value})`);
  const proto = Object.getPrototypeOf(value);
  assert.ok(proto === Object.prototype || proto === null, `${path} must be a plain object`);
  for (const key of Object.keys(value)) {
    assert.notEqual(value[key], undefined, `${path}.${key} must not be undefined (DSH snapshotJsonValue rejects undefined own properties)`);
    assertLosslessJson(value[key], `${path}.${key}`);
  }
}

const KEY = 'synthetic-key-only-not-a-secret';
const PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=', 'base64');
const MP4 = Buffer.from('000000186674797069736f6d0000020069736f6d69736f32', 'hex');
const price = { currency: 'CNY', unit: 'per_call', quantity: 'call', min: {}, max: {} };
function catalog() {
  return {
    revision: 'fixture-r1', base_url: 'https://deepclub.net', api_key_env: 'DEEPCLUB_API_KEY',
    tools: {
      image_generation: { enabled: true, model_ids: ['fixture-image'] },
      image_editing: { enabled: true, model_ids: ['fixture-image'] },
      video: { enabled: true, model_ids: ['fixture-video', 'fixture-generic'] },
      embedding: { enabled: true, model_ids: ['fixture-embedding'] },
      audio: { enabled: false }, rerank: { enabled: false }, web_search: { enabled: false },
    },
    models: [
      { id: 'fixture-image', category: 'image', endpoints: ['/v1/images/generations', '/v1/images/edits'], price,
        specifications: [{ key: 'square', parameters: { size: '1024x1024' }, media: { resolution: '1K', max_images: 1 } },
          { key: 'wide', parameters: { size: '1536x1024' }, media: { resolution: '1K', max_images: 1 } }] },
      { id: 'fixture-video', category: 'video', endpoints: ['/v1/videos'], parameters: { seconds: '4' },
        media: { video_protocol: 'openai', duration_seconds: 4 }, price },
      { id: 'fixture-generic', category: 'video', endpoints: ['/v1/video/generations'], parameters: { duration: '5' },
        media: { video_protocol: 'generations', duration_seconds: 5, reference_images: true }, price },
      { id: 'fixture-embedding', category: 'embedding', endpoints: ['/v1/embeddings'], price },
    ],
  };
}
const imageArgs = () => ({ model: 'fixture-image', specification: 'square', prompt: 'a cat', user_intent: '生成图片' });
const videoArgs = (model = 'fixture-video') => ({ model, prompt: 'a cat', user_intent: '生成视频' });
const isCode = kind => error => error.code === 'DEEPCLUB_TOOLS_' + kind.toUpperCase();

async function harness(t, options = {}) {
  const temp = await mkdtemp(join(tmpdir(), 'deepclub-tools-test-'));
  const root = await realpath(temp);
  const context = new Context();
  const fibers = [await context.plugin(LocalFileSystem, { cwd: root }), await context.plugin(SessionDataService), await context.plugin(SessionProjections), await context.plugin(AgentRegistry), await context.plugin(LocalJobs, { maxConcurrentJobsPerOwner: 1 })];
  const detachController = context.jobs.attachController('test-controller');
  const agentFiber = await context.plugin(() => {});
  const sessionId = 'fixture-session-' + root.split('/').at(-1);
  const sessionData = new ArraySessionData(checkSessionLog(sessionId, buildSessionHeader(sessionId), [], 0, 'create'), undefined);
  const session = Session.fromData(sessionData, { mode: 'create' });
  const user = text => session.append('user/message', { role: 'user', id: 'message-' + session.seq, source: { kind: 'user' }, content: [{ type: 'text', text }] }, { surfaceOp: 'append' });
  user('请生成图片，编辑图片，生成视频，并计算嵌入');
  const agent = { id: session.id, session, ctx: agentFiber.ctx, status: 'idle', options: {} };
  context.agents.register(agent);
  const handlers = new Map(), tools = new Map(), effects = [], requests = [], approvals = [];
  let current = catalog(), key = KEY, mode = 'workspace-write', approval = 'allowed-once', responseHook, writeDenied = false, nextCwd = root;
  const pendingRequests = [];
  const server = createServer((req, res) => {
    const work = (async () => {
      const parts = [];
      for await (const part of req) parts.push(part);
      const row = { method: req.method, path: req.url, auth: req.headers.authorization,
        contentType: req.headers['content-type'], body: Buffer.concat(parts).toString('utf8') };
      requests.push(row);
      if (responseHook && await responseHook(row, req, res)) return;
      res.setHeader('Content-Type', 'application/json');
      if (req.url === '/v1/images/generations' || req.url === '/v1/images/edits') res.end(JSON.stringify({ data: [{ b64_json: PNG.toString('base64') }] }));
      else if (req.url === '/v1/embeddings') res.end(JSON.stringify({ data: [{ index: 0, embedding: [0.5, -0.5] }] }));
      else if (req.url === '/v1/videos' && req.method === 'POST') res.end(JSON.stringify({ id: 'task_openai_1', status: 'queued' }));
      else if (req.url === '/v1/videos/task_openai_1') res.end(JSON.stringify({ id: 'task_openai_1', status: 'completed' }));
      else if (req.url === '/v1/videos/task_openai_1/content' || req.url === '/asset.mp4') res.end(MP4);
      else if (req.url === '/v1/video/generations' && req.method === 'POST') res.end(JSON.stringify({ id: 'task_generic_1', task_id: 'task_generic_1', status: 'submitted' }));
      else if (req.url === '/v1/video/generations/task_generic_1') res.end(JSON.stringify({ code: 'success', data: { task_id: 'task_generic_1', status: 'SUCCESS', result_url: base + '/asset.mp4' } }));
      else { res.statusCode = 404; res.end('{}'); }
    })();
    pendingRequests.push(work);
    void work.catch(() => res.destroy());
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const base = 'http://127.0.0.1:' + server.address().port;
  const ctx = {
    fiber: context.fiber,
    fs: context.fs,
    jobs: context.jobs,
    workingDirectory: { ensure: async () => nextCwd, get: () => nextCwd },
    sandboxPolicy: { resolve: () => ({ mode, workspaceRoot: root }) },
    credentials: { describe: async () => ({ configured: Boolean(key) }), resolve: async () => key ? { value: key } : undefined },
    tools: { register(tool) { assert.ok(!tools.has(tool.name)); tools.set(tool.name, tool); return () => tools.delete(tool.name); } },
    systemPrompt: { section: () => () => {} },
    approval: { async request(value) { approvals.push(value); return typeof approval === 'function' ? approval(value) : approval; } },
    async waterfall(event, target, exec, next) {
      assert.equal(event, 'fs/write-intent');
      if (writeDenied) throw Object.assign(new Error('denied'), { code: 'FS_SANDBOX_DENIED' });
      return next();
    },
    effect(factory) { const dispose = factory(); effects.push(dispose); return dispose; },
    on(event, callback) { handlers.set(event, callback); },
  };
  const config = { catalog: { get: () => current } };
  const installed = installDeepclubTools(ctx, config, { loopbackBaseURL: base, stateDir: join(root, '.deepclub-state'), pollMs: 5, timeoutMs: 5000, ...options });
  await installed.ready;
  t.after(async () => {
    await installed.dispose();
    await agentFiber.dispose();
    detachController();
    for (const fiber of fibers.reverse()) await fiber.dispose();
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
    await Promise.allSettled(pendingRequests);
    assert.equal(await realpath(root), root);
    assert.ok(root.startsWith(await realpath(tmpdir()) + '/deepclub-tools-test-'));
    await rm(root, { recursive: true });
  });
  const execution = (signal = new AbortController().signal, selectedAgent = agent) => ({ agent: selectedAgent, signal, callId: 'call-test', rootCallId: 'call-test' });
  return {
    root, ctx, tools, requests, approvals, config, installed, context, agent, session, user, base, execution,
    setApproval(value) { approval = value; }, setMode(value) { mode = value; }, denyWrite() { writeDenied = true; }, setCwd(value) { nextCwd = value; },
    onRequest(fn) { responseHook = fn; },
    async setCatalog(value, emit = true) { current = value; if (emit) { handlers.get('loader/volatile-update')([['catalog']]); await installed.settled(); } },
    async setKey(value, emit = true) { key = value; if (emit) { handlers.get('credentials/reference-updated')('DEEPCLUB_API_KEY'); await installed.settled(); } },
    invoke(toolName, args, exec = execution()) { return tools.get(toolName).execute(args, exec); },
    detachController,
  };
}

test('Node ESM plugin uses exact namespace and volatile catalog schema', () => {
  assert.equal(name, 'deepclub-tools');
  assert.ok(inject.includes('approval') && inject.includes('fs') && inject.includes('jobs'));
  assert.deepEqual(Config({}).catalog.get(), {});
  assert.deepEqual(Config({ catalog: catalog() }).catalog.get(), catalog());
  assert.equal(Config.dict.catalog.meta.volatile, true);
  assert.equal(baseURL(catalog()), 'https://deepclub.net');
  for (const url of ['http://deepclub.net', 'https://deepclub.net.evil.test', 'http://127.0.0.1:8080', 'https://user:pw@deepclub.net', 'https://deepclub.net/?token=secret']) {
    assert.throws(() => baseURL({ ...catalog(), base_url: url }), isCode('unsafe_url'));
  }
  assert.throws(() => baseURL(catalog(), 'http://example.test'), isCode('unsafe_url'));
  const debug = 'http://10.0.2.2:18453';
  assert.throws(() => baseURL({ ...catalog(), base_url: debug }), isCode('unsafe_url'));
  assert.equal(baseURL({ ...catalog(), base_url: debug }, debug), debug);
  assert.throws(() => baseURL({ ...catalog(), base_url: 'http://10.0.2.2:9999' }, debug), isCode('unsafe_url'));
  assert.throws(() => baseURL(catalog(), 'http://192.168.1.1:18453'), isCode('unsafe_url'));
  for (const url of ['https://127.0.0.1/file', 'https://[::1]/file', 'https://169.254.169.254/file', 'https://[::ffff:127.0.0.1]/file', 'file:///tmp/file']) assert.throws(() => safeURL(url), isCode('unsafe_url'));
});

test('catalog grants, endpoints and complete specifications constrain every request', () => {
  const data = catalog();
  const selection = selectRequest(data, 'deepclub_generate_image', imageArgs());
  assert.equal(selection.body.size, '1024x1024');
  assert.equal(selection.body.resolution, '1K');
  // Omitting specification deterministically resolves to the authorized default spec.
  const defaulted = selectRequest(data, 'deepclub_generate_image', { ...imageArgs(), specification: undefined });
  assert.equal(defaulted.specification, 'square');
  assert.equal(defaulted.body.size, '1024x1024');
  // Narrowing by size picks the matching authorized spec automatically.
  const wide = selectRequest(data, 'deepclub_generate_image', { model: 'fixture-image', prompt: 'a cat', size: '1536x1024' });
  assert.equal(wide.specification, 'wide');
  assert.equal(wide.body.size, '1536x1024');
  for (const args of [{ ...imageArgs(), specification: 'unpublished' },
    { ...imageArgs(), model: 'model-guessed-from-name' }, { ...imageArgs(), size: '2048x2048' }, { ...imageArgs(), n: 2 },
    { ...imageArgs(), endpoint: '/v1/other' }, { ...imageArgs(), output_path: '/etc/leak' }]) assert.throws(() => selectRequest(data, 'deepclub_generate_image', args));
  data.models[0].endpoints = ['/v1/images/edits'];
  assert.throws(() => selectRequest(data, 'deepclub_generate_image', imageArgs()), isCode('authorization'));
});

test('image POST uses scoped credential and writes through real DSH fs reservation', async t => {
  const h = await harness(t);
  assert.deepEqual([...h.tools.keys()].sort(), [
    'deepclub_edit_image', 'deepclub_embed', 'deepclub_generate_image', 'deepclub_generate_video',
    'deepclub_get_result', 'deepclub_list_media_images', 'deepclub_list_media_models', 'deepclub_resume_media',
  ]);
  const value = await h.invoke('deepclub_generate_image', imageArgs());
  assert.equal(h.requests.length, 1);
  assert.equal(h.requests[0].method, 'POST');
  assert.equal(h.requests[0].path, '/v1/images/generations');
  assert.equal(h.requests[0].auth, 'Bearer ' + KEY);
  assert.equal(JSON.parse(h.requests[0].body).resolution, '1K');
  assert.equal(h.approvals.length, 1);
  assert.ok(h.approvals[0].reason.includes('可能产生服务费用'));
  assert.equal(dirname(value.files[0].path), h.root);
  assert.deepEqual(await readFile(value.files[0].path), PNG);
  assert.equal(value.files[0].width, 1);
  assert.equal(value.files[0].height, 1);
  assert.equal(value.meta.v, 1);
  assert.equal(value.meta.status, 'done');
  assert.equal(value.meta.prompt, 'a cat');
  assert.ok(!JSON.stringify(value).includes(KEY));
  assert.equal((await readdir(h.root)).filter(f => f.endsWith('.tmp')).length, 0);
});

test('approval refusal, absent key, empty session and fs denials never POST', async t => {
  const h = await harness(t);
  h.setApproval('rejected');
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('approval'));
  assert.equal(h.requests.length, 0);
  h.setApproval('allowed-once');
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs(), h.execution(undefined, { ...h.agent, session: { id: 'empty-session', seq: 0, eventAt: () => undefined } })), isCode('permission'));
  h.setMode('read-only');
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('permission'));
  h.setMode('workspace-write'); h.denyWrite();
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('filesystem'));
  await h.setKey('', false);
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('credential'));
  assert.equal(h.requests.length, 0);
});

test('edits send only user-selected workspace files as multipart', async t => {
  const h = await harness(t);
  const path = join(h.root, 'reference.png');
  await writeFile(path, PNG);
  const args = { ...imageArgs(), user_intent: '编辑图片', references: [path] };
  await assert.rejects(h.invoke('deepclub_edit_image', args), isCode('reference'));
  h.user('编辑图片 ' + path + '-a-different-file');
  await assert.rejects(h.invoke('deepclub_edit_image', args), isCode('reference'));
  h.user('编辑图片 ' + path);
  await h.invoke('deepclub_edit_image', args);
  assert.equal(h.requests[0].path, '/v1/images/edits');
  assert.match(h.requests[0].contentType, /^multipart\/form-data; boundary=/);
  assert.match(h.requests[0].body, /name="image"; filename="input-1.png"/);
  assert.match(h.requests[0].body, /name="model"\r\n\r\nfixture-image/);
  assert.ok(h.approvals[0].reason.includes(path));
});

test('reference path traversal and symlink escapes fail before HTTP', async t => {
  const h = await harness(t);
  const outside = join(h.root, '..', 'outside.png');
  const link = join(h.root, 'link.png');
  await symlink('/etc/passwd', link);
  for (const path of [outside, link, '/etc/passwd', h.root, 'https://deepclub.net/input.png']) {
    h.user('编辑图片 ' + path);
    await assert.rejects(h.invoke('deepclub_edit_image', { ...imageArgs(), user_intent: '编辑图片', references: [path] }));
  }
  assert.equal(h.requests.length, 0);
});

test('catalog or reference changes during approval fail before paid request', async t => {
  const h = await harness(t);
  h.setApproval(async () => { const next = catalog(); next.tools.image_generation.enabled = false; await h.setCatalog(next, false); return 'allowed-once'; });
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('authorization'));
  assert.equal(h.requests.length, 0);
  await h.setCatalog(catalog());
  const path = join(h.root, 'reference.png'); await writeFile(path, PNG); h.user('编辑图片 ' + path);
  h.setApproval(async () => { await writeFile(path, Buffer.concat([PNG, Buffer.from('modified')])); return 'allowed-once'; });
  await assert.rejects(h.invoke('deepclub_edit_image', { ...imageArgs(), user_intent: '编辑图片', references: [path] }), isCode('reference'));
  assert.equal(h.requests.length, 0);
});

test('failed or lost POST is never retried and upstream text cannot leak key', async t => {
  const h = await harness(t);
  h.onRequest((_row, _req, res) => { res.statusCode = 500; res.end(JSON.stringify({ error: { message: KEY } })); return true; });
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), error => isCode('http')(error) && !error.message.includes(KEY));
  assert.equal(h.requests.length, 1);
  h.onRequest((_row, req) => { req.socket.destroy(); return true; });
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('network'));
  assert.equal(h.requests.length, 2);
});

test('embedding returns a workspace JSON artifact without dumping vectors to the model', async t => {
  const h = await harness(t);
  const value = await h.invoke('deepclub_embed', { model: 'fixture-embedding', user_intent: '计算嵌入', input: 'hello' });
  assert.equal(h.requests[0].path, '/v1/embeddings');
  assert.equal(value.files[0].mime, 'application/json');
  assert.deepEqual(JSON.parse(await readFile(value.files[0].path, 'utf8')).data, [{ index: 0, embedding: [0.5, -0.5] }]);
  assert.equal(value.meta, null);
  assert.ok(!value.text.includes('0.5'));
});

test('OpenAI video is a real session-owned DSH job and ignores completed call signal', async t => {
  const h = await harness(t);
  const call = new AbortController();
  const value = await h.invoke('deepclub_generate_video', videoArgs(), h.execution(call.signal));
  assert.ok(value.job_id.startsWith('deepclub-video-'));
  call.abort();
  await h.ctx.jobs.wait(value.job_id, 5000, h.session.id);
  assert.equal(h.ctx.jobs.get(value.job_id, h.session.id).status, 'completed');
  const result = await h.invoke('deepclub_get_result', { job_id: value.job_id });
  assert.deepEqual(await readFile(result.files[0].path), MP4);
  assert.equal(h.requests.filter(r => r.method === 'POST').length, 1);
  assert.deepEqual(h.requests.map(r => r.path), ['/v1/videos', '/v1/videos/task_openai_1', '/v1/videos/task_openai_1/content']);
  assert.match(h.requests[0].contentType, /^multipart\/form-data/);
  await assert.rejects(h.invoke('deepclub_get_result', { job_id: value.job_id }, h.execution(undefined, { ...h.agent, session: { id: 'foreign-session' } })), isCode('permission'));
  await assert.rejects(h.invoke('deepclub_get_result', { job_id: 'task_openai_1' }), isCode('permission'));
});

test('generic video uses authorized JSON protocol and downloads without bearer', async t => {
  const h = await harness(t);
  const value = await h.invoke('deepclub_generate_video', videoArgs('fixture-generic'));
  await h.ctx.jobs.wait(value.job_id, 5000, h.session.id);
  assert.equal(h.ctx.jobs.get(value.job_id, h.session.id).status, 'completed');
  assert.equal(JSON.parse(h.requests[0].body).duration, 5);
  assert.equal(h.requests[0].path, '/v1/video/generations');
  assert.equal(h.requests.at(-1).path, '/asset.mp4');
  assert.equal(h.requests.at(-1).auth, undefined);
});

test('disabled job controller prevents video POST', async t => {
  const h = await harness(t);
  h.detachController();
  await assert.rejects(h.invoke('deepclub_generate_video', videoArgs()));
  assert.equal(h.requests.length, 0);
});

test('job kill stops local polling and never sends cancellation/refund requests', async t => {
  const h = await harness(t);
  let polled;
  const firstPoll = new Promise(resolve => { polled = resolve; });
  h.onRequest((row, _req, res) => {
    if (row.path !== '/v1/videos/task_openai_1') return false;
    res.end(JSON.stringify({ id: 'task_openai_1', status: 'in_progress' })); polled(); return true;
  });
  const value = await h.invoke('deepclub_generate_video', videoArgs());
  await firstPoll;
  await h.ctx.jobs.kill(value.job_id, h.session.id);
  await h.ctx.jobs.wait(value.job_id, 5000, h.session.id);
  const result = await h.invoke('deepclub_get_result', { job_id: value.job_id });
  assert.match(result.text, /未确认上游取消或退款/);
  assert.equal(h.ctx.jobs.get(value.job_id, h.session.id).status, 'killed');
  assert.equal(h.requests.filter(r => r.method !== 'GET' && r.method !== 'POST').length, 0);
  assert.equal(h.requests.filter(r => r.method === 'POST').length, 1);
});

test('config refresh replaces tools and immediately invalidates captured old executors', async t => {
  const h = await harness(t);
  const old = h.tools.get('deepclub_generate_image');
  const next = catalog(); next.models[0].id = 'new-image'; next.tools.image_generation.model_ids = ['new-image']; next.tools.image_editing.enabled = false;
  await h.setCatalog(next);
  assert.ok(!h.tools.has('deepclub_edit_image'));
  await assert.rejects(old.execute(imageArgs(), h.execution()), isCode('authorization'));
  await h.invoke('deepclub_generate_image', { ...imageArgs(), model: 'new-image' });
  assert.equal(JSON.parse(h.requests[0].body).model, 'new-image');
  const currentTool = h.tools.get('deepclub_generate_image');
  await h.setCatalog({ models: [], tools: {} });
  assert.equal(h.tools.size, 0);
  await assert.rejects(currentTool.execute({ ...imageArgs(), model: 'new-image' }, h.execution()));
  await h.setCatalog(catalog()); await h.setKey('');
  assert.equal(h.tools.size, 0);
});

test('logout retires video polling and old result handles; new login starts clean', async t => {
  const h = await harness(t);
  let polled; const firstPoll = new Promise(resolve => { polled = resolve; });
  h.onRequest((row, _req, res) => {
    if (row.path !== '/v1/videos/task_openai_1') return false;
    res.end(JSON.stringify({ id: 'task_openai_1', status: 'queued' })); polled(); return true;
  });
  const value = await h.invoke('deepclub_generate_video', videoArgs());
  const resultTool = h.tools.get('deepclub_get_result');
  await firstPoll;
  await h.setCatalog({ models: [], tools: {} }); await h.setKey('');
  await h.ctx.jobs.wait(value.job_id, 5000, h.session.id);
  const count = h.requests.length;
  await assert.rejects(resultTool.execute({ job_id: value.job_id }, h.execution()), isCode('permission'));
  await h.setKey('second-synthetic-key'); await h.setCatalog(catalog());
  await assert.rejects(h.invoke('deepclub_get_result', { job_id: value.job_id }), isCode('permission'));
  assert.equal(h.requests.length, count);
});

test('credential rotation while approval is pending refuses the paid POST', async t => {
  const h = await harness(t);
  h.setApproval(async () => { await h.setKey('rotated-during-approval', false); return 'allowed-once'; });
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('credential'));
  assert.equal(h.requests.length, 0);
});

test('logout before response publication prevents output even without an event', async t => {
  const h = await harness(t);
  h.onRequest(async (_row, _req, res) => {
    await h.setKey('', false);
    res.end(JSON.stringify({ data: [{ b64_json: PNG.toString('base64') }] }));
    return true;
  });
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('credential'));
  assert.equal(h.requests.length, 1);
  assert.deepEqual((await readdir(h.root)).filter(f => !f.startsWith('.')), []);
});

test('download URLs receive no bearer and redirects never cause another POST', async t => {
  const h = await harness(t);
  h.onRequest((row, _req, res) => {
    if (row.path === '/v1/images/generations') res.end(JSON.stringify({ data: [{ url: h.base + '/image.png' }] }));
    else if (row.path === '/image.png') res.end(PNG);
    else return false;
    return true;
  });
  await h.invoke('deepclub_generate_image', imageArgs());
  assert.equal(h.requests.at(-1).auth, undefined);
  h.onRequest((_row, _req, res) => { res.statusCode = 307; res.setHeader('Location', h.base + '/paid-again'); res.end(); return true; });
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('http'));
  assert.equal(h.requests.filter(r => r.method === 'POST').length, 2);
  assert.ok(!h.requests.some(r => r.path === '/paid-again'));
});

test('a substituted binary reservation never overwrites its symlink target', async t => {
  const h = await harness(t);
  const victim = join(h.root, 'keep.txt'); await writeFile(victim, 'unchanged');
  const original = h.ctx.fs.writeText.bind(h.ctx.fs);
  h.ctx.fs.writeText = async (...args) => {
    const value = await original(...args);
    const path = h.ctx.fs.processPath(args[0]);
    if (path.endsWith('.png')) {
      assert.equal(dirname(path), h.root);
      assert.match(path, /deepclub-[a-f0-9-]+\.png$/);
      await rm(path); await symlink(victim, path);
    }
    return value;
  };
  await assert.rejects(h.invoke('deepclub_generate_image', imageArgs()), isCode('filesystem'));
  assert.equal(await readFile(victim, 'utf8'), 'unchanged');
  assert.equal(h.requests.length, 1);
});

test('result access revalidates catalog and key even without an update event', async t => {
  const h = await harness(t);
  const value = await h.invoke('deepclub_generate_video', videoArgs());
  await h.ctx.jobs.wait(value.job_id, 5000, h.session.id);
  await h.setKey('rotated-without-event', false);
  await assert.rejects(h.invoke('deepclub_get_result', { job_id: value.job_id }), isCode('credential'));
  await h.setKey(KEY, false); await h.setCatalog({ models: [], tools: {} }, false);
  await assert.rejects(h.invoke('deepclub_get_result', { job_id: value.job_id }), isCode('authorization'));
});

test('media tool schemas stay compact and cache-stable; specs load on demand via deepclub_list_media_models', async t => {
  const h = await harness(t);
  const big = catalog();
  big.tools.image_generation.model_ids = [];
  big.tools.image_editing.model_ids = [];
  big.tools.video.model_ids = [];
  big.models = [];
  for (let i = 0; i < 20; i++) {
    const id = `fixture-img-${i}`;
    big.tools.image_generation.model_ids.push(id);
    big.tools.image_editing.model_ids.push(id);
    big.models.push({
      id, category: 'image', endpoints: ['/v1/images/generations', '/v1/images/edits'], price,
      specifications: ['1K', '2K', '4K'].map(res => ({
        key: `${res.toLowerCase()}-std`,
        parameters: { quality: 'high' },
        media: { resolution: res, max_images: 4, ratios: ['1:1', '3:4', '4:3', '9:16', '16:9'].map(ratio => ({ ratio, size: '1024x1024' })) },
      })),
    });
  }
  for (let i = 0; i < 15; i++) {
    const id = `fixture-vid-${i}`;
    big.tools.video.model_ids.push(id);
    big.models.push({
      id, category: 'video', endpoints: ['/v1/videos'], price,
      specifications: [4, 8, 12].map(sec => ({
        key: `${sec}s`, parameters: { seconds: String(sec) },
        media: { video_protocol: 'openai', duration_seconds: sec, ratios: [{ ratio: '16:9', size: '1280x720' }] },
      })),
    });
  }
  big.models.push({ id: 'fixture-embedding', category: 'embedding', endpoints: ['/v1/embeddings'], price });
  await h.setCatalog(big);
  const schemaSnapshot = () => JSON.stringify([...h.tools.values()].map(tool => ({
    name: tool.name, description: tool.description, parameters: tool.parameters,
  })));
  const beforeSchema = schemaSnapshot();
  assert.ok(Buffer.byteLength(JSON.stringify(big.models), 'utf8') > 20000);
  assert.ok(Buffer.byteLength(beforeSchema, 'utf8') < 8192, `expected compact media tool schemas, got ${Buffer.byteLength(beforeSchema, 'utf8')} bytes`);
  assert.ok(!beforeSchema.includes('fixture-img-0'), 'tool descriptions/schemas must not inline catalog model inventories');

  // Mutating media specs or adding another media model keeps registered tool schemas byte-identical (no prompt-cache bust).
  const mutated = structuredClone(big);
  mutated.models[0].specifications[0].key = '1k-pro';
  mutated.tools.image_generation.model_ids.push('fixture-img-extra');
  mutated.models.push({
    id: 'fixture-img-extra', category: 'image', endpoints: ['/v1/images/generations'], price,
    specifications: [{ key: 'default', parameters: { size: '1024x1024' }, media: { resolution: '1K', max_images: 1 } }],
  });
  await h.setCatalog(mutated);
  assert.equal(schemaSnapshot(), beforeSchema);

  // On-demand read-only lookup returns exact authorized specs with zero HTTP calls or approvals.
  const all = await h.invoke('deepclub_list_media_models', {});
  assert.equal(h.requests.length, 0);
  assert.equal(h.approvals.length, 0);
  assert.ok(!JSON.stringify(all).includes(KEY));
  assert.equal(all.tools.deepclub_generate_image.length, 21);
  assert.equal(all.tools.deepclub_generate_video.length, 15);
  const single = await h.invoke('deepclub_list_media_models', { tool: 'deepclub_generate_image', model: 'fixture-img-0' });
  assert.deepEqual(Object.keys(single.tools), ['deepclub_generate_image']);
  assert.equal(single.tools.deepclub_generate_image[0].specifications[0].key, '1k-pro');
  const miss = await h.invoke('deepclub_list_media_models', { tool: 'deepclub_generate_image', model: 'non-existent' });
  assert.deepEqual(miss.tools, {});
  assert.match(miss.text, /没有匹配/);

  // Validation and fail-closed authorization boundaries.
  await assert.rejects(h.invoke('deepclub_list_media_models', { tool: 'unknown_tool' }), { name: 'ToolArgsError' });
  await assert.rejects(h.invoke('deepclub_list_media_models', { extra: 1 }), { name: 'ToolArgsError' });
  await assert.rejects(h.invoke('deepclub_list_media_models', { model: '   ' }), isCode('request'));
  await assert.rejects(h.invoke('deepclub_list_media_models', {}, h.execution(undefined, { ...h.agent, session: {} })), isCode('permission'));
  const listTool = h.tools.get('deepclub_list_media_models');
  await h.setKey('', false);
  await assert.rejects(listTool.execute({}, h.execution()), isCode('credential'));
  await h.setKey(KEY, false);
  await h.setCatalog({ models: [], tools: {} }, false);
  await assert.rejects(listTool.execute({}, h.execution()), isCode('authorization'));
});

test('natural chat call (e.g. 6.3A) works with omitted model/specification/user_intent and shows CNY cost', async t => {
  const h = await harness(t);
  const rich = catalog();
  rich.models[0] = {
    id: 'gpt-image-2.6',
    name: 'gpt-image-2.6',
    category: 'image',
    endpoints: ['/v1/images/generations', '/v1/images/edits'],
    price: { currency: 'CNY', unit: 'usd_per_call', quantity: 'image', min: { per_call: 0.16 }, max: { per_call: 0.2 } },
    media: { resolution: '1K', max_images: 1, ratios: [{ ratio: '1:1', size: '1024x1024' }, { ratio: '3:4', size: '768x1024' }] },
    specifications: [
      { key: '1K', parameters: {}, media: { resolution: '1K', max_images: 1, ratios: [{ ratio: '1:1', size: '1024x1024' }, { ratio: '3:4', size: '768x1024' }] },
        price: { currency: 'CNY', unit: 'usd_per_call', quantity: 'image', min: { per_call: 0.16 }, max: { per_call: 0.16 } } },
      { key: '2K', parameters: {}, media: { resolution: '2K', max_images: 1, ratios: [{ ratio: '1:1', size: '2048x2048' }, { ratio: '3:4', size: '1536x2048' }] },
        price: { currency: 'CNY', unit: 'usd_per_call', quantity: 'image', min: { per_call: 0.2 }, max: { per_call: 0.2 } } },
    ],
  };
  rich.tools.image_generation.model_ids = ['gpt-image-2.6'];
  rich.tools.image_editing.model_ids = ['gpt-image-2.6'];
  await h.setCatalog(rich);
  h.user('帮我画一只赛博朋克橘猫');

  // Empty optional strings (as emitted by some chat models) are normalized cleanly.
  const value = await h.invoke('deepclub_generate_image', { prompt: 'cyberpunk orange cat', model: '', specification: '  ', ratio: '3:4', quality: '2K' });
  assert.equal(h.requests.length, 1);
  const posted = JSON.parse(h.requests[0].body);
  assert.equal(posted.model, 'gpt-image-2.6');
  assert.equal(posted.size, '1536x2048');
  assert.equal(posted.resolution, '2K');
  assert.match(h.approvals[0].reason, /¥0\.20/);
  assert.equal(value.meta.request.model, 'gpt-image-2.6');
  assert.equal(value.meta.request.aspect, '3:4');
  assert.equal(value.meta.request.quality, '2K');
  assert.equal(value.meta.cost.estimate, 0.2);
  assert.equal(value.meta.cost.currency, 'CNY');
  assert.equal(value.meta.prompt, 'cyberpunk orange cat');
});

test('image spec pinning parameters.quality alongside media.resolution accepts 2K/4K via chat and HEADER-V1', async t => {
  const h = await harness(t);
  const pinnedCat = catalog();
  pinnedCat.models[0] = {
    id: 'gpt-image-2.6',
    name: 'GPT Image 2.6',
    category: 'image',
    endpoints: ['/v1/images/generations'],
    price: { currency: 'CNY', unit: 'usd_per_call', quantity: 'image', min: { per_call: 0.16 }, max: { per_call: 0.25 } },
    media: { resolution: '1K', max_images: 4, ratios: [{ ratio: '1:1', size: '1024x1024' }] },
    specifications: [
      {
        key: '1K',
        parameters: { quality: 'medium' },
        media: { resolution: '1K', max_images: 4, ratios: [{ ratio: '1:1', size: '1024x1024' }] },
        price: { currency: 'CNY', unit: 'usd_per_call', quantity: 'image', min: { per_call: 0.16 }, max: { per_call: 0.16 } },
      },
      {
        key: '2K',
        parameters: { quality: 'high' },
        media: { resolution: '2K', max_images: 4, ratios: [{ ratio: '1:1', size: '2048x2048' }] },
        price: { currency: 'CNY', unit: 'usd_per_call', quantity: 'image', min: { per_call: 0.25 }, max: { per_call: 0.25 } },
      },
    ],
  };
  pinnedCat.tools.image_generation.model_ids = ['gpt-image-2.6'];
  await h.setCatalog(pinnedCat);

  // 1) Natural chat call (e.g. 6.3A) passing quality: '2K' keeps pinned upstream quality: 'high'.
  h.user('帮我画一张 2K 海边灯塔');
  const chatRes = await h.invoke('deepclub_generate_image', { prompt: 'lighthouse by the sea', quality: '2K', ratio: '1:1' });
  assert.equal(h.requests.length, 1);
  const chatBody = JSON.parse(h.requests[0].body);
  assert.equal(chatBody.quality, 'high');
  assert.equal(chatBody.resolution, '2K');
  assert.equal(chatBody.size, '2048x2048');
  assert.equal(chatRes.meta.request.quality, '2K');
  assert.equal(chatRes.meta.cost.estimate, 0.25);

  // 2) Native Generation Mode HEADER-V1 emitting 质量=2K also succeeds and preserves pinned quality: 'high'.
  h.user('〔生成图像 · 1:1 · 1 张 · 质量=2K · GPT Image 2.6〈deepclub/gpt-image-2.6〉〕\n清晨竹林咖啡馆');
  const hdrRes = await h.invoke('deepclub_generate_image', { prompt: '清晨竹林咖啡馆' });
  assert.equal(h.requests.length, 2);
  const hdrBody = JSON.parse(h.requests[1].body);
  assert.equal(hdrBody.quality, 'high');
  assert.equal(hdrBody.resolution, '2K');
  assert.equal(hdrRes.meta.request.quality, '2K');

  // 3) Invalid quality that matches neither media.resolution nor pinned parameters.quality still fails closed.
  h.user('画一只猫');
  await assert.rejects(
    h.invoke('deepclub_generate_image', { prompt: 'a cat', quality: '8K', ratio: '1:1' }),
    isCode('request'),
  );
  assert.equal(h.requests.length, 2);
});

test('Option A userQuestions approval succeeds even when approval.policy rejects, and falls back on NO_PROVIDER', async t => {
  const h = await harness(t);
  const asked = [];
  let answerMode = 'allow';
  h.ctx.userQuestions = {
    async ask(payload) {
      asked.push(payload);
      if (answerMode === 'no_provider') throw Object.assign(new Error('no provider'), { code: 'NO_PROVIDER' });
      return { answers: [{ id: payload.questions[0].id, selected: [answerMode === 'allow' ? '允许本次生成' : '拒绝'] }] };
    },
  };
  // Simulate approval.policy === 'never' (ctx.approval.request always rejects).
  h.setApproval('rejected');

  await h.invoke('deepclub_generate_image', { prompt: 'ocean sunset' });
  assert.equal(asked.length, 1);
  assert.equal(asked[0].questions[0].intent.kind, 'approval');
  assert.deepEqual(Object.keys(asked[0].questions[0].intent.display).sort(), ['approve', 'detail', 'question']);
  assert.equal(h.approvals.length, 0);
  assert.equal(h.requests.length, 1);

  answerMode = 'deny';
  await assert.rejects(h.invoke('deepclub_generate_image', { prompt: 'denied prompt' }), isCode('approval'));
  assert.equal(h.requests.length, 1);

  answerMode = 'no_provider';
  h.setApproval('allowed-once');
  await h.invoke('deepclub_generate_image', { prompt: 'fallback prompt' });
  assert.equal(h.approvals.length, 1);
  assert.equal(h.requests.length, 2);
});

test('phone gallery attachments auto-pickup for edit/video and deepclub_list_media_images lists session media', async t => {
  const h = await harness(t);
  const attId = 'sha256:' + 'a'.repeat(64);
  const foreignId = 'sha256:' + 'b'.repeat(64);
  h.ctx.attachments = {
    async readImage(ref) {
      assert.equal(ref.attachmentId, attId);
      return { data: new Uint8Array(PNG) };
    },
  };
  h.session.append('user/message', {
    role: 'user',
    id: 'msg-img-1',
    source: { kind: 'user' },
    content: [
      { type: 'text', text: '把这张照片的背景换成雪山' },
      { type: 'image', attachment: { attachmentId: attId, mediaType: 'image/png', bytes: PNG.length, width: 1, height: 1, name: 'cat.png' } },
    ],
  }, { surfaceOp: 'append' });

  const listed = await h.invoke('deepclub_list_media_images', {});
  assert.equal(listed.images.length, 1);
  assert.equal(listed.images[0].source, 'uploaded');
  assert.equal(listed.images[0].image, attId);

  // Edit auto-picks up the attached phone photo when references is omitted.
  const edited = await h.invoke('deepclub_edit_image', { model: 'fixture-image', prompt: 'snowy mountain background' });
  assert.equal(h.requests[0].path, '/v1/images/edits');
  assert.match(h.requests[0].body, /name="image"; filename="input-1.png"/);
  assert.match(h.approvals[0].reason, /cat\.png/);

  // Log the generated tool result on the session, then verify it can be reused directly without user typing path.
  h.session.append('tool/result', {
    turn: 1, step: 1,
    message: { role: 'toolResult', toolCallId: 'c1', toolName: 'deepclub_edit_image', isError: false, content: [{ type: 'text', text: edited.text }] },
    meta: { 'dsh-go/media': edited.meta },
  }, { surfaceOp: 'append' });
  const listed2 = await h.invoke('deepclub_list_media_images', {});
  assert.equal(listed2.images.length, 2);
  assert.equal(listed2.images[1].source, 'generated');
  assert.equal(listed2.images[1].image, edited.files[0].path);

  await h.invoke('deepclub_edit_image', { model: 'fixture-image', prompt: 'add sunset', references: [edited.files[0].path] });
  assert.equal(h.requests.length, 2);

  // Video with reference_images: true auto-picks up the current-turn photo.
  h.session.append('user/message', {
    role: 'user',
    id: 'msg-vid-1',
    source: { kind: 'user' },
    content: [
      { type: 'text', text: '〔生成视频 · 5 秒 · fixture-generic〈deepclub/fixture-generic〉〕\n镜头缓缓推进' },
      { type: 'image', attachment: { attachmentId: attId, mediaType: 'image/png', bytes: PNG.length, width: 1, height: 1, name: 'first-frame.png' } },
    ],
  }, { surfaceOp: 'append' });
  const vid = await h.invoke('deepclub_generate_video', { prompt: '镜头缓缓推进' });
  await h.ctx.jobs.wait(vid.job_id, 5000, h.session.id);
  const vidPost = h.requests.find(r => r.path === '/v1/video/generations' && r.method === 'POST');
  assert.ok(vidPost);
  assert.equal(JSON.parse(vidPost.body).images.length, 1);

  // Corrupt local attachment bytes fail cleanly as DEEPCLUB_TOOLS_REFERENCE (never upstream RESPONSE).
  const corruptId = 'sha256:' + 'd'.repeat(64);
  const prevAttachments = h.ctx.attachments;
  h.ctx.attachments = {
    readImage: async ref => (ref.attachmentId === corruptId
      ? { data: Buffer.from('NOT_A_VALID_IMAGE_HEADER'), mimeType: 'image/jpeg' }
      : prevAttachments.readImage(ref)),
  };
  h.session.append('user/message', {
    role: 'user',
    id: 'msg-corrupt-1',
    source: { kind: 'user' },
    content: [
      { type: 'text', text: '把这张损坏图片修一下' },
      { type: 'image', attachment: { attachmentId: corruptId, mediaType: 'image/jpeg', bytes: 24, name: 'corrupt.jpg' } },
    ],
  }, { surfaceOp: 'append' });
  await assert.rejects(
    h.invoke('deepclub_edit_image', { model: 'fixture-image', prompt: 'fix', references: [corruptId] }),
    isCode('reference'),
  );
  h.ctx.attachments = prevAttachments;

  // Foreign attachment ID not present in this session must fail before HTTP.
  await assert.rejects(
    h.invoke('deepclub_edit_image', { model: 'fixture-image', prompt: 'steal', references: [foreignId] }),
    isCode('reference'),
  );
});

test('HEADER-V1 fills params, enforces pinned model, strips echoed header, and steers image+attachment to edit', async t => {
  const h = await harness(t);
  const attId = 'sha256:' + 'c'.repeat(64);
  h.session.append('user/message', {
    role: 'user', id: 'msg-hdr-1', source: { kind: 'user' },
    content: [
      { type: 'text', text: '〔生成图像 · fixture-image〈deepclub/fixture-image〉〕\n把猫改成金色' },
      { type: 'image', attachment: { attachmentId: attId, mediaType: 'image/png', bytes: PNG.length } },
    ],
  }, { surfaceOp: 'append' });
  await assert.rejects(h.invoke('deepclub_generate_image', { prompt: '把猫改成金色' }), isCode('use_edit_image'));

  // Text-only HEADER-V1 strips accidental header echo and enforces pinned model.
  h.user('〔生成图像 · fixture-image〈deepclub/fixture-image〉〕\n海边灯塔');
  await assert.rejects(
    h.invoke('deepclub_generate_image', { model: 'other-model', prompt: '海边灯塔' }),
    isCode('header_model'),
  );
  const res = await h.invoke('deepclub_generate_image', {
    prompt: '〔生成图像 · fixture-image〈deepclub/fixture-image〉〕\n海边灯塔',
  });
  assert.equal(JSON.parse(h.requests[0].body).prompt, '海边灯塔');
  assert.equal(res.meta.prompt, '海边灯塔');
});

test('deepclub_resume_media recovers a persisted video job across plugin restart without reposting', async t => {
  const h = await harness(t);
  let ready = false;
  let polled;
  const firstPoll = new Promise(resolve => { polled = resolve; });
  h.onRequest((row, _req, res) => {
    if (row.path === '/v1/videos/task_openai_1') {
      res.end(JSON.stringify({ id: 'task_openai_1', status: ready ? 'completed' : 'in_progress' }));
      polled();
      return true;
    }
    return false;
  });

  const started = await h.invoke('deepclub_generate_video', videoArgs());
  assert.ok(started.rid && started.rid.startsWith('m_'));
  await firstPoll;
  // Simulate engine restart: dispose old plugin instance and mount a fresh one on the same stateDir.
  await h.installed.dispose();
  assert.equal(h.requests.filter(r => r.method === 'POST').length, 1);

  ready = true;
  const freshTools = new Map();
  const freshCtx = {
    ...h.ctx,
    tools: { register(tool) { freshTools.set(tool.name, tool); return () => freshTools.delete(tool.name); } },
  };
  const restarted = installDeepclubTools(freshCtx, h.config, {
    loopbackBaseURL: h.base,
    stateDir: join(h.root, '.deepclub-state'),
    pollMs: 5,
    timeoutMs: 5000,
  });
  await restarted.ready;
  t.after(() => restarted.dispose());

  // Cross-session resume is refused.
  await assert.rejects(
    freshTools.get('deepclub_resume_media').execute({ rid: started.rid }, h.execution(undefined, { ...h.agent, session: { id: 'other-session' } })),
    isCode('video_not_found'),
  );

  // Same-session resume polls existing task and saves MP4 with ZERO additional POSTs.
  const resumed = await freshTools.get('deepclub_resume_media').execute({ rid: started.rid }, h.execution());
  await h.ctx.jobs.wait(resumed.job_id, 5000, h.session.id);
  const done = await freshTools.get('deepclub_get_result').execute({ job_id: resumed.job_id }, h.execution());
  assert.equal(done.meta.status, 'done');
  assert.deepEqual(await readFile(done.files[0].path), MP4);
  assert.equal(h.requests.filter(r => r.method === 'POST').length, 1);
});

test('media-inspect parses PNG/GIF/WebP/JPEG dimensions and MP4 video track metadata', async () => {
  const { inspectImageDimensions, inspectMp4Metadata } = await import('../src/media-inspect.js');
  assert.deepEqual(inspectImageDimensions(PNG, 'image/png'), { width: 1, height: 1 });
  const gif = Buffer.from([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x40, 0x01, 0xf0, 0x00, 0x00, 0x00]); // 320x240
  assert.deepEqual(inspectImageDimensions(gif, 'image/gif'), { width: 320, height: 240 });
  // Minimal valid JPEG SOF0 header: SOI + SOF0(len=11, prec=8, h=512, w=768)
  const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xc0, 0x00, 0x0b, 0x08, 0x02, 0x00, 0x03, 0x00, 0x01, 0x01, 0x11, 0x00, 0xff, 0xd9]);
  assert.deepEqual(inspectImageDimensions(jpeg, 'image/jpeg'), { width: 768, height: 512 });
  // Minimal VP8X WebP header: 1024x768 -> stored as (w-1)=1023 (0x0003ff), (h-1)=767 (0x0002ff)
  const webp = Buffer.alloc(30);
  webp.write('RIFF', 0, 'ascii');
  webp.writeUInt32LE(22, 4);
  webp.write('WEBPVP8X', 8, 'ascii');
  webp[24] = 0xff; webp[25] = 0x03; webp[26] = 0x00;
  webp[27] = 0xff; webp[28] = 0x02; webp[29] = 0x00;
  assert.deepEqual(inspectImageDimensions(webp, 'image/webp'), { width: 1024, height: 768 });

  // Synthetic MP4 with ftyp + moov(trak(tkhd + mdia(mdhd + hdlr + minf(stbl(stsd)))))
  const box = (type, payload) => {
    const out = Buffer.alloc(8 + payload.length);
    out.writeUInt32BE(out.length, 0);
    out.write(type, 4, 'ascii');
    payload.copy(out, 8);
    return out;
  };
  const tkhd = Buffer.alloc(84);
  tkhd.writeUInt32BE(1280 * 65536, 76);
  tkhd.writeUInt32BE(720 * 65536, 80);
  const mdhd = Buffer.alloc(24);
  mdhd.writeUInt32BE(1000, 12); // timescale
  mdhd.writeUInt32BE(5000, 16); // 5.0s
  const hdlr = Buffer.alloc(16);
  hdlr.write('vide', 8, 'ascii');
  const stsd = Buffer.alloc(20);
  stsd.write('avc1', 12, 'ascii');
  const mp4 = Buffer.concat([
    box('ftyp', Buffer.from('isom0000', 'ascii')),
    box('moov', box('trak', Buffer.concat([
      box('tkhd', tkhd),
      box('mdia', Buffer.concat([box('mdhd', mdhd), box('hdlr', hdlr), box('minf', box('stbl', box('stsd', stsd)))])),
    ]))),
  ]);
  assert.deepEqual(inspectMp4Metadata(mp4), { width: 1280, height: 720, duration: 5, codec: 'h264' });
  assert.deepEqual(inspectMp4Metadata(MP4), {});
});

test('isPublic and filterPublicAddresses allow public IPv4 and TUN Fake-IP hostnames while blocking SSRF targets', () => {
  // Public IPv4 and IPv4-mapped public IPv6 must NOT be blocked by ::ffff:0:0/96.
  for (const ip of ['154.37.152.125', '8.8.8.8', '1.1.1.1', '::ffff:154.37.152.125', '2606:4700:4700::1111']) {
    assert.equal(isPublic(ip), true, `expected public IP ${ip} to be allowed`);
  }
  // Private, loopback, link-local, metadata, CGNAT, multicast, ULA, and IPv4-mapped private IPs stay blocked.
  for (const ip of [
    '0.0.0.0', '10.0.0.1', '100.64.0.1', '127.0.0.1', '169.254.169.254', '172.16.0.1',
    '192.0.0.1', '192.168.1.1', '224.0.0.1', '240.0.0.1', '198.18.0.1',
    '::', '::1', '::127.0.0.1', '::ffff:127.0.0.1', '::ffff:10.0.0.1', '::ffff:169.254.169.254',
    'fc00::1', 'fd12:3456::1', 'fe80::1', 'ff02::1',
  ]) {
    assert.equal(isPublic(ip), false, `expected private/reserved IP ${ip} to be blocked`);
  }
  // Raw Fake-IP URLs remain blocked by safeURL, while HTTPS hostname DNS answers in 198.18.0.0/15 pass.
  assert.throws(() => safeURL('https://198.18.0.1/v1/images/generations'), isCode('unsafe_url'));
  assert.equal(filterPublicAddresses('198.18.0.1', [{ address: '198.18.0.1', family: 4 }]), null);
  assert.deepEqual(
    filterPublicAddresses('deepclub.net', [{ address: '154.37.152.125', family: 4 }]),
    [{ address: '154.37.152.125', family: 4 }],
  );
  assert.deepEqual(
    filterPublicAddresses('deepclub.net', [{ address: '198.18.0.15', family: 4 }]),
    [{ address: '198.18.0.15', family: 4 }],
  );
  // Dual-stack TUN Fake-IP drops synthetic ULA IPv6 and keeps only the 198.18.x.x TUN route.
  assert.deepEqual(
    filterPublicAddresses('deepclub.net', [
      { address: '198.18.0.15', family: 4 },
      { address: 'fdfe:dcba:9876::15', family: 6 },
    ]),
    [{ address: '198.18.0.15', family: 4 }],
  );
  // Mixed DNS rebinding answers containing loopback, metadata, RFC1918, or standalone ULA stay blocked.
  for (const bad of [
    [{ address: '154.37.152.125', family: 4 }, { address: '127.0.0.1', family: 4 }],
    [{ address: '198.18.0.15', family: 4 }, { address: '127.0.0.1', family: 4 }],
    [{ address: '154.37.152.125', family: 4 }, { address: 'fc00::1', family: 6 }],
    [{ address: '::ffff:169.254.169.254', family: 6 }],
    [],
  ]) {
    assert.equal(filterPublicAddresses('deepclub.net', bad), null);
  }
});

test('all tool outputs are strict lossless JSON even when live models omit optional fields', async t => {
  const h = await harness(t);
  const liveShaped = catalog();
  liveShaped.models = [
    {
      id: 'gpt-image-2.6',
      name: 'gpt-image-2.6',
      category: 'image',
      endpoints: ['/v1/images/generations', '/v1/images/edits'],
      price: { currency: 'CNY', unit: 'usd_per_call', quantity: 'image', min: { per_call: 0.16 }, max: { per_call: 0.25 } },
      media: { resolution: '1K', max_images: 1, ratios: [{ ratio: '1:1', size: '1024x1024' }] },
      // Notice top-level `parameters` is omitted (matching Go omitempty on production /api/client/agent-config).
      specifications: [
        { key: '1K', media: { resolution: '1K', max_images: 1, ratios: [{ ratio: '1:1', size: '1024x1024' }] } },
        { key: '2K', media: { resolution: '2K', max_images: 1, ratios: [{ ratio: '1:1', size: '2048x2048' }] } },
      ],
    },
    {
      id: 'seedream-5.0-pro',
      category: 'image',
      endpoints: ['/v1/images/generations'],
      // Notice name, parameters, and specifications are all omitted.
      media: { resolution: '2K', max_images: 1, ratios: [{ ratio: '1:1', size: '2048x2048' }] },
      price: { currency: 'CNY', unit: 'usd_per_call', quantity: 'image', min: { per_call: 0.2 }, max: { per_call: 0.2 } },
    },
  ];
  liveShaped.tools = {
    image_generation: { enabled: true, model_ids: ['gpt-image-2.6', 'seedream-5.0-pro'] },
    image_editing: { enabled: true, model_ids: ['gpt-image-2.6'] },
    video: { enabled: false },
    embedding: { enabled: false },
  };
  await h.setCatalog(liveShaped);

  const listed = await h.invoke('deepclub_list_media_models', {});
  assertLosslessJson(listed);
  assert.equal(Object.hasOwn(listed.tools.deepclub_generate_image[0], 'parameters'), false);
  assert.equal(Object.hasOwn(listed.tools.deepclub_generate_image[1], 'specifications'), false);

  const images = await h.invoke('deepclub_list_media_images', {});
  assertLosslessJson(images);

  // Generic chat default quality ('standard'/'auto'/'default') on a resolution-only model resolves to default spec without emitting upstream quality.
  const stdRes = await h.invoke('deepclub_generate_image', { model: 'gpt-image-2.6', prompt: 'sunrise over river', quality: 'standard' });
  assertLosslessJson(stdRes);
  const stdBody = JSON.parse(h.requests[0].body);
  assert.equal(stdBody.resolution, '1K');
  assert.equal(Object.hasOwn(stdBody, 'quality'), false);
  assert.equal(stdRes.meta.request.quality, '1K');

  // Upgraded/unknown quality ('high', '8K') still fails closed; explicit HEADER-V1 invalid quality also fails closed.
  await assert.rejects(h.invoke('deepclub_generate_image', { model: 'gpt-image-2.6', prompt: 'cat', quality: 'high' }), isCode('request'));
  await assert.rejects(h.invoke('deepclub_generate_image', { model: 'gpt-image-2.6', prompt: 'cat', quality: '8K' }), isCode('request'));
  h.user('〔生成图像 · 质量=standard · gpt-image-2.6〈deepclub/gpt-image-2.6〉〕\n画一只猫');
  await assert.rejects(h.invoke('deepclub_generate_image', { prompt: '画一只猫' }), isCode('request'));
});

test('image client accepts line-wrapped b64_json, empty-b64 url fallback, and inline data URI responses', async t => {
  const h = await harness(t);
  const b64 = PNG.toString('base64');
  const wrapped = b64.slice(0, 32) + '\r\n' + b64.slice(32) + '\n';
  let mode = 'wrapped';
  h.onRequest((row, _req, res) => {
    if (row.path === '/v1/images/generations') {
      if (mode === 'wrapped') res.end(JSON.stringify({ data: [{ b64_json: wrapped }] }));
      else if (mode === 'empty-b64') res.end(JSON.stringify({ data: [{ b64_json: '', url: h.base + '/fallback.png' }] }));
      else if (mode === 'data-uri') res.end(JSON.stringify({ data: [{ url: `data:image/png;base64,${wrapped}` }] }));
      return true;
    }
    if (row.path === '/fallback.png') { res.end(PNG); return true; }
    return false;
  });

  for (const next of ['wrapped', 'empty-b64', 'data-uri']) {
    mode = next;
    const out = await h.invoke('deepclub_generate_image', imageArgs());
    assertLosslessJson(out);
    assert.deepEqual(await readFile(out.files[0].path), PNG);
  }
});

test('OpenAI video models with ratio-only specs emit aspect_ratio (never size="undefined"), and 4k video specs accept 2160p HEADER-V1', async t => {
  const h = await harness(t);
  const cat = catalog();
  cat.models.push(
    {
      id: 'Seedance-2.5-native',
      name: 'Seedance-2.5-native',
      category: 'video',
      endpoints: ['/v1/videos'],
      media: {
        video_protocol: 'openai',
        ratios: [{ ratio: '16:9' }, { ratio: '9:16' }, { ratio: '1:1' }],
      },
      price,
    },
    {
      id: 'Seedance-2.0-count',
      name: 'Seedance-2.0-count',
      category: 'video',
      endpoints: ['/v1/videos'],
      specifications: [
        {
          key: '4k-5s',
          media: {
            video_protocol: 'openai',
            resolution: '4k',
            duration_seconds: 5,
            ratios: [{ ratio: '16:9', size: '3840x2160' }],
          },
          price: { currency: 'CNY', unit: 'usd_per_call', quantity: 'video', min: { per_call: 5.9 }, max: { per_call: 5.9 } },
        },
      ],
    },
  );
  cat.tools.video.model_ids.push('Seedance-2.5-native', 'Seedance-2.0-count');
  await h.setCatalog(cat);

  // 1) Ratio-only /v1/videos model (Seedance-2.5-native) must send aspect_ratio and NEVER size="undefined".
  h.user('生成一段海浪视频');
  const nativeVid = await h.invoke('deepclub_generate_video', { model: 'Seedance-2.5-native', prompt: 'ocean waves', ratio: '9:16' });
  await h.ctx.jobs.wait(nativeVid.job_id, 5000, h.session.id);
  const nativePost = h.requests.find(r => r.path === '/v1/videos' && r.method === 'POST' && r.body.includes('Seedance-2.5-native'));
  assert.ok(nativePost);
  assert.match(nativePost.body, /name="aspect_ratio"\r\n\r\n9:16/);
  assert.doesNotMatch(nativePost.body, /name="size"\r\n\r\nundefined/);

  // 2) 4k video spec (Seedance-2.0-count) matches canonical HEADER-V1 2160p and sends published resolution="4k".
  h.user('〔生成视频 · 16:9 · 5 秒 · 2160p · Seedance-2.0-count〈deepclub/Seedance-2.0-count〉〕\n航拍雪山');
  const uhdVid = await h.invoke('deepclub_generate_video', { prompt: '航拍雪山' });
  await h.ctx.jobs.wait(uhdVid.job_id, 5000, h.session.id);
  const uhdPost = h.requests.find(r => r.path === '/v1/videos' && r.method === 'POST' && r.body.includes('Seedance-2.0-count'));
  assert.ok(uhdPost);
  assert.match(uhdPost.body, /name="resolution"\r\n\r\n4k/);
  assert.match(uhdPost.body, /name="size"\r\n\r\n3840x2160/);
  assertLosslessJson(uhdVid);
});
