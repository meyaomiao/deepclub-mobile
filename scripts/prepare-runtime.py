#!/usr/bin/env python3
"""Build the DeepClub runtime overlay from a checksum-pinned upstream runtime APK.

Only runtime assets, the four documented Termux libraries, and the checksum-pinned
MIT tawcroot launcher library are reused. No APK DEX, Flutter bundle, restricted
artwork or phone-control implementation is copied. The original runtime build
recipe remains in the reconstructed upstream source.
"""
from __future__ import annotations

import argparse
import hashlib
import io
import json
import lzma
from pathlib import Path, PurePosixPath
import shutil
import tarfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
PLUGIN_ROOT = "opt/dsh-go/deepclub-tools"
PATCH_PATH = "etc/dsh-app/dsh-web.patch.yml"
RUNTIME_INFO = "etc/dsh-app/runtime.json"
PRESET_PATCHES = {
    "opt/dsh/node_modules/@deepseek-ai/dsh-web-app/presets/standard.patch.yml": (
        "c218f397bd59dc25064388c06e0940d21d6bf303bb8e2575c23eda283fbb6a2a",
        "c69eb8bd97818b32a6a24e9428c89eafdbe73617e99ffd01d275dcbd56579cf5",
    ),
    "opt/dsh/node_modules/@deepseek-ai/dsh-web-app/presets/ptc.patch.yml": (
        "79beac32279a727eb87dff00d0711b0ab993bd2ce079a93c503144692b28f92a",
        "8b0ab284d6e8d3d5a111be26bc192c6fae71d2afa2e630f2d29edea31def7432",
    ),
    "opt/dsh/node_modules/@deepseek-ai/dsh-web-app/presets/cordis.patch.yml": (
        "43cdb2f654f0cc19da79da62cd3940215114b3ca298321ca6b1ec33aedccd3ca",
        "558e54f86e08b209b3411d09e81ea8af48ad0ec4affdefe51ba049e5e25661a2",
    ),
}
DSH_LLM_INDEX_PATH = "opt/dsh/node_modules/@deepseek-ai/dsh-llm/lib/index.js"
DSH_LLM_INDEX_DIGESTS = (
    "b0f972d9cec0a745b53d6923db80ddeb5a243681ffa8cd5473309ca7f9a2ae2c",
    "bb84731e19781217b77b6ae158fca28be4c8f2467c65a2cf9e124371ab4bebde",
)
DSH_LLM_PATCHES = (
    (
        "\tDISCOVERY_FAILED: {},\n",
        "\tDISCOVERY_FAILED: {},\n\tFORBIDDEN: {},\n",
    ),
    (
        "function isQuotaExceededError(detail) {\n"
        "\treturn /\\binsufficient[\\s_-]+(?:quota|balance|credits?)\\b/i.test(detail) || /\\b(?:quota|usage[\\s_-]+limit)[\\s_-]+(?:exceeded|exhausted|reached)\\b/i.test(detail) || /\\bexceed(?:ed|s)?[\\s_-]+(?:(?:your|the)[\\s_-]+)?(?:current[\\s_-]+)?quota\\b/i.test(detail) || /\\b(?:balance|credits?)[\\s_-]+(?:exhausted|depleted)\\b/i.test(detail) || /\\bout[\\s_-]+of[\\s_-]+(?:credits?|budget)\\b/i.test(detail);\n"
        "}",
        "function isQuotaExceededError(detail) {\n"
        "\treturn /\\binsufficient[\\s_-]+(?:(?:user|account|token|subscription|remaining)[\\s_-]+)?(?:quota|balance|credits?)\\b/i.test(detail) || /\\b(?:user|account|token|subscription)[\\s_-]+(?:remaining[\\s_-]+)?(?:quota|balance|credits?)\\s+(?:is\\s+)?(?:not\\s+enough|insufficient)\\b/i.test(detail) || /\\bpre[\\s_-]?consume(?:\\s+quota)?\\s+failed\\b/i.test(detail) || /\\b(?:quota|usage[\\s_-]+limit)[\\s_-]+(?:exceeded|exhausted|reached)\\b/i.test(detail) || /\\bexceed(?:ed|s)?[\\s_-]+(?:(?:your|the)[\\s_-]+)?(?:current[\\s_-]+)?quota\\b/i.test(detail) || /\\b(?:balance|credits?)[\\s_-]+(?:exhausted|depleted)\\b/i.test(detail) || /\\bout[\\s_-]+of[\\s_-]+(?:credits?|budget)\\b/i.test(detail) || /余额不足|额度不足|预扣费(?:额度)?失败|额度已用尽|配额已用尽/.test(detail);\n"
        "}",
    ),
)
PI_AI_INDEX_PATH = "opt/dsh/node_modules/@deepseek-ai/dsh-llm-pi-ai/lib/index.js"
PI_AI_INDEX_DIGESTS = (
    "b5e03d5094a0a6791cfbf934fb142d1689023b6defd7e9575f5966efc0dd4768",
    "7a5bbde0748fe88536868b63b4b9e27f323021fc05845f5e21cf9be1a60e944b",
)
PI_AI_ERROR_PATCHES = (
    (
        "function classifyPiAiError(message, status, rawStopReason) {\n"
        "\tconst statusSource = status === void 0 ? LEADING_HTTP_STATUS.exec(message)?.[0] ?? message : String(status);\n"
        '\tif (/\\b(?:401|403)\\b/.test(statusSource)) return "AUTH";\n'
        "\tif (isQuotaExceededError(message)) return QUOTA_EXCEEDED_CODE;\n",
        "const STRUCTURED_SERVER_KINDS = new Set([\n"
        '\t"api_error", "overloaded_error", "upstream_error", "server_error", "internal_error",\n'
        '\t"no_available_account", "update_data_error", "query_data_error",\n'
        '\t"internal", "unavailable", "deadline_exceeded", "data_loss"\n'
        "]);\n"
        'const STRUCTURED_AUTH_KINDS = new Set(["authentication_error", "invalid_api_key", "unauthenticated"]);\n'
        "const STRUCTURED_QUOTA_KINDS = new Set([\n"
        '\t"insufficient_quota", "insufficient_user_quota", "insufficient_token_quota",\n'
        '\t"insufficient_subscription_quota", "pre_consume_token_quota_failed", "quota_exceeded"\n'
        "]);\n"
        "const STRUCTURED_FORBIDDEN_KINDS = new Set([\n"
        '\t"permission_error", "permission_denied", "access_denied",\n'
        '\t"sale_model_forbidden", "sale_key_models_required", "sale_channel_override_forbidden"\n'
        "]);\n"
        'const STRUCTURED_RATE_LIMIT_KINDS = new Set(["rate_limit_error", "rate_limit_exceeded", "resource_exhausted"]);\n'
        'const STRUCTURED_INVALID_REQUEST_KINDS = new Set(["invalid_request_error", "invalid_argument", "failed_precondition", "out_of_range"]);\n'
        "function isKnownStructuredErrorKind(kind) {\n"
        "\treturn STRUCTURED_SERVER_KINDS.has(kind) || STRUCTURED_AUTH_KINDS.has(kind) || STRUCTURED_QUOTA_KINDS.has(kind) || STRUCTURED_FORBIDDEN_KINDS.has(kind) || STRUCTURED_RATE_LIMIT_KINDS.has(kind) || STRUCTURED_INVALID_REQUEST_KINDS.has(kind);\n"
        "}\n"
        "function readJsonString(text, start) {\n"
        '\tlet out = "", i = start + 1;\n'
        "\twhile (i < text.length) {\n"
        "\t\tconst ch = text.charAt(i);\n"
        '\t\tif (ch === "\\\\") {\n'
        "\t\t\tif (i + 1 >= text.length) return { value: out, end: text.length, closed: false };\n"
        "\t\t\tout += text.charAt(i + 1); i += 2; continue;\n"
        "\t\t}\n"
        '\t\tif (ch === "\\"") return { value: out, end: i + 1, closed: true };\n'
        "\t\tout += ch; i += 1;\n"
        "\t}\n"
        "\treturn { value: out, end: text.length, closed: false };\n"
        "}\n"
        "function scanTruncatedErrorJson(text) {\n"
        "\tconst result = {};\n"
        "\tlet i = 0, depth = 0, errorDepth = -1, expectingKey = false, pendingKey;\n"
        "\twhile (i < text.length) {\n"
        "\t\tconst ch = text.charAt(i);\n"
        '\t\tif (ch === " " || ch === "\\t" || ch === "\\n" || ch === "\\r") { i += 1; continue; }\n'
        '\t\tif (ch === "{") { depth += 1; if (pendingKey === "error" && depth === 2 && errorDepth === -1) errorDepth = 2; pendingKey = void 0; expectingKey = true; i += 1; continue; }\n'
        '\t\tif (ch === "}") { if (depth === errorDepth) errorDepth = -1; depth -= 1; if (depth === 0) break; pendingKey = void 0; expectingKey = false; i += 1; continue; }\n'
        '\t\tif (ch === ",") { pendingKey = void 0; expectingKey = true; i += 1; continue; }\n'
        '\t\tif (ch === ":") { expectingKey = false; i += 1; continue; }\n'
        '\t\tif (ch === "\\"") {\n'
        "\t\t\tconst str = readJsonString(text, i); i = str.end;\n"
        "\t\t\tif (expectingKey) { pendingKey = str.value; expectingKey = false; }\n"
        "\t\t\telse if (pendingKey !== void 0 && str.closed) {\n"
        "\t\t\t\tconst target = errorDepth !== -1 ? depth === errorDepth : depth === 1;\n"
        "\t\t\t\tif (target) {\n"
        '\t\t\t\t\tif (pendingKey === "type" && !(depth === 1 && str.value === "error")) result.type ??= str.value;\n'
        '\t\t\t\t\telse if (pendingKey === "code") { if (/^[45]\\d\\d$/.test(str.value)) result.httpStatus ??= Number(str.value); else result.code ??= str.value; }\n'
        '\t\t\t\t\telse if (pendingKey === "status") result.status ??= str.value;\n'
        "\t\t\t\t}\n"
        "\t\t\t\tpendingKey = void 0;\n"
        "\t\t\t} else pendingKey = void 0;\n"
        "\t\t\tcontinue;\n"
        "\t\t}\n"
        '\t\tif (pendingKey === "code" && !expectingKey && ch >= "0" && ch <= "9") {\n'
        '\t\t\tlet end = i; while (end < text.length && text.charAt(end) >= "0" && text.charAt(end) <= "9") end += 1;\n'
        "\t\t\tconst num = Number(text.slice(i, end));\n"
        "\t\t\tconst target = errorDepth !== -1 ? depth === errorDepth : depth === 1;\n"
        '\t\t\tif (target && text.charAt(end) !== "." && Number.isInteger(num) && num >= 400 && num <= 599) result.httpStatus ??= num;\n'
        "\t\t\tpendingKey = void 0; i = end; continue;\n"
        "\t\t}\n"
        '\t\tif (ch === "[") {\n'
        "\t\t\tlet arrDepth = 1; i += 1;\n"
        "\t\t\twhile (i < text.length && arrDepth > 0) {\n"
        "\t\t\t\tconst c = text.charAt(i);\n"
        '\t\t\t\tif (c === "\\"") { i = readJsonString(text, i).end; continue; }\n'
        '\t\t\t\tif (c === "[") arrDepth += 1; else if (c === "]") arrDepth -= 1;\n'
        "\t\t\t\ti += 1;\n"
        "\t\t\t}\n"
        "\t\t\tpendingKey = void 0; continue;\n"
        "\t\t}\n"
        "\t\tpendingKey = void 0; i += 1;\n"
        "\t}\n"
        "\treturn result;\n"
        "}\n"
        "function classifyPiAiError(message, status, rawStopReason) {\n"
        "\tlet httpStatus = status;\n"
        '\tlet normalized = message.trimStart().replace(/^Error:\\s*/i, "").trimStart();\n'
        "\tlet inBandType, inBandCode, inBandStatus;\n"
        "\tif (httpStatus === void 0) {\n"
        "\t\tconst gotNum = /^got\\s+status:\\s*([45]\\d\\d)\\b/i.exec(normalized);\n"
        "\t\tif (gotNum !== null) httpStatus = Number(gotNum[1]);\n"
        "\t\telse {\n"
        "\t\t\tconst gotJson = /^got\\s+status:\\s*([A-Z0-9_ ]*?)\\.\\s*(?=\\{)/i.exec(normalized);\n"
        "\t\t\tif (gotJson !== null) {\n"
        "\t\t\t\tconst label = gotJson[1]?.trim();\n"
        "\t\t\t\tif (label !== void 0 && /^[A-Z][A-Z0-9_]+$/.test(label)) inBandStatus = label;\n"
        "\t\t\t\tnormalized = normalized.slice(gotJson[0].length);\n"
        "\t\t\t} else {\n"
        "\t\t\t\tconst gotWord = /^got\\s+status:\\s*([A-Z][A-Z0-9_]+)\\b\\.?\\s*/i.exec(normalized);\n"
        "\t\t\t\tif (gotWord !== null) { inBandStatus = gotWord[1]; normalized = normalized.slice(gotWord[0].length); }\n"
        "\t\t\t}\n"
        "\t\t}\n"
        "\t}\n"
        "\tif (httpStatus === void 0) {\n"
        "\t\tconst leading = /^(?:HTTP(?:\\/\\d(?:\\.\\d)?)?\\s+)?([45]\\d\\d)\\b/i.exec(normalized);\n"
        "\t\tif (leading !== null) httpStatus = Number(leading[1]);\n"
        "\t\telse if (/^Error\\s+Code\\s+([45]\\d\\d)\\b/i.test(normalized)) {\n"
        "\t\t\tconst errNum = /^Error\\s+Code\\s+([45]\\d\\d)\\b/i.exec(normalized);\n"
        "\t\t\tif (errNum !== null) httpStatus = Number(errNum[1]);\n"
        '\t\t} else if (normalized.startsWith("{")) {\n'
        "\t\t\ttry {\n"
        "\t\t\t\tconst parsed = JSON.parse(normalized);\n"
        "\t\t\t\tconst rawErr = parsed?.error;\n"
        '\t\t\t\tconst errObj = rawErr !== null && typeof rawErr === "object" && !Array.isArray(rawErr) ? rawErr : parsed;\n'
        "\t\t\t\tconst parsedCode = errObj?.code;\n"
        '\t\t\t\tif (typeof parsedCode === "number" && Number.isInteger(parsedCode) && parsedCode >= 400 && parsedCode <= 599) httpStatus = parsedCode;\n'
        '\t\t\t\telse if (typeof parsedCode === "string" && /^[45]\\d\\d$/.test(parsedCode)) httpStatus = Number(parsedCode);\n'
        '\t\t\t\telse if (typeof parsedCode === "string") inBandCode = parsedCode;\n'
        '\t\t\t\tif (typeof errObj?.type === "string" && !(errObj === parsed && errObj.type === "error")) inBandType = errObj.type;\n'
        '\t\t\t\tif (typeof errObj?.status === "string") inBandStatus ??= errObj.status;\n'
        "\t\t\t} catch {\n"
        "\t\t\t\tconst scanned = scanTruncatedErrorJson(normalized);\n"
        "\t\t\t\tif (scanned.httpStatus !== void 0) httpStatus = scanned.httpStatus;\n"
        "\t\t\t\tif (scanned.type !== void 0) inBandType = scanned.type;\n"
        "\t\t\t\tif (scanned.code !== void 0) inBandCode = scanned.code;\n"
        "\t\t\t\tif (scanned.status !== void 0) inBandStatus ??= scanned.status;\n"
        "\t\t\t}\n"
        "\t\t} else {\n"
        "\t\t\tconst prefixKind = /^(?:Error\\s+Code\\s+)?([a-z][a-z0-9_]+)\\s*:/i.exec(normalized);\n"
        "\t\t\tconst candidate = prefixKind?.[1]?.toLowerCase();\n"
        "\t\t\tif (candidate !== void 0 && isKnownStructuredErrorKind(candidate)) inBandCode = candidate;\n"
        "\t\t\telse {\n"
        "\t\t\t\tconst apiErr = /^[^\\n{]*?\\bAPI\\s+error\\s*\\(([45]\\d\\d)\\)\\s*:/i.exec(normalized);\n"
        "\t\t\t\tif (apiErr !== null) httpStatus = Number(apiErr[1]);\n"
        "\t\t\t}\n"
        "\t\t}\n"
        "\t}\n"
        "\tif (httpStatus !== void 0) {\n"
        '\t\tif (httpStatus >= 500 && httpStatus <= 599) return "SERVER";\n'
        '\t\tif (httpStatus === 401) return "AUTH";\n'
        "\t\tif (httpStatus === 402 || isQuotaExceededError(message)) return QUOTA_EXCEEDED_CODE;\n"
        '\t\tif (httpStatus === 403) return "FORBIDDEN";\n'
        "\t} else {\n"
        '\t\tif (/upstream.?sse.?stream.?failed/i.test(message)) return "TRANSPORT";\n'
        "\t\tconst kinds = [inBandType, inBandCode, inBandStatus].filter((k) => k !== void 0 && k.length > 0).map((k) => k.toLowerCase());\n"
        '\t\tif (kinds.some((k) => STRUCTURED_SERVER_KINDS.has(k)) || inBandStatus?.toLowerCase() === "unknown") return "SERVER";\n'
        '\t\tif (kinds.some((k) => STRUCTURED_AUTH_KINDS.has(k))) return "AUTH";\n'
        "\t\tif (kinds.some((k) => STRUCTURED_QUOTA_KINDS.has(k)) || isQuotaExceededError(message)) return QUOTA_EXCEEDED_CODE;\n"
        '\t\tif (kinds.some((k) => STRUCTURED_FORBIDDEN_KINDS.has(k))) return "FORBIDDEN";\n'
        '\t\tif (kinds.some((k) => STRUCTURED_RATE_LIMIT_KINDS.has(k))) return "RATE_LIMIT";\n'
        '\t\tif (kinds.some((k) => STRUCTURED_INVALID_REQUEST_KINDS.has(k))) return "INVALID_REQUEST";\n'
        "\t}\n"
        "\tconst statusSource = httpStatus !== void 0 ? String(httpStatus) : LEADING_HTTP_STATUS.exec(normalized)?.[0] ?? message;\n"
        "\tif (httpStatus === void 0) {\n"
        '\t\tif (/\\b401\\b/.test(statusSource)) return "AUTH";\n'
        "\t\tif (/\\b402\\b/.test(statusSource)) return QUOTA_EXCEEDED_CODE;\n"
        '\t\tif (/\\b403\\b/.test(statusSource)) return "FORBIDDEN";\n'
        "\t}\n",
    ),
    (
        'throw new LlmError(`${url} answered ${response.status}${response.status === 401 || response.status === 403 ? "; check the API key" : ""}`, "DISCOVERY_FAILED");',
        'throw new LlmError(`${url} answered ${response.status}${response.status === 401 ? "; check the API key" : ""}`, "DISCOVERY_FAILED");',
    ),
)
WEB_TOOL_BLOCK = (
    "          - id: tool-web\n"
    "            name: '@deepseek-ai/dsh-tool-web'\n"
    "            config:\n"
    "              fetch: true\n"
    "              searchTimeoutMs: 60000\n"
)


class HashingWriter:
    def __init__(self, stream):
        self.stream = stream
        self.digest = hashlib.sha256()
        self.size = 0

    def write(self, data):
        self.digest.update(data)
        self.size += len(data)
        return self.stream.write(data)

    def flush(self):
        self.stream.flush()


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def safe_output(root: Path, relative: str) -> Path:
    path = root / relative
    if not path.resolve().is_relative_to(root.resolve()):
        raise SystemExit(f"Output escapes build directory: {relative}")
    path.parent.mkdir(parents=True, exist_ok=True)
    return path


def add_file(archive, name, data, epoch, mode=0o644):
    info = tarfile.TarInfo(name)
    info.uid = info.gid = 0
    info.uname = info.gname = "root"
    info.mtime, info.mode, info.size = epoch, mode, len(data)
    archive.addfile(info, io.BytesIO(data))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", required=True, type=Path)
    parser.add_argument("--apk", required=True, type=Path)
    args = parser.parse_args()
    checkout, apk = args.checkout.resolve(), args.apk.resolve()
    lock = json.loads((ROOT / "upstream.lock.json").read_text())
    source = lock["runtimeSource"]
    if apk.stat().st_size != source["bytes"] or sha256(apk) != source["sha256"]:
        raise SystemExit("Upstream APK does not match the pinned SHA-256 and length.")
    plugin = checkout / "runtime/deepclub-tools"
    if not (plugin / "src/index.js").is_file():
        raise SystemExit("Prepare the source adaptation before preparing its runtime.")
    files = sorted(path for path in plugin.rglob("*") if path.is_file()
                   and not any(part in {"node_modules", "test"} for part in path.relative_to(plugin).parts))
    if any(path.is_symlink() for path in files):
        raise SystemExit("Unexpected symlink in plugin source files.")
    revision = hashlib.sha256()
    revision.update(Path(__file__).read_bytes())
    revision.update((ROOT / "upstream.lock.json").read_bytes())
    for path in files:
        revision.update(str(path.relative_to(plugin)).encode())
        revision.update(path.read_bytes())
    version = "deepclub-1-" + revision.hexdigest()[:12]
    preset_evidence = {name: {"before_sha256": pair[0], "sha256": pair[1]} for name, pair in PRESET_PATCHES.items()}
    piai_evidence = {
        DSH_LLM_INDEX_PATH: {"before_sha256": DSH_LLM_INDEX_DIGESTS[0], "sha256": DSH_LLM_INDEX_DIGESTS[1]},
        PI_AI_INDEX_PATH: {"before_sha256": PI_AI_INDEX_DIGESTS[0], "sha256": PI_AI_INDEX_DIGESTS[1]},
    }
    target = checkout / "runtime/out" / source["abi"]
    target.mkdir(parents=True, exist_ok=True)
    cache = ROOT / ".cache"
    cache.mkdir(exist_ok=True)
    original = cache / "upstream-rootfs-arm64-v8a.tar.xz"

    with zipfile.ZipFile(apk) as bundle:
        manifest = json.loads(bundle.read("assets/runtime/manifest.json"))
        if manifest["schema"] != 1 or manifest["abi"] != "arm64-v8a" or manifest["dshVersion"] != lock["dsh"]:
            raise SystemExit("Unsupported pinned runtime contract.")
        rootfs_name = manifest["rootfs"]
        if rootfs_name != "rootfs-arm64-v8a.tar.xz":
            raise SystemExit("Unexpected upstream runtime archive name.")
        if not original.exists() or sha256(original) != manifest["rootfsSha256"]:
            with bundle.open("assets/runtime/" + rootfs_name) as src, original.open("wb") as dst:
                shutil.copyfileobj(src, dst)
        if sha256(original) != manifest["rootfsSha256"]:
            raise SystemExit("The extracted rootfs checksum is invalid.")
        for library, metadata in manifest["jniLibs"].items():
            if library not in {"libproot.so", "libproot-loader.so", "libtalloc.so", "libandroid-shmem.so"}:
                raise SystemExit("Unexpected native runtime library.")
            content = bundle.read(f"lib/arm64-v8a/{library}")
            if hashlib.sha256(content).hexdigest() != metadata["sha256"]:
                raise SystemExit(f"Native library checksum mismatch: {library}")
            output = safe_output(target, f"jniLibs/arm64-v8a/{library}")
            output.write_bytes(content)
            output.chmod(0o755)
        tawc = source["tawcroot"]
        tawc_content = bundle.read(tawc["path"])
        tawc_sha256 = hashlib.sha256(tawc_content).hexdigest()
        if len(tawc_content) != tawc["bytes"] or tawc_sha256 != tawc["sha256"]:
            raise SystemExit(f"Pinned tawcroot library checksum mismatch: {tawc['path']}")
        tawc_target = checkout / "runtime/out-tawcroot"
        tawc_output = safe_output(tawc_target, f"jniLibs/{source['abi']}/libtawcroot.so")
        tawc_output.write_bytes(tawc_content)
        tawc_output.chmod(0o755)
        safe_output(tawc_target, "manifest.json").write_text(json.dumps({
            "schema": 2,
            "sourceApkSha256": source["sha256"],
            "license": tawc["license"],
            "artifacts": [{
                "abi": source["abi"],
                "path": f"jniLibs/{source['abi']}/libtawcroot.so",
                "bytes": len(tawc_content),
                "sha256": tawc_sha256,
            }],
        }, indent=2, sort_keys=True) + "\n")
        for name in bundle.namelist():
            if name.startswith("assets/runtime/licenses/") and not name.endswith("/"):
                if ".." in PurePosixPath(name).parts:
                    raise SystemExit("Unsafe runtime license path.")
                safe_output(target, name).write_bytes(bundle.read(name))

    # Keep the app bridge and plugin-manager fallback registries, but omit companion
    # presets. Providers and tools get their mutable catalog from account sync, never
    # from this static patch.
    patch = """# DeepClub Android runtime; generated from the reviewed adaptation.
- id: plugin-manager
  config:
    fallbackRegistries:
      - https://registry.npmmirror.com/
      - https://registry.npmjs.org/
- id: llm-deepseek-account
  disabled: true
- id: llm-deepseek
  disabled: true
- id: session-log-deepseek
  disabled: true
- id: plugin-market
  disabled: true
- id: tool-plugin-market
  disabled: true
- id: tool-web
  config:
    search: false
    fetch: true
- id: web-search-deepseek
  disabled: true
- id: web-deepseek-api
  disabled: true
- id: session-telemetry-otel
  disabled: true
- id: dsh-media
  disabled: true
- insert:
    - id: dsh-go-bridge
      name: /opt/dsh-go/dsh-go-bridge/lib/index.js
# deepclub-tools is registered by native bootstrap in the writable web profile.
# A CLI-layer insert would prevent settings/mutate from updating its catalog.
""".encode()
    output = safe_output(target, "assets/runtime/" + rootfs_name)
    epoch = manifest.get("build", {}).get("sourceDateEpoch", 1767225600)
    counts = {"dir": 0, "file": 0, "symlink": 0}
    uncompressed = 0
    found = set()
    with lzma.open(output, "wb", preset=6) as compressed:
        writer = HashingWriter(compressed)
        with tarfile.open(original, "r|xz") as incoming, tarfile.open(fileobj=writer, mode="w|", format=tarfile.GNU_FORMAT) as outgoing:
            for entry in incoming:
                path = PurePosixPath(entry.name)
                if path.is_absolute() or ".." in path.parts:
                    raise SystemExit("Unsafe path in pinned runtime archive.")
                if entry.name == PLUGIN_ROOT or entry.name.startswith(PLUGIN_ROOT + "/"):
                    raise SystemExit("Pinned runtime unexpectedly contains DeepClub tools.")
                if entry.isfile():
                    counts["file"] += 1
                    stream = incoming.extractfile(entry)
                    if entry.name == PATCH_PATH:
                        add_file(outgoing, entry.name, patch, epoch)
                        uncompressed += len(patch)
                        found.add(PATCH_PATH)
                    elif entry.name == RUNTIME_INFO:
                        info = json.load(stream)
                        info["runtimeVersion"] = version
                        info["deepclub"] = {
                            "sourceAPK": source["sha256"],
                            "overlayRevision": revision.hexdigest(),
                            "presetPatches": preset_evidence,
                            "piAiPatches": piai_evidence,
                            "tawcroot": {"bytes": tawc["bytes"], "sha256": tawc_sha256},
                        }
                        content = (json.dumps(info, indent=2, sort_keys=True) + "\n").encode()
                        add_file(outgoing, entry.name, content, epoch)
                        uncompressed += len(content)
                        found.add(RUNTIME_INFO)
                    elif entry.name in PRESET_PATCHES:
                        content = stream.read()
                        before, after = PRESET_PATCHES[entry.name]
                        if hashlib.sha256(content).hexdigest() != before:
                            raise SystemExit(f"Pinned preset changed: {entry.name}")
                        text = content.decode("utf-8")
                        if text.count(WEB_TOOL_BLOCK) != 1:
                            raise SystemExit(f"Expected exactly one web-tool block: {entry.name}")
                        replacement = WEB_TOOL_BLOCK.replace("              fetch: true\n", "              fetch: true\n              search: false\n")
                        content = text.replace(WEB_TOOL_BLOCK, replacement).encode("utf-8")
                        if hashlib.sha256(content).hexdigest() != after:
                            raise SystemExit(f"Preset adaptation digest mismatch: {entry.name}")
                        add_file(outgoing, entry.name, content, epoch)
                        uncompressed += len(content)
                        found.add(entry.name)
                    elif entry.name == DSH_LLM_INDEX_PATH:
                        content = stream.read()
                        before, after = DSH_LLM_INDEX_DIGESTS
                        if hashlib.sha256(content).hexdigest() != before:
                            raise SystemExit(f"Pinned dsh-llm module changed: {entry.name}")
                        text = content.decode("utf-8")
                        for old, new in DSH_LLM_PATCHES:
                            if text.count(old) != 1:
                                raise SystemExit(f"Expected exact single match in {entry.name}: {old[:40]!r}")
                            text = text.replace(old, new, 1)
                        content = text.encode("utf-8")
                        if hashlib.sha256(content).hexdigest() != after:
                            raise SystemExit(f"dsh-llm adaptation digest mismatch: {entry.name}")
                        add_file(outgoing, entry.name, content, epoch)
                        uncompressed += len(content)
                        found.add(entry.name)
                    elif entry.name == PI_AI_INDEX_PATH:
                        content = stream.read()
                        before, after = PI_AI_INDEX_DIGESTS
                        if hashlib.sha256(content).hexdigest() != before:
                            raise SystemExit(f"Pinned pi-ai adapter changed: {entry.name}")
                        text = content.decode("utf-8")
                        for old, new in PI_AI_ERROR_PATCHES:
                            if text.count(old) != 1:
                                raise SystemExit(f"Expected exact single match in {entry.name}: {old[:40]!r}")
                            text = text.replace(old, new, 1)
                        content = text.encode("utf-8")
                        if hashlib.sha256(content).hexdigest() != after:
                            raise SystemExit(f"pi-ai adaptation digest mismatch: {entry.name}")
                        add_file(outgoing, entry.name, content, epoch)
                        uncompressed += len(content)
                        found.add(entry.name)
                    else:
                        outgoing.addfile(entry, stream)
                        uncompressed += entry.size
                elif entry.isdir():
                    counts["dir"] += 1
                    outgoing.addfile(entry)
                elif entry.issym():
                    counts["symlink"] += 1
                    outgoing.addfile(entry)
                else:
                    raise SystemExit("Unexpected special entry in pinned runtime.")
            if found != {PATCH_PATH, RUNTIME_INFO, DSH_LLM_INDEX_PATH, PI_AI_INDEX_PATH, *PRESET_PATCHES}:
                raise SystemExit("Pinned runtime overlay, dsh-llm, pi-ai adapter and preset inputs were not found.")
            directories = {PLUGIN_ROOT}
            for path in files:
                parent = PurePosixPath(PLUGIN_ROOT, path.relative_to(plugin).as_posix()).parent
                while str(parent).startswith(PLUGIN_ROOT):
                    directories.add(str(parent))
                    parent = parent.parent
            for directory in sorted(directories, key=lambda value: value.split("/")):
                info = tarfile.TarInfo(directory)
                info.type, info.mode, info.mtime = tarfile.DIRTYPE, 0o755, epoch
                info.uid = info.gid = 0
                outgoing.addfile(info)
                counts["dir"] += 1
            for path in files:
                content = path.read_bytes()
                add_file(outgoing, PLUGIN_ROOT + "/" + path.relative_to(plugin).as_posix(), content, epoch)
                counts["file"] += 1
                uncompressed += len(content)
            info = tarfile.TarInfo(PLUGIN_ROOT + "/node_modules")
            info.type, info.mode, info.mtime = tarfile.SYMTYPE, 0o777, epoch
            info.linkname = "../../dsh/node_modules"
            outgoing.addfile(info)
            counts["symlink"] += 1
    manifest.update(runtimeVersion=version, rootfsSha256=sha256(output), rootfsBytes=output.stat().st_size,
                    tarBytes=writer.size, tarSha256=writer.digest.hexdigest(), uncompressedBytes=uncompressed, entries=counts)
    manifest["deepclub"] = {
        "sourceAPK": source["sha256"],
        "overlayRevision": revision.hexdigest(),
        "presetPatches": preset_evidence,
        "piAiPatches": piai_evidence,
        "tawcroot": {"bytes": tawc["bytes"], "sha256": tawc_sha256},
    }
    manifest["archiveNotes"] += "; DeepClub tools appended with explicit parent directories"
    safe_output(target, "assets/runtime/manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Prepared {version}: {output} sha256={manifest['rootfsSha256']}")


if __name__ == "__main__":
    main()
