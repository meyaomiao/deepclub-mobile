import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'

import {
  encodeS3Path,
  parseSha256Sums,
  planReleaseObjects,
  putObject,
  readCredentials,
  signS3Request,
} from './publish-r2.mjs'

function makeTempRelease(filename, payload, sumsContent) {
  const dir = mkdtempSync(join(tmpdir(), 'deepclub-mobile-r2-'))
  const apkPath = join(dir, filename)
  writeFileSync(apkPath, payload)
  const sha256 = createHash('sha256').update(payload).digest('hex')
  const sha256sumsPath = join(dir, 'SHA256SUMS')
  writeFileSync(
    sha256sumsPath,
    sumsContent ?? `${sha256}  ${filename}\n`
  )
  return { dir, apkPath, sha256sumsPath, sha256 }
}

test('encodeS3Path preserves slashes and encodes special characters', () => {
  assert.equal(
    encodeS3Path('/bucket/mobile/DeepClub-0.2.0-arm64.apk'),
    '/bucket/mobile/DeepClub-0.2.0-arm64.apk'
  )
  assert.equal(encodeS3Path("/a/b(1)'c"), '/a/b%281%29%27c')
})

test('planReleaseObjects verifies SHA256SUMS and builds immutable R2 keys', async () => {
  const fixture = makeTempRelease('DeepClub-0.2.0-arm64.apk', Buffer.from('fake-apk-bytes'))
  try {
    const plan = await planReleaseObjects({
      apkPath: fixture.apkPath,
      sha256sumsPath: fixture.sha256sumsPath,
    })
    assert.equal(
      plan.publicUrl,
      'https://download.deepclub.net/mobile/DeepClub-0.2.0-arm64.apk'
    )
    assert.equal(plan.planned.length, 2)
    assert.equal(plan.planned[0].object.key, 'mobile/DeepClub-0.2.0-arm64.apk')
    assert.equal(
      plan.planned[0].object.contentType,
      'application/vnd.android.package-archive'
    )
    assert.equal(
      plan.planned[0].object.cacheControl,
      'public, max-age=31536000, immutable'
    )
    assert.equal(plan.planned[0].hashes.sha256, fixture.sha256)
    assert.equal(
      plan.planned[1].object.key,
      'mobile/DeepClub-0.2.0-arm64.apk.sha256'
    )
    assert.equal(
      plan.planned[1].object.contents,
      `${fixture.sha256}  DeepClub-0.2.0-arm64.apk\n`
    )
  } finally {
    rmSync(fixture.dir, { recursive: true, force: true })
  }
})

test('planReleaseObjects rejects unversioned filename and checksum mismatch', async () => {
  const badName = makeTempRelease('deepclub-latest.apk', Buffer.from('x'))
  const badSum = makeTempRelease(
    'DeepClub-0.2.0-arm64.apk',
    Buffer.from('actual-bytes'),
    `${'0'.repeat(64)}  DeepClub-0.2.0-arm64.apk\n`
  )
  try {
    await assert.rejects(
      () => planReleaseObjects({ apkPath: badName.apkPath }),
      /DeepClub-<version>-arm64\.apk/
    )
    await assert.rejects(
      () =>
        planReleaseObjects({
          apkPath: badSum.apkPath,
          sha256sumsPath: badSum.sha256sumsPath,
        }),
      /SHA-256 mismatch/
    )
  } finally {
    rmSync(badName.dir, { recursive: true, force: true })
    rmSync(badSum.dir, { recursive: true, force: true })
  }
})

test('readCredentials validates account ID, bucket, and loopback-only test endpoint', () => {
  const baseEnv = {
    R2_ACCOUNT_ID: '0123456789abcdef0123456789abcdef',
    R2_ACCESS_KEY_ID: 'ak-test',
    R2_SECRET_ACCESS_KEY: 'sk-test',
    R2_BUCKET: 'deepclub-desktop-downloads',
  }
  const creds = readCredentials(baseEnv)
  assert.equal(
    creds.endpoint,
    'https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com'
  )
  assert.throws(
    () =>
      readCredentials({
        ...baseEnv,
        R2_ENDPOINT: 'https://evil.example.com',
      }),
    /local http:\/\/ test server/
  )
  assert.throws(
    () => readCredentials({ ...baseEnv, R2_ACCOUNT_ID: 'short' }),
    /32-character/
  )
})

test('parseSha256Sums supports standard two-space and binary-star formats', () => {
  const hash = 'a'.repeat(64)
  const parsed = parseSha256Sums(
    `${hash}  DeepClub-0.2.0-arm64.apk\n${'b'.repeat(64)} *DeepClub-0.2.0-source.tar.gz\n`
  )
  assert.equal(parsed.get('DeepClub-0.2.0-arm64.apk'), hash)
  assert.equal(parsed.get('DeepClub-0.2.0-source.tar.gz'), 'b'.repeat(64))
})

test('putObject signs SigV4 and streams APK + checksum to mock R2 endpoint', async () => {
  const payload = Buffer.from('signed-android-apk-content-0.2.0')
  const fixture = makeTempRelease('DeepClub-0.2.0-arm64.apk', payload)
  const received = []
  const server = createServer((req, res) => {
    const chunks = []
    req.on('data', (chunk) => chunks.push(chunk))
    req.on('end', () => {
      received.push({
        method: req.method,
        url: req.url,
        headers: req.headers,
        body: Buffer.concat(chunks),
      })
      res.writeHead(200)
      res.end()
    })
  })
  await new Promise((resolveListen) => server.listen(0, '127.0.0.1', resolveListen))
  const { port } = server.address()
  try {
    const plan = await planReleaseObjects({
      apkPath: fixture.apkPath,
      sha256sumsPath: fixture.sha256sumsPath,
    })
    const creds = readCredentials({
      R2_ACCOUNT_ID: '0123456789abcdef0123456789abcdef',
      R2_ACCESS_KEY_ID: 'ak-test',
      R2_SECRET_ACCESS_KEY: 'sk-test',
      R2_BUCKET: 'deepclub-desktop-downloads',
      R2_ENDPOINT: `http://127.0.0.1:${port}`,
    })
    for (const { object, hashes } of plan.planned) {
      const res = await putObject(creds, object, hashes)
      assert.equal(res.status, 200)
    }
    assert.equal(received.length, 2)
    assert.equal(
      received[0].url,
      '/deepclub-desktop-downloads/mobile/DeepClub-0.2.0-arm64.apk'
    )
    assert.equal(
      received[0].headers['content-type'],
      'application/vnd.android.package-archive'
    )
    assert.equal(
      received[0].headers['cache-control'],
      'public, max-age=31536000, immutable'
    )
    assert.equal(received[0].headers['x-amz-content-sha256'], fixture.sha256)
    assert.match(
      String(received[0].headers.authorization),
      /^AWS4-HMAC-SHA256 Credential=ak-test\/\d{8}\/auto\/s3\/aws4_request, /
    )
    assert.deepEqual(received[0].body, payload)
    assert.equal(
      received[1].url,
      '/deepclub-desktop-downloads/mobile/DeepClub-0.2.0-arm64.apk.sha256'
    )
    assert.equal(
      received[1].body.toString('utf8'),
      `${fixture.sha256}  DeepClub-0.2.0-arm64.apk\n`
    )
    const sig = signS3Request({
      method: 'PUT',
      path: '/b/k',
      headers: { host: '127.0.0.1', 'x-amz-date': '20261230T000000Z' },
      payloadHash: fixture.sha256,
      region: 'auto',
      accessKeyId: 'ak-test',
      secretAccessKey: 'sk-test',
      amzDate: '20261230T000000Z',
    })
    assert.match(sig, /^AWS4-HMAC-SHA256 Credential=ak-test\/20261230\/auto\/s3\/aws4_request, /)
  } finally {
    await new Promise((resolveClose) => server.close(resolveClose))
    rmSync(fixture.dir, { recursive: true, force: true })
  }
})
