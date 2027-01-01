# 构建与源码 / Build and source

## 固定输入

- Flutter 3.47.7 / Dart 3.13.5，JDK 17，Android SDK 36、NDK 28.2.13676358。
- Python 3.12+；Node.js 24 用于运行时与 helper 测试。
- 原始源码和 runtime APK 的版本、长度与 SHA-256 位于 [upstream.lock.json](upstream.lock.json)。
- 运行时原始下载：[GitHub v2.3.3 arm64 APK](https://github.com/ccch1mneyyy/dsh-Go/releases/download/v2.3.3/dsh-go-2.3.3-arm64.apk)；上游公开镜像 URL 也记录在 lock 中。下载后必须通过脚本摘要校验，不信任文件名。

## 准备源码

```sh
python3 scripts/prepare.py --checkout .work/dsh-go
```

该命令固定检出上游提交、预检文本补丁、核对原资产摘要，再应用自有替换和新增源码。已有 dirty 或不匹配提交的目录会被拒绝，不执行 reset/stash。重新验证时使用新的目录。

在准备树的 `app/` 中，使用原始依赖锁和 pub.dev 源：

```sh
flutter pub get --enforce-lockfile
python3 tool/l10n_merge.py
python3 tool/l10n_merge.py --check
flutter analyze --no-pub
flutter test --no-pub test/deepclub test/deepclub_surface test/brand/site_update_test.dart \
  test/icons/app_icons_test.dart test/arch/import_direction_test.dart
```

UI 几何、图标与截图使用真实 Noto CJK Light / Regular / Bold 字体。Linux 可安装 `fonts-noto-cjk` 和 `fonts-noto-cjk-extra`，并设置 `DSH_TEST_FONT_DIR=/usr/share/fonts/opentype/noto`；其它平台将该变量指向包含三个对应 TTC 的目录，`FLUTTER_ROOT` 指向固定 Flutter SDK。不用 Regular 冒充其它字重，也不以缺字方框作为通过证据。

显式生成准备页与账户页的截图矩阵：

```sh
flutter test --no-pub --update-goldens \
  --dart-define=DEEPCLUB_FULL_MATRIX=true test/deepclub/ui_capture.dart
```

该入口渲染真实生产组件、注入合成状态，输出按宿主平台分目录保存，需人工看图；它是组件截图，不能替代 Android 模拟器或真机验收。常规测试覆盖相同的状态、几何和交互，不跨平台盲目重写像素基线。上游退休功能和其它历史金图仍属于原产品矩阵，不以本批检查代替全量通过。Kotlin cleanup/ownership/launch-guard、GuestSetup 与品牌测试按验证记录执行；完整 Gradle 单测源集仍包含引用已排除 phone 实现的历史测试，不宣称全量通过。

本批 Android 原生品牌回归可从准备树的 `app/android/` 运行（`<adaptation>` 指本改造层仓库）：

```sh
./gradlew testArm64DebugUnitTest \
  -I <adaptation>/scripts/test-native-brand.gradle \
  -x compileFlutterBuildArm64Debug --console=plain
```

这会编译真实原生源码，运行 GuestSetup、LauncherManifest 和 PictureShortcuts 三组已有测试；显式跳过 Flutter 编译，因此不能当作完整 APK 构建。完整上游原生测试源集仍不在本批通过范围。

## 准备运行时

```sh
python3 scripts/prepare-runtime.py --checkout .work/dsh-go --apk /absolute/path/dsh-go-2.3.3-arm64.apk
```

脚本只导入固定 APK 的 Linux runtime、许可证、声明的四个 Termux 库以及经 SHA-256 校验的 MIT `libtawcroot.so`（写入 `runtime/out-tawcroot/jniLibs/arm64-v8a/libtawcroot.so`，避免安装包缺失该库导致 Android 10+ 静默退回较慢的 PRoot 路径），不导入原 DEX/Flutter 资产。它把 `runtime/deepclub-tools` 放进 `/opt/dsh-go`，保留运行时升级的路径边界；构建配方、插件源和 lock 都纳入运行时版本摘要。

standard/ptc/cordis 中的内置搜索配置按精确 SHA 和唯一块替换，保留网页读取。`deepclub-tools` 的插件入口不放在 CLI overlay：原生启动前 helper 幂等写入可配置的 web profile，保留已有用户设置。

验证命令从准备树根目录执行：

```sh
python3 tooling/check_runtime_bundle.py arm64
```

## 准备 iOS 运行时与打包（TestFlight / App Store）

在 macOS + Xcode 环境下，从准备树先拉取上游 iOS NodeMobile 运行时，再运行深云运行时重打包脚本注入 `runtime/deepclub-tools` 与同口径的搜索预设 / 402-403 额度补丁：

```sh
bash .work/dsh-go/tooling/ios/prepare-engine.sh
python3 scripts/prepare-ios-engine.py --checkout .work/dsh-go
```

随后在 `.work/dsh-go/app` 构建 Release 并使用自己的 Apple Developer 团队签名归档与上传（`Runner` Bundle ID 为 `net.deepclub.remote`，`ShareExtension` 为 `net.deepclub.remote.ShareExtension`，默认不包含可选 iSH 内核 `DSH_IOS_INCLUDE_GUEST=0`）：

```sh
flutter build ios --release --no-codesign --build-name 1.1.0 --build-number 6 --dart-define=DSH_APP_VERSION=1.1.0+6
xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  -archivePath /tmp/DeepClub-1.1.0-6.xcarchive \
  DEVELOPMENT_TEAM=<YOUR_TEAM_ID> CODE_SIGN_STYLE=Automatic -allowProvisioningUpdates archive
```

## 签名与 APK

在仓库外保存自己的签名材料，并在准备树的 `app/android/key.properties` 配置 `storeFile`、`storePassword`、`keyAlias`、`keyPassword`。该文件已被忽略，权限应仅限所有者；不将其加入源码导出或 CI。

将已安装 Flutter 加入 PATH，并正确设置 JAVA_HOME、ANDROID_HOME。捕获并提交审查后的改造层后，从本仓库根目录构建：

```sh
python3 scripts/build-apk.py --checkout .work/dsh-go
```

release wrapper 要求改造层已提交、准备树与捕获的源码摘要一致、签名文件存在。它调用上游统一构建入口生成时间型 versionCode，写入精确源码提交 URL，输出 APK 与 SHA-256 到 `dist/`。发行包使用 `net.deepclub.agent`，适用于 Android 8+ arm64 侧载；不是 Google Play 配置。

debug 联调可显式指定：

```sh
python3 scripts/build-apk.py --checkout .work/dsh-go --debug --test-origin http://10.0.2.2:18453
```

该例外只在 debug 生效且限定 loopback/模拟器地址。release/profile 固定使用生产 origin，不接受该定义；正式站点需要先部署配套后端。

构建完成后校验实际 APK（产品版本号统一维护在根目录 `VERSION`）：

```sh
python3 scripts/verify-apk.py dist/deepclub-agent-0.2.0-arm64-release.apk \
  --build-tools "$ANDROID_HOME/build-tools/36.0.0" \
  --mapping .work/dsh-go/app/build/app/outputs/mapping/arm64Release/mapping.txt \
  --report dist/apk-verification.json
```

发布 GitHub Release 后同步至 Cloudflare R2 高速下载通道见 [docs/cloudflare-r2.md](docs/cloudflare-r2.md)。

若构建没有启用 R8，则不传 `--mapping`。验证覆盖包名、版本、签名、受限素材、真实 DEX class definitions、R8 原类型映射与运行时归档摘要。签名证书的公开摘要可以发布，私钥和密码不可以。

## 更新改造层

仅在隔离源码树内修改，保留原版权与声明。图标从现有深云 SVG 母版生成；修改 ARB 输入后运行 l10n 生成器，不手改生成代码。

```sh
python3 scripts/capture-overlay.py --checkout /absolute/path/to/reviewed-source
```

已有生成层时，先审查再显式使用 `--refresh`。文本差异与资产新字节分开保存，以免 Git 二进制补丁携带上游受限图像的反向数据。随后用新的干净源码树运行 prepare，并比对 `overlay/source-state.json`。

运行 Node helper 测试时，`DSH_CREDENTIALS_PACKAGE` 指向固定 DSH host 的 `@deepseek-ai/dsh-credentials-local/package.json`；媒体工具测试通过其开发用 `node_modules` 链接使用同版本 DSH 模块。链接不进入改造层或 APK。真实 Android artifact 的 search-scope 测试另外使用 `DEEPCLUB_TEST_DSH_PREFIX`，其源摘要与独立执行证据见验证记录。

## English

Use the toolchain and immutable inputs above. `prepare.py` reconstructs the modified source and refuses dirty or drifted checkouts. `prepare-runtime.py` verifies and adapts the original runtime without importing upstream application code or artwork. Configure your own signing key outside version control, then use `build-apk.py` and `verify-apk.py`.

Release builds require a committed adaptation and matching source hashes. They embed a precise source URL. Debug test origins are restricted and cannot change release/profile production routing. Keep licenses and notices with source exports and distribution. Do not treat focused tests or emulator acceptance as physical-device or production verification.
