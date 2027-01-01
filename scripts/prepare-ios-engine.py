#!/usr/bin/env python3
"""Prepare and specialize the DeepClub iOS NodeMobile runtime archive.

Takes the verified upstream iOS runtime archive produced by
`tooling/ios/prepare-engine.sh` and applies the exact DeepClub mobile overlay:
  1. Injects pure-JS `runtime/deepclub-tools` at
     `node_modules/@deepclub/dsh-mobile-tools/` (no native binaries).
  2. Patches the 3 pinned preset files (`standard.patch.yml`, `ptc.patch.yml`,
     `cordis.patch.yml`) to disable upstream DeepSeek web search while keeping
     web fetch enabled.
  3. Patches `@deepseek-ai/dsh-llm/lib/index.js` and
     `@deepseek-ai/dsh-llm-pi-ai/lib/index.js` for HTTP 402/403 and bilingual
     quota exhaustion classification.
  4. Recomputes `manifest.json` digests + `runtimeVersion` and writes a strict
     ZIP32 archive verified by `RuntimeArchive` round-trip checks.
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
PLUGIN_TARGET = "node_modules/@deepclub/dsh-mobile-tools"

# Import exact pinned patch constants from prepare-runtime.py so Android & iOS
# stay 100% aligned with zero drift.
_rt_spec = importlib.util.spec_from_file_location("prepare_runtime", ROOT / "scripts/prepare-runtime.py")
_rt = importlib.util.module_from_spec(_rt_spec)
_rt_spec.loader.exec_module(_rt)

IOS_PRESET_PATCHES = {
    path.removeprefix("opt/dsh/"): digests
    for path, digests in _rt.PRESET_PATCHES.items()
}
IOS_DSH_LLM_PATH = _rt.DSH_LLM_INDEX_PATH.removeprefix("opt/dsh/")
IOS_PI_AI_PATH = _rt.PI_AI_INDEX_PATH.removeprefix("opt/dsh/")


def _patch_preset(name: str, data: bytes) -> bytes:
    before, after = IOS_PRESET_PATCHES[name]
    actual = hashlib.sha256(data).hexdigest()
    if actual == after:
        return data
    if actual != before:
        raise SystemExit(f"Pinned iOS preset changed unexpectedly: {name} ({actual})")
    text = data.decode("utf-8")
    if text.count(_rt.WEB_TOOL_BLOCK) != 1:
        raise SystemExit(f"Expected exactly one tool-web block in {name}")
    replacement = _rt.WEB_TOOL_BLOCK.replace(
        "              fetch: true\n",
        "              fetch: true\n              search: false\n",
    )
    out = text.replace(_rt.WEB_TOOL_BLOCK, replacement, 1).encode("utf-8")
    if hashlib.sha256(out).hexdigest() != after:
        raise SystemExit(f"iOS preset adaptation digest mismatch: {name}")
    return out


def _patch_dsh_llm(data: bytes) -> bytes:
    before, after = _rt.DSH_LLM_INDEX_DIGESTS
    actual = hashlib.sha256(data).hexdigest()
    if actual == after:
        return data
    if actual != before:
        raise SystemExit(f"Pinned iOS dsh-llm changed unexpectedly: {actual}")
    text = data.decode("utf-8")
    for old, new in _rt.DSH_LLM_PATCHES:
        if text.count(old) != 1:
            raise SystemExit(f"Expected single match in dsh-llm: {old[:40]!r}")
        text = text.replace(old, new, 1)
    out = text.encode("utf-8")
    if hashlib.sha256(out).hexdigest() != after:
        raise SystemExit("iOS dsh-llm adaptation digest mismatch")
    return out


def _patch_pi_ai(data: bytes) -> bytes:
    text = data.decode("utf-8")
    if "STRUCTURED_QUOTA_KINDS" in text and "sale_model_forbidden" in text:
        return data
    for old, new in _rt.PI_AI_ERROR_PATCHES:
        if text.count(old) != 1:
            raise SystemExit(f"Expected single match in dsh-llm-pi-ai: {old[:48]!r}")
        text = text.replace(old, new, 1)
    return text.encode("utf-8")


def _load_composer(checkout: Path):
    spec = importlib.util.spec_from_file_location(
        "shared_composition",
        checkout / "runtime/ohos/package/compose-runtime.py",
    )
    composer = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(composer)
    return composer


def patch_ios_runtime(checkout: Path, verify_node: Path | None = None) -> dict:
    engine_dir = checkout / "app/ios/Engine"
    runtime_zip = engine_dir / "runtime.zip"
    if not runtime_zip.is_file() or not (engine_dir / ".ready").is_file():
        raise SystemExit(f"Prepared iOS engine missing at {engine_dir}; run tooling/ios/prepare-engine.sh first.")

    plugin_dir = checkout / "runtime/deepclub-tools"
    if not (plugin_dir / "src/index.js").is_file():
        raise SystemExit(f"DeepClub tools plugin missing at {plugin_dir}; run scripts/prepare.py first.")

    plugin_files = sorted(
        path
        for path in plugin_dir.rglob("*")
        if path.is_file()
        and not any(part in {"node_modules", "test"} for part in path.relative_to(plugin_dir).parts)
        and not path.name.startswith("._")
    )
    if any(path.is_symlink() for path in plugin_files):
        raise SystemExit("Unexpected symlink in runtime/deepclub-tools.")
    for path in plugin_files:
        suffix = path.suffix.lower()
        if suffix in {".node", ".so", ".dylib"}:
            raise SystemExit(f"Native binary forbidden in iOS writable runtime payload: {path}")

    composer = _load_composer(checkout)

    with tempfile.TemporaryDirectory(prefix=".deepclub-ios-runtime-", dir=engine_dir) as tmp:
        stage = Path(tmp)
        tree = stage / "expanded"
        tree.mkdir(parents=True)

        with zipfile.ZipFile(runtime_zip, "r") as zin:
            manifest = json.loads(zin.read("manifest.json"))
            entries = {row["path"]: row for row in manifest["files"]}
            for member in zin.infolist():
                if member.filename == "manifest.json":
                    continue
                if not member.filename.startswith("files/"):
                    raise SystemExit(f"Unexpected member in iOS runtime.zip: {member.filename}")
                rel = member.filename.removeprefix("files/")
                dest = tree / "files" / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(zin.read(member.filename))

        # 1. Inject pure-JS @deepclub/dsh-mobile-tools package
        injected_count = 0
        for src in plugin_files:
            rel_inside = src.relative_to(plugin_dir).as_posix()
            rel_path = f"{PLUGIN_TARGET}/{rel_inside}"
            data = src.read_bytes()
            dest = tree / "files" / rel_path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
            row = {"path": rel_path, "size": len(data), "sha256": composer.digest(data)}
            if rel_path in entries:
                entries[rel_path].update(row)
            else:
                entries[rel_path] = row
                manifest["files"].append(row)
            injected_count += 1

        # 2. Patch the 3 search presets
        for preset_path in IOS_PRESET_PATCHES:
            target_file = tree / "files" / preset_path
            if not target_file.is_file():
                raise SystemExit(f"Missing preset in iOS runtime: {preset_path}")
            patched = _patch_preset(preset_path, target_file.read_bytes())
            target_file.write_bytes(patched)
            entries[preset_path]["size"] = len(patched)
            entries[preset_path]["sha256"] = composer.digest(patched)

        # 3. Patch dsh-llm and dsh-llm-pi-ai error classification
        llm_file = tree / "files" / IOS_DSH_LLM_PATH
        llm_patched = _patch_dsh_llm(llm_file.read_bytes())
        llm_file.write_bytes(llm_patched)
        entries[IOS_DSH_LLM_PATH]["size"] = len(llm_patched)
        entries[IOS_DSH_LLM_PATH]["sha256"] = composer.digest(llm_patched)

        piai_file = tree / "files" / IOS_PI_AI_PATH
        piai_patched = _patch_pi_ai(piai_file.read_bytes())
        piai_file.write_bytes(piai_patched)
        entries[IOS_PI_AI_PATH]["size"] = len(piai_patched)
        entries[IOS_PI_AI_PATH]["sha256"] = composer.digest(piai_patched)

        # 4. Verify ESM resolution of injected @deepclub/dsh-mobile-tools with host Node 24
        if verify_node and verify_node.is_file():
            entry_js = (tree / "files" / PLUGIN_TARGET / "src/index.js").resolve()
            probe = (
                f"const m = await import({json.dumps(entry_js.as_uri())});"
                "if (m.name !== 'deepclub-tools' || typeof m.apply !== 'function') {"
                "  throw new Error('Unexpected deepclub-tools module shape');"
                "}"
                "console.log('ESM_VERIFY_OK:' + m.name + ':' + (m.inject || []).join(','));"
            )
            res = subprocess.run(
                [str(verify_node), "--input-type=module", "-e", probe],
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode != 0 or "ESM_VERIFY_OK:deepclub-tools:" not in res.stdout:
                raise SystemExit(
                    f"Node ESM verification failed for iOS deepclub-tools:\nSTDOUT: {res.stdout}\nSTDERR: {res.stderr}"
                )

        # 5. Recompute deterministic manifest + runtimeVersion + ZIP32 archive
        manifest["files"].sort(key=lambda item: item["path"])
        identity = composer.digest(
            composer.json_bytes(
                {
                    "target": "ios-deepclub",
                    "dsh": manifest["dshVersion"],
                    "node": manifest["nodeVersion"],
                    "files": manifest["files"],
                }
            )
        )
        manifest["runtimeVersion"] = "ios-deepclub-" + identity[:24]
        (tree / "manifest.json").write_bytes(composer.json_bytes(manifest))

        out_zip = stage / "runtime.zip"
        archive_report = composer.write_runtime_archive(tree, out_zip)
        out_zip.replace(runtime_zip)

        summary = {
            "runtimeVersion": manifest["runtimeVersion"],
            "dshVersion": manifest["dshVersion"],
            "nodeVersion": manifest["nodeVersion"],
            "injectedPluginFiles": injected_count,
            "totalFiles": len(manifest["files"]),
            "archive": archive_report,
        }
        (engine_dir / "deepclub-ios-runtime.json").write_text(
            json.dumps(summary, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        return summary


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, default=ROOT / ".work/dsh-go")
    parser.add_argument(
        "--run-upstream",
        action="store_true",
        help="Run tooling/ios/prepare-engine.sh first if app/ios/Engine/.ready is absent.",
    )
    parser.add_argument(
        "--verify-node",
        type=Path,
        default=Path.home() / "Library/Caches/dsh-ios-engine/node-v24.22.1-darwin-arm64/bin/node",
        help="Optional host Node binary to verify ESM loading of @deepclub/dsh-mobile-tools.",
    )
    args = parser.parse_args()
    checkout = args.checkout.resolve()
    if args.run_upstream and not (checkout / "app/ios/Engine/.ready").is_file():
        env = os.environ.copy()
        env.setdefault("PYTHON", sys.executable)
        subprocess.run(["bash", str(checkout / "tooling/ios/prepare-engine.sh")], cwd=checkout, env=env, check=True)
    verify_node = args.verify_node if args.verify_node and args.verify_node.is_file() else None
    summary = patch_ios_runtime(checkout, verify_node=verify_node)
    print(json.dumps(summary, sort_keys=True))


if __name__ == "__main__":
    main()
