import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';

// For artifact verification, point this at an isolated prefix containing the
// pinned APK's @deepseek-ai packages. Never rewrite an installed runtime.
const artifactPrefix = process.env.DEEPCLUB_TEST_DSH_PREFIX;
const require = createRequire(artifactPrefix ? join(artifactPrefix, 'package.json') : new URL('../package.json', import.meta.url));
const load = name => import(pathToFileURL(require.resolve(name)).href);
const [{ Context }, { default: Tools }, { default: SystemPrompt }, WebTools, { createScope }, { loadOverlayPatches }] = await Promise.all([
  load('@deepseek-ai/cordis'), load('@deepseek-ai/dsh-tools'), load('@deepseek-ai/dsh-system-prompt'),
  load('@deepseek-ai/dsh-tool-web'), load('@deepseek-ai/dsh-scope'), load('@deepseek-ai/dsh-app-boot'),
]);
const bundle = dirname(require.resolve('@deepseek-ai/dsh-web-app/package.json'));
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');

// Exact inputs from dsh-Go v2.3.3's checksum-pinned Android runtime APK.
// The build recipe can use these original hashes + the unique block below;
// only one configuration line changes. These are not model inventory pins.
const pins = {
  standard: ['c218f397bd59dc25064388c06e0940d21d6bf303bb8e2575c23eda283fbb6a2a', 'c69eb8bd97818b32a6a24e9428c89eafdbe73617e99ffd01d275dcbd56579cf5'],
  ptc: ['79beac32279a727eb87dff00d0711b0ab993bd2ce079a93c503144692b28f92a', '8b0ab284d6e8d3d5a111be26bc192c6fae71d2afa2e630f2d29edea31def7432'],
  cordis: ['43cdb2f654f0cc19da79da62cd3940215114b3ca298321ca6b1ec33aedccd3ca', '558e54f86e08b209b3411d09e81ea8af48ad0ec4affdefe51ba049e5e25661a2'],
  minimal: ['fe16a3f788cda556b6c03029e4310a01e666ba749a26eca657911a1e3a71afc2'],
};
const oldBlock = "          - id: tool-web\n            name: '@deepseek-ai/dsh-tool-web'\n            config:\n              fetch: true\n              searchTimeoutMs: 60000\n";
const newBlock = oldBlock.replace('              fetch: true\n', '              fetch: true\n              search: false\n');

async function harness(t) {
  const ctx = new Context(), fibers = [], scopes = [], requests = [];
  fibers.push(await ctx.plugin(SystemPrompt));
  fibers.push(await ctx.plugin(Tools));
  const disposeWeb = ctx.provide('web', {
    // Keep both ready: provider absence must not hide a registration regression.
    searchReady: () => true, fetchReady: () => true,
    search() { throw new Error('No search request is permitted in this test'); },
    async fetch({ url }) {
      requests.push(url);
      return { url, statusCode: 200, body: { kind: 'text', content: 'scope fixture' }, truncated: false };
    },
  });
  t.after(async () => {
    for (const scope of scopes.reverse()) await scope.dispose();
    for (const fiber of fibers.reverse()) await fiber.dispose();
    disposeWeb();
  });
  // Mirrors the insufficient root override: it cannot suppress another scope's
  // own default-enabled search registration.
  fibers.push(await ctx.plugin(WebTools, { search: false, fetch: true }));
  async function agentFor(config) {
    const presetKey = {}, preset = createScope(ctx, presetKey);
    scopes.push(preset);
    if (config) await preset.ctx.plugin(WebTools, config);
    const agent = { session: { id: 'scope-fixture' } };
    const child = createScope(ctx, agent, { parent: presetKey });
    scopes.push(child); agent.ctx = child.ctx;
    const signal = new AbortController().signal;
    const toolSet = await ctx.tools.resolve({ agent, modelSelection: { provider: 'fixture', model: 'fixture' }, signal });
    t.after(() => toolSet.dispose());
    return { agent, signal, toolSet, names: ctx.tools.schemas(agent, toolSet).map(tool => tool.name).sort() };
  }
  return { ctx, agentFor, requests };
}

for (const preset of ['standard', 'ptc', 'cordis']) {
  test(`${preset}: preset search:false removes scoped web_search while web_fetch executes`, async t => {
    const path = join(bundle, 'presets', `${preset}.patch.yml`);
    const source = await readFile(path, 'utf8');
    assert.equal(source.split(oldBlock).length - 1, 1, 'patch must match one complete tool-web row');
    if (artifactPrefix) {
      assert.equal(sha256(source), pins[preset][0], 'unexpected pinned Android preset');
      assert.equal(sha256(source.replace(oldBlock, newBlock)), pins[preset][1]);
    }
    const rows = loadOverlayPatches('dsh', path);
    const declaration = rows.flatMap(row => row.insert ?? []).find(row => row.config?.id === preset);
    const selected = declaration.config.plugins.filter(row => row.id === 'tool-web');
    assert.equal(selected.length, 1);
    assert.deepEqual(selected[0].config, { fetch: true, searchTimeoutMs: 60000 });
    const h = await harness(t);
    const before = await h.agentFor(selected[0].config);
    assert.deepEqual(before.names, ['web_fetch', 'web_search'], 'root search:false does not remove a preset-owned tool');
    const after = await h.agentFor({ ...selected[0].config, search: false });
    assert.deepEqual(after.names, ['web_fetch']);
    assert.equal(h.ctx.tools.get('web_search', after.agent, after.toolSet), undefined);
    // A sibling with the original config remains unchanged: this is a scope
    // result, not deletion of a global web service or a tool-registry stub.
    assert.deepEqual(h.ctx.tools.schemas(before.agent, before.toolSet).map(tool => tool.name).sort(), before.names);
    const fetch = h.ctx.tools.get('web_fetch', after.agent, after.toolSet);
    const result = await fetch.execute({ url: 'https://example.test/fixture' }, { agent: after.agent, signal: after.signal, callId: 'fetch-fixture' });
    assert.equal(result.body.content, 'scope fixture');
    assert.deepEqual(h.requests, ['https://example.test/fixture']);
  });
}

test('minimal has no tool-web row and needs no preset mutation', async t => {
  const path = join(bundle, 'presets', 'minimal.patch.yml');
  const source = await readFile(path, 'utf8');
  if (artifactPrefix) assert.equal(sha256(source), pins.minimal[0]);
  assert.equal(source.includes(oldBlock), false);
  const declaration = loadOverlayPatches('dsh', path).flatMap(row => row.insert ?? []).find(row => row.config?.id === 'minimal');
  assert.equal(declaration.config.plugins.some(row => row.id === 'tool-web'), false);
  const h = await harness(t);
  const minimal = await h.agentFor();
  assert.deepEqual(minimal.names, ['web_fetch'], 'minimal adds no search and preserves any host fetch capability');
});
