import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../media/generate_header.dart';
import '../state/engine_settings_state.dart';
import '../state/hosts_state.dart' show activeHostProvider;
import '../state/media_catalog.dart';
import 'account_state.dart';
import 'client_api.dart';

/// Namespace and service identifiers shared with `runtime/deepclub-tools`.
const deepClubMediaNamespace = 'deepclub-tools';
const deepClubMediaServiceId = 'deepclub';

const _preferredImageDefaults = <String>[
  'gpt-image-2.6',
  'gpt-image-2',
  'nano-banana-2',
  'nano-banana-3',
  'seedream-5.5',
  'seedream-5.0-pro',
];

const _preferredVideoDefaults = <String>[
  'Seedance-2.0-Fast',
  'Seedance-2.0-Mini',
  'MiniMax-H3-Turbo',
  'Seedance-2.5-count',
  'MiniMax-H3',
];

const _imageRatioOrder = <String>['1:1', '3:4', '4:3', '9:16', '16:9', '2:3', '3:2', '4:5', '5:4', '21:9'];
const _videoRatioOrder = <String>['16:9', '9:16', '1:1', '4:3', '3:4', '21:9'];

final _aspectRegex = RegExp(r'^[1-9]\d?:[1-9]\d?$');
final _qualityRegex = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$');
final _videoResolutionRegex = RegExp(r'^[1-9]\d{2,3}[pP]$');
final _videoKResolutionRegex = RegExp(r'^(2|4)[kK]$');

/// Normalize DeepClub video resolution specs to HEADER-V1 canonical tokens
/// (`4k`/`4K` → `2160p`, `2k`/`2K` → `1440p`, `720P` → `720p`).
String? normalizeVideoResolution(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (_videoResolutionRegex.hasMatch(trimmed)) return trimmed.toLowerCase();
  if (_videoKResolutionRegex.hasMatch(trimmed)) {
    return trimmed.toLowerCase() == '4k' ? '2160p' : '1440p';
  }
  return null;
}
final _labelMiddleDot = RegExp(r'\s*·\s*');
final _labelForbiddenChars = RegExp(r'[〔〕〈〉\x00-\x1f\x7f-\x9f]');
final _multiSpace = RegExp(r'\s+');
final _numericPrefix = RegExp(r'^(\d+(?:\.\d+)?)([kKpP])?$');

/// Concrete CNY cost estimate for one media generation selection (never multipliers).
class DeepClubMediaCostEstimate {
  const DeepClubMediaCostEstimate({required this.min, required this.max, this.currency = 'CNY'});

  final double min;
  final double max;
  final String currency;

  bool get isExact => (max - min).abs() < 1e-6;
}

/// One published media specification from `GET /api/client/agent-config`.
class DeepClubMediaSpec {
  const DeepClubMediaSpec({
    required this.key,
    required this.endpoint,
    this.resolution,
    this.quality,
    this.videoResolution,
    this.durationSeconds,
    this.ratios = const [],
    this.customRatios = false,
    this.maxImages = 1,
    this.referenceImages = false,
    this.imageProtocol,
    this.minPerCall,
    this.maxPerCall,
    this.currency = 'CNY',
  });

  final String key;
  final String endpoint;
  final String? resolution;
  final String? quality;
  final String? videoResolution;
  final int? durationSeconds;
  final List<String> ratios;
  final bool customRatios;
  final int maxImages;
  final bool referenceImages;
  final String? imageProtocol;
  final double? minPerCall;
  final double? maxPerCall;
  final String currency;
}

/// One authorized DeepClub image or video model with all its published specs.
class DeepClubMediaModel {
  const DeepClubMediaModel({
    required this.id,
    required this.label,
    required this.kind,
    required this.specs,
    this.ratios = const [],
    this.qualities = const [],
    this.resolutions = const [],
    this.durations = const [],
    this.defaultQuality,
    this.defaultResolution,
    this.defaultDuration,
    this.maxN = 1,
    this.maxRefs = 0,
    this.firstFrame = false,
    this.lastFrame = false,
    this.edit = false,
    this.fallbackMinPerCall,
    this.fallbackMaxPerCall,
    this.currency = 'CNY',
  });

  final String id;
  final String label;
  final GenerateKind kind;
  final List<DeepClubMediaSpec> specs;
  final List<String> ratios;
  final List<String> qualities;
  final List<String> resolutions;
  final List<int> durations;
  final String? defaultQuality;
  final String? defaultResolution;
  final int? defaultDuration;
  final int maxN;
  final int maxRefs;
  final bool firstFrame;
  final bool lastFrame;
  final bool edit;
  final double? fallbackMinPerCall;
  final double? fallbackMaxPerCall;
  final String currency;

  bool get isVideo => kind == GenerateKind.video;

  /// Price range across all published specs of this model (per single image or video call).
  DeepClubMediaCostEstimate? get priceRange {
    double? low;
    double? high;
    var cur = currency;
    for (final spec in specs) {
      final minVal = spec.minPerCall ?? spec.maxPerCall;
      final maxVal = spec.maxPerCall ?? spec.minPerCall;
      if (minVal == null || maxVal == null) continue;
      cur = spec.currency;
      low = low == null || minVal < low ? minVal : low;
      high = high == null || maxVal > high ? maxVal : high;
    }
    if (low == null || high == null) {
      final minVal = fallbackMinPerCall ?? fallbackMaxPerCall;
      final maxVal = fallbackMaxPerCall ?? fallbackMinPerCall;
      if (minVal == null || maxVal == null) return null;
      low = minVal;
      high = maxVal;
    }
    return DeepClubMediaCostEstimate(min: _roundCny(low), max: _roundCny(high), currency: cur);
  }

  MediaModel toMediaModel() {
    final range = priceRange;
    return MediaModel(
      id: id,
      label: label,
      kind: kind,
      ratios: ratios,
      qualities: qualities,
      maxN: maxN,
      durations: durations,
      resolutions: resolutions,
      maxRefs: maxRefs,
      firstFrame: firstFrame,
      lastFrame: lastFrame,
      edit: edit,
      price: range != null && range.isExact
          ? MediaPrice(perSecond: false, amount: range.min, currency: range.currency)
          : null,
    );
  }
}

/// Authorized DeepClub image and video models parsed from `GET /api/client/agent-config`.
class DeepClubMediaCatalog {
  const DeepClubMediaCatalog({this.models = const {}, this.order = const []});

  static const empty = DeepClubMediaCatalog();

  final Map<String, DeepClubMediaModel> models;
  final List<String> order;

  bool get isEmpty => order.isEmpty;
  bool get isNotEmpty => order.isNotEmpty;

  DeepClubMediaModel? operator [](String? id) => id == null ? null : models[id];

  List<DeepClubMediaModel> of(GenerateKind kind) => [
    for (final id in order)
      if (models[id] case final m? when m.kind == kind) m,
  ];

  DeepClubMediaModel? defaultModelFor(GenerateKind kind) {
    final list = of(kind);
    if (list.isEmpty) return null;
    final preferred = kind == GenerateKind.video ? _preferredVideoDefaults : _preferredImageDefaults;
    for (final id in preferred) {
      for (final model in list) {
        if (model.id == id) return model;
      }
    }
    return list.first;
  }

  /// Valid video durations for [modelId] under [resolution] (falls back to all specs).
  List<int> durationsFor(String modelId, {String? resolution}) {
    final model = models[modelId];
    if (model == null || !model.isVideo) return const [];
    final matched = _specsMatching(model, resolution: resolution);
    final set = <int>{
      for (final spec in matched)
        if (spec.durationSeconds != null) spec.durationSeconds!,
    };
    final out = set.toList()..sort();
    return out.isNotEmpty ? List.unmodifiable(out) : model.durations;
  }

  /// Valid aspect ratios for [modelId] under the selected quality/resolution/seconds.
  List<String> ratiosFor(String modelId, {String? quality, String? resolution, int? seconds}) {
    final model = models[modelId];
    if (model == null) return const [];
    final matched = _specsMatching(
      model,
      quality: model.isVideo ? null : quality,
      resolution: model.isVideo ? resolution : null,
      seconds: model.isVideo ? seconds : null,
    );
    final set = <String>{
      for (final spec in matched) ...spec.ratios,
    };
    if (set.isNotEmpty) return _sortRatios(set, isVideo: model.isVideo);
    if (model.isVideo && matched.any((s) => s.customRatios)) return const ['16:9', '9:16', '1:1'];
    return model.ratios;
  }

  /// Exact per-specification CNY cost estimate for the current selection.
  DeepClubMediaCostEstimate? estimateCost({
    required String? service,
    required String? modelId,
    required GenerateKind kind,
    String? aspect,
    int count = 1,
    String? quality,
    int? seconds,
    String? resolution,
  }) {
    if (service != deepClubMediaServiceId || modelId == null) return null;
    final model = models[modelId];
    if (model == null || model.kind != kind) return null;
    final matched = _specsMatching(
      model,
      quality: model.isVideo ? null : (quality ?? model.defaultQuality),
      resolution: model.isVideo ? (resolution ?? model.defaultResolution) : null,
      seconds: model.isVideo ? (seconds ?? model.defaultDuration) : null,
      aspect: aspect,
    );
    final mult = model.isVideo ? 1 : count.clamp(1, 4);
    double? low;
    double? high;
    var currency = model.currency;
    for (final spec in matched) {
      final minVal = spec.minPerCall ?? spec.maxPerCall;
      final maxVal = spec.maxPerCall ?? spec.minPerCall;
      if (minVal == null || maxVal == null) continue;
      currency = spec.currency;
      low = low == null || minVal < low ? minVal : low;
      high = high == null || maxVal > high ? maxVal : high;
    }
    if (low == null || high == null) {
      final minVal = model.fallbackMinPerCall ?? model.fallbackMaxPerCall;
      final maxVal = model.fallbackMaxPerCall ?? model.fallbackMinPerCall;
      if (minVal == null || maxVal == null) return null;
      low = minVal;
      high = maxVal;
    }
    return DeepClubMediaCostEstimate(
      min: _roundCny(low * mult),
      max: _roundCny(high * mult),
      currency: currency,
    );
  }

  /// Converts into the upstream [MediaCatalog] consumed by Generation Mode.
  MediaCatalog toMediaCatalog() {
    if (isEmpty) return MediaCatalog.missing;
    const service = MediaService(id: deepClubMediaServiceId, label: 'DeepClub', provider: deepClubMediaServiceId);
    final entries = <MediaEntry>[];
    final byId = <String, MediaModel>{};
    for (final id in order) {
      final model = models[id];
      if (model == null) continue;
      final converted = model.toMediaModel();
      byId[id] = converted;
      entries.add(MediaEntry(namespace: deepClubMediaNamespace, service: service, model: converted));
    }
    final defaults = <MediaDefault>[
      if (defaultModelFor(GenerateKind.image) case final img?)
        MediaDefault(
          namespace: deepClubMediaNamespace,
          service: deepClubMediaServiceId,
          model: img.id,
          kind: GenerateKind.image,
        ),
      if (defaultModelFor(GenerateKind.video) case final vid?)
        MediaDefault(
          namespace: deepClubMediaNamespace,
          service: deepClubMediaServiceId,
          model: vid.id,
          kind: GenerateKind.video,
        ),
    ];
    return MediaCatalog(
      status: MediaCatalogStatus.ready,
      entries: List.unmodifiable(entries),
      models: Map.unmodifiable(byId),
      defaults: List.unmodifiable(defaults),
    );
  }

  factory DeepClubMediaCatalog.fromRawCatalog(Map<String, Object?>? raw) {
    if (raw == null || raw['api_key_env'] != deepClubKeyRef) return empty;
    final tools = raw['tools'];
    final rawModels = raw['models'];
    if (tools is! Map || rawModels is! List) return empty;

    Set<String> grantedIds(String key) {
      final grant = tools[key];
      if (grant is! Map || grant['enabled'] != true || grant['model_ids'] is! List) return const {};
      return {
        for (final id in grant['model_ids'] as List)
          if (id is String && id.isNotEmpty) id,
      };
    }

    final imageGenIds = grantedIds('image_generation');
    final imageEditIds = grantedIds('image_editing');
    final videoIds = grantedIds('video');
    if (imageGenIds.isEmpty && videoIds.isEmpty) return empty;

    final drafts = <_ParsedModel>[];
    final seenIds = <String>{};
    for (final row in rawModels) {
      if (row is! Map) continue;
      final id = _optText(row['id']);
      final category = _optText(row['category']);
      if (id == null || !seenIds.add(id) || !GenerateModelTag.markable(deepClubMediaServiceId, id)) continue;
      final endpoints = _stringList(row['endpoints']);
      if (endpoints.isEmpty) continue;

      final GenerateKind? kind = switch (category) {
        'image' when imageGenIds.contains(id) && endpoints.contains('/v1/images/generations') => GenerateKind.image,
        'video' when videoIds.contains(id) => GenerateKind.video,
        _ => null,
      };
      if (kind == null) continue;

      final topMedia = _asMap(row['media']);
      final topParams = _asMap(row['parameters']);
      final topPrice = _parsePrice(row['price']);
      final rawSpecs = row['specifications'] is List ? row['specifications'] as List : const [];
      final specSources = rawSpecs.isNotEmpty
          ? rawSpecs
          : [
              {'key': 'default', 'media': topMedia, 'parameters': topParams, 'price': row['price']},
            ];

      final specs = <DeepClubMediaSpec>[];
      for (final rawSpec in specSources) {
        if (rawSpec is! Map) continue;
        final media = _asMap(rawSpec['media']).isNotEmpty ? _asMap(rawSpec['media']) : topMedia;
        final params = _asMap(rawSpec['parameters']).isNotEmpty ? _asMap(rawSpec['parameters']) : topParams;
        final endpoint = _resolveEndpoint(kind, endpoints, media);
        if (endpoint == null || !endpoints.contains(endpoint)) continue;
        final specPrice = _parsePrice(rawSpec['price']) ?? topPrice;
        final res = _optText(media['resolution']);
        final paramQuality = _optText(params['quality']);
        final quality = kind == GenerateKind.image
            ? (res != null && _qualityRegex.hasMatch(res)
                  ? res
                  : (paramQuality != null && _qualityRegex.hasMatch(paramQuality) ? paramQuality : null))
            : null;
        final videoRes = kind == GenerateKind.video ? normalizeVideoResolution(res) : null;
        final duration = kind == GenerateKind.video ? _parseDuration(media, params) : null;
        final ratios = _parseRatios(media['ratios']);
        final customRatios = media['custom_ratios'] == true && endpoint == '/v1/video/generations';
        final rawMax = media['max_images'];
        final maxImages = rawMax is num && rawMax.isFinite ? rawMax.toInt().clamp(1, 4) : 1;

        specs.add(
          DeepClubMediaSpec(
            key: _optText(rawSpec['key']) ?? 'default',
            endpoint: endpoint,
            resolution: res,
            quality: quality,
            videoResolution: videoRes,
            durationSeconds: duration,
            ratios: ratios,
            customRatios: customRatios,
            maxImages: kind == GenerateKind.video ? 1 : maxImages,
            referenceImages: media['reference_images'] == true,
            imageProtocol: _optText(media['image_protocol']),
            minPerCall: specPrice?.min,
            maxPerCall: specPrice?.max,
            currency: specPrice?.currency ?? 'CNY',
          ),
        );
      }
      if (specs.isEmpty) continue;

      final edit = kind == GenerateKind.image && imageEditIds.contains(id) && endpoints.contains('/v1/images/edits');
      drafts.add(
        _ParsedModel(
          id: id,
          rawLabel: _sanitizeLabel(_optText(row['name']), fallbackId: id),
          kind: kind,
          specs: specs,
          edit: edit,
          topMedia: topMedia,
          topParams: topParams,
          topPrice: topPrice,
        ),
      );
    }

    if (drafts.isEmpty) return empty;

    // Deduplicate labels within the same kind so GenerateHeader tags remain unambiguous.
    final labelCounts = <(GenerateKind, String), int>{};
    for (final d in drafts) {
      final k = (d.kind, d.rawLabel);
      labelCounts[k] = (labelCounts[k] ?? 0) + 1;
    }

    final models = <String, DeepClubMediaModel>{};
    final order = <String>[];
    for (final d in drafts) {
      var label = (labelCounts[(d.kind, d.rawLabel)] ?? 0) > 1 ? d.id : d.rawLabel;
      if (!GenerateModelTag.expressible(label)) {
        label = GenerateModelTag.expressible(d.id) ? d.id : 'model-${order.length + 1}';
      }
      final isVideo = d.kind == GenerateKind.video;
      final ratioSet = <String>{for (final s in d.specs) ...s.ratios};
      final ratios = ratioSet.isNotEmpty
          ? _sortRatios(ratioSet, isVideo: isVideo)
          : (isVideo && d.specs.any((s) => s.customRatios) ? const ['16:9', '9:16', '1:1'] : const <String>[]);

      final qualities = isVideo
          ? const <String>[]
          : _sortQualities({for (final s in d.specs) if (s.quality != null) s.quality!});
      final resolutions = isVideo
          ? _sortVideoResolutions({for (final s in d.specs) if (s.videoResolution != null) s.videoResolution!})
          : const <String>[];
      final durations = isVideo
          ? (({for (final s in d.specs) if (s.durationSeconds != null) s.durationSeconds!}.toList())..sort())
          : const <int>[];

      final topRes = _optText(d.topMedia['resolution']);
      final defaultQuality = !isVideo
          ? _matchCaseInsensitive(topRes, qualities) ?? (qualities.isNotEmpty ? qualities.first : null)
          : null;
      final defaultResolution = isVideo
          ? _matchCaseInsensitive(normalizeVideoResolution(topRes) ?? topRes, resolutions) ??
                (resolutions.contains('720p') ? '720p' : (resolutions.isNotEmpty ? resolutions.first : null))
          : null;
      final topDur = isVideo ? _parseDuration(d.topMedia, d.topParams) : null;
      final defaultDuration = isVideo
          ? (topDur != null && durations.contains(topDur)
                ? topDur
                : (durations.isNotEmpty ? durations.first : null))
          : null;

      final maxN = isVideo ? 1 : d.specs.fold<int>(1, (acc, s) => s.maxImages > acc ? s.maxImages : acc);
      final int maxRefs;
      final bool firstFrame;
      final bool lastFrame;
      if (!isVideo) {
        maxRefs = d.edit ? (d.specs.any((s) => s.imageProtocol == null) ? 16 : 1) : 0;
        firstFrame = false;
        lastFrame = false;
      } else {
        final hasRef = d.specs.any((s) => s.referenceImages);
        final hasGenerationsRef = d.specs.any((s) => s.referenceImages && s.endpoint == '/v1/video/generations');
        maxRefs = hasRef ? (hasGenerationsRef ? 2 : 1) : 0;
        firstFrame = hasRef;
        lastFrame = hasGenerationsRef;
      }

      models[d.id] = DeepClubMediaModel(
        id: d.id,
        label: label,
        kind: d.kind,
        specs: List.unmodifiable(d.specs),
        ratios: List.unmodifiable(ratios),
        qualities: List.unmodifiable(qualities),
        resolutions: List.unmodifiable(resolutions),
        durations: List.unmodifiable(durations),
        defaultQuality: defaultQuality,
        defaultResolution: defaultResolution,
        defaultDuration: defaultDuration,
        maxN: maxN.clamp(1, 4),
        maxRefs: maxRefs,
        firstFrame: firstFrame,
        lastFrame: lastFrame,
        edit: d.edit,
        fallbackMinPerCall: d.topPrice?.min,
        fallbackMaxPerCall: d.topPrice?.max,
        currency: d.topPrice?.currency ?? 'CNY',
      );
      order.add(d.id);
    }

    return DeepClubMediaCatalog(models: Map.unmodifiable(models), order: List.unmodifiable(order));
  }
}

/// Active DeepClub media catalog strictly scoped to the LOCAL phone Agent.
/// Always empty on paired remote computers or when signed out.
final deepClubMediaCatalogProvider = Provider.autoDispose<DeepClubMediaCatalog>((ref) {
  if (!ref.watch(activeHostProvider).isLocal) return DeepClubMediaCatalog.empty;
  final account = ref.watch(
    deepClubAccountProvider.select((a) => (signedIn: a.signedIn, config: a.config)),
  );
  if (!account.signedIn) return DeepClubMediaCatalog.empty;
  if (account.config != null) return account.config!.mediaCatalog;
  final settings = ref.watch(engineSettingsProvider).value;
  if (settings == null || settings.credentials[deepClubKeyRef]?.configured != true) {
    return DeepClubMediaCatalog.empty;
  }
  final raw = settings.namespaces[deepClubMediaNamespace]?.value['catalog'];
  return raw is Map ? DeepClubMediaCatalog.fromRawCatalog(raw.cast<String, Object?>()) : DeepClubMediaCatalog.empty;
});

// ── Pure parsing helpers ─────────────────────────────────────────────────────

class _ParsedModel {
  const _ParsedModel({
    required this.id,
    required this.rawLabel,
    required this.kind,
    required this.specs,
    required this.edit,
    required this.topMedia,
    required this.topParams,
    required this.topPrice,
  });

  final String id;
  final String rawLabel;
  final GenerateKind kind;
  final List<DeepClubMediaSpec> specs;
  final bool edit;
  final Map<String, Object?> topMedia;
  final Map<String, Object?> topParams;
  final ({double? min, double? max, String currency})? topPrice;
}

List<DeepClubMediaSpec> _specsMatching(
  DeepClubMediaModel model, {
  String? quality,
  String? resolution,
  int? seconds,
  String? aspect,
}) {
  var list = model.specs;
  if (quality != null && quality.isNotEmpty) {
    final target = quality.toLowerCase();
    final next = list.where((s) => s.quality?.toLowerCase() == target || s.resolution?.toLowerCase() == target).toList();
    if (next.isNotEmpty) list = next;
  }
  if (resolution != null && resolution.isNotEmpty) {
    final target = (normalizeVideoResolution(resolution) ?? resolution).toLowerCase();
    final next = list
        .where(
          (s) =>
              s.videoResolution?.toLowerCase() == target ||
              (normalizeVideoResolution(s.resolution) ?? s.resolution)?.toLowerCase() == target,
        )
        .toList();
    if (next.isNotEmpty) list = next;
  }
  if (seconds != null) {
    final next = list.where((s) => s.durationSeconds == seconds).toList();
    if (next.isNotEmpty) list = next;
  }
  if (aspect != null && aspect.isNotEmpty) {
    final next = list.where((s) => s.ratios.contains(aspect) || s.customRatios).toList();
    if (next.isNotEmpty) list = next;
  }
  return list;
}

String? _optText(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

Map<String, Object?> _asMap(Object? value) =>
    value is Map ? {for (final e in value.entries) if (e.key is String) e.key as String: e.value} : const {};

List<String> _stringList(Object? value) => value is List
    ? [for (final item in value) if (item is String && item.trim().isNotEmpty) item.trim()]
    : const [];

String? _resolveEndpoint(GenerateKind kind, List<String> endpoints, Map<String, Object?> media) {
  if (kind == GenerateKind.image) return '/v1/images/generations';
  final protocol = _optText(media['video_protocol']);
  if (protocol == 'openai') return '/v1/videos';
  if (protocol == 'generations') return '/v1/video/generations';
  final videoEndpoints = endpoints.where((e) => e == '/v1/videos' || e == '/v1/video/generations').toList();
  return videoEndpoints.length == 1 ? videoEndpoints.single : null;
}

int? _parseDuration(Map<String, Object?> media, Map<String, Object?> params) {
  final raw = media['duration_seconds'] ?? params['seconds'] ?? params['duration'];
  final int? parsed;
  if (raw is num && raw.isFinite && raw == raw.roundToDouble()) {
    parsed = raw.toInt();
  } else if (raw is String) {
    parsed = int.tryParse(raw.trim());
  } else {
    parsed = null;
  }
  return parsed != null && parsed >= 1 && parsed <= 60 ? parsed : null;
}

List<String> _parseRatios(Object? raw) {
  if (raw is! List) return const [];
  final out = <String>[];
  final seen = <String>{};
  for (final item in raw) {
    if (item is! Map) continue;
    final ratio = _optText(item['ratio']);
    if (ratio != null && _aspectRegex.hasMatch(ratio) && seen.add(ratio)) {
      out.add(ratio);
    }
  }
  return List.unmodifiable(out);
}

({double? min, double? max, String currency})? _parsePrice(Object? raw) {
  if (raw is! Map) return null;
  double? positive(Object? v) => v is num && v.isFinite && v > 0 ? v.toDouble() : null;
  final minMap = _asMap(raw['min']);
  final maxMap = _asMap(raw['max']);
  final minVal = positive(minMap['per_call']);
  final maxVal = positive(maxMap['per_call']);
  if (minVal == null && maxVal == null) return null;
  return (min: minVal ?? maxVal, max: maxVal ?? minVal, currency: _optText(raw['currency']) ?? 'CNY');
}

String _sanitizeLabel(String? rawName, {required String fallbackId}) {
  if (rawName == null) return fallbackId;
  final cleaned = rawName
      .replaceAll(_labelMiddleDot, ' - ')
      .replaceAll(_labelForbiddenChars, '')
      .replaceAll(_multiSpace, ' ')
      .trim();
  if (cleaned.isEmpty || !GenerateModelTag.expressible(cleaned)) return fallbackId;
  return cleaned;
}

List<String> _sortRatios(Set<String> set, {required bool isVideo}) {
  final preferred = isVideo ? _videoRatioOrder : _imageRatioOrder;
  final list = set.toList();
  list.sort((a, b) {
    final ia = preferred.indexOf(a);
    final ib = preferred.indexOf(b);
    if (ia >= 0 && ib >= 0) return ia.compareTo(ib);
    if (ia >= 0) return -1;
    if (ib >= 0) return 1;
    return a.compareTo(b);
  });
  return List.unmodifiable(list);
}

List<String> _sortQualities(Set<String> set) {
  const words = {'low': 0, 'medium': 1, 'high': 2};
  final list = set.toList();
  list.sort((a, b) {
    final la = a.toLowerCase();
    final lb = b.toLowerCase();
    final ma = _numericPrefix.firstMatch(la);
    final mb = _numericPrefix.firstMatch(lb);
    if (ma != null && mb != null) {
      return double.parse(ma.group(1)!).compareTo(double.parse(mb.group(1)!));
    }
    if (words.containsKey(la) && words.containsKey(lb)) {
      return words[la]!.compareTo(words[lb]!);
    }
    return la.compareTo(lb);
  });
  return List.unmodifiable(list);
}

List<String> _sortVideoResolutions(Set<String> set) {
  int rank(String raw) {
    final norm = normalizeVideoResolution(raw) ?? raw.toLowerCase();
    return int.tryParse(norm.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
  }

  final list = set.toList();
  list.sort((a, b) {
    final na = rank(a);
    final nb = rank(b);
    return na != nb ? na.compareTo(nb) : a.compareTo(b);
  });
  return List.unmodifiable(list);
}

String? _matchCaseInsensitive(String? wanted, List<String> candidates) {
  if (wanted == null) return null;
  final lower = wanted.toLowerCase();
  for (final c in candidates) {
    if (c.toLowerCase() == lower) return c;
  }
  return null;
}

double _roundCny(double value) => (value * 10000).round() / 10000;
