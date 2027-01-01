# DeepClub mobile tools

[中文](README.md)

A directly loadable ESM plugin for DSH `0.2.2-rc.1` and Node 22.19+. The device's authenticated agent-config is the sole source of model inventory, endpoints and specifications. There is no model-name inference, model probing or manual API-key setup.

## Packaging and settings

Copy `src/`, `package.json`, `cordis.patch.yml` and the documentation/license into `/opt/dsh-go/deepclub-tools/`. This path belongs to the existing `/opt/dsh-go` engine upgrade transaction. Link its dependencies to the existing runtime:

```sh
ln -s /opt/dsh/node_modules /opt/dsh-go/deepclub-tools/node_modules
```

The plugin registration must belong to the profile. Before a normal Android engine launch, idempotently merge this single insertion into the guest `$DSH_HOME/profiles/web/cordis.patch.yml` (`/root/.dsh/profiles/web/cordis.patch.yml` on the local runtime). Place it before existing `deepclub-tools` configuration overrides and preserve the catalog and other settings:

```yaml
- insert:
    - id: deepclub-tools
      name: file:///opt/dsh-go/deepclub-tools/src/index.js
```

**Do not insert this plugin through a CLI `--patch`**, including passing this package's `cordis.patch.yml` to `dsh web --patch`. DSH applies bundle, profile, home and CLI patches in that order. A plugin inserted last by the CLI cannot receive an earlier profile configuration override, so `settings/mutate` rejects it with `Configuration for "deepclub-tools" is overridden by a home patch or command-line overlay`. Remove the old CLI insertion during migration; inserting the same ID in both layers creates duplicates.

On first launch, the profile patch can be created before the profile exists. DSH then initializes the official `web` profile and preserves the existing patch. Existing installations also need this registration check before normal startup: seeding only the rootfs is insufficient because engine upgrades preserve `/root` user data. Repeated launches should retain the correct existing registration and settings.

The package manifest still declares `dsh.bundle.patch` pointing to `cordis.patch.yml`. A profile may load it as a bundle layer, which precedes the writable profile settings layer and supports normal settings writes. Do not also insert that ID into the profile patch when using bundle registration. Android currently uses the profile patch registration described above.

The required services are `credentials`, `tools`, `fs`, `workingDirectory`, `sandboxPolicy`, `jobs`, `approval` and `systemPrompt`. The service exported by `dsh-user-approval` is named `approval`. Keep `dsh-tool-jobs` in the agent composition: an unavailable job controller rejects video creation before any paid POST.

The Schemastery `Config` has one volatile field, `catalog`. The settings namespace is the patch entry ID `deepclub-tools`. Write `{catalog: <complete agent-config>}` through `settings/mutate`; obtain `DEEPCLUB_API_KEY` through credentials, never through Config. On logout, clear catalog to `{models:[],tools:{}}` before removing the key. An empty `{}` is safe too.

The profile registration must also use the canonical `file:///` URL. Loader normalizes absolute paths to URLs; using that same name from the start lets ConfigEditor's generated override match the original entry. Both the canonical URL and registration in the correct profile layer are required.

Catalog and credential events immediately retire old registrations and task access. Execution, HTTP requests, file output and result retrieval additionally revalidate authorization and credentials. The production API origin is fixed to `https://deepclub.net`. Trusted in-process tests may inject `installDeepclubTools(ctx, config, {loopbackBaseURL: 'http://127.0.0.1:PORT'})`. The Android debug launcher may also set the engine environment variable `DEEPCLUB_TEST_ORIGIN=http://10.0.2.2:18453`. Only HTTP origins on `127.0.0.1`, `[::1]` or the emulator host `10.0.2.2` are accepted, without credentials, paths, queries or fragments. The catalog base must equal the production site or this exact injected origin. Config and tool arguments expose no test switch; production launch leaves the environment variable unset.

## Tools and approval

- `deepclub_list_media_models`: local read-only, zero-cost lookup of currently authorized image, edit, video and embedding models with their full specification tables; avoids inlining tens of kilobytes of media specs into every chat turn and keeps tool schemas cache-stable.
- `deepclub_list_media_images`: local read-only listing of uploaded mobile photo attachments (`sha256:...`) and previously generated DeepClub image paths in the current session.
- `deepclub_generate_image`: the intersection of `tools.image_generation`, authorized image models and `/v1/images/generations`; defaults to the preferred authorized model and specification when omitted.
- `deepclub_edit_image`: `image_editing` and `/v1/images/edits`, supporting mobile photo attachments, session-generated images and workspace paths.
- `deepclub_generate_video`: `video`, selecting `/v1/videos` multipart or `/v1/video/generations` JSON from `media.video_protocol`. It acquires a real session-owned DSH job before the single submission, polls with GET, downloads the result, and persists a non-secret recovery record.
- `deepclub_get_result`: retrieves that session's job status and media card. Arbitrary upstream task IDs are not accepted, and retrieval does not create another paid task.
- `deepclub_resume_media`: resumes polling a previously submitted video task by its persisted `rid` after an engine restart using GET only, never resending a paid POST.
- `deepclub_embed`: `embedding` and `/v1/embeddings`; vectors are saved as a workspace JSON artifact instead of filling the model context.

Audio, rerank and web search are not registered in this release. Native generation-mode `HEADER-V1` headers (`〔生成图像 ...〕` / `〔生成视频 ...〕`) are parsed and enforce any pinned `〈deepclub/modelId〉` model selection; in ordinary chat with any chat model, omitting `model` or `specification` automatically resolves the authorized default model and matching specification. Size, quality, count, duration, ratios and reference limits come from that specification. The request sends its published parameters and resolution discriminator; the specification key itself is not an API request field.

Every paid call verifies that the current session has a real latest user message and requests explicit per-operation cost confirmation: preferentially via `userQuestions.ask` (`intent.kind = 'approval'`) showing model, specification, aspect/duration, references and concrete CNY reference price (still confirming even under `approval.policy = 'never'`), falling back to `ctx.approval.request`. Unknown prices are never reported as zero. POST requests are never retried, and there is no automatic endpoint or provider fallback.

References accept three session-scoped trusted sources: mobile photo attachments uploaded in the current session (`sha256:...`, read through `ctx.attachments.readImage`), workspace images previously generated by DeepClub in the same session, and absolute workspace paths explicitly mentioned by the user; external URLs, links escaping the workspace and cross-session images are refused. Image/video results emit full `dsh-go/media` v1 card metadata with parsed PNG/JPEG/WebP/GIF dimensions and MP4 width/height/duration/codec.

## File and task boundaries

Output filenames are random `deepclub-UUID.ext` files in the session working directory. There is no model-supplied output path. Preflight and binary reservations use the real `fs/write-intent` and `fs.writeText(createIfAbsent)` gates. Binary data only fills the exact empty inode that was reserved, opened with `O_NOFOLLOW`, with repeated session, sandbox, directory and identity checks. JSON writes stay entirely within the engine's text API.

The binary adapter supports only a host filesystem with a verified identity mapping. Other backends fail closed. Like the DSH trusted-path model, these checks do not claim to defeat a malicious process with host write access racing ancestor replacement between checks and syscalls.

Responses have byte limits. API and download redirects are refused. Downloads never receive the device Bearer key, even on the API origin. DNS is checked at connection time to reject private, loopback and link-local destinations; only the explicitly injected test origin allows loopback HTTP. Errors never echo upstream response bodies, keys or signed URLs.

Jobs belong to the current Session object and authorization generation. Signing out (clearing the API key) clears the non-secret video recovery journal (`<dshHome>/deepclub-tools/pending-videos.json`, 24h TTL, never storing API keys); engine restarts preserve it so `deepclub_resume_media(rid)` can poll submitted tasks with GET only without ever re-submitting a paid POST. `job_kill` stops local work only; it sends no upstream DELETE and never claims cancellation or a refund. Submitted work may continue upstream and be charged.

## Verification

Use the existing rootfs dependencies or a temporary link to a pinned DSH dependency prefix; no dependency installation or update is required:

```sh
node --test runtime/deepclub-tools/test/*.test.mjs
```

Behavior tests use real DSH 0.2.2-rc.1 filesystem, Session, Agent registry and job services with a loopback HTTP server, synthetic credentials and controlled approval replies. They cover authorization, endpoints/specifications, denied approval, sandbox/path boundaries, multipart requests, no POST retry, embeddings, both video protocols, session isolation, cancellation, logout and live configuration/credential changes. The settings regression tests exercise the actual profile patch, ConfigEditor, Settings and Loader. They contrast a CLI overlay insertion, whose settings write is refused without changing disk or live configuration, with profile registration, whose namespace supports volatile updates without recreating the plugin and removes tools when catalog is cleared. Missing disabled plugin IDs are also covered. Services that perform I/O use stand-ins.

Android installation, PRoot loading, native approval UI and real paid endpoints require integration validation. Desktop Node tests do not replace those checks.

## Source and license

The MIT-declared `@deepclub/dsh-media-tools` package in `meyaomiao/deepclub-desktop@b9719c4` was inspected. Its `overlay/new/packages/deepclub/media-tools/src/media-client.ts` and `output.ts` were adapted for bounded transport, no POST retry, signature checks and engine-backed binary reservations. Desktop settings/public-catalog caching/default inventory were replaced with device authorization, session jobs and per-operation approval. No desktop UI, Whaleness gateway or gateway dependency was copied. The dsh-media API, approval contract and media metadata at dsh-Go `288234a` were also checked; this plugin does not depend on the old media plugin. Attribution, modifications and the MIT text are in `LICENSE`.
