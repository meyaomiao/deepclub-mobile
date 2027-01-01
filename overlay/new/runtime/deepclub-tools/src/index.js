import { createHash, randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import { credentialRef } from '@deepseek-ai/dsh-credentials';
import { defineTool } from '@deepseek-ai/dsh-tools';
import {
  Config, KEY, ROUTE_TIER_HEADER, TOOLS, baseURL, controlledTestOrigin,
  formatMoneyCny, modelsFor, object, resolveRouteTierHeader, selectRequest, snapshot,
} from './config.js';
import { createClient } from './client.js';
import { createWorkspace, latestUserMessage, sessionMediaImages } from './files.js';
import { check, fail, mediaErrorCode, safeError, ToolError } from './errors.js';
import { parseGenerationHeader } from './header.js';
import { createVideoStore } from './video-store.js';

export { Config };
export const name = 'deepclub-tools';
// user-approval's service key in DSH is "approval".
// Optional DSH 0.3 services ("userQuestions", "attachments") are read via ctx.get?.()
// so both live DSH 0.3 runtimes and older/headless test harnesses work seamlessly.
export const inject = ['credentials', 'tools', 'fs', 'workingDirectory', 'sandboxPolicy', 'jobs', 'approval', 'systemPrompt'];
const ref = credentialRef(KEY);
const digest = value => createHash('sha256').update(value).digest('hex');

const APPROVAL_QUESTION_ID = 'deepclub-media-approval';
const APPROVAL_FALLBACK_CODES = new Set(['NO_PROVIDER', 'BAD_INTENT']);

const SYSTEM_PROMPT_TEXT = [
  '深云媒体工具（deepclub_*）可用于在普通对话或生成模式下为用户生图、改图、生成视频或计算嵌入：',
  '1. 当用户明确要求生成/修改图片或制作视频时，直接调用 deepclub_generate_image / deepclub_edit_image / deepclub_generate_video；可省略 model 和 specification 使用当前账号默认授权模型与规格，或在需要特定模型/分辨率/时长时先调用 deepclub_list_media_models 查询。',
  '2. 若用户当前消息第一行以〔生成图像或〔生成视频开头（生成模式参数头），立即按参数头里的模型、比例、张数、质量/清晰度、秒数和下一行原始描述调用对应工具，不要先讨论或改写描述，也不要把〔...〕参数头放进 prompt；若用户同时附带了图片且要求生图/改图，调用 deepclub_edit_image。',
  '3. 改图或图生视频支持直接使用当前消息附带的手机相册图片（省略 references 时会自动读取），也可先调用 deepclub_list_media_images 获取本会话已上传图片附件 ID（sha256:...）或本会话已生成图片路径；也可使用用户在请求中明确指定的工作区文件路径。',
  '4. 所有付费生成都会由主机弹出确认卡片；失败、拒绝或超时严禁自动重试 POST。',
  '5. 视频提交后会返回后台任务 job_id 与恢复标识 rid；等待完成通知后调用 deepclub_get_result(job_id)，引擎重启后调用 deepclub_resume_media(rid) 续查，不要重复生成。job_kill 只停止本地等待，不代表上游取消或退款。',
  '6. 成图或成片完成后用简短一句话回复说明由 AI 生成即可（原生媒体卡片会自动渲染）。不得读取或输出登录 Key。',
].join('\n');

const output = {
  schema: { type: 'object', additionalProperties: false, properties: {
    text: { type: 'string', required: true }, files: { type: 'json', required: true },
    meta: { type: 'json', required: true }, job_id: { type: 'string' }, rid: { type: 'string' },
  } },
  render: (_args, value) => [{ type: 'text', text: value.text }],
  presentationMeta: (_args, value) => value.meta ? { 'dsh-go/media': value.meta } : {},
};
const listOutput = {
  schema: { type: 'object', additionalProperties: false, properties: {
    text: { type: 'string', required: true }, tools: { type: 'json', required: true },
  } },
  render: (_args, value) => [{ type: 'text', text: value.text }],
};
const imagesOutput = {
  schema: { type: 'object', additionalProperties: false, properties: {
    text: { type: 'string', required: true }, images: { type: 'json', required: true },
  } },
  render: (_args, value) => [{ type: 'text', text: value.text }],
};

function result(request, status, files = [], jobId, error) {
  const meta = request.category === 'embedding' ? null : {
    v: 1,
    rid: request.rid,
    kind: request.category,
    status,
    ...(jobId ? { job: jobId } : {}),
    items: files,
    request: {
      provider: 'deepclub',
      model: request.model,
      label: request.modelLabel ?? request.model,
      n: request.body?.n ?? 1,
      refs: Array.isArray(request.references) ? request.references.length : 0,
      ...(request.aspect ? { aspect: request.aspect } : {}),
      ...(request.quality ? { quality: request.quality } : {}),
      ...(request.resolution ? { resolution: request.resolution } : {}),
      ...(request.seconds ? { seconds: request.seconds } : {}),
    },
    ...(request.body?.prompt ? { prompt: request.body.prompt } : {}),
    ...(request.costEstimate ? { cost: request.costEstimate } : {}),
    ...(error ? { error: { code: mediaErrorCode(error.kind), text: error.message } } : {}),
  };
  return {
    files,
    meta,
    ...(jobId ? { job_id: jobId } : {}),
    ...(request.rid ? { rid: request.rid } : {}),
    text: error ? error.message
      : status === 'running'
        ? `视频已进入后台任务 ${jobId}（恢复标识 ${request.rid}）。等待完成通知后调用 deepclub_get_result；引擎重启后可用 deepclub_resume_media 续查，不要重新提交。停止等待不代表上游取消或退款。`
        : '深云结果已保存：\n' + files.map(file => `[${file.mime}](<${file.path}>)`).join('\n'),
  };
}

function priceLine(request) {
  const summary = request.priceSummary;
  if (summary?.exact !== undefined) {
    return `参考费用：约 ${formatMoneyCny(summary.exact, summary.currency)}（实际收费以深云账单为准）。`;
  }
  if (summary?.min !== undefined && summary?.max !== undefined) {
    return `参考费用：约 ${formatMoneyCny(summary.min, summary.currency)}–${formatMoneyCny(summary.max, summary.currency)}（实际收费以深云账单为准）。`;
  }
  if (summary?.min !== undefined) {
    return `参考费用：${formatMoneyCny(summary.min, summary.currency)} 起（实际收费以深云账单为准）。`;
  }
  return '参考费用：按实际用量计费（实际收费以深云账单为准）。';
}

function priceLineEn(request) {
  const summary = request.priceSummary;
  if (summary?.exact !== undefined) {
    return `Estimated cost: About ${formatMoneyCny(summary.exact, summary.currency)} (final billing follows DeepClub ledger).`;
  }
  if (summary?.min !== undefined && summary?.max !== undefined) {
    return `Estimated cost: About ${formatMoneyCny(summary.min, summary.currency)}–${formatMoneyCny(summary.max, summary.currency)} (final billing follows DeepClub ledger).`;
  }
  if (summary?.min !== undefined) {
    return `Estimated cost: From ${formatMoneyCny(summary.min, summary.currency)} (final billing follows DeepClub ledger).`;
  }
  return 'Estimated cost: Billed by usage (final billing follows DeepClub ledger).';
}

function approvalPrompts(toolName) {
  if (toolName === 'deepclub_generate_video') {
    return {
      zh: '确认提交本次视频生成（可能产生服务费用）？',
      en: 'Allow this video generation request (may incur charges)?',
    };
  }
  if (toolName === 'deepclub_edit_image') {
    return {
      zh: '确认提交本次图片编辑（可能产生服务费用）？',
      en: 'Allow this image edit request (may incur charges)?',
    };
  }
  if (toolName === 'deepclub_embed') {
    return {
      zh: '确认提交本次文本嵌入（可能产生服务费用）？',
      en: 'Allow this embedding request (may incur charges)?',
    };
  }
  return {
    zh: '确认提交本次图片生成（可能产生服务费用）？',
    en: 'Allow this image generation request (may incur charges)?',
  };
}

function approvalReason(request, resolvedRefs = []) {
  const specKey = request.specification;
  const specLower = specKey?.toLowerCase();
  const resLower = request.resolution?.toLowerCase();
  const qualLower = request.quality?.toLowerCase();
  const secTag = request.seconds !== undefined ? `${request.seconds}s` : undefined;
  const specRedundant = Boolean(
    specLower && (
      specLower === resLower
      || specLower === qualLower
      || (resLower && secTag && specLower === `${resLower}-${secTag}`)
    ),
  );
  const specParts = [
    specKey && !specRedundant ? `规格 ${specKey}` : null,
    request.aspect ? `比例 ${request.aspect}` : null,
    request.category === 'image' ? `${request.body.n ?? 1} 张` : null,
    request.category === 'image' && request.quality ? `清晰度 ${request.quality}` : null,
    request.seconds ? `${request.seconds} 秒` : null,
    request.category === 'video' && request.resolution ? request.resolution : null,
  ].filter(Boolean);
  const promptPreview = request.body?.prompt
    ? (request.body.prompt.length > 160 ? request.body.prompt.slice(0, 160) + '…' : request.body.prompt)
    : undefined;
  return [
    `模型：${request.modelLabel ?? request.model}${request.modelLabel && request.modelLabel !== request.model ? ` (${request.model})` : ''}${specParts.length ? ` · ${specParts.join(' · ')}` : ''}`,
    priceLine(request),
    promptPreview ? `内容描述：${promptPreview}` : '',
    resolvedRefs.length
      ? `参考图（${resolvedRefs.length} 张）：${resolvedRefs.map(r => r.label).join('、')}`
      : '',
    '本次操作会向深云提交付费请求并可能产生服务费用；停止等待、超时或失败不代表上游取消或退款。',
  ].filter(Boolean).join('\n');
}

function approvalReasonEn(request, resolvedRefs = []) {
  const specKey = request.specification;
  const specLower = specKey?.toLowerCase();
  const resLower = request.resolution?.toLowerCase();
  const qualLower = request.quality?.toLowerCase();
  const secTag = request.seconds !== undefined ? `${request.seconds}s` : undefined;
  const specRedundant = Boolean(
    specLower && (
      specLower === resLower
      || specLower === qualLower
      || (resLower && secTag && specLower === `${resLower}-${secTag}`)
    ),
  );
  const specParts = [
    specKey && !specRedundant ? `Spec ${specKey}` : null,
    request.aspect ? `Aspect ${request.aspect}` : null,
    request.category === 'image' ? `${request.body.n ?? 1} image${(request.body.n ?? 1) === 1 ? '' : 's'}` : null,
    request.category === 'image' && request.quality ? `Quality ${request.quality}` : null,
    request.seconds ? `${request.seconds}s` : null,
    request.category === 'video' && request.resolution ? request.resolution : null,
  ].filter(Boolean);
  const promptPreview = request.body?.prompt
    ? (request.body.prompt.length > 160 ? request.body.prompt.slice(0, 160) + '…' : request.body.prompt)
    : undefined;
  return [
    `Model: ${request.modelLabel ?? request.model}${request.modelLabel && request.modelLabel !== request.model ? ` (${request.model})` : ''}${specParts.length ? ` · ${specParts.join(' · ')}` : ''}`,
    priceLineEn(request),
    promptPreview ? `Prompt: ${promptPreview}` : '',
    resolvedRefs.length
      ? `References (${resolvedRefs.length}): ${resolvedRefs.map(r => r.labelEn ?? r.label).join(', ')}`
      : '',
    'This submits a paid request to DeepClub; stopping, timeout, or failure does not imply upstream cancellation or refund.',
  ].filter(Boolean).join('\n');
}

/**
 * Option A: always confirm paid media generation via interactive userQuestions
 * approval card (works even when approval.policy === 'never' / danger-full-access),
 * falling back to ctx.approval.request when userQuestions is unavailable.
 */
async function requestMediaApproval(ctx, { agent, toolName, callId, reason, reasonEn, signal }) {
  check(signal);
  const questions = typeof ctx.get === 'function' ? ctx.get('userQuestions') : ctx.userQuestions;
  if (questions && typeof questions.ask === 'function') {
    const prompt = approvalPrompts(toolName);
    const approve = '允许本次生成';
    const reject = '拒绝';
    try {
      const reply = await questions.ask({
        agent,
        signal,
        questions: [{
          id: APPROVAL_QUESTION_ID,
          header: '费用确认',
          question: prompt.zh,
          detail: reason,
          options: [{ label: approve }, { label: reject }],
          intent: {
            kind: 'approval',
            approve,
            reject,
            display: {
              question: prompt,
              detail: { zh: reason, en: reasonEn ?? reason },
              approve: { zh: approve, en: 'Allow once' },
            },
          },
        }],
      });
      check(signal);
      const answers = Array.isArray(reply?.answers) ? reply.answers : [];
      const [answer] = answers;
      const granted = answers.length === 1
        && answer?.id === APPROVAL_QUESTION_ID
        && !answer.custom?.trim()
        && Array.isArray(answer.selected)
        && answer.selected.length === 1
        && answer.selected[0] === approve;
      return granted ? 'allowed-once' : 'rejected';
    } catch (error) {
      if (signal?.aborted || error?.code === 'ASK_ABORTED') fail('cancelled');
      if (error?.code === 'ASK_CANCELLED') return 'rejected';
      if (!APPROVAL_FALLBACK_CODES.has(error?.code)) return 'rejected';
    }
  }
  return ctx.approval.request({ agent, toolName, callId, reason, signal });
}

/** Optional loopbackBaseURL/pollMs/timeoutMs/stateDir are in-process test seams, never settings. */
export function installDeepclubTools(ctx, config, options = {}) {
  const lifetime = new AbortController(), operations = new Set(), results = new Map();
  const videoStore = createVideoStore(options.stateDir);
  let registration, closed = false, epoch = 0, pending;
  const track = promise => {
    operations.add(promise);
    void promise.then(() => operations.delete(promise), () => operations.delete(promise));
    return promise;
  };
  function retire() {
    const previous = registration; registration = undefined;
    if (!previous) return;
    previous.abort.abort();
    for (const dispose of previous.disposers.reverse()) dispose();
    results.clear();
  }
  function getAttachments() {
    return typeof ctx.get === 'function' ? ctx.get('attachments') : ctx.attachments;
  }
  function contextFor(toolName, args, exec, lease, signal, selectContext) {
    const agent = exec.agent, session = agent?.session;
    if (!session?.id) fail('permission');
    const before = snapshot(config), fingerprint = JSON.stringify(before);
    const selected = selectRequest(before, toolName, args, options.loopbackBaseURL, selectContext);
    let keyFingerprint;
    function authorize() {
      if (closed || registration !== lease || agent.session !== session) fail('authorization');
      ctx.fiber.assertActive(); agent.ctx.fiber.assertActive();
      if (JSON.stringify(snapshot(config)) !== fingerprint) fail('authorization');
      // Re-evaluate model, endpoint and specification on every network/file operation.
      selectRequest(snapshot(config), toolName, args, options.loopbackBaseURL, selectContext);
    }
    async function validate() { check(signal); authorize(); }
    async function resolveKey(allowStopped = false) {
      if (!allowStopped) check(signal);
      authorize();
      const credential = await ctx.credentials.resolve(ref);
      authorize();
      if (!allowStopped) check(signal);
      if (typeof credential?.value !== 'string' || !credential.value.trim()) fail('credential');
      const hash = digest(credential.value);
      if (keyFingerprint !== undefined && hash !== keyFingerprint) fail('credential');
      keyFingerprint = hash;
      return credential.value;
    }
    return { ...options, selected, session, signal, validate, resolveKey,
      async checkAccess() { await resolveKey(true); } };
  }
  async function prepare(toolName, args, exec, lease, signal) {
    const session = exec.agent?.session;
    if (!session?.id) fail('permission');
    const userMsg = latestUserMessage(session);
    if (!userMsg.found || (!userMsg.text.trim() && userMsg.images.length === 0)) fail('permission');
    const header = parseGenerationHeader(userMsg.text);
    const autoReferences = userMsg.images.map(img => img.attachmentId);
    // If user used Image Generation Mode with attached photo(s), steer to deepclub_edit_image
    // when the model supports editing so attached references are never silently ignored.
    if (toolName === 'deepclub_generate_image' && header?.kind === 'image' && autoReferences.length > 0) {
      const current = snapshot(config);
      const editModels = modelsFor(current, 'deepclub_edit_image');
      const targetId = (typeof args?.model === 'string' && args.model.trim()) || header.model?.id;
      if (editModels.length > 0 && (!targetId || editModels.some(m => m.id === targetId))) {
        fail('use_edit_image');
      }
    }
    const selectContext = { header, autoReferences };
    const context = contextFor(toolName, args, exec, lease, signal, selectContext);
    const request = { ...context.selected, rid: 'm_' + randomUUID() };
    await context.resolveKey();
    const workspace = await createWorkspace(ctx, { ...exec, signal }, async () => { await context.resolveKey(); });
    const sessionImages = sessionMediaImages(context.session);
    const references = await workspace.references(request.references, {
      userText: userMsg.text,
      sessionImages,
      attachments: getAttachments(),
    });
    await workspace.preflight();
    let approval;
    try {
      approval = await requestMediaApproval(ctx, {
        agent: exec.agent,
        toolName,
        callId: exec.callId,
        reason: approvalReason(request, references),
        reasonEn: approvalReasonEn(request, references),
        signal: exec.signal,
      });
    } catch (error) {
      if (error instanceof ToolError) throw error;
      fail('approval');
    }
    if (approval !== 'allowed-once') fail('approval');
    check(exec.signal);
    await context.resolveKey();
    await workspace.validateReferences(references);
    return { request, context, workspace, references, client: createClient(request, context) };
  }
  function capability(toolName, catalog, lease) {
    const models = modelsFor(catalog, toolName);
    if (!models.length) return;
    const category = TOOLS[toolName].category;
    const parameters = {
      model: { type: 'string', description: '授权模型 ID；省略时使用默认模型，可先用 deepclub_list_media_models 查询。' },
      user_intent: { type: 'string', description: '可选，用户请求摘要。' },
      specification: { type: 'string', description: '可选，授权规格 key；省略时按清晰度/时长或默认规格匹配。' },
      ...(category === 'embedding' ? {
        input: { type: 'json', required: true, description: '要嵌入的字符串或字符串数组。' },
      } : {
        prompt: { type: 'string', required: true, description: '生成或编辑描述（不要包含〔生成...〕参数头）。' },
        size: { type: 'string', description: '可选，规格允许的像素尺寸。' },
        quality: { type: 'string', description: '可选，仅在模型规格支持时传清晰度或画质（如 1K/2K/4K）；未指定时请省略。' },
        resolution: { type: 'string', description: '可选，分辨率（如 1K/2K/4K 或 720p/1080p）。' },
        ratio: { type: 'string', description: '可选，画面比例（如 1:1、3:4、16:9）。' },
        n: { type: 'integer', description: '可选，图片张数（默认 1，视频只能 1）。' },
        ...(category === 'video' ? { seconds: { type: 'integer', description: '可选，视频秒数。' } } : {}),
        ...(['deepclub_edit_image', 'deepclub_generate_video'].includes(toolName) ? {
          references: { type: 'array', items: { type: 'string' },
            description: '可选，参考图引用列表（相册附件 sha256:...、本会话成图路径或用户指定的工作区路径）；省略时自动读取当前消息附带的图片。' },
        } : {}),
      }),
    };
    const desc = category === 'embedding'
      ? '计算文本嵌入并保存工作区 JSON；付费 POST 不自动重试。'
      : category === 'video'
        ? '提交深云后台视频任务（可选自动附带当前消息图片作首帧），完成后保存 MP4；付费 POST 不自动重试。'
        : toolName === 'deepclub_edit_image'
          ? '按要求编辑或参考图生图（支持当前消息相册图、历史成图与工作区文件）；付费 POST 不自动重试。'
          : '按要求文生图并保存到工作区（若用户附带参考图请改用 deepclub_edit_image）；付费 POST 不自动重试。';
    const tool = defineTool({ name: toolName, parameters, output, timeoutMs: 180000, isConcurrencySafe: () => false,
      description: desc,
      execute(args, exec) {
        return track((async () => {
          const controller = new AbortController();
          const timeout = AbortSignal.timeout(options.timeoutMs ?? (category === 'video' ? 30 * 60000 : 180000));
          const signal = AbortSignal.any([lifetime.signal, lease.abort.signal, controller.signal, timeout,
            ...(category === 'video' ? [] : [exec.signal])]);
          // During approval/preflight, cancelling the initiating tool cancels work too.
          const abortPrepare = () => controller.abort();
          exec.signal.addEventListener('abort', abortPrepare, { once: true });
          let prepared;
          try {
            check(exec.signal);
            prepared = await prepare(toolName, args, exec, lease, signal);
            check(exec.signal);
            if (category === 'video') {
              // Reserve the host job before any paid POST: a full/disabled job
              // registry must never leave a charged request without an owner.
              return startVideo(prepared, exec, controller, lease);
            }
            const files = category === 'embedding'
              ? [await prepared.workspace.saveJSON(await prepared.client.embed())] : [];
            if (category === 'image') for (const asset of await prepared.client.image(prepared.references)) files.push(await prepared.workspace.save(asset));
            return result(prepared.request, 'done', files);
          } catch (error) {
            if (timeout.aborted) throw new ToolError('timeout');
            throw safeError(error, signal);
          } finally { exec.signal.removeEventListener('abort', abortPrepare); }
        })());
      },
    });
    tool.parameters.additionalProperties = false;
    return tool;
  }
  function startVideo({ request, context, client, workspace, references, resumeTaskId }, exec, controller, lease) {
    const jobId = ctx.jobs.start({ kind: 'deepclub-video', label: request.modelLabel ?? request.model, owner: context.session.id,
      toolCall: { callId: exec.callId, rootCallId: exec.rootCallId ?? exec.callId }, outputLimitBytes: 4096,
      run(job) {
        const entry = { session: context.session, lease, rid: request.rid, value: result(request, 'running', [], job.id), checkAccess: context.checkAccess };
        results.set(job.id, entry);
        const done = track(Promise.resolve().then(async () => {
          try {
            let id = resumeTaskId;
            if (!id) {
              await workspace.validateReferences(references);
              id = await client.submitVideo(references);
              await videoStore.save({
                rid: request.rid,
                sessionId: context.session.id,
                cwd: workspace.cwd,
                model: request.model,
                modelLabel: request.modelLabel ?? request.model,
                specification: request.specification,
                endpoint: request.endpoint,
                taskId: id,
                prompt: request.body?.prompt ?? '',
                aspect: request.aspect,
                resolution: request.resolution,
                seconds: request.seconds,
                costEstimate: request.costEstimate,
                status: 'running',
              }).catch(() => {});
            }
            while (true) {
              const task = await client.videoStatus(id);
              if (task.done) {
                const file = await workspace.save(task.asset);
                await context.validate();
                entry.value = result(request, 'done', [file], job.id);
                await videoStore.update(request.rid, { status: 'done', file }).catch(() => {});
                return { status: 'completed', result: `视频已保存；调用 deepclub_get_result(job_id="${job.id}") 展示媒体卡片。` };
              }
              job.updateProgress('视频正在排队或生成');
              await delay(options.pollMs ?? 5000, undefined, { signal: context.signal });
            }
          } catch (error) {
            const safe = safeError(error, context.signal);
            entry.value = result(request, 'failed', [], job.id, safe);
            if (!controller.signal.aborted && !['network', 'timeout', 'cancelled'].includes(safe.kind)) {
              await videoStore.update(request.rid, { status: 'failed', error: { kind: safe.kind, message: safe.message } }).catch(() => {});
            }
            return { status: controller.signal.aborted ? 'killed' : 'failed', detail: safe.message, result: safe.message };
          }
        }));
        return { cancel() { controller.abort(); }, done };
      },
    });
    return results.get(jobId).value;
  }
  function listModelsTool(lease) {
    const tool = defineTool({
      name: 'deepclub_list_media_models',
      description: '查询已授权的深云生图、改图、视频与嵌入模型、规格及人民币参考单价（只读不收费）。',
      parameters: {
        tool: { type: 'string', enum: Object.keys(TOOLS), description: '按工具名筛选；省略返回全部。' },
        model: { type: 'string', description: '按模型 ID 精确筛选。' },
      },
      output: listOutput,
      timeoutMs: 15000,
      isConcurrencySafe: () => true,
      async execute(args, exec) {
        check(exec.signal);
        const input = args ?? {};
        if (!object(input) || Object.keys(input).some(k => k !== 'tool' && k !== 'model')) fail('request');
        if (input.tool !== undefined && (typeof input.tool !== 'string' || !Object.hasOwn(TOOLS, input.tool))) fail('request');
        if (input.model !== undefined && (typeof input.model !== 'string' || !input.model.trim())) fail('request');
        const agent = exec.agent, session = agent?.session;
        if (!session?.id) fail('permission');
        try {
          if (closed || registration !== lease || lease.abort.signal.aborted || agent.session !== session) fail('authorization');
          ctx.fiber.assertActive(); agent.ctx.fiber.assertActive();
          const before = snapshot(config);
          baseURL(before, options.loopbackBaseURL);
          const credential = await ctx.credentials.resolve(ref);
          check(exec.signal);
          if (closed || registration !== lease || lease.abort.signal.aborted || agent.session !== session) fail('authorization');
          ctx.fiber.assertActive(); agent.ctx.fiber.assertActive();
          if (typeof credential?.value !== 'string' || !credential.value.trim()) fail('credential');
          const current = snapshot(config);
          baseURL(current, options.loopbackBaseURL);
          if (!Object.keys(TOOLS).some(toolName => modelsFor(current, toolName).length > 0)) fail('authorization');
          const requestedTools = input.tool ? [input.tool] : Object.keys(TOOLS);
          const modelFilter = input.model?.trim();
          const listed = {};
          for (const toolName of requestedTools) {
            const models = modelsFor(current, toolName)
              .filter(m => !modelFilter || m.id === modelFilter)
              .map(m => ({
                model: m.id,
                ...(m.name !== undefined ? { name: m.name } : {}),
                ...(m.price !== undefined ? { price: m.price } : {}),
                ...(m.parameters !== undefined ? { parameters: m.parameters } : {}),
                ...(m.media !== undefined ? { media: m.media } : {}),
                ...(m.specifications !== undefined ? { specifications: m.specifications } : {}),
              }));
            if (models.length) listed[toolName] = models;
          }
          const text = Object.keys(listed).length ? JSON.stringify(listed) : '当前没有匹配的已授权深云媒体模型。';
          return { text, tools: listed };
        } catch (error) {
          throw safeError(error, exec.signal);
        }
      },
    });
    tool.parameters.additionalProperties = false;
    return tool;
  }
  function listImagesTool(lease) {
    const tool = defineTool({
      name: 'deepclub_list_media_images',
      description: '列出当前会话已上传的图片附件（sha256:...）及深云生成的图片路径（只读不收费），供改图或图生视频使用。',
      parameters: {
        limit: { type: 'integer', description: '最多返回条数（1–50，默认 20）。' },
      },
      output: imagesOutput,
      timeoutMs: 15000,
      isConcurrencySafe: () => true,
      async execute(args, exec) {
        check(exec.signal);
        const input = args ?? {};
        if (!object(input) || Object.keys(input).some(k => k !== 'limit')) fail('request');
        const limit = input.limit ?? 20;
        if (!Number.isInteger(limit) || limit < 1 || limit > 50) fail('request');
        const agent = exec.agent, session = agent?.session;
        if (!session?.id) fail('permission');
        try {
          if (closed || registration !== lease || lease.abort.signal.aborted || agent.session !== session) fail('authorization');
          ctx.fiber.assertActive(); agent.ctx.fiber.assertActive();
          const { items } = sessionMediaImages(session);
          const sliced = items.slice(-limit);
          const text = sliced.length ? JSON.stringify(sliced) : '当前会话暂无已上传或已生成的图片。';
          return { text, images: sliced };
        } catch (error) {
          throw safeError(error, exec.signal);
        }
      },
    });
    tool.parameters.additionalProperties = false;
    return tool;
  }
  function resultTool(lease) {
    const tool = defineTool({ name: 'deepclub_get_result', description: '读取本会话后台视频任务状态与媒体卡片；不创建新任务或再次收费。',
      parameters: { job_id: { type: 'string', required: true } }, output, isConcurrencySafe: () => true,
      async execute(args, exec) {
        check(exec.signal);
        if (!args || Object.keys(args).some(k => k !== 'job_id')) fail('request');
        const entry = results.get(args.job_id);
        if (!entry || entry.session !== exec.agent?.session || entry.lease !== lease || registration !== lease) fail('permission');
        // A locally killed producer can still expose its honest terminal status.
        if (closed || lease.abort.signal.aborted) fail('authorization');
        try { await entry.checkAccess(); } catch (error) { throw safeError(error, exec.signal); }
        check(exec.signal);
        ctx.jobs.get(args.job_id, exec.agent.session.id);
        return structuredClone(entry.value);
      },
    });
    tool.parameters.additionalProperties = false;
    return tool;
  }
  function resumeVideoTool(lease) {
    const tool = defineTool({
      name: 'deepclub_resume_media',
      description: '引擎重启后续查本会话已提交的深云后台视频任务（传入 rid）；绝不重新提交或再次收费。',
      parameters: { rid: { type: 'string', required: true } },
      output,
      isConcurrencySafe: () => false,
      execute(args, exec) {
        return track((async () => {
          const controller = new AbortController();
          const timeout = AbortSignal.timeout(options.timeoutMs ?? 30 * 60000);
          const signal = AbortSignal.any([lifetime.signal, lease.abort.signal, controller.signal, timeout]);
          try {
            check(exec.signal);
            if (!object(args) || Object.keys(args).some(k => k !== 'rid') || typeof args.rid !== 'string' || !args.rid.trim()) fail('request');
            const agent = exec.agent, session = agent?.session;
            if (!session?.id) fail('permission');
            if (closed || registration !== lease || lease.abort.signal.aborted || agent.session !== session) fail('authorization');
            for (const entry of results.values()) {
              if (entry.session === session && entry.lease === lease && entry.rid === args.rid) {
                await entry.checkAccess();
                return structuredClone(entry.value);
              }
            }
            const saved = await videoStore.get(args.rid.trim());
            if (!saved || saved.sessionId !== session.id) fail('video_not_found');
            const current = snapshot(config);
            const base = baseURL(current, options.loopbackBaseURL);
            const allowedModels = modelsFor(current, 'deepclub_generate_video');
            const model = allowedModels.find(m => m.id === saved.model);
            if (!model || !Array.isArray(model.endpoints) || !model.endpoints.includes(saved.endpoint)) fail('authorization');
            const fingerprint = JSON.stringify(current);
            let keyFingerprint;
            const authorize = () => {
              if (closed || registration !== lease || agent.session !== session) fail('authorization');
              ctx.fiber.assertActive(); agent.ctx.fiber.assertActive();
              if (JSON.stringify(snapshot(config)) !== fingerprint) fail('authorization');
            };
            const resolveKey = async (allowStopped = false) => {
              if (!allowStopped) check(signal);
              authorize();
              const credential = await ctx.credentials.resolve(ref);
              authorize();
              if (!allowStopped) check(signal);
              if (typeof credential?.value !== 'string' || !credential.value.trim()) fail('credential');
              const hash = digest(credential.value);
              if (keyFingerprint !== undefined && hash !== keyFingerprint) fail('credential');
              keyFingerprint = hash;
              return credential.value;
            };
            await resolveKey();
            const request = {
              toolName: 'deepclub_generate_video',
              category: 'video',
              base,
              endpoint: saved.endpoint,
              body: { model: saved.model, prompt: saved.prompt ?? '' },
              model: saved.model,
              modelLabel: saved.modelLabel ?? saved.model,
              specification: saved.specification,
              references: [],
              rid: saved.rid,
              aspect: saved.aspect,
              resolution: saved.resolution,
              seconds: saved.seconds,
              costEstimate: saved.costEstimate ?? null,
            };
            if (saved.status === 'done' && saved.file) {
              return result(request, 'done', [saved.file]);
            }
            const context = {
              ...options,
              selected: request,
              session,
              signal,
              async validate() { check(signal); authorize(); },
              resolveKey,
              async checkAccess() { await resolveKey(true); },
            };
            const workspace = await createWorkspace(ctx, { ...exec, signal }, async () => { await resolveKey(); });
            if (saved.cwd && workspace.cwd !== saved.cwd) fail('permission');
            const client = createClient(request, context);
            return startVideo({ request, context, client, workspace, references: [], resumeTaskId: saved.taskId }, exec, controller, lease);
          } catch (error) {
            if (timeout.aborted) throw new ToolError('timeout');
            throw safeError(error, signal);
          }
        })());
      },
    });
    tool.parameters.additionalProperties = false;
    return tool;
  }
  async function refresh() {
    const mine = ++epoch;
    retire();
    if (closed) return;
    let catalog;
    try { catalog = snapshot(config); baseURL(catalog, options.loopbackBaseURL); } catch { return; }
    const info = await ctx.credentials.describe(ref);
    if (closed || epoch !== mine) return;
    if (!info.configured) {
      await videoStore.clear().catch(() => {});
      return;
    }
    const next = { abort: new AbortController(), disposers: [] };
    registration = next;
    try {
      ctx.fiber.assertActive();
      for (const toolName of Object.keys(TOOLS)) {
        const tool = capability(toolName, catalog, next);
        if (tool) next.disposers.push(ctx.tools.register(tool));
      }
      const hasVideo = modelsFor(catalog, 'deepclub_generate_video').length > 0;
      const hasImage = modelsFor(catalog, 'deepclub_generate_image').length > 0 || modelsFor(catalog, 'deepclub_edit_image').length > 0;
      if (hasVideo) {
        next.disposers.push(ctx.tools.register(resultTool(next)));
        next.disposers.push(ctx.tools.register(resumeVideoTool(next)));
      }
      if (hasImage || hasVideo) {
        next.disposers.push(ctx.tools.register(listImagesTool(next)));
      }
      if (next.disposers.length) {
        next.disposers.push(ctx.tools.register(listModelsTool(next)));
        next.disposers.push(ctx.systemPrompt.section({ name, order: 520, interpolate: false, text: SYSTEM_PROMPT_TEXT }));
      }
    } catch (error) { retire(); throw error; }
  }
  function scheduleRefresh() {
    pending = refresh();
    void pending.catch(() => retire());
    return pending;
  }
  const stopResults = ctx.jobs.events.subscribe({ owners: 'all' }, event => {
    if (event.type === 'removed') results.delete(event.job.id);
  });
  async function dispose() {
    if (closed) return;
    closed = true; epoch += 1; lifetime.abort(); retire();
    await Promise.allSettled([...operations]);
    results.clear(); await stopResults();
  }
  ctx.effect(() => dispose);
  ctx.on('llm-pi-ai/request-headers', (request, headers, next) => {
    if (!closed && headers && typeof headers.set === 'function') {
      const directive = resolveRouteTierHeader(config.catalog?.get?.(), config.routeTiers?.get?.(), request);
      if (directive.action === 'set') headers.set(ROUTE_TIER_HEADER, directive.value);
      else if (directive.action === 'delete' && typeof headers.delete === 'function') headers.delete(ROUTE_TIER_HEADER);
    }
    return typeof next === 'function' ? next() : headers;
  });
  ctx.on('loader/volatile-update', paths => { if (paths.some(path => path[0] === 'catalog')) void scheduleRefresh(); });
  ctx.on('credentials/reference-updated', updated => { if (String(updated) === KEY) void scheduleRefresh(); });
  const ready = scheduleRefresh();
  return { ready, settled: () => pending, dispose };
}
export async function apply(ctx, config) {
  // Only the trusted debug launcher sets this environment variable. No Config
  // or model argument can enable HTTP, and only these fixed local hosts pass.
  const loopbackBaseURL = controlledTestOrigin(process.env.DEEPCLUB_TEST_ORIGIN);
  await installDeepclubTools(ctx, config, { loopbackBaseURL }).ready;
}
