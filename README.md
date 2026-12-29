# DeepClub for Android

深云 Android 手机 Agent，基于 [DSH Go](https://github.com/ccch1mneyyy/dsh-Go) 修改。登录深云后，App 自动配置本机 DeepSeek Harness 的模型、凭据和工具，保留任务规划、文件、终端、审批与会话能力，不需要用户填写接口地址或 API Key。

本仓库维护固定上游版本之上的改造层。产品与原作者及 DeepSeek 无隶属关系；代码遵循 [AGPL-3.0](LICENSE)，原版权及第三方声明保留。原品牌、桌宠、Live2D 和许可不适用于本发行版的手机操控实现不进入 APK。来源与修改范围见 [NOTICE.md](NOTICE.md)。

## 已实现

- Android arm64 本机运行；所有系统语言下的显示名为 **DeepClub**，包名 `net.deepclub.agent`。现有安装可保留数据升级，品牌改名不改变应用身份。
- 系统浏览器 S256 PKCE 主登录，密码和 2FA 备用；设备会话安全存储、退出/撤销清理、断连后的清理恢复。
- 按服务端 `agent-config` 同步销售模型和工具。只有首次且没有用户选择时采用推荐；后续保留已有会话模型、思考档和自定义渠道。
- 深云媒体与 embedding 工具：按授权目录启用，付费请求走审批，收费 POST 不自动重试，视频轮询为真实本地后台任务。
- 账户余额（人民币 `¥` 展示）、周限额订阅只读状态、设备管理、公告和本站 Android 更新信息（支持深云官方域名及本仓库官方 GitHub Release APK 链接）；本地分享、文件及终端保留。
- 本机深云 Agent 支持三档线路切换（特价 / 标准 / 企业专线，按模型与账号可用档位动态展示具体人民币单价，仅作用于本机会话，不影响远程配对电脑）；同步支持原生 Gemini `XHIGH` 思考档位与 401/402/403 错误分类隔离。
- 准备页按登录、运行环境、引擎、模型四个阶段显示单一进度，失败时只保留一个重试入口；账户页复用设置卡片，刷新不插入整页进度条。
- 默认关闭原 DeepSeek 账号引导、遥测、论坛/市场、托管分享、桌宠/伙伴及未接代理的内置联网搜索。`web_fetch` 保留；普通连接入口只显示深云扫码与我的电脑，不提供 SSH/接口地址/API Key 表单。
- 统一二维码、相册识别、粘贴与深链配对；使用受限原生通道复用电脑上的工作区、会话、文件、终端与审批。只连接电脑登录跳过本机运行环境和模型配置。
- 只连接电脑的 Android 设备可通过浏览器明确授权启用本机 Agent：保持同一 installation ID；取消/失败保留远程账号和配对，成功兑换后更新账户绑定、清旧配对并准备本机。依赖下述新后端与桌面版本。

尚未提供跨设备会话同步、云端音频/重排工具或手机操控。P4 专属 Android 模拟器已执行真实 Go 网页授权与系统回调、相册二维码、实际桌面 Host 工作区/会话、直连与 Go relay、流式/停止/文件工具和退出冷启；网络通过 ADB reverse，外部相机、真实异网和实体设备验收尚未完成。视频任务的客户端句柄不跨引擎重启恢复；取消本地轮询不代表供应商取消或退款。

## 后端要求

运行站点必须包含 [deepclub#446 / PR #450](https://github.com/meyaomiao/deepclub/pull/450) 的设备销售授权与配置接口，以及 [deepclub#452 / PR #459](https://github.com/meyaomiao/deepclub/pull/459) 的网页 PKCE、设备管理、续期和 Android 版本信息。这些后端能力已由 [deepclub#477](https://github.com/meyaomiao/deepclub/issues/477) 整合并上线；该后端验收不代替本 APK 的真机验收。

扫码/远程登录另需冻结的 [后端 P1 #501](https://github.com/meyaomiao/deepclub/pull/501) 与 [桌面 #43](https://github.com/meyaomiao/deepclub-desktop/pull/43)；同设备启用本机需 [显式授权 #508](https://github.com/meyaomiao/deepclub/pull/508)。这些 Draft 的代码/CI 不代表生产已经支持新能力。

正式构建固定访问 `https://deepclub.net`。debug 构建可显式使用受限的 loopback/模拟器 origin 进行合成验证；release/profile 忽略该测试定义。

## 重建与验证

详见 [BUILD.md](BUILD.md)。固定输入见 [upstream.lock.json](upstream.lock.json)：DSH Go `da15c4d81b3c56b58c070838898fcb7a3df33d73`（v2.3.3）、Flutter 3.47.7 / Dart 3.13.5、DSH 0.3.0-rc.2。

```sh
python3 scripts/prepare.py --checkout .work/dsh-go
python3 scripts/prepare-runtime.py --checkout .work/dsh-go --apk /path/to/verified-upstream.apk
```

源码层使用文本补丁、带原始摘要的资产替换与新增文件。不会用 Git 二进制反向补丁重新分发原受限美术。构建脚本拒绝上游漂移；运行时输入、三个 preset 配置修改和生成归档均校验摘要。

开发在准备好的源码树进行，审查后用 `scripts/capture-overlay.py` 更新本仓库。所有签名密钥和设备凭据留在仓库外，APK 与构建缓存不提交。

## 验证范围

[验证记录](docs/verification.md)区分本地自动检查、真实 DSH 协议测试、Android 模拟器和未验证环境。模拟器通过真实浏览器授权、本机 PRoot/DSH、真实 Go relay 与受控模型响应，执行了实际文件工具和取消链路；没有真实付费模型调用。

完整适配方案见 [docs/adaptation-plan.md](docs/adaptation-plan.md)，包括扫码连接电脑和读取电脑已有项目。界面改动按 [UI 检查规范](docs/ui-review.md) 自查并附截图。P0 的品牌、加载和账户界面结果及截图矩阵见 [P0 验证记录](docs/p0-verification.md)。功能整合的源码快照、协议与 72 张组件截图见 [P3 验证记录](docs/p3-verification.md)；独立真实服务、实际 Android UI 证据、修复与未验范围见 [P4 验证记录](docs/p4-verification.md)。

方案索引：[deepclub#444](https://github.com/meyaomiao/deepclub/issues/444)、[deepclub#480](https://github.com/meyaomiao/deepclub/issues/480)。本仓库执行单：[mobile#1](https://github.com/meyaomiao/deepclub-mobile/issues/1)、[mobile#3](https://github.com/meyaomiao/deepclub-mobile/issues/3)、[P4 mobile#11](https://github.com/meyaomiao/deepclub-mobile/issues/11)。

---

## English

DeepClub for Android is an adaptation of DSH Go. The display name is DeepClub in every language; the application ID remains `net.deepclub.agent` so existing installation data is preserved. A DeepClub account provisions a device credential and managed model configuration for the local DeepSeek Harness runtime. It preserves Agent tasks, files, terminals, approvals and conversations, while removing upstream account setup and the retired first-release services listed above.

The application is not an official DeepSeek product. Code is available under AGPL-3.0 with upstream notices preserved. This repository contains the reproducible adaptation layer and pinned inputs; see [BUILD.md](BUILD.md), [NOTICE.md](NOTICE.md) and the [verification record](docs/verification.md).

The required backend login flow was integrated and deployed through [deepclub#477](https://github.com/meyaomiao/deepclub/issues/477). Android acceptance uses synthetic identities and a local mock provider, not paid upstream calls. The P3 integration adds QR/photo/paste/deep-link pairing, native desktop sessions/workspaces/files/approvals, and remote-only login. Enabling a local Android Agent requires explicit browser consent through backend #508 while retaining the same installation identity; cancellation or failed exchange preserves the remote session. Remote features require backend #501 and desktop #43. Actual Dart carrier → real desktop Host checks, a local debug APK and the synthetic component matrix are recorded in [P3 verification](docs/p3-verification.md). [P4 verification](docs/p4-verification.md) records actual Android emulator UI with real Go browser PKCE/callback, photo QR pairing, desktop projects/chat, direct and Go relay transport, streaming/stop, file tools and logout/restart. The task uses ADB reverse; physical-device camera/ROM and real cross-network acceptance remain unverified. Backend Drafts are not production deployment evidence.
