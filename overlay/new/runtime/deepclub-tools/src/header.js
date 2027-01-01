// Generation-message header v1 parser aligned with app/lib/media/generate_header.dart.
// Only the first line of the current USER message is eligible.

function utf8Length(text) {
  let length = 0;
  for (const char of text) {
    const code = char.codePointAt(0);
    if (code >= 0xd800 && code <= 0xdfff) return -1;
    length += code <= 0x7f ? 1 : code <= 0x7ff ? 2 : code <= 0xffff ? 3 : 4;
  }
  return length;
}

function parseModelToken(token) {
  const match = /^([^〈〉]+?)(?:〈([a-z][a-z0-9_]{0,31})\/([A-Za-z0-9][A-Za-z0-9_.:/-]{0,159})〉)?$/.exec(token);
  if (!match || match[1].trim() !== match[1] || !match[1]) return null;
  const labelBytes = utf8Length(match[1]);
  if (labelBytes < 1 || labelBytes > 160 || /[〔〕·\u0000-\u001f\u007f-\u009f]/.test(match[1])) return null;
  if (/^\d+(?::\d+|\s*(?:张|秒|p|k))$/i.test(match[1]) || match[1].startsWith('质量=')) return null;
  return {
    label: match[1],
    ...(match[2] ? { serviceId: match[2], id: match[3] } : {}),
  };
}

/**
 * Parse a `HEADER-V1` generation message (`〔生成图像 ...〕\n<prompt>` or `〔生成视频 ...〕\n<prompt>`).
 * Returns `null` for ordinary messages or invalid headers.
 */
export function parseGenerationHeader(text) {
  if (typeof text !== 'string' || !/^〔生成(?:图像|视频)(?=$|〕|·|\s)/u.test(text)) return null;
  const newline = text.indexOf('\n');
  if (newline < 0) return null;
  const header = text.slice(0, newline).replace(/\r$/, '');
  const prompt = text.slice(newline + 1);
  if (!prompt.trim()) return null;
  const headerBytes = utf8Length(header);
  const promptBytes = utf8Length(prompt);
  if (headerBytes < 0 || promptBytes < 0 || headerBytes > 1024 || promptBytes > 4096) return null;
  if (!header.endsWith('〕') || /[\r\n]/.test(header)) return null;
  const tokens = header.slice(1, -1).split(' · ');
  if (!['生成图像', '生成视频'].includes(tokens[0]) || tokens.length > 5
    || tokens.some(token => !token || token.trim() !== token || /[〔〕·]/.test(token))) return null;
  const kind = tokens[0] === '生成图像' ? 'image' : 'video';
  const result = { kind, prompt };
  let previous = 0;
  for (const token of tokens.slice(1)) {
    let rank;
    if (/^[+-]?\d+(?:\.\d+)?:[+-]?\d+(?:\.\d+)?$/.test(token)) {
      if (!/^[1-9]\d?:[1-9]\d?$/.test(token)) return null;
      rank = 1;
      result.aspect = token;
    } else if (/^[+-]?\d+(?:\.\d+)?\s*张$/.test(token)) {
      if (kind !== 'image' || !/^[1-4] 张$/.test(token)) return null;
      rank = 2;
      result.n = Number(token.slice(0, -2));
    } else if (/^[+-]?\d+(?:\.\d+)?\s*秒$/.test(token)) {
      if (kind !== 'video' || !/^[1-9]\d? 秒$/.test(token) || Number(token.slice(0, -2)) > 60) return null;
      rank = 2;
      result.seconds = Number(token.slice(0, -2));
    } else if (token.startsWith('质量=')) {
      if (kind !== 'image' || !/^质量=[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$/.test(token)) return null;
      rank = 3;
      result.quality = token.slice(3);
    } else if (/^[+-]?\d+(?:\.\d+)?[pPkK]$/.test(token)) {
      if (kind !== 'video' || !/^[1-9]\d{2,3}p$/.test(token)) return null;
      rank = 3;
      result.resolution = token;
    } else {
      rank = 4;
      const model = parseModelToken(token);
      if (!model) return null;
      result.model = model;
    }
    if (rank <= previous) return null;
    previous = rank;
  }
  return result;
}

/** Strip a leading `〔生成图像/视频 ...〕` header line if a model accidentally echoed it into prompt. */
export function stripLeadingGenerationHeader(prompt) {
  if (typeof prompt !== 'string') return prompt;
  const parsed = parseGenerationHeader(prompt);
  return parsed ? parsed.prompt : prompt;
}
