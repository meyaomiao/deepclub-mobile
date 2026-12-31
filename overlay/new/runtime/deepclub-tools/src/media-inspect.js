// Zero-dependency bounded header parsers for PNG, JPEG, WebP, GIF, and MP4.
// Only reports dimensions/duration/codec actually parsed from container headers;
// never invents metadata when a container omits optional boxes.

const validDim = (w, h) => Number.isInteger(w) && Number.isInteger(h) && w > 0 && h > 0 && w <= 16384 && h <= 16384;

function parsePngDimensions(bytes) {
  if (bytes.length < 24 || bytes.toString('ascii', 12, 16) !== 'IHDR') return null;
  const width = bytes.readUInt32BE(16);
  const height = bytes.readUInt32BE(20);
  return validDim(width, height) ? { width, height } : null;
}

function parseGifDimensions(bytes) {
  if (bytes.length < 10) return null;
  const width = bytes.readUInt16LE(6);
  const height = bytes.readUInt16LE(8);
  return validDim(width, height) ? { width, height } : null;
}

function parseWebpDimensions(bytes) {
  if (bytes.length < 30) return null;
  const chunk = bytes.toString('ascii', 12, 16);
  if (chunk === 'VP8X') {
    const width = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
    const height = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
    return validDim(width, height) ? { width, height } : null;
  }
  if (chunk === 'VP8L' && bytes[20] === 0x2f) {
    const bits = bytes.readUInt32LE(21);
    const width = (bits & 0x3fff) + 1;
    const height = ((bits >> 14) & 0x3fff) + 1;
    return validDim(width, height) ? { width, height } : null;
  }
  if (chunk === 'VP8 ' && bytes[23] === 0x9d && bytes[24] === 0x01 && bytes[25] === 0x2a) {
    const width = bytes.readUInt16LE(26) & 0x3fff;
    const height = bytes.readUInt16LE(28) & 0x3fff;
    return validDim(width, height) ? { width, height } : null;
  }
  return null;
}

function parseJpegDimensions(bytes) {
  let offset = 2;
  let markers = 0;
  while (offset + 4 <= bytes.length && ++markers < 2048) {
    if (bytes[offset] !== 0xff) break;
    while (offset < bytes.length && bytes[offset] === 0xff) offset += 1;
    if (offset >= bytes.length) break;
    const marker = bytes[offset];
    offset += 1;
    if (marker === 0xd8 || marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) continue;
    if (marker === 0xd9 || marker === 0xda) break;
    if (offset + 2 > bytes.length) break;
    const len = bytes.readUInt16BE(offset);
    if (len < 2 || offset + len > bytes.length) break;
    const isSof = (marker >= 0xc0 && marker <= 0xc3) || (marker >= 0xc5 && marker <= 0xc7)
      || (marker >= 0xc9 && marker <= 0xcb) || (marker >= 0xcd && marker <= 0xcf);
    if (isSof && len >= 7) {
      const height = bytes.readUInt16BE(offset + 3);
      const width = bytes.readUInt16BE(offset + 5);
      return validDim(width, height) ? { width, height } : null;
    }
    offset += len;
  }
  return null;
}

export function inspectImageDimensions(bytes, mime) {
  const buf = Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes);
  if (mime === 'image/png') return parsePngDimensions(buf);
  if (mime === 'image/jpeg') return parseJpegDimensions(buf);
  if (mime === 'image/webp') return parseWebpDimensions(buf);
  if (mime === 'image/gif') return parseGifDimensions(buf);
  return null;
}

function readMp4Boxes(bytes, start = 0, end = bytes.length) {
  const result = [];
  for (let at = start; at < end;) {
    if (at + 8 > end) return null;
    let size = bytes.readUInt32BE(at);
    let header = 8;
    if (size === 1) {
      if (at + 16 > end) return null;
      size = Number(bytes.readBigUInt64BE(at + 8));
      header = 16;
    }
    if (size === 0) size = end - at;
    if (!Number.isSafeInteger(size) || size < header || at + size > end) return null;
    result.push({ type: bytes.toString('ascii', at + 4, at + 8), data: bytes.subarray(at + header, at + size) });
    at += size;
    if (result.length > 4096) return null;
  }
  return result;
}

const CODEC_MAP = Object.freeze({ avc1: 'h264', avc3: 'h264', hvc1: 'hevc', hev1: 'hevc', av01: 'av1', vp09: 'vp9' });

/**
 * Best-effort bounded ISO BMFF metadata inspection from MP4 bytes.
 * Returns `{ width?, height?, duration?, codec? }` or `{}` if moov/video track is absent.
 */
export function inspectMp4Metadata(bytes) {
  const buf = Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes);
  if (buf.length < 32) return {};
  const top = readMp4Boxes(buf);
  if (!top) return {};
  const moov = top.find(b => b.type === 'moov')?.data;
  if (!moov || moov.length > 4 * 1024 * 1024) return {};
  const moovBoxes = readMp4Boxes(moov);
  if (!moovBoxes) return {};
  const findChild = (data, type) => readMp4Boxes(data)?.find(b => b.type === type)?.data;
  for (const track of moovBoxes.filter(b => b.type === 'trak')) {
    const mdia = findChild(track.data, 'mdia');
    if (!mdia) continue;
    const hdlr = findChild(mdia, 'hdlr');
    if (!hdlr || hdlr.length < 12 || hdlr.toString('ascii', 8, 12) !== 'vide') continue;
    const out = {};
    const tkhd = findChild(track.data, 'tkhd');
    if (tkhd && tkhd.length >= 84) {
      const width = Math.round(tkhd.readUInt32BE(tkhd.length - 8) / 65536);
      const height = Math.round(tkhd.readUInt32BE(tkhd.length - 4) / 65536);
      if (validDim(width, height)) { out.width = width; out.height = height; }
    }
    const mdhd = findChild(mdia, 'mdhd');
    if (mdhd && mdhd.length >= 24) {
      const long = mdhd[0] === 1;
      if (!long || mdhd.length >= 36) {
        const timescale = mdhd.readUInt32BE(long ? 20 : 12);
        const ticks = long ? Number(mdhd.readBigUInt64BE(24)) : mdhd.readUInt32BE(16);
        if (timescale > 0 && Number.isFinite(ticks)) {
          const duration = Math.round((ticks / timescale) * 100) / 100;
          if (Number.isFinite(duration) && duration > 0 && duration <= 3600) out.duration = duration;
        }
      }
    }
    const minf = findChild(mdia, 'minf');
    const stbl = minf && findChild(minf, 'stbl');
    const stsd = stbl && findChild(stbl, 'stsd');
    if (stsd && stsd.length >= 16) {
      const rawCodec = stsd.toString('ascii', 12, 16);
      if (CODEC_MAP[rawCodec]) out.codec = CODEC_MAP[rawCodec];
    }
    return out;
  }
  return {};
}
