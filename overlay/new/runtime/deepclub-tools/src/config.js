import z from '@deepseek-ai/schemastery';
import { fail } from './errors.js';
import { stripLeadingGenerationHeader } from './header.js';

export const Config = z.object({
  catalog: z.any().default({}).volatile().description('深云登录同步的完整设备 agent-config；退出时清空。'),
  routeTiers: z.any().default({ defaultTier: 'default', sessions: {} }).volatile().description('深云本机会话线路档位偏好（sale / default / enterprise）。'),
});
export const KEY = 'DEEPCLUB_API_KEY';
export const ROUTE_TIER_ORDER = Object.freeze(['sale', 'default', 'enterprise']);
export const ROUTE_TIER_HEADER = 'X-DeepClub-Route-Tier';
export const isDeepClubRouteProvider = provider => provider === 'deepclub' || (typeof provider === 'string' && provider.startsWith('deepclub-'));
export const isDeepClubRouteTier = value => value === 'sale' || value === 'default' || value === 'enterprise';
export const TOOLS = Object.freeze({
  deepclub_generate_image: { grant: 'image_generation', category: 'image', endpoint: '/v1/images/generations' },
  deepclub_edit_image: { grant: 'image_editing', category: 'image', endpoint: '/v1/images/edits' },
  deepclub_generate_video: { grant: 'video', category: 'video' },
  deepclub_embed: { grant: 'embedding', category: 'embedding', endpoint: '/v1/embeddings' },
});
const PREFERRED_DEFAULTS = Object.freeze({
  image: ['gpt-image-2.6', 'gpt-image-2', 'nano-banana-2', 'nano-banana-3', 'seedream-5.5', 'seedream-5.0-pro'],
  video: ['Seedance-2.0-Fast', 'Seedance-2.0-Mini', 'MiniMax-H3-Turbo', 'Seedance-2.5-count', 'MiniMax-H3'],
});
export const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const text = value => typeof value === 'string' && value.trim().length > 0;
const optText = value => (typeof value === 'string' && value.trim().length > 0 ? value.trim() : undefined);
const positiveNum = value => (typeof value === 'number' && Number.isFinite(value) && value > 0 ? value : undefined);
const roundCny = value => Math.round(value * 10000) / 10000;

// baseURL is absent from tool arguments. A trusted debug launcher or an
// in-process test may inject one exact loopback/emulator-host origin. It is not
// a settings field and an unapproved catalog URL cannot enable this exception.
export function controlledTestOrigin(value) {
  if (value === undefined) return undefined;
  let url;
  try { url = new URL(value); } catch { fail('unsafe_url'); }
  if (url.protocol !== 'http:' || !['127.0.0.1', '[::1]', '10.0.2.2'].includes(url.hostname)
    || url.username || url.password || url.search || url.hash || url.pathname !== '/') fail('unsafe_url');
  return url.origin;
}
export function baseURL(catalog, loopbackBaseURL) {
  const testOrigin = controlledTestOrigin(loopbackBaseURL);
  let url;
  try { url = new URL(catalog.base_url ?? 'https://deepclub.net'); } catch { fail('unsafe_url'); }
  const value = url.href.replace(/\/$/, '');
  if (value !== 'https://deepclub.net' && value !== testOrigin) fail('unsafe_url');
  return testOrigin ?? 'https://deepclub.net';
}
export function snapshot(config) {
  const value = config.catalog?.get?.();
  if (!object(value)) fail('authorization');
  // Copy volatile data: a live update cannot mutate an already-approved payload.
  return JSON.parse(JSON.stringify(value));
}
export function endpointFor(def, model, media) {
  if (def.endpoint) return def.endpoint;
  const protocol = media?.video_protocol;
  if (protocol === 'openai') return '/v1/videos';
  if (protocol === 'generations') return '/v1/video/generations';
  // Legacy publications may have no media spec. An unambiguous endpoint is evidence.
  if (!protocol) {
    const endpoints = (model.endpoints ?? []).filter(p => ['/v1/videos', '/v1/video/generations'].includes(p));
    if (endpoints.length === 1) return endpoints[0];
  }
  return undefined;
}
export function modelsFor(catalog, toolName) {
  const def = TOOLS[toolName], grant = catalog.tools?.[def.grant];
  if (catalog.api_key_env !== KEY || grant?.enabled !== true || !Array.isArray(grant.model_ids)
    || !Array.isArray(catalog.models)) return [];
  return catalog.models.filter(model => object(model) && text(model.id) && model.category === def.category
    && grant.model_ids.includes(model.id) && Array.isArray(model.endpoints)
    && (model.specifications?.length ? model.specifications : [{ media: model.media }]).some(spec => {
      const endpoint = endpointFor(def, model, spec.media ?? model.media);
      return endpoint && model.endpoints.includes(endpoint);
    }));
}

export function defaultModelFor(models, category) {
  if (!models.length) return undefined;
  const preferred = PREFERRED_DEFAULTS[category] ?? [];
  for (const id of preferred) {
    const match = models.find(m => m.id === id);
    if (match) return match;
  }
  return models[0];
}

export function priceSummaryFor(price, multiplier = 1) {
  if (!object(price)) return null;
  const currency = optText(price.currency) ?? 'CNY';
  const minCall = positiveNum(price.min?.per_call);
  const maxCall = positiveNum(price.max?.per_call);
  const mult = Number.isInteger(multiplier) && multiplier > 1 ? multiplier : 1;
  if (minCall !== undefined && maxCall !== undefined) {
    const min = roundCny(minCall * mult);
    const max = roundCny(maxCall * mult);
    if (Math.abs(min - max) < 1e-6) return { exact: min, currency };
    return { min, max, currency };
  }
  if (minCall !== undefined) return { min: roundCny(minCall * mult), currency };
  return null;
}

export function formatMoneyCny(amount, currency = 'CNY') {
  const upper = String(currency || 'CNY').toUpperCase();
  const symbol = upper === 'CNY' || upper === 'RMB' ? '¥' : upper === 'USD' ? '$' : upper === 'EUR' ? '€' : `${upper} `;
  const fixed = Math.abs(amount - Math.round(amount)) < 1e-6 ? String(Math.round(amount)) : amount.toFixed(2);
  return `${symbol}${fixed}`;
}

function modelLabelOf(model) {
  const raw = optText(model.name);
  if (!raw) return model.id;
  return raw.replace(/\s*·\s*/g, ' - ').trim() || model.id;
}

function canonicalVideoResolution(value) {
  const lower = optText(value)?.toLowerCase();
  if (!lower) return undefined;
  if (lower === '4k') return '2160p';
  if (lower === '2k') return '1440p';
  return lower;
}

function specMatchesResolution(spec, wanted) {
  const target = wanted.toLowerCase();
  const res = optText(spec.media?.resolution)?.toLowerCase();
  const key = optText(spec.key)?.toLowerCase();
  const paramQuality = optText(spec.parameters?.quality)?.toLowerCase();
  return res === target || key === target || paramQuality === target
    || (res !== undefined && canonicalVideoResolution(res) === canonicalVideoResolution(wanted));
}

function specMatchesDuration(spec, seconds) {
  const mediaSec = spec.media?.duration_seconds;
  const paramSec = spec.parameters?.seconds ?? spec.parameters?.duration;
  const value = mediaSec ?? (paramSec !== undefined ? Number(paramSec) : undefined);
  return Number(value) === seconds;
}

function specMatchesSize(spec, size) {
  if (spec.parameters?.size === size) return true;
  const ratios = spec.media?.ratios ?? [];
  if (ratios.some(r => r.size === size)) return true;
  const parts = /^(\d+)x(\d+)$/.exec(size)?.slice(1).map(Number);
  return Boolean(parts && spec.media?.custom_ratio_long_edge > 0
    && Math.max(...parts) === spec.media.custom_ratio_long_edge
    && Math.min(...parts) >= 64 && parts.every(n => n % 16 === 0));
}

function specMatchesRatio(spec, ratio, endpoint) {
  const ratios = spec.media?.ratios ?? [];
  if (ratios.some(r => r.ratio === ratio)) return true;
  if (spec.media?.custom_ratios === true && endpoint === '/v1/video/generations' && /^[1-9]\d?:[1-9]\d?$/.test(ratio)) return true;
  return false;
}

function chooseSpec(model, def, { specification, resolution, quality, seconds, size, ratio }) {
  const specs = model.specifications ?? [];
  if (!Array.isArray(specs)) fail('authorization');
  if (specification !== undefined) {
    const exact = specs.find(s => s.key === specification) ?? specs.find(s => s.key?.toLowerCase() === specification.toLowerCase());
    if (!exact) fail('authorization');
    return exact;
  }
  if (specs.length === 0) return undefined;
  if (specs.length === 1) return specs[0];

  let candidates = specs.filter(s => {
    const ep = endpointFor(def, model, s.media ?? model.media);
    return ep && model.endpoints.includes(ep);
  });
  if (!candidates.length) fail('authorization');

  const wantedRes = resolution ?? quality;
  if (wantedRes !== undefined) {
    const byRes = candidates.filter(s => specMatchesResolution(s, wantedRes));
    if (byRes.length) candidates = byRes;
    else if (resolution !== undefined) fail('request');
  }
  if (seconds !== undefined) {
    const bySec = candidates.filter(s => specMatchesDuration(s, seconds));
    if (!bySec.length) fail('request');
    candidates = bySec;
  }
  if (size !== undefined) {
    const bySize = candidates.filter(s => specMatchesSize(s, size));
    if (bySize.length) candidates = bySize;
    else fail('request');
  }
  if (ratio !== undefined) {
    const byRatio = candidates.filter(s => {
      const ep = endpointFor(def, model, s.media ?? model.media);
      return specMatchesRatio(s, ratio, ep);
    });
    if (byRatio.length) candidates = byRatio;
  }
  if (candidates.length === 1) return candidates[0];

  // Prefer the model's top-level default spec metadata when multiple authorized specs remain.
  const defaultRes = optText(model.media?.resolution);
  const defaultSec = positiveNum(model.media?.duration_seconds);
  const defaultSize = optText(model.parameters?.size);
  const preferred = candidates.filter(s =>
    (!defaultRes || optText(s.media?.resolution)?.toLowerCase() === defaultRes.toLowerCase())
    && (defaultSec === undefined || Number(s.media?.duration_seconds ?? s.parameters?.seconds ?? s.parameters?.duration) === defaultSec)
    && (!defaultSize || s.parameters?.size === defaultSize));
  return preferred[0] ?? candidates[0];
}

const commonArgs = ['model', 'specification', 'user_intent'];
const mediaArgs = ['prompt', 'size', 'quality', 'resolution', 'ratio', 'seconds', 'n'];
const GENERIC_DEFAULT_QUALITIES = new Set(['auto', 'default', 'standard']);

/** Fixed parameters come from the selected published specification, never a model-name heuristic. */
export function selectRequest(catalog, toolName, args, loopbackBaseURL, context = {}) {
  const def = TOOLS[toolName];
  const allowed = new Set([...commonArgs, ...(def.category === 'embedding' ? ['input'] : mediaArgs),
    ...(['deepclub_edit_image', 'deepclub_generate_video'].includes(toolName) ? ['references'] : [])]);
  if (!object(args) || Object.keys(args).some(k => !allowed.has(k))) fail('request');

  const header = context.header && context.header.kind === def.category ? context.header : null;
  const rawUserIntent = optText(args.user_intent);
  if (args.user_intent !== undefined && typeof args.user_intent !== 'string') fail('request');
  if (rawUserIntent && rawUserIntent.length > 2048) fail('request');

  const models = modelsFor(catalog, toolName);
  if (!models.length) fail('authorization');

  const argModel = optText(args.model);
  if (args.model !== undefined && typeof args.model !== 'string') fail('request');
  const headerModelId = header?.model?.id;
  if (headerModelId && argModel && argModel !== headerModelId) fail('header_model');

  let model;
  if (argModel) {
    model = models.find(m => m.id === argModel);
    if (!model || models.filter(m => m.id === model.id).length !== 1) fail('authorization');
  } else if (headerModelId) {
    model = models.find(m => m.id === headerModelId);
    if (!model) fail('authorization');
  } else if (header?.model?.label) {
    const byLabel = models.filter(m => m.id === header.model.label || modelLabelOf(m) === header.model.label);
    if (byLabel.length !== 1) fail('authorization');
    model = byLabel[0];
  } else {
    model = defaultModelFor(models, def.category);
    if (!model) fail('authorization');
  }

  if (args.specification !== undefined && typeof args.specification !== 'string') fail('request');
  const argSpec = optText(args.specification);
  const argQuality = optText(args.quality) ?? (def.category === 'image' ? header?.quality : undefined);
  const argResolution = optText(args.resolution) ?? (def.category === 'video' ? header?.resolution : undefined);
  const argSize = optText(args.size);
  const argRatio = optText(args.ratio) ?? header?.aspect;
  const argSeconds = args.seconds !== undefined ? args.seconds : (def.category === 'video' ? header?.seconds : undefined);
  const argN = args.n !== undefined ? args.n : (def.category === 'image' ? header?.n : undefined);

  if (args.quality !== undefined && typeof args.quality !== 'string') fail('request');
  if (args.resolution !== undefined && typeof args.resolution !== 'string') fail('request');
  if (args.size !== undefined && typeof args.size !== 'string') fail('request');
  if (args.ratio !== undefined && typeof args.ratio !== 'string') fail('request');
  if (argSeconds !== undefined && (def.category !== 'video' || !Number.isInteger(argSeconds) || argSeconds < 1)) fail('request');

  const spec = chooseSpec(model, def, {
    specification: argSpec,
    resolution: argResolution,
    quality: argQuality,
    seconds: argSeconds,
    size: argSize,
    ratio: argRatio,
  });

  const media = spec?.media ?? model.media ?? {};
  const pinned = spec?.parameters ?? model.parameters ?? {};
  if (!object(media) || !object(pinned)) fail('authorization');
  const endpoint = endpointFor(def, model, media);
  if (!endpoint || !model.endpoints.includes(endpoint)) fail('authorization');

  const body = { model: model.id };
  let resolvedAspect;
  let resolvedQuality;
  let resolvedResolution = optText(media.resolution);
  let resolvedSeconds;

  if (def.category === 'embedding') {
    const inputs = Array.isArray(args.input) ? args.input : [args.input];
    if (!inputs.length || inputs.length > 128 || inputs.some(i => !text(i))
      || Buffer.byteLength(JSON.stringify(inputs)) > 512 * 1024) fail('request');
    if (Object.keys(pinned).length) fail('authorization'); // Unknown embedding parameters must not be guessed.
    body.input = args.input;
  } else {
    const rawPrompt = typeof args.prompt === 'string' ? stripLeadingGenerationHeader(args.prompt) : '';
    const prompt = rawPrompt.trim() ? rawPrompt : (header?.prompt ?? '');
    if (!text(prompt) || Buffer.byteLength(prompt) > 32000) fail('request');
    body.prompt = prompt;
    const fields = def.category === 'image' ? ['size', 'quality'] : ['size', 'seconds', 'duration', 'aspect_ratio'];
    if (Object.keys(pinned).some(k => !fields.includes(k)) || Object.values(pinned).some(v => !text(v))) fail('authorization');
    Object.assign(body, pinned);
    if (body.duration !== undefined) body.duration = Number(body.duration);
    const maxImages = media.max_images || 1;
    const n = argN ?? 1;
    if (!Number.isInteger(n) || n < 1 || n > Math.min(maxImages, 4) || (def.category === 'video' && n !== 1)) fail('request');
    if (def.category === 'image') body.n = n;
    const ratios = media.ratios ?? [];
    if (!Array.isArray(ratios)) fail('authorization');
    const ratioKey = endpoint === '/v1/video/generations' ? 'aspect_ratio' : 'size';
    if (argRatio !== undefined) {
      let ratio = ratios.find(r => r.ratio === argRatio);
      if (!ratio && media.custom_ratios === true && ratioKey === 'aspect_ratio' && /^[1-9]\d?:[1-9]\d?$/.test(argRatio)) ratio = { ratio: argRatio };
      if (!ratio) {
        if (ratios.length > 0) fail('request');
      } else {
        if (ratio.ratio !== 'auto') {
          if (ratioKey === 'size' && optText(ratio.size)) {
            body.size = ratio.size;
          } else {
            body.aspect_ratio = ratio.ratio;
          }
          resolvedAspect = ratio.ratio;
        } else {
          delete body[ratioKey];
        }
      }
    } else if (ratios.length && !ratios.some(r => r.ratio === 'auto')) {
      const first = ratios[0];
      if (ratioKey === 'size' && optText(first.size)) {
        body.size = first.size;
      } else {
        body.aspect_ratio = first.ratio;
      }
      resolvedAspect = first.ratio;
    }

    if (argSize !== undefined) {
      if (argRatio === undefined && !pinned.size) {
        const parts = /^(\d+)x(\d+)$/.exec(argSize)?.slice(1).map(Number);
        const custom = parts && media.custom_ratio_long_edge > 0 && Math.max(...parts) === media.custom_ratio_long_edge
          && Math.min(...parts) >= 64 && parts.every(v => v % 16 === 0);
        const matchedRatio = ratios.find(r => r.size === argSize);
        if (!matchedRatio && !custom) fail('request');
        body.size = argSize;
        resolvedAspect = matchedRatio && matchedRatio.ratio !== 'auto' ? matchedRatio.ratio : undefined;
      } else if (String(body.size) !== argSize) {
        fail('request');
      }
    }

    if (argQuality !== undefined) {
      const matchedSpecRes = resolvedResolution && resolvedResolution.toLowerCase() === argQuality.toLowerCase();
      const modelPinsQuality = Boolean(
        optText(model.parameters?.quality)
        || (Array.isArray(model.specifications) && model.specifications.some(s => optText(s.parameters?.quality))),
      );
      if (matchedSpecRes) {
        resolvedQuality = resolvedResolution;
      } else if (body.quality !== undefined) {
        if (String(body.quality).toLowerCase() !== argQuality.toLowerCase()) fail('request');
        resolvedQuality = String(body.quality);
      } else if (
        def.category === 'image'
        && header?.quality === undefined
        && !modelPinsQuality
        && GENERIC_DEFAULT_QUALITIES.has(argQuality.toLowerCase())
      ) {
        // Common chat models occasionally supply generic "standard"/"auto"/"default" quality
        // on resolution-only image models. Keep the default spec and omit upstream quality.
        if (resolvedResolution) resolvedQuality = resolvedResolution;
      } else {
        fail('request');
      }
    } else if (def.category === 'image' && resolvedResolution) {
      resolvedQuality = resolvedResolution;
    } else if (def.category === 'image' && body.quality !== undefined) {
      resolvedQuality = String(body.quality);
    }

    if (argResolution !== undefined) {
      const matched = resolvedResolution && (
        resolvedResolution.toLowerCase() === argResolution.toLowerCase()
        || (def.category === 'video' && canonicalVideoResolution(resolvedResolution) === canonicalVideoResolution(argResolution))
      );
      if (!matched) fail('request');
    }

    if (argSeconds !== undefined) {
      const key = endpoint === '/v1/videos' ? 'seconds' : 'duration';
      const expected = pinned[key] ?? media.duration_seconds;
      if (!expected || Number(expected) !== argSeconds) fail('request');
      body[key] = key === 'seconds' ? String(argSeconds) : argSeconds;
      resolvedSeconds = argSeconds;
    } else if (def.category === 'video' && media.duration_seconds) {
      const key = endpoint === '/v1/videos' ? 'seconds' : 'duration';
      if (body[key] !== undefined && Number(body[key]) !== media.duration_seconds) fail('authorization');
      body[key] = key === 'seconds' ? String(media.duration_seconds) : media.duration_seconds;
      resolvedSeconds = media.duration_seconds;
    } else if (def.category === 'video') {
      const rawSec = body.seconds ?? body.duration;
      if (rawSec !== undefined && Number.isFinite(Number(rawSec))) resolvedSeconds = Number(rawSec);
    }
    if (def.category === 'image' && args.seconds !== undefined) fail('request');
  }

  // The sale gate uses resolution as the discriminator before stripping it;
  // a specification key itself is not a public request parameter.
  if (spec && text(media.resolution)) body.resolution = media.resolution;

  const maxRefs = toolName === 'deepclub_edit_image' ? (media.image_protocol ? 1 : 16)
    : media.reference_images === true ? (endpoint === '/v1/videos' ? 1 : 2) : 0;
  let references;
  if (args.references !== undefined) {
    if (!Array.isArray(args.references)) fail('reference');
    references = args.references.filter(p => !(typeof p === 'string' && !p.trim()));
  } else if (Array.isArray(context.autoReferences) && context.autoReferences.length > 0 && maxRefs > 0) {
    references = context.autoReferences.slice(0, maxRefs);
  } else {
    references = [];
  }
  if (references.length > maxRefs || references.some(p => !text(p))
    || (toolName === 'deepclub_edit_image' && !references.length)) fail('reference');

  const rawPrice = spec?.price ?? model.price;
  const priceSummary = priceSummaryFor(rawPrice, def.category === 'image' ? (body.n ?? 1) : 1);
  const costEstimate = priceSummary?.exact !== undefined
    ? { estimate: priceSummary.exact, currency: priceSummary.currency }
    : null;

  return {
    toolName,
    category: def.category,
    base: baseURL(catalog, loopbackBaseURL),
    endpoint,
    body,
    model: model.id,
    modelLabel: modelLabelOf(model),
    specification: spec?.key,
    media,
    references,
    userIntent: rawUserIntent ?? '',
    aspect: resolvedAspect,
    quality: resolvedQuality,
    resolution: resolvedResolution,
    seconds: resolvedSeconds,
    price: rawPrice,
    priceSummary,
    costEstimate,
  };
}

export function availableTiersForModel(catalog, modelId) {
  if (!object(catalog) || !text(modelId) || !Array.isArray(catalog.models)) return [];
  const model = catalog.models.find(m => object(m) && m.id === modelId);
  if (!model || !object(model.route_tiers)) return [];
  const accountEligible = Array.isArray(catalog.available_route_tiers)
    ? new Set(catalog.available_route_tiers.filter(isDeepClubRouteTier))
    : undefined;
  return ROUTE_TIER_ORDER.filter(tier =>
    object(model.route_tiers[tier]) && (accountEligible === undefined || accountEligible.has(tier)),
  );
}

/**
 * Resolve X-DeepClub-Route-Tier header instruction for one llm-pi-ai request.
 * Mirrors Desktop RouteTierHost semantics:
 * - Only DeepClub providers are touched.
 * - Untouched sessions on 'default' omit the header so pinned keys don't hit 403.
 * - Single-tier sale-only models automatically emit 'sale'.
 * - Explicit per-session choices (including explicit 'default' or a 'sale' choice
 *   falling back to 'default' on a 2-tier model) emit the resolved tier header.
 */
export function resolveRouteTierHeader(catalog, routeTiers, request) {
  if (!object(request) || !isDeepClubRouteProvider(request.provider)) return { action: 'noop' };
  const available = availableTiersForModel(catalog, request.model);
  if (!available.length) return { action: 'delete' };
  const prefs = object(routeTiers) ? routeTiers : {};
  const sessions = object(prefs.sessions) ? prefs.sessions : {};
  const sessionId = typeof request.sessionId === 'string' && request.sessionId.length > 0 ? request.sessionId : undefined;
  const sessionChoice = sessionId !== undefined && isDeepClubRouteTier(sessions[sessionId]) ? sessions[sessionId] : undefined;
  const hasExplicit = sessionChoice !== undefined;
  const defaultTier = isDeepClubRouteTier(prefs.defaultTier) ? prefs.defaultTier : 'default';
  const preferred = sessionChoice ?? defaultTier;
  let effective;
  if (available.length === 1) effective = available[0];
  else if (available.includes(preferred)) effective = preferred;
  else if (available.includes('default')) effective = 'default';
  else effective = available[0];
  if (effective === 'sale' || effective === 'enterprise' || (effective === 'default' && hasExplicit)) {
    return { action: 'set', value: effective };
  }
  return { action: 'delete' };
}
