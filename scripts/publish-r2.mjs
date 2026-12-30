#!/usr/bin/env node
// Publish a verified DeepClub Android release APK to Cloudflare R2 (S3-compatible API).
//
//   node scripts/publish-r2.mjs --apk <path/to/DeepClub-0.2.0-arm64.apk> [--sha256sums <path/to/SHA256SUMS>] [--dry-run]
//
// Credentials (never read with --dry-run):
//   R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_BUCKET.

import { createHash, createHmac } from 'node:crypto'
import { createReadStream, existsSync, readFileSync, statSync } from 'node:fs'
import { request as httpRequest } from 'node:http'
import { request as httpsRequest } from 'node:https'
import { basename, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'

const DOWNLOAD_ORIGIN = 'https://download.deepclub.net'
const CACHE_IMMUTABLE = 'public, max-age=31536000, immutable'
const APK_NAME_PATTERN = /^DeepClub-\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?-arm64\.apk$/u
const MD5_LIMIT = 5 * 1024 ** 3

function sha256Hex(data) {
  return createHash('sha256').update(data).digest('hex')
}

function hmac(key, data) {
  return createHmac('sha256', key).update(data).digest()
}

/** S3 path encoding: every byte except unreserved characters, once, keeping `/`. */
export function encodeS3Path(path) {
  return path
    .split('/')
    .map((segment) =>
      encodeURIComponent(segment).replace(
        /[!'()*]/gu,
        (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`
      )
    )
    .join('/')
}

/**
 * Sign one S3 request with SigV4 and return the Authorization header value.
 * @param {{ method: string, path: string, query?: string, headers: Record<string, string>, payloadHash: string,
 *   region: string, service?: string, accessKeyId: string, secretAccessKey: string, amzDate: string }} input
 */
export function signS3Request(input) {
  const service = input.service ?? 's3'
  const date = input.amzDate.slice(0, 8)
  const names = Object.keys(input.headers)
    .map((name) => name.toLowerCase())
    .sort()
  const lower = Object.fromEntries(
    Object.entries(input.headers).map(([name, value]) => [
      name.toLowerCase(),
      value,
    ])
  )
  const canonicalHeaders = names
    .map((name) => `${name}:${String(lower[name]).trim().replace(/\s+/gu, ' ')}\n`)
    .join('')
  const signedHeaders = names.join(';')
  const canonicalRequest = [
    input.method,
    input.path,
    input.query ?? '',
    canonicalHeaders,
    signedHeaders,
    input.payloadHash,
  ].join('\n')
  const scope = `${date}/${input.region}/${service}/aws4_request`
  const stringToSign = [
    'AWS4-HMAC-SHA256',
    input.amzDate,
    scope,
    sha256Hex(canonicalRequest),
  ].join('\n')
  const signingKey = hmac(
    hmac(
      hmac(hmac(`AWS4${input.secretAccessKey}`, date), input.region),
      service
    ),
    'aws4_request'
  )
  const signature = createHmac('sha256', signingKey)
    .update(stringToSign)
    .digest('hex')
  return `AWS4-HMAC-SHA256 Credential=${input.accessKeyId}/${scope}, SignedHeaders=${signedHeaders}, Signature=${signature}`
}

function fail(message) {
  console.error(`publish-r2: ${message}`)
  process.exit(1)
}

export function readCredentials(env = process.env) {
  const value = (name) => {
    const raw = env[name]?.trim()
    if (!raw) throw new Error(`${name} must be set`)
    return raw
  }
  const accountId = value('R2_ACCOUNT_ID')
  const bucket = value('R2_BUCKET')
  if (!/^[a-f0-9]{32}$/u.test(accountId)) {
    throw new Error('R2_ACCOUNT_ID must be the 32-character Cloudflare account ID')
  }
  if (!/^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$/u.test(bucket)) {
    throw new Error('R2_BUCKET is not a valid bucket name')
  }
  let endpoint = `https://${accountId}.r2.cloudflarestorage.com`
  // Test-only override for a local mock endpoint; never accepted for remote hosts.
  const override = env.R2_ENDPOINT?.trim()
  if (override) {
    const url = new URL(override)
    if (
      url.protocol !== 'http:' ||
      !['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname)
    ) {
      throw new Error('R2_ENDPOINT may only point at a local http:// test server')
    }
    endpoint = url.origin
  }
  return {
    endpoint,
    bucket,
    accountId,
    accessKeyId: value('R2_ACCESS_KEY_ID'),
    secretAccessKey: value('R2_SECRET_ACCESS_KEY'),
  }
}

export function parseSha256Sums(text) {
  const entries = new Map()
  for (const rawLine of text.split(/\r?\n/u)) {
    const line = rawLine.trim()
    if (!line) continue
    const match = /^([a-fA-F0-9]{64})\s+\*?(.+)$/u.exec(line)
    if (!match) throw new Error(`invalid SHA256SUMS line: ${line}`)
    entries.set(match[2].trim(), match[1].toLowerCase())
  }
  return entries
}

export async function digestArtifact(artifact) {
  const sha256 = createHash('sha256')
  const md5 = createHash('md5')
  let size = 0
  const source =
    artifact.contents === undefined
      ? createReadStream(artifact.path)
      : [Buffer.from(artifact.contents)]
  for await (const bytes of source) {
    size += bytes.length
    sha256.update(bytes)
    md5.update(bytes)
  }
  return { size, sha256: sha256.digest('hex'), md5: md5.digest('base64') }
}

export async function planReleaseObjects({ apkPath, sha256sumsPath }) {
  const resolvedApk = resolve(apkPath)
  if (!existsSync(resolvedApk) || !statSync(resolvedApk).isFile()) {
    throw new Error(`APK file not found: ${resolvedApk}`)
  }
  const apkName = basename(resolvedApk)
  if (!APK_NAME_PATTERN.test(apkName)) {
    throw new Error(
      `APK filename must match DeepClub-<version>-arm64.apk (got ${apkName})`
    )
  }
  const apkHashes = await digestArtifact({ path: resolvedApk })
  if (apkHashes.size === 0) {
    throw new Error(`APK file is empty: ${resolvedApk}`)
  }
  if (sha256sumsPath) {
    const resolvedSums = resolve(sha256sumsPath)
    if (!existsSync(resolvedSums) || !statSync(resolvedSums).isFile()) {
      throw new Error(`SHA256SUMS file not found: ${resolvedSums}`)
    }
    const sums = parseSha256Sums(readFileSync(resolvedSums, 'utf8'))
    const expected = sums.get(apkName)
    if (!expected) {
      throw new Error(`SHA256SUMS does not contain an entry for ${apkName}`)
    }
    if (expected !== apkHashes.sha256) {
      throw new Error(
        `SHA-256 mismatch for ${apkName}: expected ${expected}, got ${apkHashes.sha256}`
      )
    }
  }
  const sha256Content = `${apkHashes.sha256}  ${apkName}\n`
  const sha256Hashes = await digestArtifact({ contents: sha256Content })
  const apkKey = `mobile/${apkName}`
  const shaKey = `${apkKey}.sha256`
  return {
    label: `Android APK ${apkName}`,
    apkName,
    publicUrl: `${DOWNLOAD_ORIGIN}/${apkKey}`,
    planned: [
      {
        object: {
          key: apkKey,
          path: resolvedApk,
          contentType: 'application/vnd.android.package-archive',
          cacheControl: CACHE_IMMUTABLE,
        },
        hashes: apkHashes,
      },
      {
        object: {
          key: shaKey,
          contents: sha256Content,
          contentType: 'text/plain; charset=utf-8',
          cacheControl: CACHE_IMMUTABLE,
        },
        hashes: sha256Hashes,
      },
    ],
  }
}

export function putObject(credentials, object, hashes) {
  const endpoint = new URL(credentials.endpoint)
  const path = encodeS3Path(`/${credentials.bucket}/${object.key}`)
  const amzDate = new Date()
    .toISOString()
    .replace(/[-:]/gu, '')
    .replace(/\.\d{3}/u, '')
  const headers = {
    host: endpoint.host,
    'content-length': String(hashes.size),
    'content-type': object.contentType,
    'cache-control': object.cacheControl,
    'x-amz-content-sha256': hashes.sha256,
    'x-amz-date': amzDate,
    ...(hashes.size < MD5_LIMIT ? { 'content-md5': hashes.md5 } : {}),
  }
  headers.authorization = signS3Request({
    method: 'PUT',
    path,
    headers,
    payloadHash: hashes.sha256,
    region: 'auto',
    accessKeyId: credentials.accessKeyId,
    secretAccessKey: credentials.secretAccessKey,
    amzDate,
  })
  const send = endpoint.protocol === 'http:' ? httpRequest : httpsRequest
  return new Promise((resolvePut, rejectPut) => {
    const request = send(
      {
        method: 'PUT',
        hostname: endpoint.hostname,
        port: endpoint.port || undefined,
        path,
        headers,
      },
      (response) => {
        let body = ''
        response.setEncoding('utf8')
        response.on('data', (chunk) => {
          if (body.length < 4096) body += chunk
        })
        response.on('end', () =>
          resolvePut({ status: response.statusCode ?? 0, body })
        )
      }
    )
    request.setTimeout(10 * 60 * 1000, () =>
      request.destroy(new Error('request timed out'))
    )
    request.on('error', rejectPut)
    const source =
      object.contents === undefined ? createReadStream(object.path) : null
    if (source === null) {
      request.end(Buffer.from(object.contents))
    } else {
      source.on('error', (error) => request.destroy(error))
      source.pipe(request)
    }
  })
}

/** Only the S3 error code is printed; messages can echo request details. */
function errorCode(body) {
  return /<Code>([A-Za-z0-9.]{1,64})<\/Code>/u.exec(body)?.[1] ?? 'unknown'
}

async function main() {
  const { values } = parseArgs({
    allowPositionals: false,
    options: {
      apk: { type: 'string' },
      sha256sums: { type: 'string' },
      'dry-run': { type: 'boolean' },
    },
  })
  if (!values.apk) {
    fail(
      'usage: node scripts/publish-r2.mjs --apk <DeepClub-<version>-arm64.apk> [--sha256sums <SHA256SUMS>] [--dry-run]'
    )
  }
  const dryRun = values['dry-run'] === true
  const release = await planReleaseObjects({
    apkPath: values.apk,
    sha256sumsPath: values.sha256sums,
  })
  console.log(
    `publish-r2: ${release.label}${dryRun ? ' (dry run, no credentials read, nothing uploaded)' : ''}`
  )
  for (const [index, { object, hashes }] of release.planned.entries()) {
    console.log(`  ${index + 1}. ${object.key}`)
    console.log(`     size=${hashes.size} sha256=${hashes.sha256}`)
    console.log(
      `     content-type=${object.contentType} cache-control=${object.cacheControl}`
    )
    console.log(`     public=${DOWNLOAD_ORIGIN}/${object.key}`)
  }
  if (dryRun) return

  const credentials = readCredentials()
  for (const { object, hashes } of release.planned) {
    if (
      object.contents === undefined &&
      statSync(object.path).size !== hashes.size
    ) {
      fail(`${object.path} changed after planning`)
    }
    let result
    try {
      result = await putObject(credentials, object, hashes)
    } catch (error) {
      fail(
        `PUT ${object.key} failed before a response: ${error instanceof Error ? error.message : String(error)}; later objects were not uploaded`
      )
    }
    if (result.status < 200 || result.status >= 300) {
      fail(
        `PUT ${object.key} -> HTTP ${result.status} (${errorCode(result.body)}); later objects were not uploaded, no retry`
      )
    }
    console.log(`publish-r2: PUT ${object.key} -> HTTP ${result.status}`)
  }
  console.log(`publish-r2: done, ${release.planned.length} object(s)`)
  console.log(`publish-r2: public_url=${release.publicUrl}`)
}

if (
  process.argv[1] !== undefined &&
  resolve(process.argv[1]) === fileURLToPath(import.meta.url)
) {
  main().catch((error) =>
    fail(error instanceof Error ? error.message : String(error))
  )
}
