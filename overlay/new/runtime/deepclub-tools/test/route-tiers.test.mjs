import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { availableTiersForModel, resolveRouteTierHeader, ROUTE_TIER_HEADER } from '../src/config.js';
import { imageMime, requestBytes } from '../src/client.js';

const sampleCatalog = {
  available_route_tiers: ['sale', 'default', 'enterprise'],
  models: [
    {
      id: 'gpt-6.2-sol',
      default_route_tier: 'default',
      route_tiers: {
        sale: { currency: 'CNY', unit: 'cny_per_million_tokens', min: { input: 0.3, output: 1.5 } },
        default: { currency: 'CNY', unit: 'cny_per_million_tokens', min: { input: 0.6, output: 3.0 } },
        enterprise: { currency: 'CNY', unit: 'cny_per_million_tokens', min: { input: 2.4, output: 12.0 } },
      },
    },
    {
      id: 'claude-opus-5-6',
      default_route_tier: 'default',
      route_tiers: {
        default: { currency: 'CNY', unit: 'cny_per_million_tokens', min: { input: 6, output: 30 } },
        enterprise: { currency: 'CNY', unit: 'cny_per_million_tokens', min: { input: 8.4, output: 42 } },
      },
    },
    {
      id: 'gemini-3.8-flash',
      default_route_tier: 'sale',
      route_tiers: {
        sale: { currency: 'CNY', unit: 'cny_per_million_tokens', min: { input: 0.26, output: 1.3 } },
      },
    },
    {
      id: 'deepseek-v4.1-flash',
      default_route_tier: 'default',
      route_tiers: {
        default: { currency: 'CNY', unit: 'cny_per_million_tokens', min: { input: 1.2, output: 4.8 } },
      },
    },
  ],
};

test('availableTiersForModel orders tiers and respects account available_route_tiers', () => {
  assert.deepEqual(availableTiersForModel(sampleCatalog, 'gpt-6.2-sol'), ['sale', 'default', 'enterprise']);
  assert.deepEqual(availableTiersForModel(sampleCatalog, 'gemini-3.8-flash'), ['sale']);
  const restricted = { ...sampleCatalog, available_route_tiers: ['sale', 'default'] };
  assert.deepEqual(availableTiersForModel(restricted, 'gpt-6.2-sol'), ['sale', 'default']);
});

test('resolveRouteTierHeader mirrors Desktop RouteTierHost semantics', () => {
  assert.equal(ROUTE_TIER_HEADER, 'X-DeepClub-Route-Tier');
  // Non-DeepClub provider is untouched.
  assert.deepEqual(
    resolveRouteTierHeader(sampleCatalog, { defaultTier: 'default', sessions: { s1: 'enterprise' } }, {
      provider: 'openai-custom', model: 'gpt-6.2-sol', sessionId: 's1',
    }),
    { action: 'noop' },
  );
  // Untouched session on multi-tier model omits header on default.
  assert.deepEqual(
    resolveRouteTierHeader(sampleCatalog, { defaultTier: 'default', sessions: {} }, {
      provider: 'deepclub-openai', model: 'gpt-6.2-sol', sessionId: 's-fresh',
    }),
    { action: 'delete' },
  );
  // Explicit session choice for 'default' emits default header.
  assert.deepEqual(
    resolveRouteTierHeader(sampleCatalog, { defaultTier: 'default', sessions: { s1: 'default' } }, {
      provider: 'deepclub-openai', model: 'gpt-6.2-sol', sessionId: 's1',
    }),
    { action: 'set', value: 'default' },
  );
  // Explicit sale / enterprise choices emit their tier.
  assert.deepEqual(
    resolveRouteTierHeader(sampleCatalog, { defaultTier: 'default', sessions: { s1: 'sale' } }, {
      provider: 'deepclub-openai', model: 'gpt-6.2-sol', sessionId: 's1',
    }),
    { action: 'set', value: 'sale' },
  );
  assert.deepEqual(
    resolveRouteTierHeader(sampleCatalog, { defaultTier: 'default', sessions: { s1: 'enterprise' } }, {
      provider: 'deepclub-openai', model: 'gpt-6.2-sol', sessionId: 's1',
    }),
    { action: 'set', value: 'enterprise' },
  );
  // Explicit 'sale' session on 2-tier (default+enterprise) model falls back to emitting explicit 'default'.
  assert.deepEqual(
    resolveRouteTierHeader(sampleCatalog, { defaultTier: 'default', sessions: { s1: 'sale' } }, {
      provider: 'deepclub-claude', model: 'claude-opus-5-6', sessionId: 's1',
    }),
    { action: 'set', value: 'default' },
  );
  // Sale-only model auto-emits 'sale' even on untouched sessions.
  assert.deepEqual(
    resolveRouteTierHeader(sampleCatalog, { defaultTier: 'default', sessions: {} }, {
      provider: 'deepclub-gemini', model: 'gemini-3.8-flash', sessionId: 's-fresh',
    }),
    { action: 'set', value: 'sale' },
  );
});

test('imageMime detects GIF87a and GIF89a alongside PNG/JPEG/WebP', () => {
  assert.equal(imageMime(Buffer.from('GIF87a000000')), 'image/gif');
  assert.equal(imageMime(Buffer.from('GIF89a000000')), 'image/gif');
});

test('requestBytes separates 401 credential, 402 quota, and 403 authorization errors', async t => {
  let status = 401;
  const server = createServer((_req, res) => {
    res.statusCode = status;
    res.end('{"error":"synthetic"}');
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => server.close(resolve)));
  const base = `http://127.0.0.1:${server.address().port}`;
  for (const [code, kind] of [[401, 'credential'], [402, 'quota'], [403, 'authorization']]) {
    status = code;
    await assert.rejects(
      requestBytes(`${base}/v1/images/generations`, { key: 'k', body: {}, testBase: base }),
      error => error.kind === kind && error.code === 'DEEPCLUB_TOOLS_' + kind.toUpperCase(),
    );
  }
});
