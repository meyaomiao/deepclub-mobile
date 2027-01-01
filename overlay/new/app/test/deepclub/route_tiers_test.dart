import 'package:dsh_app/deepclub/account_service.dart';
import 'package:dsh_app/deepclub/account_state.dart';
import 'package:dsh_app/deepclub/agent_config.dart';
import 'package:dsh_app/deepclub/route_tiers.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/ui/chat/chat_header.dart';
import 'package:dsh_app/ui/chat/model_sheet.dart';
import 'package:dsh_app/ui/chat/route_tier_pill.dart';
import 'package:dsh_app/ui/common/side_insets.dart';
import 'package:dsh_app/ui/common/status_dot.dart';
import 'package:dsh_app/ui/settings/deepclub_account_page.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_fonts.dart';
import 'ui_fixture.dart';

final _sampleRawConfig = <String, Object?>{
  'revision': 'sha256:tier-test',
  'base_url': 'https://deepclub.net',
  'api_key_env': 'DEEPCLUB_API_KEY',
  'available_route_tiers': ['sale', 'default', 'enterprise'],
  'providers': {
    'deepclub-openai': {
      'displayName': '深云 · OpenAI',
      'api': 'openai-responses',
      'baseURL': 'https://deepclub.net/v1',
      'apiKeyEnv': 'DEEPCLUB_API_KEY',
      'models': [
        {'id': 'gpt-6.2-sol', 'name': 'GPT-6.2 Sol'},
      ],
    },
    'deepclub-gemini': {
      'displayName': '深云 · Gemini',
      'api': 'google-generative-ai',
      'baseURL': 'https://deepclub.net/v1beta',
      'apiKeyEnv': 'DEEPCLUB_API_KEY',
      'models': [
        {'id': 'gemini-3.8-flash', 'name': 'Gemini 3.8 Flash'},
      ],
    },
    'deepclub-deepseek': {
      'displayName': '深云 · DeepSeek',
      'api': 'openai-completions',
      'baseURL': 'https://deepclub.net/v1',
      'apiKeyEnv': 'DEEPCLUB_API_KEY',
      'models': [
        {'id': 'deepseek-v4.1-flash', 'name': 'DeepSeek V4.1 Flash'},
      ],
    },
  },
  'models': [
    {
      'id': 'gpt-6.2-sol',
      'category': 'chat',
      'default_route_tier': 'default',
      'route_tiers': {
        'sale': {
          'currency': 'CNY',
          'unit': 'cny_per_million_tokens',
          'quantity': 'tokens',
          'min': {'input': 0.3, 'output': 1.5, 'cache_read': 0.03},
          'max': {'input': 0.3, 'output': 1.5},
        },
        'default': {
          'currency': 'CNY',
          'unit': 'cny_per_million_tokens',
          'quantity': 'tokens',
          'min': {'input': 0.6, 'output': 3.0, 'cache_read': 0.06},
          'max': {'input': 0.6, 'output': 3.0},
        },
        'enterprise': {
          'currency': 'CNY',
          'unit': 'cny_per_million_tokens',
          'quantity': 'tokens',
          'min': {'input': 2.4, 'output': 12.0, 'cache_read': 0.24},
          'max': {'input': 2.4, 'output': 12.0},
        },
      },
    },
    {
      'id': 'gemini-3.8-flash',
      'category': 'chat',
      'default_route_tier': 'sale',
      'route_tiers': {
        'sale': {
          'currency': 'CNY',
          'unit': 'cny_per_million_tokens',
          'quantity': 'tokens',
          'min': {'input': 0.26, 'output': 1.3},
          'max': {'input': 0.26, 'output': 1.3},
        },
      },
    },
    {
      'id': 'deepseek-v4.1-flash',
      'category': 'chat',
      'default_route_tier': 'default',
      'route_tiers': {
        'default': {
          'currency': 'CNY',
          'unit': 'cny_per_million_tokens',
          'quantity': 'tokens',
          'min': {'input': 1.2, 'output': 4.8},
          'max': {'input': 1.2, 'output': 4.8},
        },
      },
    },
  ],
};

class _FakeRouteTiersNotifier extends DeepClubRouteTiersNotifier {
  _FakeRouteTiersNotifier(this.initial);
  final DeepClubRouteTierStoreState initial;
  final List<(String, DeepClubRouteTier)> writes = [];

  @override
  DeepClubRouteTierStoreState build() => initial;

  @override
  Future<bool> setSessionTier(String sessionId, DeepClubRouteTier tier) async {
    writes.add((sessionId, tier));
    state = state.copyWith(prefs: state.prefs.withSessionTier(sessionId, tier));
    return true;
  }
}

class _StubSettingsCarrier extends DshCarrier {
  _StubSettingsCarrier(this.toolsValue);
  Map<String, Object?> toolsValue;
  int revision = 1;

  @override
  String get kind => 'stub-local';
  @override
  DshTracer? get tracer => null;
  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnimplementedError();
  @override
  Future<void> close() async {}

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == 'settings/describe') {
      return RpcOk({
        'writable': true,
        'hasDocument': true,
        'namespaces': [
          {
            'ns': 'deepclub-tools',
            'revision': revision,
            'value': toolsValue,
            'user': toolsValue,
          },
        ],
      });
    }
    if (endpoint == 'settings/mutate') {
      revision++;
      return RpcOk({
        'ns': 'deepclub-tools',
        'revision': revision,
        'value': toolsValue,
        'user': toolsValue,
      });
    }
    return RpcOk(const <String, Object?>{});
  }
}

class _MutableAccountController extends DeepClubAccountController {
  _MutableAccountController(this.initial);
  final DeepClubAccountState initial;

  @override
  DeepClubAccountState build() => initial;

  void emit(DeepClubAccountState next) => state = next;
}

class _FixedLocalConnectionController extends LocalConnectionController {
  _FixedLocalConnectionController(this.connection);
  final HostConnection? connection;

  @override
  Future<HostConnection?> build() async => connection;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);
  setUp(() => AppLocale.use(AppLocale.zhCN));

  test('DeepClubRouteTierCatalog parses multi-tier, sale-only, and single-tier standard models cleanly', () {
    final config = DeepClubAgentConfig.fromJson(_sampleRawConfig);
    final catalog = config.routeTierCatalog;
    expect(catalog.eligibleTiers, [DeepClubRouteTier.sale, DeepClubRouteTier.standard, DeepClubRouteTier.enterprise]);

    final sol = catalog['gpt-6.2-sol']!;
    expect(sol.isMultiTier, isTrue);
    expect(sol.showsPill, isTrue);
    expect(formatRouteTierPrice(sol.tiers[DeepClubRouteTier.sale], zh: true), '¥0.3 / ¥1.5');
    expect(formatRouteTierCachePrice(sol.tiers[DeepClubRouteTier.sale]), '¥0.03');

    final flash = catalog['gemini-3.8-flash']!;
    expect(flash.isSaleOnly, isTrue);
    expect(flash.showsPill, isTrue);
    expect(flash.effectiveTier(DeepClubRouteTier.standard), DeepClubRouteTier.sale);

    final ds = catalog['deepseek-v4.1-flash']!;
    expect(ds.isMultiTier, isFalse);
    expect(ds.isSaleOnly, isFalse);
    expect(ds.showsPill, isFalse);
  });

  test('formatDeepClubCny renders 2-decimal CNY amounts without multipliers', () {
    expect(formatDeepClubCny(1234000, 500000), '¥2.47');
    expect(formatDeepClubCny(0, 500000), '¥0.00');
    expect(formatDeepClubCny(500000, 0), '—');
  });

  testWidgets('RouteTierPill shows interactive sheet on local multi-tier model and hides on remote host', (
    tester,
  ) async {
    final config = DeepClubAgentConfig.fromJson(_sampleRawConfig);
    final tierNotifier = _FakeRouteTiersNotifier(const DeepClubRouteTierStoreState());
    final hostNotifier = UiHostController(HostRef.local);
    final fixture = DeepClubUiFixture(
      DeepClubUiScene.account,
      accountState: DeepClubAccountState(loaded: true, signedIn: true, engineReady: true, config: config),
    );
    addTearDown(fixture.close);

    Widget buildHost(ModelSelection selection) => ProviderScope(
      overrides: [
        deepClubAccountProvider.overrideWith(() => fixture.account),
        activeHostProvider.overrideWith(() => hostNotifier),
        deepClubRouteTiersProvider.overrideWith(() => tierNotifier),
        currentModelCatalogProvider.overrideWithValue(
          const ModelCatalog(defaultSelection: null, routableProviders: [], groups: [], failures: []),
        ),
      ],
      child: MaterialApp(
        theme: withTestFonts(buildLightTheme()),
        locale: AppLocale.zhCN,
        supportedLocales: AppLocale.supported,
        localizationsDelegates: L10n.localizationsDelegates,
        home: MirroredSideInsets(
          child: Scaffold(
            body: Center(
              child: RouteTierPill(sessionId: 'sess-1', selection: selection),
            ),
          ),
        ),
      ),
    );

    // 1. Multi-tier local model shows interactive pill and opens CNY price sheet.
    await tester.pumpWidget(buildHost(const ModelSelection(provider: 'deepclub-openai', model: 'gpt-6.2-sol')));
    await tester.pump();
    expect(find.byKey(const ValueKey('route-tier-trigger')), findsOneWidget);
    expect(find.text('标准'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('route-tier-trigger')));
    await tester.pumpAndSettle();
    expect(find.text('特价线路'), findsOneWidget);
    expect(find.text('标准线路'), findsOneWidget);
    expect(find.text('企业专线'), findsOneWidget);
    expect(find.text('¥0.3 / ¥1.5'), findsOneWidget);
    expect(find.text('¥2.4 / ¥12'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('route-tier-option-enterprise')));
    await tester.pumpAndSettle();
    expect(tierNotifier.writes, [('sess-1', DeepClubRouteTier.enterprise)]);
    expect(find.text('企业专线'), findsOneWidget);

    // 2. Sale-only model shows quiet read-only badge (no trigger button).
    await tester.pumpWidget(buildHost(const ModelSelection(provider: 'deepclub-gemini', model: 'gemini-3.8-flash')));
    await tester.pump();
    expect(find.byKey(const ValueKey('route-tier-pill-sale')), findsOneWidget);
    expect(find.byKey(const ValueKey('route-tier-trigger')), findsNothing);

    // 3. Single-tier standard model hides the pill entirely.
    await tester.pumpWidget(
      buildHost(const ModelSelection(provider: 'deepclub-deepseek', model: 'deepseek-v4.1-flash')),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('route-tier-trigger')), findsNothing);
    expect(find.byKey(const ValueKey('route-tier-pill-default')), findsNothing);

    // 4. Remote paired computer NEVER shows the local route-tier pill.
    hostNotifier.emit(const HostRef.gateway('gw-remote-1'));
    await tester.pumpWidget(buildHost(const ModelSelection(provider: 'deepclub-openai', model: 'gpt-6.2-sol')));
    await tester.pump();
    expect(find.byKey(const ValueKey('route-tier-trigger')), findsNothing);
  });

  testWidgets('DeepClubAccountPage renders CNY balance and read-only weekly subscription card', (tester) async {
    final fixture = DeepClubUiFixture(
      DeepClubUiScene.account,
      accountState: const DeepClubAccountState(
        loaded: true,
        signedIn: true,
        engineReady: true,
        user: fixtureUser,
        devices: fixtureDevices,
        bootstrap: {
          'user': {'quota': 12340000},
          'site': {'quota_per_unit': 500000},
          'subscription': {
            'active_count': 1,
            'plan_title': 'Pro 周限额计划',
            'total_quota': 25000000,
            'used_quota': 8750000,
            'remaining_quota': 16250000,
            'unlimited': false,
            'next_reset_time': 1767225600,
            'end_time': 1769817600,
          },
        },
      ),
    );
    addTearDown(fixture.close);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(fixture.app(home: const DeepClubAccountPage()));
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.textContaining('¥24.68'), findsOneWidget);
    expect(find.byKey(const ValueKey('deepclub-subscription-card')), findsOneWidget);
    expect(find.text('Pro 周限额计划'), findsOneWidget);
    expect(find.textContaining('¥32.50'), findsOneWidget);
    expect(find.textContaining('¥50.00'), findsOneWidget);
    expect(find.textContaining('倍率'), findsNothing);
    expect(find.textContaining('信用卡'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('route-tier state and pending pick clear on logout, account switch, and empty-tier config refresh', () async {
    final configWithTiers = DeepClubAgentConfig.fromJson(_sampleRawConfig);
    final configWithoutTiers = DeepClubAgentConfig.fromJson({
      ..._sampleRawConfig,
      'revision': 'sha256:tier-empty',
      'available_route_tiers': <String>[],
      'models': <Object?>[],
    });
    final carrier = _StubSettingsCarrier({
      'catalog': _sampleRawConfig,
      'routeTiers': {
        'defaultTier': 'default',
        'sessions': {'sess-a': 'enterprise'},
      },
    });
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);

    final accountController = _MutableAccountController(
      const DeepClubAccountState(
        loaded: true,
        signedIn: true,
        engineReady: true,
        user: {'id': 101, 'username': 'alice'},
      ),
    );
    final hostController = UiHostController(HostRef.local);
    final localConn = HostConnection(client: client, isLocal: true);
    final container = ProviderContainer(
      overrides: [
        deepClubAccountProvider.overrideWith(() => accountController),
        activeHostProvider.overrideWith(() => hostController),
        localConnectionProvider.overrideWith(() => _FixedLocalConnectionController(localConn)),
      ],
    );
    addTearDown(container.dispose);

    // Cold boot (signedIn: true, config: null) loads persisted local prefs & fallback catalog.
    await container.read(localConnectionProvider.future);
    container.read(deepClubRouteTiersProvider);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(container.read(deepClubRouteTiersProvider).prefs.preferredFor('sess-a'), DeepClubRouteTier.enterprise);
    expect(container.read(deepClubRouteTierCatalogProvider)['gpt-6.2-sol']?.isMultiTier, isTrue);

    container.read(pendingRouteTierProvider.notifier).select(DeepClubRouteTier.enterprise);
    expect(container.read(pendingRouteTierProvider), DeepClubRouteTier.enterprise);

    // Live config with empty route_tiers must NOT fall back to stale fallbackCatalog.
    accountController.emit(
      DeepClubAccountState(
        loaded: true,
        signedIn: true,
        engineReady: true,
        user: const {'id': 101, 'username': 'alice'},
        config: configWithoutTiers,
      ),
    );
    expect(container.read(deepClubRouteTierCatalogProvider).isEmpty, isTrue);

    // Restoring multi-tier config updates catalog cleanly.
    accountController.emit(
      DeepClubAccountState(
        loaded: true,
        signedIn: true,
        engineReady: true,
        user: const {'id': 101, 'username': 'alice'},
        config: configWithTiers,
      ),
    );
    expect(container.read(deepClubRouteTierCatalogProvider)['gpt-6.2-sol']?.isMultiTier, isTrue);

    // Logout must immediately clear prefs, fallbackCatalog, catalog, and pending pick even if local engine stays up.
    accountController.emit(const DeepClubAccountState(loaded: true, signedIn: false));
    expect(container.read(deepClubRouteTiersProvider).prefs.sessions, isEmpty);
    expect(container.read(deepClubRouteTiersProvider).fallbackCatalog.isEmpty, isTrue);
    expect(container.read(deepClubRouteTierCatalogProvider).isEmpty, isTrue);
    expect(container.read(pendingRouteTierProvider), isNull);

    // Account switch (user A -> user B) clears previous user's pending pick and reloads new engine state.
    accountController.emit(
      DeepClubAccountState(
        loaded: true,
        signedIn: true,
        engineReady: true,
        user: const {'id': 101, 'username': 'alice'},
        config: configWithTiers,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    container.read(pendingRouteTierProvider.notifier).select(DeepClubRouteTier.sale);
    expect(container.read(pendingRouteTierProvider), DeepClubRouteTier.sale);

    carrier.toolsValue = {
      'catalog': <String, Object?>{},
      'routeTiers': {'defaultTier': 'default', 'sessions': <String, Object?>{}},
    };
    accountController.emit(
      DeepClubAccountState(
        loaded: true,
        signedIn: true,
        engineReady: true,
        user: const {'id': 202, 'username': 'bob'},
        config: configWithTiers,
      ),
    );
    expect(container.read(pendingRouteTierProvider), isNull);
    expect(container.read(deepClubRouteTiersProvider).prefs.sessions, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(container.read(deepClubRouteTiersProvider).prefs.sessions, isEmpty);
  });

  testWidgets('ChatHeader lays out ModelChip and enterprise RouteTierPill cleanly at 360dp without overflow', (
    tester,
  ) async {
    final config = DeepClubAgentConfig.fromJson(_sampleRawConfig);
    final tierNotifier = _FakeRouteTiersNotifier(
      const DeepClubRouteTierStoreState(
        prefs: DeepClubRouteTierPrefs(sessions: {'sess-wide': DeepClubRouteTier.enterprise}),
      ),
    );
    final hostNotifier = UiHostController(HostRef.local);
    final fixture = DeepClubUiFixture(
      DeepClubUiScene.account,
      accountState: DeepClubAccountState(loaded: true, signedIn: true, engineReady: true, config: config),
    );
    addTearDown(fixture.close);

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.reset);

    const selection = ModelSelection(provider: 'deepclub-openai', model: 'gpt-6.2-sol', reasoningEffort: 'high');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          deepClubAccountProvider.overrideWith(() => fixture.account),
          activeHostProvider.overrideWith(() => hostNotifier),
          deepClubRouteTiersProvider.overrideWith(() => tierNotifier),
          currentModelCatalogProvider.overrideWithValue(
            ModelCatalog.fromJson({
              'default': {'provider': 'deepclub-openai', 'model': 'gpt-6.2-sol', 'reasoningEffort': 'high'},
              'routableProviders': ['deepclub-openai'],
              'groups': [
                {
                  'id': 'deepclub-openai',
                  'name': '深云 · OpenAI',
                  'models': [
                    {
                      'id': 'gpt-6.2-sol',
                      'name': 'GPT-6.2 Sol',
                      'reasoning': {
                        'defaultEffort': 'high',
                        'efforts': [
                          {'id': 'high', 'name': '高'},
                        ],
                      },
                    },
                  ],
                },
              ],
              'failures': <Object?>[],
            }),
          ),
        ],
        child: MaterialApp(
          theme: withTestFonts(buildLightTheme()),
          locale: AppLocale.zhCN,
          supportedLocales: AppLocale.supported,
          localizationsDelegates: L10n.localizationsDelegates,
          home: MirroredSideInsets(
            child: Scaffold(
              body: ChatHeader(
                title: '超长对话标题用于验证窄屏顶栏不溢出也不挤压',
                status: const HeaderStatus(StatusTone.ok, '本机'),
                dshSession: false,
                onOpenDrawer: () {},
                onNewChat: () {},
                trailing: ModelChip(selection: selection, onSelected: (_) {}, grouped: true),
                trailingAccessory: const RouteTierPill(
                  sessionId: 'sess-wide',
                  selection: selection,
                  compact: true,
                  margin: EdgeInsets.only(left: AppSpace.xs),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('route-tier-pill-enterprise')), findsOneWidget);
    expect(find.text('企业专线'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Cold-start ChatHeader at 360dp 1.3x keeps ModelChip readable beside RouteTierPill in EN and ZH', (
    tester,
  ) async {
    final config = DeepClubAgentConfig.fromJson(_sampleRawConfig);
    final tierNotifier = _FakeRouteTiersNotifier(
      const DeepClubRouteTierStoreState(
        prefs: DeepClubRouteTierPrefs(defaultTier: DeepClubRouteTier.enterprise),
      ),
    );
    final hostNotifier = UiHostController(HostRef.local);
    final fixture = DeepClubUiFixture(
      DeepClubUiScene.account,
      accountState: DeepClubAccountState(loaded: true, signedIn: true, engineReady: true, config: config),
    );
    addTearDown(fixture.close);

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.reset);

    const selection = ModelSelection(provider: 'deepclub-openai', model: 'gpt-6.2-sol');
    for (final (locale, title, status) in [
      (AppLocale.en, 'New chat', 'This phone'),
      (AppLocale.zhCN, '新对话', '本机'),
    ]) {
      AppLocale.use(locale);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            deepClubAccountProvider.overrideWith(() => fixture.account),
            activeHostProvider.overrideWith(() => hostNotifier),
            deepClubRouteTiersProvider.overrideWith(() => tierNotifier),
            currentModelCatalogProvider.overrideWithValue(
              ModelCatalog.fromJson({
                'default': {'provider': 'deepclub-openai', 'model': 'gpt-6.2-sol'},
                'routableProviders': ['deepclub-openai'],
                'groups': [
                  {
                    'id': 'deepclub-openai',
                    'name': 'DeepClub · OpenAI',
                    'models': [
                      {'id': 'gpt-6.2-sol', 'name': 'GPT-6.2 Sol'},
                    ],
                  },
                ],
                'failures': <Object?>[],
              }),
            ),
          ],
          child: MaterialApp(
            theme: withTestFonts(buildLightTheme()),
            locale: locale,
            supportedLocales: AppLocale.supported,
            localizationsDelegates: L10n.localizationsDelegates,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.3)),
              child: child!,
            ),
            home: MirroredSideInsets(
              child: Scaffold(
                body: ChatHeader(
                  title: title,
                  status: HeaderStatus(StatusTone.ok, status),
                  dshSession: false,
                  onOpenDrawer: () {},
                  trailing: ModelChip(selection: selection, onSelected: (_) {}, grouped: true),
                  trailingAccessory: const RouteTierPill(
                    sessionId: null,
                    selection: selection,
                    compact: true,
                    margin: EdgeInsets.only(left: AppSpace.xs),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final chipRect = tester.getRect(find.byType(ModelChip));
      expect(chipRect.width, greaterThanOrEqualTo(96.0), reason: 'ModelChip must not collapse at $locale 1.3x');
      expect(find.descendant(of: find.byType(ModelChip), matching: find.text('GPT 6.2 Sol')), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });
}
