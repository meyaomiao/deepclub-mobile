// Explicit visual preview capture entrypoint for DeepClub mobile media
// generation UI (not part of the default *_test.dart glob).
//
// Run:
//   DSH_TEST_FONT_DIR=/Users/xzb/Documents/deepclub-mobile-cache/test-fonts-pinned \
//   FLUTTER_ROOT=/Users/xzb/.local/flutter-3.47.7/flutter \
//   flutter test --no-pub --update-goldens test/deepclub/media_ui_capture.dart

import 'dart:io';

import 'package:dsh_app/deepclub/media_catalog.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/media_generation.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/media/generate_mode.dart';
import 'package:dsh_app/ui/chat/media/generate_sheet.dart';
import 'package:dsh_app/ui/chat/media/media_card.dart';
import 'package:dsh_app/ui/chat/render/markdown_image.dart';
import 'package:dsh_app/ui/chat/widgets/question_card.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../media/support.dart' show FakeMediaReader, drawPicture, picturesFor, settlePictures;
import 'media_generation_test.dart' show realisticDeepClubMediaConfig;

class _PresetGenerateMode extends GenerateModeStore {
  _PresetGenerateMode(this._initial);
  final GenerateModes _initial;

  @override
  GenerateModes build() => _initial;
}

void _useNarrowPhone(WidgetTester tester) {
  tester.view.devicePixelRatio = 2;
  // 360×780 logical dp narrow Android phone viewport.
  tester.view.physicalSize = const Size(720, 1560);
  tester.view.padding = const FakeViewPadding(top: 48, bottom: 32);
  tester.view.viewPadding = const FakeViewPadding(top: 48, bottom: 32);
  addTearDown(tester.view.reset);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final dc = DeepClubMediaCatalog.fromRawCatalog(realisticDeepClubMediaConfig());
  final mediaCatalog = dc.toMediaCatalog();
  final outDir = 'goldens/media_preview_${Platform.operatingSystem}';

  for (final brightness in Brightness.values) {
    final modeName = brightness.name;

    testWidgets('1_chat_generate_composer_$modeName', (tester) async {
      _useNarrowPhone(tester);
      final metaJson = <String, Object?>{
        'v': 1,
        'rid': 'm_preview_1',
        'kind': 'image',
        'status': 'done',
        'items': [
          {
            'path': '/root/workspace/generated/2026-12-31/pic-3x2-0.png',
            'mime': 'image/png',
            'width': 1536,
            'height': 1024,
            'bytes': 2048000,
          },
        ],
        'request': {
          'provider': 'deepclub',
          'model': 'gpt-image-2',
          'label': 'GPT Image 2',
          'aspect': '3:2',
          'n': 1,
          'quality': '1K',
        },
        'prompt': '清晨海边木屋与金色阳光，温暖油画质感',
        'cost': {'estimate': 0.16, 'currency': 'CNY'},
      };
      final meta = MediaMeta.fromJson(metaJson)!;
      final pics = await tester.runAsync(() => picturesFor([meta]));
      final reader = FakeMediaReader(pics!);
      final harness = ChatHarness(
        session: 's1',
        states: {
          's1': ChatState(
            title: '清晨海边木屋',
            loading: false,
            items: [
              UserChatItem(
                seq: 1,
                time: DateTime(2026, 12, 31, 9, 30),
                text: '〔生成图像 · 3:2 · 1 张 · GPT Image 2〈deepclub/gpt-image-2〉〕\n清晨海边木屋与金色阳光，温暖油画质感',
                images: const [],
                files: const [],
              ),
              ToolChatItem(
                seq: 2,
                callId: 'c-img-1',
                name: 'deepclub_generate_image',
                arguments: '{"model":"gpt-image-2","ratio":"3:2","prompt":"清晨海边木屋与金色阳光，温暖油画质感"}',
                status: ToolStatus.succeeded,
                meta: {mediaMetaKey: metaJson},
              ),
            ],
          ),
        },
      );
      final genParams = const GenerateParams(
        kind: GenerateKind.image,
        aspect: '3:2',
        count: 1,
      ).startOn(mediaCatalog).fitToDeepClub(dc);

      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          brightness: brightness,
          overrides: [
            ...harness.overrides,
            workspaceImageReaderProvider.overrideWithValue(CachedImageReader(reader)),
            deepClubMediaCatalogProvider.overrideWithValue(dc),
            mediaCatalogProvider.overrideWithValue(mediaCatalog),
            mediaPluginProvider.overrideWithValue(MediaPluginState.ready),
            generateModeProvider.overrideWith(() => _PresetGenerateMode(GenerateModes(byKey: {'s1': genParams}))),
          ],
        ),
      );
      await pumpFrames(tester);
      await settlePictures(tester, find.byType(MaterialApp));
      expect(find.byType(GenerateCapsule), findsOneWidget);
      expect(find.byType(MediaCard), findsOneWidget);
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('$outDir/01_chat_generate_composer_$modeName.png'),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('2_sheet_image_params_$modeName', (tester) async {
      _useNarrowPhone(tester);
      final harness = ChatHarness(session: 's1');
      final params = const GenerateParams(
        kind: GenerateKind.image,
        aspect: '1:1',
        count: 1,
        quality: '1K',
      ).startOn(mediaCatalog).fitToDeepClub(dc);

      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          brightness: brightness,
          overrides: [
            ...harness.overrides,
            deepClubMediaCatalogProvider.overrideWithValue(dc),
            mediaCatalogProvider.overrideWithValue(mediaCatalog),
            mediaPluginProvider.overrideWithValue(MediaPluginState.ready),
            generateModeProvider.overrideWith(() => _PresetGenerateMode(GenerateModes(byKey: {'s1': params}))),
          ],
        ),
      );
      await pumpFrames(tester);
      await tester.tap(find.byType(GenerateCapsule));
      await pumpFrames(tester);
      expect(find.byType(GenerateSheet), findsOneWidget);
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('$outDir/02_sheet_image_params_$modeName.png'),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('3_sheet_video_params_$modeName', (tester) async {
      _useNarrowPhone(tester);
      final harness = ChatHarness(session: 's1');
      final params = const GenerateParams(
        kind: GenerateKind.video,
        model: MediaModelRef(
          namespace: deepClubMediaNamespace,
          service: deepClubMediaServiceId,
          id: 'Seedance-2.5-count',
          label: 'Seedance 2.5',
        ),
        resolution: '720p',
        seconds: 6,
      ).fitTo(mediaCatalog).fitToDeepClub(dc);

      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          brightness: brightness,
          overrides: [
            ...harness.overrides,
            deepClubMediaCatalogProvider.overrideWithValue(dc),
            mediaCatalogProvider.overrideWithValue(mediaCatalog),
            mediaPluginProvider.overrideWithValue(MediaPluginState.ready),
            generateModeProvider.overrideWith(() => _PresetGenerateMode(GenerateModes(byKey: {'s1': params}))),
          ],
        ),
      );
      await pumpFrames(tester);
      await tester.tap(find.byType(GenerateCapsule));
      await pumpFrames(tester);
      expect(find.byType(GenerateSheet), findsOneWidget);
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('$outDir/03_sheet_video_params_$modeName.png'),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('4_sheet_model_picker_$modeName', (tester) async {
      _useNarrowPhone(tester);
      final harness = ChatHarness(session: 's1');
      final params = const GenerateParams().startOn(mediaCatalog).fitToDeepClub(dc);

      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          brightness: brightness,
          overrides: [
            ...harness.overrides,
            deepClubMediaCatalogProvider.overrideWithValue(dc),
            mediaCatalogProvider.overrideWithValue(mediaCatalog),
            mediaPluginProvider.overrideWithValue(MediaPluginState.ready),
            generateModeProvider.overrideWith(() => _PresetGenerateMode(GenerateModes(byKey: {'s1': params}))),
          ],
        ),
      );
      await pumpFrames(tester);
      await tester.tap(find.byType(GenerateCapsule));
      await pumpFrames(tester);
      await tester.tap(find.text('模型'));
      await pumpFrames(tester);
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('$outDir/04_sheet_model_picker_$modeName.png'),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('5_chat_approval_and_video_frame_$modeName', (tester) async {
      _useNarrowPhone(tester);
      final sampleImg = await tester.runAsync(() => drawPicture(240, 240, index: 1));
      final request = UserQuestionRequest(
        eventId: 'ev-approval-1',
        sessionId: 's1',
        waitCallId: 'call-approval-1',
        questions: const [
          UserQuestion(
            id: 'deepclub-media-approval',
            header: '费用确认',
            question: '确认通过深云生成图像？',
            detail: '模型：GPT Image 2 (gpt-image-2) · 规格 1K · 比例 3:2 · 1 张\n'
                '内容描述：画一只在海边灯塔旁看日落的橘猫\n'
                '参考费用：约 ¥0.16（以实际结算为准）\n'
                '停止等待、超时或失败不代表上游取消或退款。',
            options: [
              QuestionOption('允许本次生成', null),
              QuestionOption('拒绝', null),
            ],
            intent: {'kind': 'approval', 'approve': '允许本次生成', 'reject': '拒绝'},
          ),
        ],
        raw: const {},
      );
      final videoParams = const GenerateParams(
        kind: GenerateKind.video,
        model: MediaModelRef(
          namespace: deepClubMediaNamespace,
          service: deepClubMediaServiceId,
          id: 'MiniMax-H3-Turbo',
          label: 'MiniMax H3 Turbo',
        ),
        resolution: '480p',
        seconds: 5,
      ).fitTo(mediaCatalog).fitToDeepClub(dc);

      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    QuestionCard(
                      request: request,
                      onAnswer: (_, _) async {},
                      onReject: (_) async {},
                    ),
                    const Spacer(),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: GenerateCapsule(params: videoParams, onTap: () {}, onExit: () {}),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        SizedBox(
                          width: 64,
                          height: 64,
                          child: Stack(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(12),
                                child: Image.memory(sampleImg!, width: 64, height: 64, fit: BoxFit.cover),
                              ),
                              const Positioned(left: 6, bottom: 6, child: FrameLabel(text: '首帧')),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        SizedBox(
                          width: 64,
                          height: 64,
                          child: Stack(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(12),
                                child: Image.memory(sampleImg, width: 64, height: 64, fit: BoxFit.cover),
                              ),
                              const Positioned(left: 6, bottom: 6, child: FrameLabel(text: '尾帧')),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          brightness: brightness,
        ),
      );
      await pumpFrames(tester);
      await settlePictures(tester, find.byType(MaterialApp));
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('$outDir/05_chat_approval_and_video_frame_$modeName.png'),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
