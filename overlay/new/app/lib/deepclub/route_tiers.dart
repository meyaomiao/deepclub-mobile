import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/connection_state.dart';
import '../state/hosts_state.dart' show activeHostProvider;
import 'account_state.dart';

/// Supported DeepClub route tiers in display order (matching Desktop PR #84).
enum DeepClubRouteTier {
  sale('sale'),
  standard('default'),
  enterprise('enterprise');

  const DeepClubRouteTier(this.wireValue);
  final String wireValue;

  static DeepClubRouteTier? tryParse(Object? raw) => switch (raw) {
    'sale' => DeepClubRouteTier.sale,
    'default' => DeepClubRouteTier.standard,
    'enterprise' => DeepClubRouteTier.enterprise,
    _ => null,
  };
}

/// Concrete CNY unit price for one tier of a model (never internal multipliers).
class DeepClubTierPrice {
  const DeepClubTierPrice({
    required this.currency,
    required this.unit,
    required this.quantity,
    this.input,
    this.output,
    this.cacheRead,
    this.perCall,
  });

  final String currency;
  final String unit;
  final String quantity;
  final double? input;
  final double? output;
  final double? cacheRead;
  final double? perCall;

  bool get isPerCall =>
      perCall != null || quantity.toLowerCase() == 'call' || unit.toLowerCase().contains('per_call');

  static DeepClubTierPrice? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final min = raw['min'] is Map ? raw['min'] as Map : const <Object?, Object?>{};
    double? finite(Object? v) => v is num && v.isFinite && v >= 0 ? v.toDouble() : null;
    return DeepClubTierPrice(
      currency: raw['currency'] is String ? (raw['currency'] as String) : 'CNY',
      unit: raw['unit'] is String ? (raw['unit'] as String) : '',
      quantity: raw['quantity'] is String ? (raw['quantity'] as String) : '',
      input: finite(min['input']),
      output: finite(min['output']),
      cacheRead: finite(min['cache_read']),
      perCall: finite(min['per_call']),
    );
  }
}

String _formatCnyNumber(double value, {int minDecimals = 0}) {
  if (!value.isFinite || value < 0) return '0';
  final rounded = (value * 10000).round() / 10000;
  var text = rounded.toString();
  if (text.contains('.')) {
    text = text.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
  }
  if (minDecimals > 0) {
    final dot = text.indexOf('.');
    final decimals = dot == -1 ? 0 : text.length - dot - 1;
    if (decimals < minDecimals) text = rounded.toStringAsFixed(minDecimals);
  }
  return text;
}

/// Format a concrete CNY unit price string (e.g. `¥0.3 / ¥1.5` or `¥0.20 / 次`).
String formatRouteTierPrice(DeepClubTierPrice? price, {required bool zh}) {
  if (price == null) return '';
  if (price.isPerCall && price.perCall != null) {
    final amount = _formatCnyNumber(price.perCall!, minDecimals: 2);
    return zh ? '¥$amount / 次' : '¥$amount / call';
  }
  if (price.input != null && price.output != null) {
    return '¥${_formatCnyNumber(price.input!)} / ¥${_formatCnyNumber(price.output!)}';
  }
  if (price.input != null) {
    return '¥${_formatCnyNumber(price.input!)}';
  }
  return '';
}

/// Format optional cache-read CNY price per 1M tokens (e.g. `¥0.03`).
String? formatRouteTierCachePrice(DeepClubTierPrice? price) {
  final cache = price?.cacheRead;
  if (cache == null || price!.isPerCall) return null;
  return '¥${_formatCnyNumber(cache)}';
}

/// Per-model route-tier offers from `GET /api/client/agent-config`.
class DeepClubModelRouteTiers {
  const DeepClubModelRouteTiers({required this.modelId, required this.tiers, this.defaultTier});

  final String modelId;
  final Map<DeepClubRouteTier, DeepClubTierPrice> tiers;
  final DeepClubRouteTier? defaultTier;

  List<DeepClubRouteTier> get availableTiers => [
    for (final tier in DeepClubRouteTier.values)
      if (tiers.containsKey(tier)) tier,
  ];

  bool get isSaleOnly => availableTiers.length == 1 && availableTiers.first == DeepClubRouteTier.sale;
  bool get isMultiTier => availableTiers.length >= 2;
  bool get showsPill => isMultiTier || isSaleOnly;

  DeepClubRouteTier? effectiveTier(DeepClubRouteTier preferred) {
    final available = availableTiers;
    if (available.isEmpty) return null;
    if (available.length == 1) return available.first;
    if (available.contains(preferred)) return preferred;
    if (defaultTier != null && available.contains(defaultTier)) return defaultTier;
    if (available.contains(DeepClubRouteTier.standard)) return DeepClubRouteTier.standard;
    return available.first;
  }
}

/// Parsed route-tier catalog scoped to the current account's authorized models.
class DeepClubRouteTierCatalog {
  const DeepClubRouteTierCatalog({this.eligibleTiers = const [], this.models = const {}});

  static const empty = DeepClubRouteTierCatalog();

  final List<DeepClubRouteTier> eligibleTiers;
  final Map<String, DeepClubModelRouteTiers> models;

  bool get isEmpty => models.isEmpty;
  DeepClubModelRouteTiers? operator [](String? modelId) => modelId == null ? null : models[modelId];

  factory DeepClubRouteTierCatalog.fromRawCatalog(Map<String, Object?>? raw) {
    if (raw == null) return empty;
    final rawEligible = raw['available_route_tiers'];
    final eligible = rawEligible is List
        ? [for (final item in rawEligible) ?DeepClubRouteTier.tryParse(item)]
        : const <DeepClubRouteTier>[];
    final eligibleSet = eligible.isEmpty ? null : eligible.toSet();
    final rawModels = raw['models'];
    if (rawModels is! List) return DeepClubRouteTierCatalog(eligibleTiers: eligible);
    final models = <String, DeepClubModelRouteTiers>{};
    for (final item in rawModels) {
      if (item is! Map) continue;
      final id = item['id'];
      final rawTiers = item['route_tiers'];
      if (id is! String || id.isEmpty || rawTiers is! Map) continue;
      final parsedTiers = <DeepClubRouteTier, DeepClubTierPrice>{};
      for (final tier in DeepClubRouteTier.values) {
        if (eligibleSet != null && !eligibleSet.contains(tier)) continue;
        final offer = DeepClubTierPrice.tryParse(rawTiers[tier.wireValue]);
        if (offer != null) parsedTiers[tier] = offer;
      }
      if (parsedTiers.isEmpty) continue;
      models[id] = DeepClubModelRouteTiers(
        modelId: id,
        tiers: Map.unmodifiable(parsedTiers),
        defaultTier: DeepClubRouteTier.tryParse(item['default_route_tier']),
      );
    }
    return DeepClubRouteTierCatalog(
      eligibleTiers: List.unmodifiable(eligible),
      models: Map.unmodifiable(models),
    );
  }
}

bool isDeepClubRouteProvider(String? provider) =>
    provider == 'deepclub' || (provider != null && provider.startsWith('deepclub-'));

/// Persisted local preferences stored inside `deepclub-tools.routeTiers`.
class DeepClubRouteTierPrefs {
  const DeepClubRouteTierPrefs({this.defaultTier = DeepClubRouteTier.standard, this.sessions = const {}});

  final DeepClubRouteTier defaultTier;
  final Map<String, DeepClubRouteTier> sessions;

  static const _maxStoredSessions = 400;

  DeepClubRouteTier preferredFor(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) return defaultTier;
    return sessions[sessionId] ?? defaultTier;
  }

  DeepClubRouteTierPrefs withSessionTier(String sessionId, DeepClubRouteTier tier) {
    final next = Map<String, DeepClubRouteTier>.of(sessions)..remove(sessionId);
    next[sessionId] = tier;
    while (next.length > _maxStoredSessions) {
      next.remove(next.keys.first);
    }
    return DeepClubRouteTierPrefs(defaultTier: defaultTier, sessions: Map.unmodifiable(next));
  }

  Map<String, Object?> toJson() => {
    'defaultTier': defaultTier.wireValue,
    'sessions': {for (final entry in sessions.entries) entry.key: entry.value.wireValue},
  };

  factory DeepClubRouteTierPrefs.fromJson(Object? raw) {
    if (raw is! Map) return const DeepClubRouteTierPrefs();
    final defaultTier = DeepClubRouteTier.tryParse(raw['defaultTier']) ?? DeepClubRouteTier.standard;
    final rawSessions = raw['sessions'];
    final sessions = <String, DeepClubRouteTier>{};
    if (rawSessions is Map) {
      for (final entry in rawSessions.entries) {
        final key = entry.key;
        final tier = DeepClubRouteTier.tryParse(entry.value);
        if (key is String && key.isNotEmpty && tier != null) {
          sessions[key] = tier;
        }
      }
    }
    return DeepClubRouteTierPrefs(defaultTier: defaultTier, sessions: Map.unmodifiable(sessions));
  }
}

/// Pending route-tier pick for a brand-new local chat before session creation.
/// Automatically resets whenever the DeepClub account signs out or switches user.
class PendingRouteTierNotifier extends Notifier<DeepClubRouteTier?> {
  @override
  DeepClubRouteTier? build() {
    ref.watch(deepClubAccountProvider.select((a) => (a.signedIn, a.user['id'])));
    return null;
  }

  void select(DeepClubRouteTier? tier) => state = tier;
}

final pendingRouteTierProvider = NotifierProvider<PendingRouteTierNotifier, DeepClubRouteTier?>(
  PendingRouteTierNotifier.new,
);

/// Active route-tier catalog for the LOCAL DeepClub Agent only.
/// Always empty on paired remote computers or when signed out; never falls back
/// to stale local engine state once a live config has been fetched.
final deepClubRouteTierCatalogProvider = Provider<DeepClubRouteTierCatalog>((ref) {
  if (!ref.watch(activeHostProvider).isLocal) return DeepClubRouteTierCatalog.empty;
  final account = ref.watch(deepClubAccountProvider.select((a) => (signedIn: a.signedIn, config: a.config)));
  if (!account.signedIn) return DeepClubRouteTierCatalog.empty;
  if (account.config != null) return account.config!.routeTierCatalog;
  return ref.watch(deepClubRouteTiersProvider.select((s) => s.fallbackCatalog));
});

class DeepClubRouteTierStoreState {
  const DeepClubRouteTierStoreState({
    this.prefs = const DeepClubRouteTierPrefs(),
    this.fallbackCatalog = DeepClubRouteTierCatalog.empty,
    this.saving = false,
  });

  final DeepClubRouteTierPrefs prefs;
  final DeepClubRouteTierCatalog fallbackCatalog;
  final bool saving;

  DeepClubRouteTierStoreState copyWith({
    DeepClubRouteTierPrefs? prefs,
    DeepClubRouteTierCatalog? fallbackCatalog,
    bool? saving,
  }) => DeepClubRouteTierStoreState(
    prefs: prefs ?? this.prefs,
    fallbackCatalog: fallbackCatalog ?? this.fallbackCatalog,
    saving: saving ?? this.saving,
  );
}

/// Reads and writes per-session route-tier preferences strictly on the LOCAL DSH engine.
class DeepClubRouteTiersNotifier extends Notifier<DeepClubRouteTierStoreState> {
  int _generation = 0;

  @override
  DeepClubRouteTierStoreState build() {
    ref.listen(localConnectionProvider, (_, next) {
      final client = next.value?.client;
      if (client != null && ref.read(deepClubAccountProvider).signedIn) {
        unawaited(_loadFromLocal(client));
      }
    });
    ref.listen(
      deepClubAccountProvider.select((a) => (signedIn: a.signedIn, userId: a.user['id'], revision: a.config?.revision)),
      (previous, next) {
        if (!next.signedIn) {
          _generation++;
          state = const DeepClubRouteTierStoreState();
          return;
        }
        final switchedUser = previous != null && previous.userId != null && previous.userId != next.userId;
        if (switchedUser) {
          _generation++;
          state = const DeepClubRouteTierStoreState();
        }
        if (switchedUser || previous?.signedIn != true || previous?.revision != next.revision) {
          final client = ref.read(localConnectionProvider).value?.client;
          if (client != null) unawaited(_loadFromLocal(client));
        }
      },
    );
    final existing = ref.read(localConnectionProvider).value?.client;
    if (existing != null && ref.read(deepClubAccountProvider).signedIn) {
      Future.microtask(() {
        if (ref.mounted && ref.read(deepClubAccountProvider).signedIn) {
          unawaited(_loadFromLocal(existing));
        }
      });
    }
    return const DeepClubRouteTierStoreState();
  }

  Future<void> _loadFromLocal(DshClient client) async {
    final gen = ++_generation;
    try {
      final description = await client.describeSettings();
      if (!ref.mounted || gen != _generation || !ref.read(deepClubAccountProvider).signedIn) return;
      final tools = description.namespaces['deepclub-tools'];
      if (tools == null) return;
      final rawCatalog = tools.value['catalog'];
      final catalog = rawCatalog is Map
          ? DeepClubRouteTierCatalog.fromRawCatalog(Map<String, Object?>.from(rawCatalog))
          : DeepClubRouteTierCatalog.empty;
      final prefs = DeepClubRouteTierPrefs.fromJson(tools.value['routeTiers']);
      state = state.copyWith(prefs: prefs, fallbackCatalog: catalog);
    } catch (_) {
      // Transient local engine startup or read failure keeps in-memory state.
    }
  }

  /// Persists the chosen route tier for [sessionId] to the local `deepclub-tools`
  /// namespace so `llm-pi-ai/request-headers` sends `X-DeepClub-Route-Tier` on the
  /// very next turn. Never writes to any remote host.
  Future<bool> setSessionTier(String sessionId, DeepClubRouteTier tier) async {
    if (!ref.read(deepClubAccountProvider).signedIn) return false;
    final connection = ref.read(localConnectionProvider).value;
    if (connection == null || !connection.isLocal) return false;
    final gen = _generation;
    final previous = state.prefs;
    final optimistic = previous.withSessionTier(sessionId, tier);
    state = state.copyWith(prefs: optimistic, saving: true);
    try {
      final description = await connection.client.describeSettings();
      if (!ref.mounted || gen != _generation || !ref.read(deepClubAccountProvider).signedIn) return false;
      final tools = description.namespaces['deepclub-tools'];
      if (tools == null || !tools.writable) {
        if (ref.mounted && gen == _generation) state = state.copyWith(prefs: previous, saving: false);
        return false;
      }
      final basePrefs = DeepClubRouteTierPrefs.fromJson(tools.value['routeTiers']);
      final nextPrefs = basePrefs.withSessionTier(sessionId, tier);
      await connection.client.mutateSettingsView('deepclub-tools', [
        SettingsOp.set(['routeTiers'], nextPrefs.toJson()),
      ], expectedRevision: tools.revision);
      if (!ref.mounted || gen != _generation || !ref.read(deepClubAccountProvider).signedIn) return false;
      state = state.copyWith(prefs: nextPrefs, saving: false);
      return true;
    } catch (_) {
      if (ref.mounted && gen == _generation) state = state.copyWith(prefs: previous, saving: false);
      return false;
    }
  }
}

final deepClubRouteTiersProvider = NotifierProvider<DeepClubRouteTiersNotifier, DeepClubRouteTierStoreState>(
  DeepClubRouteTiersNotifier.new,
);
