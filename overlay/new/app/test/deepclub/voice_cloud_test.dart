import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/deepclub/account_service.dart';
import 'package:dsh_app/deepclub/account_state.dart';
import 'package:dsh_app/deepclub/client_api.dart';
import 'package:dsh_app/deepclub/voice_cloud.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/speech/deepseek_speech.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:dsh_app/speech/voice_cloud.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/voice_model_state.dart';
import 'package:dsh_app/state/voice_settings.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/chat/voice/voice_bridge.dart';
import 'package:dsh_app/ui/chat/voice/voice_controller.dart';
import 'package:dsh_app/ui/settings/index/spots.dart';
import 'package:dsh_app/ui/settings/search/settings_search.dart';
import 'package:dsh_app/ui/settings/settings_screen.dart';
import 'package:dsh_app/ui/settings/voice_settings_page.dart';
import 'package:dsh_app/ui/speech/speech_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_fonts.dart';
import 'support.dart';
import 'ui_fixture.dart';

Uint8List _fakeWav({int pcmBytes = 16000}) {
  final wav = Uint8List(44 + pcmBytes);
  final header = ByteData.sublistView(wav, 0, 44);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      header.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + pcmBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, 16000, Endian.little);
  header.setUint32(28, 32000, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, pcmBytes, Endian.little);
  return wav;
}

class _FakeVoiceBridge implements VoiceBridge {
  _FakeVoiceBridge({required this.caps, this.recordedWav});
  final VoiceCapabilities caps;
  final Uint8List? recordedWav;
  final _events = StreamController<VoiceEvent>.broadcast();
  bool startedRecorder = false;
  bool startedRecognizer = false;
  int? lastMaxSeconds;

  @override
  Stream<VoiceEvent> get events => _events.stream;

  @override
  Future<VoiceCapabilities> capabilities() async => caps;

  @override
  Future<VoicePermission> requestPermission() async => VoicePermission.granted;

  @override
  Future<void> startRecognizer({String? language}) async {
    startedRecognizer = true;
  }

  @override
  Future<void> startRecorder({required int maxSeconds}) async {
    startedRecorder = true;
    lastMaxSeconds = maxSeconds;
  }

  @override
  Future<Uint8List?> stop() async => recordedWav;

  @override
  Future<void> cancel() async {}

  @override
  Future<void> openSettings() async {}

  void emit(VoiceEvent event) => _events.add(event);

  Future<void> close() => _events.close();
}

class _StaticVoiceModelController extends VoiceModelController {
  _StaticVoiceModelController(this.initial);
  final VoiceModelState initial;
  @override
  VoiceModelState build() => initial;
  @override
  Future<void> refresh() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('DeepClubApi.uploadMultipart & account transcribeSpeech', () {
    test('uploads WAV to fixed DeepClub origin with Bearer auth and refreshes session expiry', () async {
      final requests = <http.Request>[];
      final rig = ServiceRig();
      addTearDown(rig.close);
      rig.handler = (request) async {
        requests.add(request);
        if (request.url.path == '/api/client/speech/transcribe') {
          return ServiceRig.ok(
            {'text': '  帮我查一下今天的天气。 ', 'model': 'gemini-helium', 'duration_seconds': 1.0},
            headers: {'x-client-session-expires-at': '2099-06-01T00:00:00Z'},
          );
        }
        return null;
      };
      await rig.login();
      requests.clear();

      var busySawTrue = false;
      final sub = rig.service.changes.listen((state) {
        if (state.busy) busySawTrue = true;
      });
      addTearDown(sub.cancel);

      final text = await rig.service.transcribeSpeech(_fakeWav(), language: 'zh-CN');
      expect(text, '帮我查一下今天的天气。');
      expect(busySawTrue, isFalse);
      expect(requests, hasLength(1));
      final req = requests.single;
      expect(req.method, 'POST');
      expect(req.url.toString(), '$deepClubOrigin/api/client/speech/transcribe');
      expect(req.followRedirects, isFalse);
      expect(req.headers['Authorization'], 'Bearer synthetic-session');
      expect(req.headers['Accept'], 'application/json');
      expect(req.headers['content-type'], startsWith('multipart/form-data;'));
      final bodyText = utf8.decode(req.bodyBytes, allowMalformed: true);
      expect(bodyText, contains('name="file"'));
      expect(bodyText, contains('filename="speech.wav"'));
      expect(bodyText, contains('name="language"'));
      expect(bodyText, contains('zh-CN'));

      // Allow queued expiry save to flush.
      await rig.service.synchronize();
      final saved = jsonObject(jsonDecode(rig.store.values['session']!));
      expect(saved['expires_at'], startsWith('2099-06-01T00:00:00'));
    });

    test('empty transcription (silence) returns empty string without error', () async {
      final rig = ServiceRig();
      addTearDown(rig.close);
      rig.handler = (request) async {
        if (request.url.path == '/api/client/speech/transcribe') {
          return ServiceRig.ok({'text': '   ', 'model': 'gemini-helium', 'duration_seconds': 0.5});
        }
        return null;
      };
      await rig.login();

      expect(await rig.service.transcribeSpeech(_fakeWav()), '');
    });

    test('works for remote-only Android sessions without a local relay key', () async {
      final storage = MemoryStore();
      storage.values['remote_only'] = '1';
      storage.values['session'] = jsonEncode({
        ...sessionJson(withKey: false),
        'client_type': 'android_remote',
        'remote_only': true,
        'binding': 'remote-binding',
      });
      final rig = ServiceRig(storage: storage, connected: false);
      addTearDown(rig.close);
      rig.handler = (request) async {
        if (request.url.path == '/api/client/speech/transcribe') {
          return ServiceRig.ok({'text': '远程模式也能语音转文字', 'model': 'gemini-helium', 'duration_seconds': 1.2});
        }
        return null;
      };
      await rig.service.restore();
      expect(rig.service.state.signedIn, isTrue);
      expect(rig.service.state.remoteOnly, isTrue);

      final text = await rig.service.transcribeSpeech(_fakeWav());
      expect(text, '远程模式也能语音转文字');
    });

    test('402/403/429 errors keep session intact while 401 expires session', () async {
      final rig = ServiceRig();
      addTearDown(rig.close);
      var statusToReturn = 402;
      var codeToReturn = 'insufficient_balance';
      rig.handler = (request) async {
        if (request.url.path == '/api/client/speech/transcribe') {
          return http.Response(
            jsonEncode({'success': false, 'code': codeToReturn, 'message': 'err'}),
            statusToReturn,
            headers: {'content-type': 'application/json'},
          );
        }
        return null;
      };
      await rig.login();

      for (final (status, code) in [
        (402, 'insufficient_balance'),
        (403, 'speech_forbidden'),
        (429, 'rate_limited'),
        (503, 'speech_unavailable'),
      ]) {
        statusToReturn = status;
        codeToReturn = code;
        await expectLater(
          rig.service.transcribeSpeech(_fakeWav()),
          throwsA(isA<DeepClubFailure>().having((e) => e.status, 'status', status)),
        );
        expect(rig.service.state.signedIn, isTrue, reason: 'HTTP $status must not clear signed-in session');
      }

      statusToReturn = 401;
      codeToReturn = 'invalid_session';
      await expectLater(
        rig.service.transcribeSpeech(_fakeWav()),
        throwsA(isA<DeepClubFailure>().having((e) => e.status, 'status', 401)),
      );
      // Let queued expiration cleanup finish.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rig.service.state.signedIn, isFalse);
      expect(rig.service.state.error, 'session_expired');
    });

    test('uploadMultipart rejects non-client paths and query strings', () async {
      final api = DeepClubApi(client: MockClient((_) async => http.Response('{}', 200)));
      addTearDown(api.close);
      for (final badPath in ['/v1/audio/transcriptions', '/api/client/speech/transcribe?x=1', '/api/client/speech#a']) {
        await expectLater(
          api.uploadMultipart(badPath, session: 's', fieldName: 'file', bytes: _fakeWav(), filename: 'speech.wav'),
          throwsA(isA<DeepClubFailure>().having((e) => e.code, 'code', 'invalid_endpoint')),
        );
      }
    });
  });

  group('DeepClubVoiceCloud failure mapping & providers', () {
    test('rejects oversized WAV locally before network upload', () async {
      final rig = ServiceRig();
      addTearDown(rig.close);
      await rig.login();
      rig.requests.clear();

      final cloud = DeepClubVoiceCloud(rig.service);
      expect(cloud.maxSeconds, 118);
      await expectLater(
        cloud.transcribe(Uint8List(DeepClubVoiceCloud.maxWavBytes + 1)),
        throwsA(isA<DeepSeekSpeechError>().having((e) => e.failure, 'failure', DeepSeekSpeechFailure.tooLarge)),
      );
      expect(rig.requests, isEmpty);
    });

    test('maps DeepClubFailure statuses and codes to localized DeepSeekSpeechFailure', () async {
      final cases = <(int, String, DeepSeekSpeechFailure)>[
        (402, 'insufficient_balance', DeepSeekSpeechFailure.insufficientBalance),
        (402, 'insufficient_token_quota', DeepSeekSpeechFailure.insufficientBalance),
        (401, 'invalid_session', DeepSeekSpeechFailure.signIn),
        (403, 'speech_forbidden', DeepSeekSpeechFailure.unauthorized),
        (413, 'audio_too_large', DeepSeekSpeechFailure.tooLarge),
        (429, 'rate_limited', DeepSeekSpeechFailure.rateLimited),
        (400, 'audio_too_short', DeepSeekSpeechFailure.rejected),
        (409, 'client_relay_token_required', DeepSeekSpeechFailure.busy),
        (503, 'speech_unavailable', DeepSeekSpeechFailure.busy),
      ];
      for (final (status, code, expected) in cases) {
        final rig = ServiceRig();
        addTearDown(rig.close);
        rig.handler = (req) async {
          if (req.url.path == '/api/client/speech/transcribe') {
            return http.Response(jsonEncode({'success': false, 'code': code}), status);
          }
          return null;
        };
        await rig.login();
        final cloud = DeepClubVoiceCloud(rig.service);
        await expectLater(
          cloud.transcribe(_fakeWav()),
          throwsA(isA<DeepSeekSpeechError>().having((e) => e.failure, 'failure', expected)),
        );
      }
    });

    test('voiceCloudProvider resolves DeepClubVoiceCloud in auto and deepseek modes when signed in', () async {
      final fixture = DeepClubUiFixture(DeepClubUiScene.account);
      addTearDown(fixture.close);
      final container = ProviderContainer(overrides: fixture.overrides);
      addTearDown(container.dispose);

      final resolve = container.read(voiceCloudProvider);
      expect(await resolve(VoiceMode.auto), isA<DeepClubVoiceCloud>());
      expect(await resolve(VoiceMode.deepseek), isA<DeepClubVoiceCloud>());
      expect(await resolve(VoiceMode.system), isNull);
      expect(await resolve(VoiceMode.engine), isNull);
      expect(container.read(voiceCloudLikelyProvider)(), isTrue);

      fixture.account.emit(const DeepClubAccountState(loaded: true, signedIn: false));
      expect(await resolve(VoiceMode.auto), isNull);
      expect(await resolve(VoiceMode.deepseek), isNull);
      expect(container.read(voiceCloudLikelyProvider)(), isFalse);
    });
  });

  group('VoiceInputController with DeepClub Cloud', () {
    test('default auto mode dictates via DeepClub Cloud even without system SpeechRecognizer or SenseVoice', () async {
      final rig = ServiceRig();
      addTearDown(rig.close);
      rig.handler = (request) async {
        if (request.url.path == '/api/client/speech/transcribe') {
          return ServiceRig.ok({'text': '深云语音转文字测试成功', 'model': 'gemini-helium', 'duration_seconds': 1.5});
        }
        return null;
      };
      await rig.login();

      final bridge = _FakeVoiceBridge(
        caps: const VoiceCapabilities(recognizer: false, recorder: true),
        recordedWav: _fakeWav(pcmBytes: 16000),
      );
      addTearDown(bridge.close);
      final input = TextEditingController();
      addTearDown(input.dispose);
      final messages = <VoiceMessage>[];

      final controller = VoiceInputController(
        input: input,
        bridge: bridge,
        client: () => null,
        cloud: (mode) async =>
            mode == VoiceMode.auto || mode == VoiceMode.deepseek ? DeepClubVoiceCloud(rig.service) : null,
        cloudLikely: () => true,
        signedIn: () => true,
        observeLifecycle: false,
      )..onMessage = messages.add;
      addTearDown(controller.dispose);

      await controller.refresh();
      expect(controller.available, isTrue);

      await controller.start();
      expect(controller.phase, VoicePhase.listening);
      expect(controller.engine, VoiceEngine.cloud);
      expect(bridge.startedRecorder, isTrue);
      expect(bridge.startedRecognizer, isFalse);
      expect(bridge.lastMaxSeconds, 118);

      await controller.stop();
      expect(controller.phase, VoicePhase.idle);
      expect(input.text, '深云语音转文字测试成功');
      for (final msg in messages) {
        expect(msg.text.toLowerCase(), isNot(contains('deepseek')));
      }
    });

    test('system recognizer permission error offers one-tap switch button and non-misleading copy', () async {
      final bridge = _FakeVoiceBridge(caps: const VoiceCapabilities(recognizer: true, recorder: true));
      addTearDown(bridge.close);
      final input = TextEditingController();
      addTearDown(input.dispose);
      final messages = <VoiceMessage>[];

      final controller = VoiceInputController(
        input: input,
        bridge: bridge,
        client: () => null,
        mode: () async => VoiceMode.system,
        observeLifecycle: false,
      )..onMessage = messages.add;
      addTearDown(controller.dispose);

      await controller.start();
      bridge.emit(const VoiceError(VoiceError.permission));
      await Future<void>.delayed(Duration.zero);

      expect(messages, hasLength(1));
      expect(messages.single.change, isTrue);
      expect(messages.single.text, appL10n.voiceErrorPermission);
      expect(messages.single.text.toLowerCase(), isNot(contains('deepseek')));
    });

    test('all user-facing speech error strings have zero DeepSeek references', () {
      for (final locale in [AppLocale.zhCN, AppLocale.en]) {
        final l10n = lookupL10n(locale);
        for (final failure in DeepSeekSpeechFailure.values) {
          final text = speechErrorText(l10n, DeepSeekSpeechError(failure), listening: true);
          expect(text.toLowerCase(), isNot(contains('deepseek')), reason: '$locale ${failure.name}: $text');
        }
        expect(l10n.voiceModeDeepseek.toLowerCase(), isNot(contains('deepseek')));
        expect(l10n.voiceModeDeepseekHint.toLowerCase(), isNot(contains('deepseek')));
        expect(l10n.voiceModeAutoHint.toLowerCase(), isNot(contains('deepseek')));
        expect(l10n.speechCloudNotice.toLowerCase(), isNot(contains('deepseek')));
      }
    });
  });

  group('VoiceSettingsPage UI', () {
    for (final (locale, brightness, size, scale) in [
      (AppLocale.zhCN, Brightness.light, const Size(360, 800), 1.0),
      (AppLocale.zhCN, Brightness.dark, const Size(360, 800), 1.0),
      (AppLocale.zhCN, Brightness.light, const Size(360, 800), 1.3),
      (AppLocale.en, Brightness.light, const Size(360, 800), 1.0),
      (AppLocale.en, Brightness.dark, const Size(840, 800), 1.0),
    ]) {
      testWidgets(
        'renders DeepClub Cloud, hides broken Live Captions (${locale.languageCode} ${brightness.name} ${size.width.toInt()}dp @${scale}x)',
        (tester) async {
          final fixture = DeepClubUiFixture(DeepClubUiScene.account);
          addTearDown(fixture.close);
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
          tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 24);
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            fixture.app(
              home: const VoiceSettingsPage(),
              brightness: brightness,
              locale: locale,
              textScale: scale,
              extraOverrides: [
                voiceModelProvider.overrideWith(
                  () => _StaticVoiceModelController(
                    const VoiceModelState(status: VoiceModelStatus.absent, totalBytes: voiceModelDefaultBytes),
                  ),
                ),
              ],
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          final l10n = lookupL10n(locale);
          expect(find.byKey(const ValueKey('voice-mode-auto')), findsOneWidget);
          expect(find.byKey(const ValueKey('voice-mode-deepseek')), findsOneWidget);
          expect(find.text(l10n.voiceModeDeepseek), findsOneWidget);
          expect(find.byKey(const ValueKey('voice-mode-system')), findsOneWidget);
          expect(find.byKey(const ValueKey('voice-mode-engine')), findsOneWidget);
          expect(find.byKey(const ValueKey('voice-mode-cloud')), findsOneWidget);

          // Broken live-captions section must stay hidden.
          expect(find.byKey(const ValueKey('live-model-card')), findsNothing);
          expect(find.byKey(const ValueKey('live-system-card')), findsNothing);
          expect(find.text(l10n.speechLiveSection), findsNothing);

          // No stray DeepSeek branding anywhere on the rendered page.
          for (final widget in tester.widgetList<Text>(find.byType(Text))) {
            final value = widget.data ?? widget.textSpan?.toPlainText() ?? '';
            expect(value.toLowerCase(), isNot(contains('deepseek')), reason: 'Found stale DeepSeek text: "$value"');
          }
        },
      );
    }

    testWidgets('selecting other cloud service reveals custom OpenAI-compatible form cleanly', (tester) async {
      final fixture = DeepClubUiFixture(DeepClubUiScene.account);
      addTearDown(fixture.close);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 800);
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
      tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 24);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        fixture.app(
          home: const VoiceSettingsPage(),
          extraOverrides: [
            voiceModelProvider.overrideWith(
              () => _StaticVoiceModelController(
                const VoiceModelState(status: VoiceModelStatus.absent, totalBytes: voiceModelDefaultBytes),
              ),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('voice-mode-cloud')));
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('voice-cloud-form')), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('voice-cloud-status')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byKey(const ValueKey('voice-cloud-status')), findsOneWidget);
      // Typing an insecure http:// base URL with an API key surfaces the inline warning immediately.
      final fields = find.descendant(
        of: find.byKey(const ValueKey('voice-cloud-form')),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(0), 'http://example.com/v1');
      await tester.enterText(fields.at(1), 'sk-test');
      await tester.enterText(fields.at(2), 'whisper-1');
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(lookupL10n(AppLocale.zhCN).speechInsecure), findsOneWidget);

      // Invalid URLs (missing scheme, missing host, embedded spaces) must never show Ready.
      for (final badUrl in ['https://', 'api.siliconflow.cn/v1', 'https://api.siliconflow.cn /v1', 'ftp://x.com/v1']) {
        expect(cloudBaseValid(badUrl), isFalse, reason: badUrl);
        await tester.enterText(fields.at(0), badUrl);
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text(lookupL10n(AppLocale.zhCN).voiceCloudInvalidUrl), findsOneWidget, reason: badUrl);
        expect(find.text(lookupL10n(AppLocale.zhCN).voiceModelReady), findsNothing, reason: badUrl);
      }

      // Valid HTTPS URL switches cleanly to Ready.
      await tester.enterText(fields.at(0), 'https://api.siliconflow.cn/v1');
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(lookupL10n(AppLocale.zhCN).voiceModelReady), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('remote-only gateway host hides local SenseVoice card and shows remote section', (tester) async {
      final fixture = DeepClubUiFixture(
        DeepClubUiScene.account,
        accountState: const DeepClubAccountState(loaded: true, signedIn: true, remoteOnly: true),
      );
      addTearDown(fixture.close);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 800);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(fixture.app(home: const VoiceSettingsPage()));
      fixture.host.emit(const HostRef.gateway('gw-1', name: 'My Mac'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('voice-model-card')), findsNothing);
      // Remote gateway auto hint must not advertise a non-existent phone-local voice model.
      expect(find.text(lookupL10n(AppLocale.zhCN).harmonyVoiceAutoHint), findsOneWidget);
    });

    testWidgets('HarmonyOS auto hint and all 6 locales have zero DeepSeek references', (tester) async {
      for (final locale in AppLocale.supported) {
        final l10n = lookupL10n(locale);
        expect(l10n.harmonyVoiceAutoHint.toLowerCase(), isNot(contains('deepseek')), reason: '$locale');
        expect(l10n.searchKwAccount.toLowerCase(), isNot(contains('deepseek')), reason: '$locale');
        expect(l10n.searchKwVoice.toLowerCase(), isNot(contains('tts')), reason: '$locale');
      }
      final fixture = DeepClubUiFixture(DeepClubUiScene.account);
      addTearDown(fixture.close);
      await tester.pumpWidget(
        fixture.app(
          home: const VoiceSettingsPage(),
          extraOverrides: [operatingSystemProvider.overrideWithValue('ohos')],
        ),
      );
      await tester.pumpAndSettle();
      for (final widget in tester.widgetList<Text>(find.byType(Text))) {
        final value = widget.data ?? widget.textSpan?.toPlainText() ?? '';
        expect(value.toLowerCase(), isNot(contains('deepseek')));
      }
    });

    test(
      'settings search excludes removed voice-call/read-aloud keywords, ghost sub-rows, and maps Permission to General',
      () {
        final zh = lookupL10n(AppLocale.zhCN);
        final en = lookupL10n(AppLocale.en);
        final available = SettingsIndex.spots.where(SettingsIndex.available).toList();
        for (final active in [zh, en]) {
          for (final query in [
            '朗读',
            '语音通话',
            'TTS',
            'DeepSeek',
            'read aloud',
            'voice call',
            '手机操控确认',
            '自动检查更新',
            '添加 SSH 主机',
          ]) {
            final hits = searchSettings(query, spots: available, features: const [], active: active, zh: zh, en: en);
            expect(hits, isEmpty, reason: 'Unexpected search hit for "$query"');
          }
        }
        final permPathZh = SettingsIndex.path(SettingsIndex.entry(SettingsPageId.permission), zh);
        expect(permPathZh, contains(zh.hubGroupGeneral));
        expect(permPathZh, isNot(contains(zh.hubGroupAi)));
      },
    );

    testWidgets('SettingsScreen AppearanceEntryTile fits cleanly without overflow across locales and 2.0x scale', (
      tester,
    ) async {
      for (final (locale, scale) in [
        (AppLocale.en, 1.0),
        (AppLocale.ja, 1.0),
        (AppLocale.es, 1.0),
        (AppLocale.ru, 1.0),
        (AppLocale.ko, 1.0),
        (AppLocale.zhCN, 2.0),
        (AppLocale.en, 2.0),
      ]) {
        final fixture = DeepClubUiFixture(DeepClubUiScene.account);
        addTearDown(fixture.close);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(360, 800);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(fixture.app(home: const SettingsScreen(), locale: locale, textScale: scale));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'Overflow for ${locale.languageCode} @${scale}x');
        final l10n = lookupL10n(locale);
        expect(l10n.hubAbout, contains('DeepClub'));
        expect(l10n.hubAbout, isNot(contains('DSH Go')));
        if (locale != AppLocale.en && locale != AppLocale.zhCN) {
          expect(find.text('This phone · Engine ready'), findsNothing, reason: 'Untranslated status in $locale');
        }
      }
    });

    testWidgets('Composer voice notice floats above Composer, passes Stop taps, and cancels mic on change', (
      tester,
    ) async {
      final rig = ServiceRig();
      addTearDown(rig.close);
      rig.handler = (request) async {
        if (request.url.path == '/api/client/speech/transcribe') {
          return ServiceRig.ok({'text': '点停止键不被遮挡', 'model': 'gemini-helium', 'duration_seconds': 1.0});
        }
        return null;
      };
      await rig.login();

      final bridge = _FakeVoiceBridge(
        caps: const VoiceCapabilities(recognizer: false, recorder: true),
        recordedWav: _fakeWav(pcmBytes: 16000),
      );
      addTearDown(bridge.close);
      final input = TextEditingController();
      addTearDown(input.dispose);
      final voice = VoiceInputController(
        input: input,
        bridge: bridge,
        client: () => null,
        cloud: (mode) async => DeepClubVoiceCloud(rig.service),
        cloudLikely: () => true,
        signedIn: () => true,
        observeLifecycle: false,
      );
      addTearDown(voice.dispose);

      final fixture = DeepClubUiFixture(DeepClubUiScene.account);
      addTearDown(fixture.close);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 800);
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 34);
      tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 34);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        fixture.app(
          home: Scaffold(
            body: SafeArea(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  child: Composer(
                    controller: input,
                    voice: voice,
                    connected: true,
                    sessionReady: true,
                    running: false,
                    onSend: () {},
                    onStop: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await voice.start();
      await tester.pump(const Duration(milliseconds: 400));

      final composerRect = tester.getRect(find.byType(Composer));
      final snackCardRect = tester.getRect(
        find.descendant(of: find.byType(SnackBar), matching: find.byType(Material)).first,
      );
      final clearance = composerRect.top - snackCardRect.bottom;
      expect(clearance, inInclusiveRange(8.0, 20.0));

      // Tapping the Stop button on the Composer while the floating SnackBar is visible must stop & transcribe,
      // and auto-dismiss the listening-phase notice so multi-line text is never occluded.
      final stopBtn = find.bySemanticsLabel(lookupL10n(AppLocale.zhCN).chatStopVoiceInput);
      expect(stopBtn, findsOneWidget);
      await tester.tapAt(tester.getCenter(stopBtn));
      await tester.pumpAndSettle();
      expect(voice.active, isFalse);
      expect(input.text, '点停止键不被遮挡');
      expect(find.byType(SnackBar), findsNothing);

      // Starting again (re-triggering via force notice) and tapping Change while active must cancel the mic.
      input.clear();
      await tester.pump();
      await voice.start();
      voice.onMessage?.call(VoiceMessage(lookupL10n(AppLocale.zhCN).speechCloudNotice, change: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(voice.active, isTrue);

      await tester.tap(find.text(lookupL10n(AppLocale.zhCN).nearbyChange));
      await tester.pumpAndSettle();
      expect(voice.active, isFalse);
      expect(find.byType(VoiceSettingsPage), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('starting a new recording clears stale error SnackBar from an earlier failed attempt', (tester) async {
      final rig = ServiceRig();
      addTearDown(rig.close);
      rig.handler = (request) async {
        if (request.url.path == '/api/client/speech/transcribe') {
          return ServiceRig.ok({
            'text': '这是第一行长文本，用来确保输入框自动撑高到多行后不会被陈旧的错误提示条遮挡住。',
            'model': 'gemini-helium',
            'duration_seconds': 2.0,
          });
        }
        return null;
      };
      await rig.login();
      SharedPreferences.setMockInitialValues({VoiceInputController.cloudNoticeKey: true});

      final bridge = _FakeVoiceBridge(
        caps: const VoiceCapabilities(recognizer: false, recorder: true),
        recordedWav: _fakeWav(pcmBytes: 16000),
      );
      addTearDown(bridge.close);
      final input = TextEditingController();
      addTearDown(input.dispose);
      final voice = VoiceInputController(
        input: input,
        bridge: bridge,
        client: () => null,
        cloud: (mode) async => DeepClubVoiceCloud(rig.service),
        cloudLikely: () => true,
        signedIn: () => true,
        observeLifecycle: false,
      );
      addTearDown(voice.dispose);

      final fixture = DeepClubUiFixture(DeepClubUiScene.account);
      addTearDown(fixture.close);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 800);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        fixture.app(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                child: Composer(
                  controller: input,
                  voice: voice,
                  connected: true,
                  sessionReady: true,
                  running: false,
                  onSend: () {},
                  onStop: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Emit a stale post-failure error notice while voice is idle.
      voice.onMessage?.call(VoiceMessage(lookupL10n(AppLocale.zhCN).speechInsecure, change: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(SnackBar), findsOneWidget);

      // Starting a new recording immediately clears the stale error notice.
      await voice.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(SnackBar), findsNothing);

      // Completing multi-line transcription keeps zero SnackBars occluding the text.
      await voice.stop();
      await tester.pumpAndSettle();
      expect(input.text, contains('这是第一行长文本'));
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets(
      'voice SnackBars never leak across SettingsScreen push, VoiceSettingsPage pop, or locked-tree unmount',
      (tester) async {
        final rig = ServiceRig();
        addTearDown(rig.close);
        await rig.login();

        final bridge = _FakeVoiceBridge(
          caps: const VoiceCapabilities(recognizer: false, recorder: true),
          recordedWav: _fakeWav(pcmBytes: 16000),
        );
        addTearDown(bridge.close);
        final input = TextEditingController();
        addTearDown(input.dispose);
        final voice = VoiceInputController(
          input: input,
          bridge: bridge,
          client: () => null,
          cloud: (mode) async => DeepClubVoiceCloud(rig.service),
          cloudLikely: () => true,
          signedIn: () => true,
          observeLifecycle: false,
        );
        addTearDown(voice.dispose);

        final fixture = DeepClubUiFixture(
          DeepClubUiScene.account,
          accountState: const DeepClubAccountState(loaded: true, signedIn: true, remoteOnly: true),
        );
        addTearDown(fixture.close);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(360, 800);
        addTearDown(tester.view.reset);

        final showChat = ValueNotifier<bool>(true);
        addTearDown(showChat.dispose);

        await tester.pumpWidget(
          fixture.app(
            home: ValueListenableBuilder<bool>(
              valueListenable: showChat,
              builder: (context, active, _) {
                if (!active) return const Scaffold(body: Center(child: Text('LoginGate')));
                return Scaffold(
                  appBar: AppBar(
                    actions: [
                      TextButton(
                        key: const ValueKey('open-settings'),
                        onPressed: () =>
                            Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen())),
                        child: const Text('Settings'),
                      ),
                    ],
                  ),
                  body: Align(
                    alignment: Alignment.bottomCenter,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      child: Composer(
                        controller: input,
                        voice: voice,
                        connected: true,
                        sessionReady: true,
                        running: false,
                        onSend: () {},
                        onStop: () {},
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Push SettingsScreen while Composer shows an error SnackBar -> SnackBar removed immediately, voice row clickable.
        voice.onMessage?.call(VoiceMessage(lookupL10n(AppLocale.zhCN).speechInsecure, change: true));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(SnackBar), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('open-settings')));
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);

        // 2. Enter VoiceSettingsPage, trigger voiceRemoteNotReady SnackBar, immediately pop back -> zero SnackBar at t=0..350ms.
        await tester.tap(find.byKey(const ValueKey('settings-voice')));
        await tester.pumpAndSettle();
        fixture.host.emit(const HostRef.gateway('gw-1', name: 'My Mac'));
        await tester.pumpAndSettle();
        expect(find.byType(VoiceSettingsPage), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('voice-mode-engine')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(SnackBar), findsOneWidget);

        Navigator.of(tester.element(find.byType(VoiceSettingsPage))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(SnackBar), findsNothing);
        await tester.pumpAndSettle();
        Navigator.of(tester.element(find.byType(SettingsScreen))).pop();
        await tester.pumpAndSettle();

        // 3. Emit a fresh 401 SnackBar (animation value == 0.0) and unmount Composer synchronously in the same frame -> zero FlutterError, zero zombie SnackBar.
        voice.onMessage?.call(VoiceMessage(lookupL10n(AppLocale.zhCN).speechSignIn, change: false));
        showChat.value = false;
        await tester.pump();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('LoginGate'), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
      },
    );

    test('cloud mode blocks insecure HTTP+key and invalid URL before recording; 401 omits change; fast stop never overwrites not-heard', () async {
      // 1. Pre-recording interception for insecure HTTP + key and invalid URL
      for (final (failure, expectedText) in [
        (DeepSeekSpeechFailure.insecure, appL10n.speechInsecure),
        (DeepSeekSpeechFailure.invalidUrl, appL10n.voiceCloudInvalidUrl),
      ]) {
        final bridge = _FakeVoiceBridge(
          caps: const VoiceCapabilities(recognizer: false, recorder: true),
          recordedWav: _fakeWav(),
        );
        addTearDown(bridge.close);
        final input = TextEditingController();
        addTearDown(input.dispose);
        final messages = <VoiceMessage>[];
        final controller = VoiceInputController(
          input: input,
          bridge: bridge,
          client: () => null,
          mode: () async => VoiceMode.cloud,
          cloud: (_) async => throw DeepSeekSpeechError(failure),
          cloudLikely: () => true,
          observeLifecycle: false,
        )..onMessage = messages.add;
        addTearDown(controller.dispose);

        await controller.start();
        expect(bridge.startedRecorder, isFalse, reason: '${failure.name} must block before recording');
        expect(controller.active, isFalse);
        expect(messages, hasLength(1));
        expect(messages.single.text, expectedText);
        expect(messages.single.change, isTrue);
      }

      // 2. 401 signIn error omits the misleading "Change" button
      final rig = ServiceRig();
      addTearDown(rig.close);
      rig.handler = (req) async {
        if (req.url.path == '/api/client/speech/transcribe') {
          return http.Response(jsonEncode({'success': false, 'code': 'invalid_session'}), 401);
        }
        return null;
      };
      await rig.login();
      final bridge401 = _FakeVoiceBridge(
        caps: const VoiceCapabilities(recognizer: false, recorder: true),
        recordedWav: _fakeWav(),
      );
      addTearDown(bridge401.close);
      final input401 = TextEditingController();
      addTearDown(input401.dispose);
      final msgs401 = <VoiceMessage>[];
      final ctrl401 = VoiceInputController(
        input: input401,
        bridge: bridge401,
        client: () => null,
        mode: () async => VoiceMode.deepseek,
        cloud: (_) async => DeepClubVoiceCloud(rig.service),
        cloudLikely: () => true,
        signedIn: () => true,
        observeLifecycle: false,
      )..onMessage = msgs401.add;
      addTearDown(ctrl401.dispose);
      await ctrl401.start();
      await ctrl401.stop();
      expect(msgs401, hasLength(1));
      expect(msgs401.single.text, appL10n.speechSignIn);
      expect(msgs401.single.change, isFalse);

      // 3. Fast stop on first recording must not let async _cloudNoticeOnce overwrite chatVoiceNotHeard
      SharedPreferences.setMockInitialValues({});
      final bridgeFast = _FakeVoiceBridge(
        caps: const VoiceCapabilities(recognizer: false, recorder: true),
        recordedWav: _fakeWav(pcmBytes: 640), // too short
      );
      addTearDown(bridgeFast.close);
      final inputFast = TextEditingController();
      addTearDown(inputFast.dispose);
      final msgsFast = <VoiceMessage>[];
      final ctrlFast = VoiceInputController(
        input: inputFast,
        bridge: bridgeFast,
        client: () => null,
        mode: () async => VoiceMode.auto,
        cloud: (_) async => DeepClubVoiceCloud(rig.service),
        cloudLikely: () => true,
        signedIn: () => true,
        observeLifecycle: false,
      )..onMessage = msgsFast.add;
      addTearDown(ctrlFast.dispose);
      await ctrlFast.start();
      await ctrlFast.stop();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(msgsFast, hasLength(1));
      expect(msgsFast.single.text, appL10n.chatVoiceNotHeard);
    });

    testWidgets(
      'in-flight off-route voice transcription errors never leak onto SettingsScreen, and deferred close never kills a newer route SnackBar',
      (tester) async {
        SharedPreferences.setMockInitialValues({'voice_cloud_notice_shown': true});
        final fixture = DeepClubUiFixture(
          DeepClubUiScene.account,
          accountState: const DeepClubAccountState(loaded: true, signedIn: true, remoteOnly: true),
        );
        addTearDown(fixture.close);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(360, 800);
        addTearDown(tester.view.reset);
        final input = TextEditingController();
        addTearDown(input.dispose);
        final bridge = _FakeVoiceBridge(
          caps: const VoiceCapabilities(recognizer: false, recorder: true),
          recordedWav: _fakeWav(),
        );
        addTearDown(bridge.close);
        final pendingTranscribe = Completer<String>();
        final voice = VoiceInputController(
          input: input,
          bridge: bridge,
          client: () => null,
          mode: () async => VoiceMode.deepseek,
          cloud: (_) async => _CompleterVoiceCloud(pendingTranscribe.future),
          cloudLikely: () => true,
          signedIn: () => true,
          observeLifecycle: false,
        );
        addTearDown(voice.dispose);

        await tester.pumpWidget(
          fixture.app(
            home: Builder(
              builder: (context) => Scaffold(
                appBar: AppBar(
                  actions: [
                    TextButton(
                      key: const ValueKey('push-settings'),
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(builder: (_) => const SettingsScreen()),
                        );
                      },
                      child: const Text('Settings'),
                    ),
                    TextButton(
                      key: const ValueKey('push-settings-with-snack'),
                      onPressed: () {
                        final messenger = ScaffoldMessenger.of(context);
                        // Register BEFORE Navigator.push so this post-frame callback runs BEFORE
                        // Composer.didChangeDependencies's deferred close callback in the same pass.
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          messenger
                            ..removeCurrentSnackBar()
                            ..showSnackBar(const SnackBar(content: Text('route-own-snack')));
                        });
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(builder: (_) => const _ImmediateSnackRoute()),
                        );
                      },
                      child: const Text('SnackRoute'),
                    ),
                  ],
                ),
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: Composer(
                      controller: input,
                      voice: voice,
                      connected: true,
                      sessionReady: true,
                      running: false,
                      onSend: () {},
                      onStop: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Start and stop cloud recording so _transcribeCloud is actively in flight, then push SettingsScreen.
        await voice.start();
        final stopFuture = voice.stop();
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('push-settings')));
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);

        // Show an unrelated SnackBar on SettingsScreen, then fail the off-route in-flight transcription.
        final settingsMessenger = ScaffoldMessenger.of(tester.element(find.byType(SettingsScreen)));
        settingsMessenger.showSnackBar(const SnackBar(content: Text('settings-own-snack')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          find.descendant(of: find.byType(SnackBar), matching: find.text('settings-own-snack')),
          findsOneWidget,
        );

        pendingTranscribe.completeError(const DeepSeekSpeechError(DeepSeekSpeechFailure.insufficientBalance));
        await stopFuture;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        // SettingsScreen's own SnackBar must remain intact and zero voice SnackBar may leak.
        expect(
          find.descendant(of: find.byType(SnackBar), matching: find.text('settings-own-snack')),
          findsOneWidget,
        );
        expect(find.text(lookupL10n(AppLocale.zhCN).speechBalance), findsNothing);
        settingsMessenger.removeCurrentSnackBar();
        await tester.pumpAndSettle();

        // Pop back to ChatScreen -> still zero leaked SnackBar.
        Navigator.of(tester.element(find.byType(SettingsScreen))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), findsNothing);

        // 2. Same-frame deferred close race: Composer has an active voice SnackBar S1; pushing a new route whose
        // post-frame callback runs BEFORE Composer's deferred close callback replaces S1 with S2. Composer's
        // deferred close must see S1 was superseded and leave S2 alive in the SnackBar.
        voice.onMessage?.call(VoiceMessage(lookupL10n(AppLocale.zhCN).speechInsecure, change: true));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          find.descendant(of: find.byType(SnackBar), matching: find.text(lookupL10n(AppLocale.zhCN).speechInsecure)),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('push-settings-with-snack')));
        await tester.pump();
        await tester.pumpAndSettle();
        expect(find.text('SnackRouteBody'), findsOneWidget);
        expect(tester.takeException(), isNull);
        expect(
          find.descendant(of: find.byType(SnackBar), matching: find.text('route-own-snack')),
          findsOneWidget,
        );
        expect(find.text(lookupL10n(AppLocale.zhCN).speechInsecure), findsNothing);
      },
    );
  });
}

class _CompleterVoiceCloud implements VoiceCloud {
  _CompleterVoiceCloud(this._future);
  final Future<String> _future;

  @override
  int get maxSeconds => 120;

  @override
  Future<String> transcribe(Uint8List wav) => _future;
}

class _ImmediateSnackRoute extends StatelessWidget {
  const _ImmediateSnackRoute();

  @override
  Widget build(BuildContext context) => const Scaffold(body: Center(child: Text('SnackRouteBody')));
}
