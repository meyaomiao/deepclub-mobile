// Explicit component screenshot matrix for Settings > Voice (real production
// VoiceSettingsPage widget with synthetic local voice-model state).
//
// Run:
//   flutter test --no-pub --update-goldens test/deepclub/voice_ui_capture.dart
import 'dart:io';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/voice_model_state.dart';
import 'package:dsh_app/state/voice_settings.dart';
import 'package:dsh_app/ui/settings/voice_settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_fonts.dart';
import 'ui_fixture.dart';

class _CaptureVoiceModelController extends VoiceModelController {
  _CaptureVoiceModelController(this.initial);
  final VoiceModelState initial;
  @override
  VoiceModelState build() => initial;
  @override
  Future<void> refresh() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final layouts = [
    (name: 'phone', size: const Size(360, 800), scale: 1.0),
    (name: 'phone_large', size: const Size(360, 800), scale: 1.3),
    (name: 'wide', size: const Size(840, 800), scale: 1.0),
  ];
  final scenes = [
    (name: 'auto', mode: VoiceMode.auto),
    (name: 'cloud_deepclub', mode: VoiceMode.deepseek),
    (name: 'cloud_custom', mode: VoiceMode.cloud),
  ];

  for (final locale in [AppLocale.zhCN, AppLocale.en]) {
    for (final brightness in Brightness.values) {
      for (final layout in layouts) {
        for (final scene in scenes) {
          // Focus on the full matrix for the default 'auto' scene, and phone
          // light/dark for secondary selection states so goldens stay compact.
          if (scene.name != 'auto' && (layout.name != 'phone' || locale != AppLocale.zhCN)) {
            continue;
          }
          testWidgets('${scene.name} ${locale.languageCode} ${brightness.name} ${layout.name}', (tester) async {
            AppLocale.use(locale);
            SharedPreferences.setMockInitialValues({VoiceSettingsController.preferenceKey: scene.mode.name});
            tester.view.devicePixelRatio = 2;
            tester.view.physicalSize = layout.size * 2;
            tester.view.padding = const FakeViewPadding(top: 48, bottom: 48);
            tester.view.viewPadding = const FakeViewPadding(top: 48, bottom: 48);
            addTearDown(tester.view.reset);

            final fixture = DeepClubUiFixture(DeepClubUiScene.account);
            addTearDown(fixture.close);

            await tester.pumpWidget(
              fixture.app(
                home: const VoiceSettingsPage(),
                locale: locale,
                brightness: brightness,
                textScale: layout.scale,
                extraOverrides: [
                  voiceModelProvider.overrideWith(
                    () => _CaptureVoiceModelController(
                      const VoiceModelState(status: VoiceModelStatus.absent, totalBytes: voiceModelDefaultBytes),
                    ),
                  ),
                ],
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            expect(find.byKey(const ValueKey('live-model-card')), findsNothing);
            await expectLater(
              find.byKey(const ValueKey('deepclub-capture')),
              matchesGoldenFile(
                'goldens/${Platform.operatingSystem}/voice_${scene.name}_${brightness.name}_${locale.languageCode}_${layout.name}.png',
              ),
            );
            await tester.pumpWidget(const SizedBox());
          });
        }
      }
    }
  }
}
