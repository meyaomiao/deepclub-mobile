import 'package:dsh_app/deepclub/account_state.dart';
import 'package:dsh_app/deepclub/agent_config.dart';
import 'package:dsh_app/deepclub/media_catalog.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/media/media_format.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/media_generation.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/media/generate_mode.dart';
import 'package:dsh_app/ui/chat/media/generate_sheet.dart';
import 'package:dsh_app/ui/chat/media/media_card.dart';
import 'package:dsh_app/ui/chat/media/media_viewer.dart';
import 'package:dsh_app/ui/chat/tool_view.dart';
import 'package:dsh_app/ui/common/tool_glyph.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';

Map<String, Object?> realisticDeepClubMediaConfig() => {
  'revision': 'sha256:media-test-r1',
  'base_url': 'https://deepclub.net',
  'api_key_env': 'DEEPCLUB_API_KEY',
  'providers': {
    'deepclub-openai': {
      'displayName': '深云 · OpenAI',
      'api': 'openai-responses',
      'baseURL': 'https://deepclub.net/v1',
      'apiKeyEnv': 'DEEPCLUB_API_KEY',
      'models': [
        {'id': 'gpt-6.3-astra', 'name': 'GPT-6.3 Astra'},
      ],
    },
  },
  'tools': {
    'image_generation': {
      'enabled': true,
      'model_ids': ['seedream-5.5', 'gpt-image-2', 'seedream-5.0-pro', 'seedream-5.0-flash'],
    },
    'image_editing': {
      'enabled': true,
      'model_ids': ['gpt-image-2', 'seedream-5.5'],
    },
    'video': {
      'enabled': true,
      'model_ids': ['Muse-Video', 'MiniMax-H3-Turbo', 'Seedance-2.5-count'],
    },
  },
  'models': [
    {
      'id': 'seedream-5.5',
      'name': 'Seedream 5.5 · 旗舰',
      'category': 'image',
      'endpoints': ['/v1/images/generations', '/v1/images/edits'],
      'media': {'resolution': '1.5K', 'max_images': 4},
      'price': {
        'currency': 'CNY',
        'min': {'per_call': 0.4},
        'max': {'per_call': 1.0},
      },
      'specifications': [
        {
          'key': '1.5K',
          'media': {
            'resolution': '1.5K',
            'max_images': 4,
            'ratios': [
              {'ratio': '1:1', 'size': '1536x1536'},
              {'ratio': '3:4', 'size': '1344x1792'},
              {'ratio': '16:9', 'size': '1920x1080'},
            ],
          },
          'price': {
            'currency': 'CNY',
            'min': {'per_call': 0.4},
            'max': {'per_call': 0.4},
          },
        },
        {
          'key': '2K',
          'media': {
            'resolution': '2K',
            'max_images': 4,
            'ratios': [
              {'ratio': '1:1', 'size': '2048x2048'},
              {'ratio': '3:4', 'size': '1728x2304'},
              {'ratio': '16:9', 'size': '2560x1440'},
            ],
          },
          'price': {
            'currency': 'CNY',
            'min': {'per_call': 1.0},
            'max': {'per_call': 1.0},
          },
        },
      ],
    },
    {
      'id': 'gpt-image-2',
      'name': 'GPT Image 2',
      'category': 'image',
      'endpoints': ['/v1/images/generations', '/v1/images/edits'],
      'media': {'resolution': '1K', 'max_images': 4},
      'price': {
        'currency': 'CNY',
        'min': {'per_call': 0.16},
        'max': {'per_call': 0.2},
      },
      'specifications': [
        for (final (key, cost) in [('1K', 0.16), ('2K', 0.16), ('4K', 0.2)])
          {
            'key': key,
            'media': {
              'resolution': key,
              'max_images': 4,
              'ratios': [
                for (final r in ['16:9', '1:1', '21:9', '2:3', '3:2', '3:4', '4:3', '4:5', '5:4', '9:16', 'auto'])
                  {'ratio': r, 'size': '1024x1024'},
              ],
            },
            'price': {
              'currency': 'CNY',
              'min': {'per_call': cost},
              'max': {'per_call': cost},
            },
          },
      ],
    },
    {
      'id': 'seedream-5.0-pro',
      'name': 'Seedream 5.0',
      'category': 'image',
      'endpoints': ['/v1/images/generations'],
      'media': {'resolution': '2K', 'max_images': 2},
      'price': {
        'currency': 'CNY',
        'min': {'per_call': 0.3},
        'max': {'per_call': 0.3},
      },
    },
    {
      'id': 'seedream-5.0-flash',
      'name': 'Seedream 5.0',
      'category': 'image',
      'endpoints': ['/v1/images/generations'],
      'media': {'resolution': '1K', 'max_images': 2},
      'price': {
        'currency': 'CNY',
        'min': {'per_call': 0.12},
        'max': {'per_call': 0.12},
      },
    },
    {
      'id': 'Muse-Video',
      'name': 'Muse Video',
      'category': 'video',
      'endpoints': ['/v1/videos'],
      'media': {'video_protocol': 'openai', 'resolution': '720p', 'duration_seconds': 5, 'reference_images': true},
      'price': {
        'currency': 'CNY',
        'min': {'per_call': 1.0},
        'max': {'per_call': 1.0},
      },
    },
    {
      'id': 'MiniMax-H3-Turbo',
      'name': 'MiniMax H3 Turbo',
      'category': 'video',
      'endpoints': ['/v1/video/generations'],
      'media': {'video_protocol': 'generations', 'resolution': '480p', 'duration_seconds': 5, 'reference_images': true},
      'specifications': [
        {
          'key': '480p-5s',
          'media': {
            'video_protocol': 'generations',
            'resolution': '480p',
            'duration_seconds': 5,
            'reference_images': true,
            'ratios': [
              {'ratio': '16:9', 'size': '854x480'},
              {'ratio': '9:16', 'size': '480x854'},
            ],
          },
          'price': {
            'currency': 'CNY',
            'min': {'per_call': 0.45},
            'max': {'per_call': 0.45},
          },
        },
        {
          'key': '480p-10s',
          'media': {
            'video_protocol': 'generations',
            'resolution': '480p',
            'duration_seconds': 10,
            'reference_images': true,
            'ratios': [
              {'ratio': '16:9', 'size': '854x480'},
              {'ratio': '9:16', 'size': '480x854'},
            ],
          },
          'price': {
            'currency': 'CNY',
            'min': {'per_call': 0.85},
            'max': {'per_call': 0.85},
          },
        },
        {
          'key': '1080p-5s',
          'media': {
            'video_protocol': 'generations',
            'resolution': '1080p',
            'duration_seconds': 5,
            'reference_images': true,
            'ratios': [
              {'ratio': '16:9', 'size': '1920x1080'},
              {'ratio': '9:16', 'size': '1080x1920'},
            ],
          },
          'price': {
            'currency': 'CNY',
            'min': {'per_call': 1.2},
            'max': {'per_call': 1.2},
          },
        },
      ],
    },
    {
      'id': 'Seedance-2.5-count',
      'name': 'Seedance 2.5',
      'category': 'video',
      'endpoints': ['/v1/video/generations'],
      'media': {'video_protocol': 'generations', 'resolution': '720p', 'duration_seconds': 5, 'reference_images': true},
      'specifications': [
        for (var sec = 4; sec <= 15; sec++)
          {
            'key': '720p-${sec}s',
            'media': {
              'video_protocol': 'generations',
              'resolution': '720p',
              'duration_seconds': sec,
              'reference_images': true,
              'ratios': [
                {'ratio': '16:9', 'size': '1280x720'},
                {'ratio': '9:16', 'size': '720x1280'},
              ],
            },
            'price': {
              'currency': 'CNY',
              'min': {'per_call': sec * 0.15},
              'max': {'per_call': sec * 0.15},
            },
          },
      ],
    },
  ],
};

class _FixedAccountController extends DeepClubAccountController {
  _FixedAccountController(this._value);
  final DeepClubAccountState _value;

  @override
  DeepClubAccountState build() => _value;
}

class _FixedActiveHost extends ActiveHostController {
  _FixedActiveHost(this._host);
  final HostRef _host;

  @override
  HostRef build() => _host;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('DeepClubMediaCatalog parsing and spec-exact pricing', () {
    test('parses multi-spec models, deduplicates colliding names, sanitizes middle dot, and picks defaults', () {
      final catalog = DeepClubMediaCatalog.fromRawCatalog(realisticDeepClubMediaConfig());
      expect(catalog.isNotEmpty, isTrue);

      // Middle dot sanitized so GenerateHeader stays unambiguous.
      expect(catalog['seedream-5.5']!.label, 'Seedream 5.5 - 旗舰');
      expect(GenerateModelTag.expressible(catalog['seedream-5.5']!.label), isTrue);

      // Duplicate family names fall back to exact ids.
      expect(catalog['seedream-5.0-pro']!.label, 'seedream-5.0-pro');
      expect(catalog['seedream-5.0-flash']!.label, 'seedream-5.0-flash');

      // Preferred defaults match runtime/deepclub-tools/src/config.js.
      expect(catalog.defaultModelFor(GenerateKind.image)!.id, 'gpt-image-2');
      expect(catalog.defaultModelFor(GenerateKind.video)!.id, 'MiniMax-H3-Turbo');

      // 10 ratios (with 'auto' filtered out) in friendly UX order.
      final gptImg = catalog['gpt-image-2']!;
      expect(gptImg.ratios, hasLength(10));
      expect(gptImg.ratios.first, '1:1');
      expect(gptImg.ratios, isNot(contains('auto')));
      expect(gptImg.qualities, ['1K', '2K', '4K']);
      expect(gptImg.edit, isTrue);
      expect(gptImg.maxRefs, 16);

      // Video frame capabilities follow protocol.
      expect(catalog['Muse-Video']!.firstFrame, isTrue);
      expect(catalog['Muse-Video']!.lastFrame, isFalse);
      expect(catalog['Muse-Video']!.maxRefs, 1);
      expect(catalog['MiniMax-H3-Turbo']!.firstFrame, isTrue);
      expect(catalog['MiniMax-H3-Turbo']!.lastFrame, isTrue);
      expect(catalog['MiniMax-H3-Turbo']!.maxRefs, 2);

      // Dynamic duration filtering by video resolution.
      expect(catalog.durationsFor('MiniMax-H3-Turbo', resolution: '480p'), [5, 10]);
      expect(catalog.durationsFor('MiniMax-H3-Turbo', resolution: '1080p'), [5]);
      expect(catalog.durationsFor('Seedance-2.5-count', resolution: '720p'), [for (var s = 4; s <= 15; s++) s]);

      // Exact non-linear per-spec CNY estimates.
      final img2x1k = catalog.estimateCost(
        service: deepClubMediaServiceId,
        modelId: 'gpt-image-2',
        kind: GenerateKind.image,
        quality: '1K',
        count: 2,
      );
      expect(img2x1k!.isExact, isTrue);
      expect(img2x1k.min, closeTo(0.32, 1e-6));

      final img4k = catalog.estimateCost(
        service: deepClubMediaServiceId,
        modelId: 'gpt-image-2',
        kind: GenerateKind.image,
        quality: '4K',
      );
      expect(img4k!.min, closeTo(0.20, 1e-6));

      final vid480p10s = catalog.estimateCost(
        service: deepClubMediaServiceId,
        modelId: 'MiniMax-H3-Turbo',
        kind: GenerateKind.video,
        resolution: '480p',
        seconds: 10,
      );
      expect(vid480p10s!.min, closeTo(0.85, 1e-6));

      final vid1080p5s = catalog.estimateCost(
        service: deepClubMediaServiceId,
        modelId: 'MiniMax-H3-Turbo',
        kind: GenerateKind.video,
        resolution: '1080p',
        seconds: 5,
      );
      expect(vid1080p5s!.min, closeTo(1.20, 1e-6));
    });

    test('fitToDeepClub snaps video duration when resolution drops 10s', () {
      final dc = DeepClubMediaCatalog.fromRawCatalog(realisticDeepClubMediaConfig());
      final mediaCatalog = dc.toMediaCatalog();
      final initial = const GenerateParams(
        kind: GenerateKind.video,
        model: MediaModelRef(
          namespace: deepClubMediaNamespace,
          service: deepClubMediaServiceId,
          id: 'MiniMax-H3-Turbo',
          label: 'MiniMax H3 Turbo',
        ),
        resolution: '480p',
        seconds: 10,
      ).fitTo(mediaCatalog).fitToDeepClub(dc);
      expect(initial.resolution, '480p');
      expect(initial.seconds, 10);

      final switched = initial.copyWith(resolution: '1080p').fitTo(mediaCatalog).fitToDeepClub(dc);
      expect(switched.resolution, '1080p');
      expect(switched.seconds, 5);
    });

    test('deepClubMediaCatalogProvider isolates remote hosts and signed-out state', () {
      final config = DeepClubAgentConfig.fromJson(realisticDeepClubMediaConfig());
      final signedInState = DeepClubAccountState(loaded: true, signedIn: true, engineReady: true, config: config);

      final localContainer = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedActiveHost(HostRef.local)),
          deepClubAccountProvider.overrideWith(() => _FixedAccountController(signedInState)),
        ],
      );
      addTearDown(localContainer.dispose);
      expect(localContainer.read(deepClubMediaCatalogProvider).isNotEmpty, isTrue);
      expect(localContainer.read(mediaPluginProvider), MediaPluginState.ready);
      expect(localContainer.read(mediaCatalogProvider).configured, isTrue);

      final remoteContainer = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedActiveHost(const HostRef.gateway('pc-1'))),
          deepClubAccountProvider.overrideWith(() => _FixedAccountController(signedInState)),
        ],
      );
      addTearDown(remoteContainer.dispose);
      expect(remoteContainer.read(deepClubMediaCatalogProvider).isEmpty, isTrue);

      final signedOutContainer = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedActiveHost(HostRef.local)),
          deepClubAccountProvider.overrideWith(() => _FixedAccountController(const DeepClubAccountState(loaded: true))),
        ],
      );
      addTearDown(signedOutContainer.dispose);
      expect(signedOutContainer.read(deepClubMediaCatalogProvider).isEmpty, isTrue);
    });

    test('mediaKeyRefsOf reads DEEPCLUB_API_KEY from deepclub-tools catalog', () {
      final ns = SettingsNamespaceView.fromJson({
        'ns': 'deepclub-tools',
        'schema': {'type': 'object', 'meta': {}, 'dict': {}},
        'value': {'catalog': realisticDeepClubMediaConfig()},
        'revision': 1,
      });
      expect(mediaKeyRefsOf({'deepclub-tools': ns}), contains('DEEPCLUB_API_KEY'));
    });
  });

  group('GenerateSheet narrow-phone UX and concrete CNY pricing', () {
    testWidgets('360dp narrow screen renders 10 ratios, exact CNY costs, and video resolution->duration snapping', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(720, 1560);
      addTearDown(tester.view.reset);

      final dc = DeepClubMediaCatalog.fromRawCatalog(realisticDeepClubMediaConfig());
      final mediaCatalog = dc.toMediaCatalog();
      var current = const GenerateParams().startOn(mediaCatalog).fitToDeepClub(dc);
      final controller = GenerateSheetController(current, (next) => current = next);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: SingleChildScrollView(
              child: GenerateSheet(controller: controller),
            ),
          ),
          overrides: [
            deepClubMediaCatalogProvider.overrideWithValue(dc),
            mediaCatalogProvider.overrideWithValue(mediaCatalog),
            mediaPluginProvider.overrideWithValue(MediaPluginState.ready),
          ],
        ),
      );
      await pumpFrames(tester);

      // Default image model gpt-image-2 at 1K -> ¥0.16, 10 ratios rendered without overflow.
      expect(find.text('GPT Image 2'), findsOneWidget);
      expect(find.text('约 ¥0.16'), findsOneWidget);
      expect(find.text('1:1'), findsOneWidget);
      expect(find.text('4K'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Tapping 4K updates exact CNY cost to ¥0.20.
      await tester.tap(find.text('4K'));
      await pumpFrames(tester);
      expect(find.text('约 ¥0.20'), findsOneWidget);
      expect(current.quality, '4K');

      // Switch to video -> MiniMax H3 Turbo at 480p 5s -> ¥0.45.
      await tester.tap(find.text('视频'));
      await pumpFrames(tester);
      expect(find.text('MiniMax H3 Turbo'), findsOneWidget);
      expect(find.text('约 ¥0.45'), findsOneWidget);
      expect(find.text('5 秒'), findsOneWidget);
      expect(find.text('10 秒'), findsOneWidget);

      // Tap 10s -> non-linear ¥0.85.
      await tester.tap(find.text('10 秒'));
      await pumpFrames(tester);
      expect(find.text('约 ¥0.85'), findsOneWidget);
      expect(current.seconds, 10);

      // Tap 1080p -> 10s is unsupported at 1080p, snaps to 5s and updates cost to ¥1.20.
      await tester.tap(find.text('1080p'));
      await pumpFrames(tester);
      expect(current.resolution, '1080p');
      expect(current.seconds, 5);
      expect(find.text('约 ¥1.20'), findsOneWidget);
      expect(find.text('10 秒'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('model picker shows concrete CNY unit prices with zero multiplier wording', (tester) async {
      usePhoneView(tester);
      final dc = DeepClubMediaCatalog.fromRawCatalog(realisticDeepClubMediaConfig());
      final mediaCatalog = dc.toMediaCatalog();
      final controller = GenerateSheetController(
        const GenerateParams().startOn(mediaCatalog).fitToDeepClub(dc),
        (_) {},
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showGenerateSheet(context, params: controller.value, onChanged: (_) {}),
                child: const Text('open'),
              ),
            ),
          ),
          overrides: [
            deepClubMediaCatalogProvider.overrideWithValue(dc),
            mediaCatalogProvider.overrideWithValue(mediaCatalog),
            mediaPluginProvider.overrideWithValue(MediaPluginState.ready),
          ],
        ),
      );
      await tester.tap(find.text('open'));
      await pumpFrames(tester);
      await tester.tap(find.text('模型'));
      await pumpFrames(tester);

      expect(find.text('GPT Image 2'), findsOneWidget);
      expect(find.text('¥0.16 起'), findsOneWidget);
      expect(find.text('Seedream 5.5 - 旗舰'), findsOneWidget);
      expect(find.text('¥0.40 起'), findsOneWidget);
      expect(find.text('¥0.30 / 张'), findsOneWidget);
      expect(find.text(appL10n.deepClubAccount), findsOneWidget);
      expect(find.textContaining('倍率'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('ChatScreen native Generation Mode and tool presentation', () {
    testWidgets('+ -> 生成 enters DeepClub generation mode and emits pinned HEADER-V1', (tester) async {
      usePhoneView(tester);
      final dc = DeepClubMediaCatalog.fromRawCatalog(realisticDeepClubMediaConfig());
      final mediaCatalog = dc.toMediaCatalog();
      final harness = ChatHarness(session: 's1');

      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          overrides: [
            ...harness.overrides,
            deepClubMediaCatalogProvider.overrideWithValue(dc),
            mediaCatalogProvider.overrideWithValue(mediaCatalog),
            mediaPluginProvider.overrideWithValue(MediaPluginState.ready),
          ],
        ),
      );
      await pumpFrames(tester);

      await tester.tap(find.bySemanticsLabel(appL10n.chatAddAttachment));
      await pumpFrames(tester);
      expect(find.text(appL10n.mediaGenerateTile), findsOneWidget);
      await tester.tap(find.text(appL10n.mediaGenerateTile));
      await pumpFrames(tester);

      expect(find.byType(GenerateCapsule), findsOneWidget);
      await tester.enterText(find.byType(TextField), '窗台上的橘猫');
      await tester.pump();
      await tester.tap(find.byIcon(AppIcons.send));
      await pumpFrames(tester);

      expect(harness.controllers['s1']!.sent, [
        '〔生成图像 · 1:1 · 1 张 · GPT Image 2〈deepclub/gpt-image-2〉〕\n窗台上的橘猫',
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('ToolGlyphs and ToolView render localized titles and clean summaries for all deepclub_* tools', () {
      const expected = {
        'deepclub_generate_image': '生成图像',
        'deepclub_edit_image': '编辑图像',
        'deepclub_generate_video': '生成视频',
        'deepclub_get_result': '查看生成进度',
        'deepclub_resume_media': '恢复生成任务',
        'deepclub_list_media_models': '查看可用创作模型',
        'deepclub_list_media_images': '查看会话图片',
        'deepclub_embed': '生成向量',
      };
      for (final entry in expected.entries) {
        expect(ToolGlyphs.labelFor(entry.key), entry.value);
      }

      final view = ToolView.of(
        ToolChatItem(
          seq: 1,
          callId: 'c1',
          name: 'deepclub_generate_image',
          arguments: '{"model":"gpt-image-2","prompt":"日落海边灯塔"}',
          status: ToolStatus.succeeded,
        ),
      );
      expect(view.verb, '生成图像');
      expect(view.summary, 'gpt-image-2 · 日落海边灯塔');

      final listModelsView = ToolView.of(
        ToolChatItem(
          seq: 2,
          callId: 'c2',
          name: 'deepclub_list_media_models',
          arguments: '{"tool":"deepclub_generate_image","model":"gpt-image-2"}',
          status: ToolStatus.succeeded,
        ),
      );
      expect(listModelsView.verb, '查看可用创作模型');
      expect(listModelsView.summary, '生成图像 · gpt-image-2');
    });

    test('QA regressions: approval singleQuestion exclusion, imageMask frameLabels, and mixed-aspect grid', () {
      final approvalReq = UserQuestionRequest(
        eventId: 'ev-1',
        sessionId: 's1',
        questions: const [
          UserQuestion(
            id: 'deepclub-media-approval',
            header: '费用确认',
            question: '确认提交？',
            options: [QuestionOption('允许本次生成', null), QuestionOption('拒绝', null)],
            intent: {'kind': 'approval', 'approve': '允许本次生成', 'reject': '拒绝'},
          ),
        ],
      );
      expect(ChatState(questions: [approvalReq]).singleQuestion, isNull);

      const singleFrameModel = MediaModel(
        id: 'Muse-Video',
        label: 'Muse Video',
        kind: GenerateKind.video,
        maxRefs: 1,
        firstFrame: true,
        lastFrame: false,
      );
      final mixedLabels = frameLabels(
        GenerateParams.video,
        singleFrameModel,
        3,
        imageMask: const [false, true, true],
      );
      expect(mixedLabels[0], isNull);
      expect(mixedLabels[1]!.text, '首帧');
      expect(mixedLabels[1]!.dimmed, isFalse);
      expect(mixedLabels[2]!.text, '尾帧');
      expect(mixedLabels[2]!.dimmed, isTrue);

      const textOnlyVideo = MediaModel(
        id: 'text-only',
        label: 'Text Only',
        kind: GenerateKind.video,
        maxRefs: 0,
        firstFrame: false,
        lastFrame: false,
      );
      final dimmedFirst = frameLabels(GenerateParams.video, textOnlyVideo, 1, imageMask: const [true]);
      expect(dimmedFirst.single!.dimmed, isTrue);

      final mixedMeta = MediaMeta.fromJson({
        'v': 1,
        'rid': 'm_mixed',
        'kind': 'image',
        'status': 'done',
        'request': {'aspect': '1:1', 'n': 2},
        'items': [
          {'path': '/w/a.png', 'mime': 'image/png', 'width': 240, 'height': 600},
          {'path': '/w/b.png', 'mime': 'image/png', 'width': 720, 'height': 240},
        ],
      })!;
      expect(mediaAspectOf(mixedMeta), 1.0);
    });

    testWidgets('balance-insufficient MediaCard exposes DeepClub account action', (tester) async {
      usePhoneView(tester);
      final meta = MediaMeta.fromJson({
        'v': 1,
        'rid': 'm_bal',
        'kind': 'image',
        'status': 'failed',
        'items': <Object?>[],
        'request': {'provider': 'deepclub', 'n': 1},
        'error': {'code': 'balance', 'message': 'Insufficient balance'},
      })!;
      await tester.pumpWidget(testApp(Scaffold(body: MediaCard(meta: meta))));
      expect(find.text(appL10n.mediaErrorBalance), findsOneWidget);
      expect(find.text(appL10n.deepClubAccount), findsOneWidget);
    });

    testWidgets('MediaDetails sheet at 360dp keeps provenance label untruncated and filename on one line', (
      tester,
    ) async {
      usePhoneView(tester);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 780);
      final meta = MediaMeta.fromJson({
        'v': 1,
        'rid': 'm_det',
        'kind': 'image',
        'status': 'done',
        'prompt': 'Test prompt',
        'cost': {'estimate': 0.75, 'currency': 'CNY'},
        'provenance': {'c2pa': true, 'implicitLabel': true, 'visibleMark': true},
        'request': {'provider': 'deepclub', 'label': 'GPT Image 2.6 - 最新版', 'n': 1},
        'items': [
          {'path': '/w/sample_portrait_tall.png', 'mime': 'image/png', 'width': 240, 'height': 600},
        ],
      })!;
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => showMediaDetails(context, sessionId: 's1', meta: meta, item: meta.items.first),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      final provLabel = tester.getSize(find.text(appL10n.mediaDetailProvenance));
      expect(provLabel.width, greaterThanOrEqualTo(58.0));
      expect(find.textContaining('C2PA'), findsOneWidget);
      final fileSize = tester.getSize(find.text('sample_portrait_tall.png'));
      expect(fileSize.height, lessThanOrEqualTo(26.0));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Paired remote host never leaks DeepClub account CTA on model picker or MediaCard', (tester) async {
      usePhoneView(tester);
      const remoteService = MediaService(id: 'ark', label: 'Ark Remote', provider: 'ark');
      const remoteModel = MediaModel(
        id: 'seedream-remote',
        label: 'Seedream Remote',
        kind: GenerateKind.image,
        ratios: ['1:1'],
      );
      const remoteCatalog = MediaCatalog(
        status: MediaCatalogStatus.ready,
        entries: [MediaEntry(namespace: 'dsh-media', service: remoteService, model: remoteModel)],
        models: {'seedream-remote': remoteModel},
        defaults: [MediaDefault(namespace: 'dsh-media', service: 'ark', model: 'seedream-remote', kind: GenerateKind.image)],
      );
      final params = const GenerateParams(kind: GenerateKind.image).startOn(remoteCatalog);
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  ElevatedButton(
                    onPressed: () => showGenerateSheet(context, params: params, onChanged: (_) {}),
                    child: const Text('open-sheet'),
                  ),
                  MediaCard(
                    meta: MediaMeta.fromJson({
                      'v': 1,
                      'rid': 'm_remote_bal',
                      'kind': 'image',
                      'status': 'failed',
                      'items': <Object?>[],
                      'request': {'provider': 'ark', 'n': 1},
                      'error': {'code': 'balance', 'message': 'Insufficient balance'},
                    })!,
                  ),
                ],
              ),
            ),
          ),
          overrides: [
            activeHostProvider.overrideWith(() => _FixedActiveHost(const HostRef.gateway('pc-1'))),
            mediaCatalogProvider.overrideWithValue(remoteCatalog),
            deepClubMediaCatalogProvider.overrideWithValue(DeepClubMediaCatalog.empty),
          ],
        ),
      );

      // Remote host balance-failure MediaCard must NOT expose local DeepClubAccountPage CTA.
      expect(find.text(appL10n.mediaErrorBalance), findsOneWidget);
      expect(find.text(appL10n.deepClubAccount), findsNothing);

      // Remote host model picker must NOT expose local DeepClubAccountPage footer row.
      await tester.tap(find.text('open-sheet'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(appL10n.mediaParamModel));
      await tester.pumpAndSettle();
      expect(find.text('Seedream Remote'), findsOneWidget);
      expect(find.text(appL10n.deepClubAccount), findsNothing);
    });
  });
}
