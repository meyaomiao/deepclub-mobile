import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:dsh_app/deepclub/account_state.dart';
import 'package:dsh_app/desktop/platform.dart' show debugDesktop;
import 'package:dsh_app/diagnostics/diagnostics_bundle.dart';
import 'package:dsh_app/diagnostics/diagnostics_markdown.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart' show RuntimePhase, RuntimeStatus;
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/share_code/conversation_export.dart';
import 'package:dsh_app/share_code/conversation_html.dart';
import 'package:dsh_app/share_code/conversation_redact.dart';
import 'package:dsh_app/share_code/conversation_share.dart';
import 'package:dsh_app/ui/replay/continue_chat.dart' show conversationMarkdown;
import 'package:dsh_client/dsh_client.dart' show SessionLogEvent, TextPart, ToolChatItem, ToolStatus, UserChatItem;
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/app_icon_state.dart';
import 'package:dsh_app/state/app_info.dart';
import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_destination.dart';
import 'package:dsh_app/state/quick_panel_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/usage_state.dart';
import 'package:dsh_app/ui/chat/activity_copy.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/common/ask_ai.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/chat/empty_state.dart';
import 'package:dsh_app/ui/chat/usage_sheet.dart';
import 'package:dsh_app/ui/chat/widgets/artifact_card.dart';
import 'package:dsh_app/ui/engine/engine_screen.dart';
import 'package:dsh_app/ui/features/feature_catalog.dart';
import 'package:dsh_app/ui/settings/about_page.dart';
import 'package:dsh_app/ui/settings/appearance/app_icon_picker.dart';
import 'package:dsh_app/ui/settings/appearance/appearance_page.dart';
import 'package:dsh_app/ui/settings/appearance/theme_packs_section.dart';
import 'package:dsh_app/ui/settings/diagnostics_page.dart';
import 'package:dsh_app/ui/settings/index/spots.dart';
import 'package:dsh_app/ui/settings/search/settings_search_page.dart';
import 'package:dsh_app/ui/settings/settings_screen.dart';
import 'package:dsh_app/ui/share/qr_code.dart';
import 'package:dsh_app/ui/share/share_card.dart';
import 'package:dsh_app/ui/share/share_content.dart';
import 'package:dsh_app/ui/share/share_entry.dart';
import 'package:dsh_app/ui/share/share_export.dart';
import 'package:dsh_app/ui/share/share_panel.dart';
import 'package:dsh_app/ui/shell/quick_panel.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../files/support/files_harness.dart';

class _RecordingArtifactFiles extends ArtifactFiles {
  _RecordingArtifactFiles() : super(connection: null, channel: const FilesChannel());

  final shared = <(String, Artifact)>[];
  final opened = <(String, Artifact, bool)>[];

  @override
  bool get canFetch => true;

  @override
  Future<void> share(String sessionId, Artifact artifact, {void Function(double?)? onProgress}) async {
    shared.add((sessionId, artifact));
  }

  @override
  Future<void> open(
    String sessionId,
    Artifact artifact, {
    bool chooser = false,
    void Function(double?)? onProgress,
  }) async {
    opened.add((sessionId, artifact, chooser));
  }
}

class _StaticAccountController extends DeepClubAccountController {
  _StaticAccountController(this._state);
  final DeepClubAccountState _state;

  @override
  DeepClubAccountState build() => _state;
}

class _StaticSessionUsageController extends SessionUsageController {
  _StaticSessionUsageController(super.sessionId, this._usage);
  final SessionUsage _usage;

  @override
  SessionUsage build() => _usage;
}

class _FakeLauncherIconChannel extends LauncherIconChannel {
  _FakeLauncherIconChannel(this.current);
  AppIcon current;
  final selected = <AppIcon>[];

  @override
  Future<AppIconState?> state() async => AppIconState(current: current);

  @override
  Future<AppIcon?> set(AppIcon icon) async {
    selected.add(icon);
    current = icon;
    return icon;
  }
}

DeepClubAccountState _signedInAccount() => const DeepClubAccountState(
  loaded: true,
  signedIn: true,
  engineReady: true,
  user: {'display_name': 'Alice', 'username': 'alice'},
  bootstrap: {
    'user': {'display_name': 'Alice', 'username': 'alice', 'quota': 12500000},
    'site': {'quota_per_unit': 500000},
  },
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('sharing an archive or image sends the real file instead of opening the poster panel', (tester) async {
    usePhoneView(tester);
    final files = _RecordingArtifactFiles();
    const archive = Artifact(
      path: '/workspace/release-bundle.zip',
      origin: ArtifactOrigin.delivered,
      turn: 1,
      bytes: 1024 * 512,
    );
    const image = Artifact(
      path: '/workspace/diagram.png',
      origin: ArtifactOrigin.delivered,
      turn: 1,
      bytes: 4096,
    );

    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: Column(
            children: [
              ArtifactTile(sessionId: 's1', artifact: archive),
              Builder(
                builder: (context) => TextButton(
                  key: const ValueKey('direct-share-image'),
                  onPressed: () => shareArtifact(context, sessionId: 's1', artifact: image),
                  child: const Text('share image'),
                ),
              ),
            ],
          ),
        ),
        overrides: [artifactFilesProvider.overrideWithValue(files)],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip(appL10n.chatMoreActions));
    await tester.pumpAndSettle();
    await tester.tap(find.text(appL10n.commonShare));
    await tester.pumpAndSettle();

    expect(find.byType(SharePanel), findsNothing);
    expect(files.shared, hasLength(1));
    expect(files.shared.single.$1, 's1');
    expect(files.shared.single.$2.name, 'release-bundle.zip');

    await tester.tap(find.byKey(const ValueKey('direct-share-image')));
    await tester.pumpAndSettle();
    expect(find.byType(SharePanel), findsNothing);
    expect(files.shared, hasLength(2));
    expect(files.shared.last.$2.name, 'diagram.png');
  });

  testWidgets('ZIP preview explains read-only listing, notifies on file tap, and shares the real archive', (
    tester,
  ) async {
    usePhoneView(tester);
    final files = _RecordingArtifactFiles();
    final archive = Archive()
      ..add(ArchiveFile.string('report.md', '# Q4 Summary\nAll good.'))
      ..add(ArchiveFile.string('assets/chart.png', 'png-data'));
    final zipBytes = Uint8List.fromList(ZipEncoder().encode(archive));
    final workspace = MemoryWorkspace()..write('release-bundle.zip', zipBytes);
    final artifact = Artifact(
      path: '${workspace.root}/release-bundle.zip',
      origin: ArtifactOrigin.delivered,
      turn: 1,
      bytes: zipBytes.length,
    );

    await tester.pumpWidget(
      filesApp(
        ArtifactPreviewPage(sessionId: 's1', artifact: artifact),
        workspace,
        overrides: [artifactFilesProvider.overrideWithValue(files)],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('zip-summary')), findsOneWidget);
    expect(find.byKey(const ValueKey('zip-readonly-hint')), findsOneWidget);
    expect(find.text(appL10n.deepClubZipPreviewHint), findsOneWidget);
    final fileRow = tester.widget<ListPageRow>(find.ancestor(of: find.text('report.md'), matching: find.byType(ListPageRow)));
    expect(fileRow.chevron, isFalse);

    await tester.tap(find.text('report.md'));
    await tester.pump();
    expect(find.text(appL10n.deepClubZipPreviewHint), findsNWidgets(2));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip(appL10n.commonShare));
    await tester.pumpAndSettle();
    expect(find.byType(SharePanel), findsNothing);
    expect(files.shared, hasLength(1));
    expect(files.shared.single.$2.name, 'release-bundle.zip');
  });

  testWidgets('conversation share card points QR to DeepClub mobile download with clear copy; file card omits QR', (
    tester,
  ) async {
    usePhoneView(tester);
    expect(dshGoProjectUrl, 'https://deepclub.net/download/mobile');
    expect(
      ShareExporter(files: const FilesChannel(), clock: () => DateTime(2026, 12, 31, 8, 30, 0)).fileName(),
      'deepclub-20261231-083000.png',
    );

    await tester.pumpWidget(
      testApp(
        const Scaffold(
          body: SingleChildScrollView(
            child: ShareCard(
              content: ShareContent(
                title: '整理季度报表',
                blocks: [ShareQuestion('帮我把数据打包'), ShareAnswer('已完成整理并生成归档。')],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final qr = tester.widget<QrCodeView>(find.byType(QrCodeView));
    expect(qr.data, 'https://deepclub.net/download/mobile');
    expect(find.text('扫码下载深云客户端'), findsOneWidget);
    expect(find.textContaining('DSH'), findsNothing);

    await tester.pumpWidget(
      testApp(
        const Scaffold(
          body: SingleChildScrollView(
            child: ShareCard(
              content: ShareContent(
                title: '打包交付',
                blocks: [ShareFile(name: 'bundle.zip', typeLabel: '压缩包 · ZIP · 1.2 MB')],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(QrCodeView), findsNothing);
    expect(find.byIcon(AppIcons.zip), findsOneWidget);
    expect(find.text('深云 DeepClub'), findsOneWidget);
  });

  testWidgets('About page removes upstream Whale Island star plaque while keeping DeepClub and attribution info', (
    tester,
  ) async {
    usePhoneView(tester);
    await tester.pumpWidget(testApp(const AboutPage()));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('stargazer-plaque-card')), findsNothing);
    expect(find.byKey(const ValueKey('whale-island-card-star-cta')), findsNothing);
    expect(find.text('deepclub.net'), findsOneWidget);
    expect(find.text('DSH Go · ccch1mneyyy'), findsOneWidget);
  });

  testWidgets('Usage sheet shows DeepClub account balance instead of upstream DeepSeek balance card', (tester) async {
    usePhoneView(tester);
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: UsageSheet(sessionId: 's1')),
        overrides: [
          deepClubAccountProvider.overrideWith(() => _StaticAccountController(_signedInAccount())),
          sessionUsageProvider('s1').overrideWith(() => _StaticSessionUsageController('s1', const SessionUsage())),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('deepclub-account-overview')), findsOneWidget);
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text(appL10n.deepClubBalance('¥25.00')), findsOneWidget);
    expect(find.text(appL10n.activityUsageBalance), findsNothing);
    expect(find.text(appL10n.viewBalanceTopUp), findsNothing);
  });

  test('empty-chat and thinking tips exclude retired upstream features and DSH branding', () {
    final allTips = [
      ...defaultTips(),
      ...tipPhrasesFor('android'),
      ...tipPhrasesFor('ios'),
      ...tipPhrasesFor('ohos'),
      ...tipPhrasesFor('macos', desktop: true),
    ];
    expect(allTips, isNotEmpty);
    const forbidden = [
      '伙伴小屋',
      '宠物',
      '酒馆',
      '创意工坊',
      '语音通话',
      '朗读',
      '手机操控',
      'DSH Remote',
      'SSH',
      'DSH 网页',
      '电脑上的 DSH',
      '分享的对话链接',
    ];
    for (final tip in allTips) {
      for (final word in forbidden) {
        expect(tip, isNot(contains(word)), reason: 'Tip "$tip" leaked retired feature "$word"');
      }
    }
  });

  test('settings search excludes retired spots that no longer exist on DeepClub settings pages', () {
    const retiredSpotIds = [
      'chat-text-size',
      'fold-turns',
      'ask-ai',
      'agents',
      'pair-computer',
      'add-ssh-host',
      'update-auto',
      'permission-phone-confirm',
    ];
    for (final id in retiredSpotIds) {
      final spot = SettingsIndex.spot(id);
      expect(spot, isNotNull, reason: 'Expected spot $id in index table');
      expect(SettingsIndex.available(spot!), isFalse, reason: 'Retired spot $id should not be searchable');
    }
  });

  testWidgets('QuickPanel omits stale Settings > Interface footer hint', (tester) async {
    usePhoneView(tester);
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: SizedBox(
            width: QuickPanel.width,
            child: QuickPanel(motion: const AlwaysStoppedAnimation(1), onOpen: (_) {}),
          ),
        ),
        overrides: [
          quickPanelProvider.overrideWith(_FixedQuickPanelController.new),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining(appL10n.hubSettingsInterface), findsNothing);
    expect(find.byKey(const ValueKey('quick-panel-settings')), findsOneWidget);
  });

  testWidgets('Diagnostics page shows DeepClub account status and uses deepclub-diagnostics filename', (tester) async {
    usePhoneView(tester);
    expect(DiagnosticsBundle.fileName(DateTime(2026, 12, 31, 8, 30, 0)), 'deepclub-diagnostics-20261231-083000.zip');

    await tester.pumpWidget(
      testApp(
        const DiagnosticsPage(),
        overrides: [
          deepClubAccountProvider.overrideWith(() => _StaticAccountController(_signedInAccount())),
          settingsProvider.overrideWith(() => TestSettings()),
          activeConnectionProvider.overrideWithValue(const AsyncData<HostConnection?>(null)),
          localConnectionProvider.overrideWith(NoLocalEngine.new),
          localRuntimeProvider.overrideWith(StaticRuntime.new),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(appL10n.deepClubAccount), findsOneWidget);
    expect(find.text(appL10n.deepClubSignedIn), findsOneWidget);
    expect(find.text('API Key'), findsNothing);
  });

  testWidgets('AppIconPicker shows only distinct Dark and Light choices and maps legacy aliases', (tester) async {
    usePhoneView(tester);
    final channel = _FakeLauncherIconChannel(AppIcon.night);
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: AppIconPicker()),
        overrides: [launcherIconChannelProvider.overrideWithValue(channel)],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('app-icon-mist')), findsOneWidget);
    expect(find.byKey(const ValueKey('app-icon-frost')), findsOneWidget);
    expect(find.byKey(const ValueKey('app-icon-night')), findsNothing);
    expect(find.byKey(const ValueKey('app-icon-ink')), findsNothing);
    expect(find.text(appL10n.commonDark), findsOneWidget);
    expect(find.text(appL10n.commonLight), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('app-icon-frost')));
    await tester.pumpAndSettle();
    expect(channel.selected, [AppIcon.frost]);
  });

  testWidgets('EngineScreen and feature catalog omit unbranded DSH Web buttons and live/chat copy uses DeepClub', (
    tester,
  ) async {
    usePhoneView(tester);
    final voiceItem = featureSections.expand((s) => s.items).singleWhere((i) => i.id == 'voice-input');
    expect(voiceItem.web, isNull);

    await tester.pumpWidget(
      testApp(
        const EngineScreen(),
        overrides: [
          deepClubAccountProvider.overrideWith(() => _StaticAccountController(_signedInAccount())),
          localRuntimeProvider.overrideWith(StaticRuntime.new),
        ],
      ),
    );
    await pumpFrames(tester);
    expect(find.byTooltip(appL10n.commonWeb), findsNothing);
    expect(find.byIcon(AppIcons.webApp), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    for (final text in [
      appL10n.livePublicRunning,
      appL10n.livePublicWaiting,
      appL10n.livePublicDone,
      appL10n.livePublicFailed,
      appL10n.chatImageOffline,
      appL10n.chatTimelinePauseHint,
      appL10n.chatTimelineReceiptWaiting,
    ]) {
      expect(text, contains('DeepClub'));
      expect(text, isNot(contains('DSH')));
    }
  });

  testWidgets('corrupted ZIP Open With launches system chooser and 2.0x textScale does not overflow header', (
    tester,
  ) async {
    usePhoneView(tester);
    final files = _RecordingArtifactFiles();
    final workspace = MemoryWorkspace()..write('broken.zip', Uint8List.fromList('not-a-zip'.codeUnits));
    final artifact = Artifact(
      path: '${workspace.root}/broken.zip',
      origin: ArtifactOrigin.delivered,
      turn: 1,
      bytes: 9,
    );

    await tester.pumpWidget(
      filesApp(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
          child: ArtifactPreviewPage(sessionId: 's1', artifact: artifact),
        ),
        workspace,
        overrides: [artifactFilesProvider.overrideWithValue(files)],
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.text(appL10n.commonOpenWith));
    await tester.pumpAndSettle();
    expect(files.opened, hasLength(1));
    expect(files.opened.single.$3, isTrue, reason: 'Open With must pass chooser: true');
  });

  testWidgets('SettingsSearch omits retired 字号 chip, SSH ghost hit, and Ask AI fallback', (tester) async {
    usePhoneView(tester);
    final suggestions = SettingsSearchPage.suggestions(appL10n);
    expect(suggestions, isNot(contains(appL10n.searchSuggestTextSize)));
    expect(suggestions, contains(appL10n.deepClubAccount));

    await tester.pumpWidget(testApp(const SettingsSearchPage()));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.searchSuggestTextSize), findsNothing);
    expect(find.text(appL10n.deepClubAccount), findsOneWidget);

    for (final retired in ['SSH', 'DSH Remote']) {
      await tester.enterText(find.byType(TextField), retired);
      await tester.pumpAndSettle();
      expect(find.text(appL10n.searchNoResults), findsOneWidget, reason: 'Retired "$retired" should return no hits');
      expect(find.byType(AskAiLink), findsNothing);
    }
  });

  testWidgets('Diagnostics Developer Options omits retired phone control trace and report uses deepClubSignedIn', (
    tester,
  ) async {
    usePhoneView(tester);
    final report = DiagnosticsPage.report(
      runtime: const LocalRuntimeState(),
      settings: const AppSettings(),
      connection: 'none',
      logLines: 0,
      deepClubSignedIn: true,
    );
    final settingsMap = report['settings']! as Map<String, Object?>;
    expect(settingsMap['deepClubSignedIn'], isTrue);
    expect(settingsMap.containsKey('hasApiKey'), isFalse);

    final md = diagnosticsMarkdown(
      DiagnosticsSnapshot(
        at: DateTime.utc(2026, 12, 31),
        status: const RuntimeStatus(phase: RuntimePhase.running),
        settings: const AppSettings(),
      ),
    );
    expect(md, startsWith('# DeepClub 本机诊断'));

    await tester.pumpWidget(
      testApp(
        const DiagnosticsPage(),
        overrides: [
          androidSystemFeaturesProvider.overrideWithValue(true),
          deepClubAccountProvider.overrideWith(() => _StaticAccountController(_signedInAccount())),
          settingsProvider.overrideWith(() => TestSettings()),
          activeConnectionProvider.overrideWithValue(const AsyncData<HostConnection?>(null)),
          localConnectionProvider.overrideWith(NoLocalEngine.new),
          localRuntimeProvider.overrideWith(StaticRuntime.new),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining(appL10n.phoneControlTitle), findsNothing);
  });

  test('redactJson and ConversationExport mask camelCase/plural secrets and tool summaries', () {
    final redacted = redactJson({
      'api_key': 'custom-secret-value-987654321',
      'password': 'mySecretPassword!',
      'auth_token': 'opaque-token-123456',
      'accessToken': 'camelAccessToken777888',
      'dbPassword': 'camelDbPassword999000',
      'tokens': ['listOpaqueToken111', '\$LIST_PLACEHOLDER'],
      'maxTokens': '4096',
      'nextPageToken': 'page_2_cursor',
      'nested': {'client_secret': 'shortsec', 'placeholder': '\$TOKEN'},
      'safe_label': 'hello-world',
    })! as Map<String, Object?>;

    expect(redacted['api_key'], isNot(contains('987654321')));
    expect(redacted['api_key'], contains(redactMark * 6));
    expect(redacted['password'], isNot(contains('Password')));
    expect(redacted['auth_token'], isNot(contains('123456')));
    expect(redacted['accessToken'], isNot(contains('777888')));
    expect(redacted['dbPassword'], isNot(contains('999000')));
    expect(redacted['tokens'], [startsWith('list'), '\$LIST_PLACEHOLDER']);
    expect(redacted['maxTokens'], '4096');
    expect(redacted['nextPageToken'], 'page_2_cursor');
    final nested = redacted['nested']! as Map<String, Object?>;
    expect(nested['client_secret'], redactMark * 6);
    expect(nested['placeholder'], '\$TOKEN');
    expect(redacted['safe_label'], 'hello-world');

    final t = DateTime.utc(2026, 12, 31, 10, 0);
    final exporter = ConversationExport(
      ConversationSource(
        title: 'Deploy check',
        items: [
          UserChatItem(seq: 1, text: 'Run deploy', images: const [], files: const [], time: t),
          const ToolChatItem(
            seq: 2,
            callId: 'c1',
            name: 'mcp__custom__deploy',
            arguments:
                '{"api_key":"custom-secret-value-987654321","accessToken":"camelAccessToken777888","placeholder":"\$API_KEY"}',
            status: ToolStatus.succeeded,
          ),
        ],
        events: [
          SessionLogEvent.fromJson({'seq': 1, 'type': 'turn/start', 'time': t.millisecondsSinceEpoch, 'data': <String, Object?>{}}),
          SessionLogEvent.fromJson({
            'seq': 2,
            'type': 'tool/call',
            'time': t.add(const Duration(seconds: 1)).millisecondsSinceEpoch,
            'data': <String, Object?>{},
          }),
        ],
      ),
    );
    final share = exporter.build(now: t, tools: true);
    final toolEntry = share.entries.whereType<ToolEntry>().single;
    expect(toolEntry.summary, isNot(contains('987654321')));
    expect(toolEntry.summary, isNot(contains('custom-secret-value')));
    expect(toolEntry.args['api_key'], isNot(contains('987654321')));
    expect(toolEntry.args['accessToken'], isNot(contains('777888')));
    expect(toolEntry.args['placeholder'], '\$API_KEY');
  });

  test('all 6 locales keep DeepClub brand parity on mobile tips, About disclaimer, and deepclub strings', () {
    final prevLocale = AppLocale.current;
    final prevDesktop = debugDesktop;
    addTearDown(() {
      AppLocale.use(prevLocale);
      debugDesktop = prevDesktop;
    });
    debugDesktop = false;

    for (final locale in AppLocale.all) {
      AppLocale.use(locale);
      final l10n = AppLocale.l10n;
      for (final tip in defaultTips()) {
        expect(tip, isNot(contains('DSH')), reason: 'Locale ${locale.languageCode} tip leaked DSH: $tip');
      }
      expect(l10n.hubAbout, contains('DeepClub'));
      expect(l10n.hubAbout, isNot(contains('DSH')));
      expect(l10n.chatComposerHint, isNot(contains('DSH')));
      expect(AppInfo.disclaimer, contains('DSH Go'));
      expect(AppInfo.disclaimer, isNot(contains('DeepClub')));
      if (locale.languageCode != 'en') {
        expect(l10n.deepClubAccount, isNot('DeepClub account'), reason: '${locale.languageCode} deepClubAccount untranslated');
        expect(l10n.deepClubSignedIn, isNot('Signed in to DeepClub'), reason: '${locale.languageCode} deepClubSignedIn untranslated');
      }

      // Active mobile UI strings must not leak upstream DSH / DSH Go / DSH Web branding.
      final activeMobileStrings = <String, String>{
        'autoResumeWaitingBody': l10n.autoResumeWaitingBody,
        'computerNoChatsYet': l10n.computerNoChatsYet,
        'catalogAllFeaturesSubtitle': l10n.catalogAllFeaturesSubtitle,
        'commonOpenInWeb': l10n.commonOpenInWeb,
        'updateWrongPackage': l10n.updateWrongPackage,
        'updateDowngradeBlockedMessage': l10n.updateDowngradeBlockedMessage,
        'phoneFailureStartup': l10n.phoneFailureStartup,
        'phoneFailureCrashedEarly': l10n.phoneFailureCrashedEarly,
        'phoneFailureCrashedLate': l10n.phoneFailureCrashedLate,
        'phoneEngineSafeUnsupported': l10n.phoneEngineSafeUnsupported,
        'phoneSafeRestoreAt': l10n.phoneSafeRestoreAt('12:00'),
        'phoneSafeRestoreIntro': l10n.phoneSafeRestoreIntro,
        'phoneLogShareTitle': l10n.phoneLogShareTitle,
        'localEnvInstallMessage': l10n.localEnvInstallMessage,
        'localEnvUnavailable': l10n.localEnvUnavailable,
        'localEnvSignInNeedsRuntime': l10n.localEnvSignInNeedsRuntime,
        'pluginsTestNotificationPublic': l10n.pluginsTestNotificationPublic,
        'harmonyLiveBlockedText': l10n.harmonyLiveBlockedText,
        'harmonyNotificationSettingsFailed': l10n.harmonyNotificationSettingsFailed,
        'harmonySafeRepairPrompt': l10n.harmonySafeRepairPrompt('crash'),
        'iosNotificationSettingsFailed': l10n.iosNotificationSettingsFailed,
        'fileSharingMountGuideTitle': l10n.fileSharingMountGuideTitle,
        'fileSharingMountGuideBody': l10n.fileSharingMountGuideBody,
        'fileSharingEnableRootBody': l10n.fileSharingEnableRootBody,
        'featuresJobOutputSubject': l10n.featuresJobOutputSubject,
        'viewTimerAlarmOff': l10n.viewTimerAlarmOff,
        'systemActionsResultOffScreen': l10n.systemActionsResultOffScreen,
        'stateCommandFeaturesDescription': l10n.stateCommandFeaturesDescription,
        'stateBundleBuiltIn': l10n.stateBundleBuiltIn,
        'rootAuthorizeRiskTitle': l10n.rootAuthorizeRiskTitle,
        'engineAccountBrowserFact': l10n.engineAccountBrowserFact,
        'engineSettingsVersionRequired': l10n.engineSettingsVersionRequired,
        'remoteThisPhoneDsh': l10n.remoteThisPhoneDsh,
      };
      final dshLeak = RegExp(r'\bDSH\b|dsh-go', caseSensitive: false);
      for (final entry in activeMobileStrings.entries) {
        expect(
          dshLeak.hasMatch(entry.value),
          isFalse,
          reason: 'Locale ${locale.languageCode} ${entry.key} leaked DSH: ${entry.value}',
        );
      }
      expect(l10n.stateSafeRepairPrompt('crash'), contains('DeepClub'));
      expect(l10n.stateSafeRepairPrompt('crash'), isNot(contains(RegExp(r'\bDSH\b'))));
      expect(l10n.voiceModeAutoHint, isNot(contains('DeepSeek')));
      expect(l10n.voiceModeAutoHint, isNot(contains('API')));
      expect(l10n.harmonyVoiceAutoHint, isNot(contains('DeepSeek')));
      expect(l10n.deepClubEngineCore, isNot(contains('DSH')));
      if (locale.languageCode != 'zh') {
        expect(l10n.deepClubThemePackPaperInkDesc, isNot(contains('宣纸')));
        expect(l10n.deepClubThemePackBambooCeladonDesc, isNot(contains('一汪青瓷')));
        expect(l10n.deepClubThemePackTerminalNoirDesc, isNot(contains('切角荧光')));
        expect(l10n.deepClubThemePackSakuraJournalDesc, isNot(contains('斜向樱粉')));
        expect(l10n.deepClubThemePackAmberCafeDesc, isNot(contains('头顶一盏')));
        if (locale.languageCode != 'ja') {
          expect(RegExp(r'[\u4E00-\u9FFF]').hasMatch(l10n.deepClubThemePackPaperInkDesc), isFalse);
          expect(RegExp(r'[\u4E00-\u9FFF]').hasMatch(l10n.deepClubThemePackBambooCeladonDesc), isFalse);
          expect(RegExp(r'[\u4E00-\u9FFF]').hasMatch(l10n.deepClubThemePackTerminalNoirDesc), isFalse);
          expect(RegExp(r'[\u4E00-\u9FFF]').hasMatch(l10n.deepClubThemePackSakuraJournalDesc), isFalse);
          expect(RegExp(r'[\u4E00-\u9FFF]').hasMatch(l10n.deepClubThemePackAmberCafeDesc), isFalse);
        }
      }
    }
  });

  test('ConversationExport redacts structured JSON and text secrets in tool results and array args', () {
    final t = DateTime.utc(2026, 12, 31, 10, 0);
    const secrets = [
      'camelAccessToken777888',
      'camelRefreshToken123456',
      'camelDbPassword999000',
      'listOpaqueToken111',
      'listOpaqueToken222',
      'arrayArgSecretToken333',
      'unstructuredDbPass444',
      'inlineListToken555',
      'splitChunkRefresh666',
    ];
    final exporter = ConversationExport(
      ConversationSource(
        title: 'Tool Output Security Check',
        items: [
          UserChatItem(seq: 1, text: 'Inspect API response', images: const [], files: const [], time: t),
          const ToolChatItem(
            seq: 2,
            callId: 'c1',
            name: 'mcp__auth__issue',
            arguments: '{"endpoint":"/oauth/token","maxTokens":4096}',
            status: ToolStatus.succeeded,
            resultParts: [
              TextPart(
                '{"accessToken":"camelAccessToken777888","refreshToken":"camelRefreshToken123456",'
                '"dbPassword":"camelDbPassword999000","tokens":["listOpaqueToken111","listOpaqueToken222"],'
                '"maxTokens":4096,"nextPageToken":"eyCursor123456"}',
              ),
            ],
          ),
          const ToolChatItem(
            seq: 3,
            callId: 'c2',
            name: 'mcp__batch__sync',
            arguments: '[{"accessToken":"arrayArgSecretToken333","tokens":["listOpaqueToken111"]}]',
            status: ToolStatus.succeeded,
            resultParts: [
              TextPart('Prompt tokens: 123456\ndbPassword=unstructuredDbPass444\n{"tokens":["inlineListToken555"]}'),
            ],
          ),
          const ToolChatItem(
            seq: 4,
            callId: 'c3',
            name: 'mcp__split__fetch',
            arguments: '{}',
            status: ToolStatus.succeeded,
            resultParts: [
              TextPart('{"refreshToken":'),
              TextPart('"splitChunkRefresh666"}'),
            ],
          ),
        ],
        events: [
          SessionLogEvent.fromJson({'seq': 1, 'type': 'turn/start', 'time': t.millisecondsSinceEpoch, 'data': <String, Object?>{}}),
          SessionLogEvent.fromJson({'seq': 2, 'type': 'tool/call', 'time': t.add(const Duration(seconds: 1)).millisecondsSinceEpoch, 'data': <String, Object?>{}}),
          SessionLogEvent.fromJson({'seq': 3, 'type': 'tool/call', 'time': t.add(const Duration(seconds: 2)).millisecondsSinceEpoch, 'data': <String, Object?>{}}),
          SessionLogEvent.fromJson({'seq': 4, 'type': 'tool/call', 'time': t.add(const Duration(seconds: 3)).millisecondsSinceEpoch, 'data': <String, Object?>{}}),
        ],
      ),
    );
    final share = exporter.build(now: t, tools: true, toolOutput: true);
    final deepclubJson = jsonEncode(share.toJson());
    final fileText = encodeConversationFile(share, const []);
    final html = conversationHtml(fileText, title: share.title);
    final md = conversationMarkdown(share);

    for (final secret in secrets) {
      expect(deepclubJson, isNot(contains(secret)), reason: '.deepclub JSON leaked $secret');
      expect(fileText, isNot(contains(secret)), reason: '.deepclub file leaked $secret');
      expect(html, isNot(contains(secret)), reason: '.html leaked $secret');
      expect(md, isNot(contains(secret)), reason: '.md leaked $secret');
    }
    expect(deepclubJson, contains('eyCursor123456'));
    expect(deepclubJson, contains('4096'));
    expect(deepclubJson, contains('Prompt tokens: 123456'));
    expect(redactText('Prompt tokens: 123456'), 'Prompt tokens: 123456');
    expect(redactText('maxTokens: 4096'), 'maxTokens: 4096');
    expect(redactText('{"accessToken":"camelAccessToken777888"}'), isNot(contains('777888')));
    expect(redactText('{"tokens":["inlineListToken555"]}'), isNot(contains('555')));
    expect(redactStructuredText('{"dbPassword":"camelDbPassword999000"}'), isNot(contains('999000')));

    // Prose label before secret assignment, quoted values with spaces, short secrets, and split chunks.
    const advSecrets = [
      'UserColonDbPass_U02B',
      'AsstColonAccess_X03C',
      'ColonApiKeyVal_C01A',
      'TailAfterSpace_Q01A',
      'pw995',
      'SplitPlainChunkLeak_L01A',
      'split_plain_bearer_L02B',
      'split_prefixed_json_L03C',
      'split_prefixed_tok_L04D',
      'NestedMapDbSecret_RT01',
      'NestedMapAccessTok_RT02',
      'DjangoAuthToken_RT03',
      'UnclosedQuotePass_RT04',
      'SubscriptApiKey_RT05',
      'EscapedListTok_RT06',
      'SubscriptDjango_RT07',
    ];
    final advShare = ConversationExport(
      ConversationSource(
        title: 'Adversarial Redaction Check',
        items: [
          UserChatItem(
            seq: 1,
            text:
                'Check credentials: dbPassword=UserColonDbPass_U02B and dbPassword=pw995\n'
                'Authorization: Token DjangoAuthToken_RT03\n'
                'Authorization: Token \$TOKEN\n'
                'config[\'api_key\'] = \'SubscriptApiKey_RT05\'\n'
                'headers["Authorization"] = "Token SubscriptDjango_RT07"',
            images: const [],
            files: const [],
            time: t,
          ),
          const ToolChatItem(
            seq: 2,
            callId: 'a1',
            name: 'bash',
            arguments: '{}',
            status: ToolStatus.succeeded,
            resultParts: [
              TextPart('Note: api_key=ColonApiKeyVal_C01A\ndbPassword="headPart TailAfterSpace_Q01A"\ndbPassword="UnclosedQuotePass_RT04\n"tokens": ["head\\\\EscapedListTok_RT06"]\nHTTP/1.1 200 OK\ndbPassword='),
              TextPart('SplitPlainChunkLeak_L01A\nAuthorization: Bearer '),
              TextPart('split_plain_bearer_L02B\nConfig: accessToken=AsstColonAccess_X03C\nResponse:\n{"accessToken":"'),
              TextPart('split_prefixed_json_L03C","tokens":["split_prefixed_tok_'),
              TextPart('L04D"]}'),
            ],
          ),
          const ToolChatItem(
            seq: 3,
            callId: 'a2',
            name: 'mcp__vault__read',
            arguments: '{}',
            status: ToolStatus.succeeded,
            resultParts: [
              TextPart('{"secrets":{"db":"NestedMapDbSecret_RT01"},"tokens":{"access":"NestedMapAccessTok_RT02","maxTokens":4096}}'),
            ],
          ),
        ],
        events: [
          SessionLogEvent.fromJson({'seq': 1, 'type': 'turn/start', 'time': t.millisecondsSinceEpoch, 'data': <String, Object?>{}}),
          SessionLogEvent.fromJson({'seq': 2, 'type': 'tool/call', 'time': t.add(const Duration(seconds: 1)).millisecondsSinceEpoch, 'data': <String, Object?>{}}),
          SessionLogEvent.fromJson({'seq': 3, 'type': 'tool/call', 'time': t.add(const Duration(seconds: 2)).millisecondsSinceEpoch, 'data': <String, Object?>{}}),
        ],
      ),
    ).build(now: t, tools: true, toolOutput: true);
    final advJson = jsonEncode(advShare.toJson());
    final advHtml = conversationHtml(encodeConversationFile(advShare, const []), title: advShare.title);
    final advMd = conversationMarkdown(advShare);
    for (final secret in advSecrets) {
      expect(advJson, isNot(contains(secret)), reason: 'Adversarial JSON leaked $secret');
      expect(advHtml, isNot(contains(secret)), reason: 'Adversarial HTML leaked $secret');
      expect(advMd, isNot(contains(secret)), reason: 'Adversarial MD leaked $secret');
    }
    expect(advJson, contains(r'Authorization: Token $TOKEN'));
    expect(advJson, contains('4096'));
  });

  test('diagnosticsMarkdown and DiagnosticsBundle report DeepClub sign-in without retired API Key or phone fields', () {
    final snap = DiagnosticsSnapshot(
      at: DateTime.utc(2026, 12, 31, 10, 0),
      status: const RuntimeStatus(phase: RuntimePhase.running, dshVersion: '0.3.2', nodeVersion: '24.22.1'),
      settings: const AppSettings(),
      deepClubSignedIn: true,
    );
    final md = diagnosticsMarkdown(snap);
    expect(md, contains('# DeepClub 本机诊断'));
    expect(md, contains('深云账号：已登录'));
    expect(md, isNot(contains('API Key')));
    expect(md, isNot(contains('自定义服务商')));
    expect(md, isNot(contains('对话字号')));
    expect(md, isNot(contains('手机操控')));
    expect(md, isNot(contains('DSH')));

    final summary = DiagnosticsBundle.summary(snap);
    expect(summary.containsKey('phone'), isFalse);
    final settings = DiagnosticsBundle.settingsSummary(snap.settings, deepClubSignedIn: snap.deepClubSignedIn);
    expect(settings['deepClubSignedIn'], isTrue);
    expect(settings.containsKey('hasApiKey'), isFalse);
    expect(settings.containsKey('customProviders'), isFalse);
    expect(settings.containsKey('chatTextScale'), isFalse);
    expect(settings.containsKey('webPhoneLayout'), isFalse);
  });

  testWidgets('SettingsScreen AppearanceEntryTile fits 360dp across all 6 locales with zero overflow', (tester) async {
    final prevLocale = AppLocale.current;
    addTearDown(() => AppLocale.use(prevLocale));
    for (final locale in AppLocale.all) {
      AppLocale.use(locale);
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          const SettingsScreen(),
          overrides: [
            deepClubAccountProvider.overrideWith(() => _StaticAccountController(_signedInAccount())),
            settingsProvider.overrideWith(() => TestSettings()),
            activeConnectionProvider.overrideWithValue(const AsyncData<HostConnection?>(null)),
            localConnectionProvider.overrideWith(NoLocalEngine.new),
            localRuntimeProvider.overrideWith(StaticRuntime.new),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'SettingsScreen overflowed in ${locale.languageCode}');
      expect(find.byType(AppearanceEntryTile), findsOneWidget);
      // Verify tiles with `value` align their right chevron flush with tiles without `value`,
      // and single-word titles like Notifications stay on one line.
      final appearanceBox = tester.getRect(find.byType(AppearanceEntryTile));
      final voiceFinder = find.byKey(const ValueKey('settings-voice'));
      if (voiceFinder.evaluate().isNotEmpty) {
        final voiceRect = tester.getRect(voiceFinder);
        expect((appearanceBox.right - voiceRect.right).abs(), lessThan(1.0));
        final notifTitle = find.text(AppLocale.l10n.pluginsNotifications);
        if (notifTitle.evaluate().isNotEmpty) {
          expect(
            tester.getSize(notifTitle.first).height,
            lessThan(30.0),
            reason: 'Notifications title wrapped in ${locale.languageCode}',
          );
        }
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('AppearancePage ThemePacksSection and PalettePicker fit 360dp in ru/ja with zero Chinese leaks', (tester) async {
    final prevLocale = AppLocale.current;
    addTearDown(() => AppLocale.use(prevLocale));
    for (final locale in [AppLocale.ru, AppLocale.ja]) {
      AppLocale.use(locale);
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          const AppearancePage(showThemePacks: true),
          overrides: [
            settingsProvider.overrideWith(() => TestSettings()),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'AppearancePage overflowed in ${locale.languageCode}');
      expect(find.byType(PalettePicker), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byType(ThemePacksSection),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'AppearancePage scroll overflowed in ${locale.languageCode}');
      expect(find.byType(ThemePacksSection), findsOneWidget);
      expect(find.textContaining('宣纸的细颗粒'), findsNothing);
      expect(find.textContaining('Mist Glass (Default)'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  test('all 6 Android i18n_strings.xml locales brand active service and safe-mode alerts as DeepClub', () {
    const dirs = ['values', 'values-zh', 'values-ja', 'values-ko', 'values-es', 'values-ru'];
    const keys = [
      'service_channel',
      'service_channel_description',
      'service_title',
      'service_starting',
      'service_starting_safe',
      'service_running',
      'service_running_safe',
      'service_stopped_title',
      'safe_auto_started',
      'safe_env_hazard',
      'safe_patch_hazard',
      'safe_stop_engine_first',
      'live_channel_description',
    ];
    final leak = RegExp(r'\bDSH\b|DeepSeek Harness', caseSensitive: false);
    for (final dir in dirs) {
      final file = File('android/app/src/main/res/$dir/i18n_strings.xml');
      expect(file.existsSync(), isTrue, reason: 'Missing ${file.path}');
      final xml = file.readAsStringSync();
      for (final key in keys) {
        final match = RegExp('<string\\s+name="$key"[^>]*>(.*?)</string>', dotAll: true).firstMatch(xml);
        expect(match, isNotNull, reason: 'Missing $key in ${file.path}');
        final value = match!.group(1)!;
        expect(leak.hasMatch(value), isFalse, reason: '${file.path} $key leaked upstream name: $value');
      }
    }
  });
}

class _FixedQuickPanelController extends QuickPanelController {
  @override
  QuickPanelPrefs build() => const QuickPanelPrefs(
    swipe: true,
    items: [DrawerDestination.engine, DrawerDestination.settings],
  );
}
