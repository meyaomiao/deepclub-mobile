import 'dart:convert';

import 'package:dsh_app/deepclub/account_service.dart';
import 'package:dsh_app/deepclub/account_state.dart';
import 'package:dsh_app/deepclub/client_api.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/android_features.dart' show operatingSystemProvider;
import 'package:dsh_app/ui/settings/about_page.dart';
import 'package:dsh_app/ui/settings/deepclub_account_page.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support.dart';

void main() {
  test('iOS local Agent PKCE uses platform=ios, client_id=deepclub-agent, client_type=agent', () async {
    final store = MemoryStore();
    final engine = FakeEngine();
    final requests = <http.Request>[];
    final api = DeepClubApi(
      client: MockClient((request) async {
        requests.add(request);
        final data = switch (request.url.path) {
          '/api/client/token' => {...sessionJson(), 'client_type': 'agent'},
          '/api/client/agent-config' => configJson(),
          '/api/client/bootstrap' => {
            'site': {'quota_per_unit': 500000},
            'user': {'quota': 1000000},
          },
          '/api/client/devices' => [
            {'id': 7, 'device_name': 'DeepClub iOS', 'is_current': true, 'platform': 'ios'},
          ],
          _ => null,
        };
        return data == null ? http.Response('not found', 404) : ServiceRig.ok(data);
      }),
    );
    final service = DeepClubAccountService(
      api: api,
      store: store,
      localEngine: () => engine,
      clearStoppedEngine: () async {},
      appVersion: '1.1.0+6',
      platform: 'ios',
    );
    addTearDown(() async {
      await service.close();
      api.close();
    });

    final authUri = await service.beginBrowserLogin();
    expect(authUri.queryParameters['platform'], 'ios');
    expect(authUri.queryParameters['client_id'], 'deepclub-agent');
    expect(authUri.queryParameters['client_type'], 'agent');
    expect(authUri.queryParameters['device_name'], 'DeepClub iOS');

    final callback = Uri.parse(
      '$deepClubRedirect?code=sample-ios-code&state=${Uri.encodeQueryComponent(authUri.queryParameters['state']!)}',
    );
    await service.acceptCallback(callback);
    expect(service.state.signedIn, isTrue);
    expect(service.state.remoteOnly, isFalse);
    expect(service.state.engineReady, isTrue);
    final tokenReq = requests.singleWhere((r) => r.url.path == '/api/client/token');
    final body = jsonDecode(tokenReq.body) as Map<String, Object?>;
    expect(body['client_id'], 'deepclub-agent');
    expect(body['client_type'], 'agent');
  });

  test('iOS remote-only PKCE and explicit upgrade to local Agent use versioned iOS client IDs', () async {
    final store = MemoryStore();
    final engine = FakeEngine();
    final requests = <http.Request>[];
    String? deviceId;
    final api = DeepClubApi(
      client: MockClient((request) async {
        requests.add(request);
        if (request.url.path == '/api/client/token') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          if (body['client_id'] == 'deepclub-ios-remote-v1') {
            return ServiceRig.ok({...sessionJson(withKey: false), 'client_type': 'ios_remote'});
          }
          if (body['client_id'] == 'deepclub-ios-agent-upgrade-v1') {
            return ServiceRig.ok({...sessionJson(), 'client_type': 'agent', 'device_id': deviceId});
          }
        }
        if (request.url.path == '/api/client/agent-upgrade/intents') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final query = Uri(
            path: '/client/authorize',
            queryParameters: {
              'client_id': 'deepclub-ios-agent-upgrade-v1',
              'client_type': 'agent',
              'upgrade_intent': 'i'.padRight(48, 'i'),
              'redirect_uri': deepClubRedirect,
              'state': body['state'] as String,
              'code_challenge': body['code_challenge'] as String,
              'code_challenge_method': 'S256',
              'device_id': deviceId!,
              'device_name': 'DeepClub iOS',
              'platform': 'ios',
              'app_version': '1.1.0+6',
            },
          );
          return ServiceRig.ok({'intent': 'i'.padRight(48, 'i'), 'authorize_url': query.toString(), 'expires_in': 300});
        }
        final data = switch (request.url.path) {
          '/api/client/agent-config' => configJson(),
          '/api/client/bootstrap' => {
            'site': {'quota_per_unit': 500000},
            'user': {'quota': 1000000},
          },
          '/api/client/devices' => [
            {'id': 8, 'device_name': 'DeepClub iOS', 'is_current': true, 'platform': 'ios'},
          ],
          _ => null,
        };
        return data == null ? http.Response('not found', 404) : ServiceRig.ok(data);
      }),
    );
    final service = DeepClubAccountService(
      api: api,
      store: store,
      localEngine: () => engine,
      clearStoppedEngine: () async {},
      appVersion: '1.1.0+6',
      platform: 'ios',
    );
    addTearDown(() async {
      await service.close();
      api.close();
    });

    await service.setRemoteOnly(true);
    final remoteUri = await service.beginBrowserLogin();
    deviceId = remoteUri.queryParameters['device_id'];
    expect(remoteUri.queryParameters['platform'], 'ios');
    expect(remoteUri.queryParameters['client_id'], 'deepclub-ios-remote-v1');
    expect(remoteUri.queryParameters['client_type'], 'ios_remote');
    await service.acceptCallback(
      Uri.parse(
        '$deepClubRedirect?code=ios-remote-code&state=${Uri.encodeQueryComponent(remoteUri.queryParameters['state']!)}',
      ),
    );
    expect(service.state.signedIn, isTrue);
    expect(service.state.remoteOnly, isTrue);

    final upgradeUri = await service.enableLocal();
    expect(upgradeUri.queryParameters['client_id'], 'deepclub-ios-agent-upgrade-v1');
    expect(upgradeUri.queryParameters['client_type'], 'agent');
    expect(upgradeUri.queryParameters['platform'], 'ios');
    await service.acceptCallback(
      Uri.parse(
        '$deepClubRedirect?code=ios-upgrade-code&state=${Uri.encodeQueryComponent(upgradeUri.queryParameters['state']!)}',
      ),
    );
    expect(service.state.signedIn, isTrue);
    expect(service.state.remoteOnly, isFalse);
    expect(service.state.engineReady, isTrue);
  });

  testWidgets('iOS login, account and about pages hide web management, password login and APK updater', (tester) async {
    final store = MemoryStore();
    final engine = FakeEngine();
    final api = DeepClubApi(
      client: MockClient((request) async {
        final data = switch (request.url.path) {
          '/api/client/token' => {...sessionJson(), 'client_type': 'agent'},
          '/api/client/agent-config' => configJson(),
          '/api/client/bootstrap' => {
            'site': {'quota_per_unit': 500000},
            'user': {'quota': 1000000},
          },
          '/api/client/devices' => [
            {'id': 7, 'device_name': 'DeepClub iOS', 'is_current': true, 'platform': 'ios'},
          ],
          _ => null,
        };
        return data == null ? http.Response('not found', 404) : ServiceRig.ok(data);
      }),
    );
    addTearDown(api.close);

    Widget wrap(Widget child) => ProviderScope(
      overrides: [
        operatingSystemProvider.overrideWithValue('ios'),
        deepClubStoreProvider.overrideWithValue(store),
        deepClubApiProvider.overrideWithValue(api),
        deepClubLocalEngineProvider.overrideWithValue(engine),
      ],
      child: MaterialApp(
        theme: buildLightTheme(),
        locale: const Locale('zh'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: child,
      ),
    );

    await tester.pumpWidget(wrap(const DeepClubAccountPage()));
    await tester.pumpAndSettle();
    final l10n = tester.element(find.byType(DeepClubAccountPage)).l10n;
    expect(find.text(l10n.deepClubBrowserLogin), findsOneWidget);
    expect(find.text(l10n.deepClubPasswordLogin), findsNothing);
    expect(find.text(l10n.deepClubManageOnWeb), findsNothing);

    await tester.pumpWidget(wrap(const AboutPage()));
    await tester.pumpAndSettle();
    expect(find.text('deepclub.net'), findsNothing);
    expect(find.text('meyaomiao/deepclub-mobile'), findsOneWidget);
  });
}
