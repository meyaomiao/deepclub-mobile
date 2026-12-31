import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../deepclub/route_tiers.dart';
import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/hosts_state.dart' show activeHostProvider;
import '../../state/models_state.dart';
import '../common/app_sheet.dart';
import '../common/pressable.dart';
import '../common/sheet_title_bar.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'composer.dart';
import 'model_sheet.dart' show modelShortName;

String _tierShortLabel(L10n l10n, DeepClubRouteTier tier) => switch (tier) {
  DeepClubRouteTier.sale => l10n.deepClubRouteTierSaleShort,
  DeepClubRouteTier.standard => l10n.deepClubRouteTierDefaultShort,
  DeepClubRouteTier.enterprise => l10n.deepClubRouteTierEnterpriseShort,
};

String _tierFullName(L10n l10n, DeepClubRouteTier tier) => switch (tier) {
  DeepClubRouteTier.sale => l10n.deepClubRouteTierSaleName,
  DeepClubRouteTier.standard => l10n.deepClubRouteTierDefaultName,
  DeepClubRouteTier.enterprise => l10n.deepClubRouteTierEnterpriseName,
};

String _tierDescription(L10n l10n, DeepClubRouteTier tier) => switch (tier) {
  DeepClubRouteTier.sale => l10n.deepClubRouteTierSaleDesc,
  DeepClubRouteTier.standard => l10n.deepClubRouteTierDefaultDesc,
  DeepClubRouteTier.enterprise => l10n.deepClubRouteTierEnterpriseDesc,
};

({Color dot, Color bg, Color fg}) _tierPalette(BuildContext context, DeepClubRouteTier tier) {
  final scheme = Theme.of(context).colorScheme;
  final dsh = DshColors.of(context);
  return switch (tier) {
    DeepClubRouteTier.sale => (dot: dsh.success, bg: dsh.successContainer, fg: dsh.onSuccessContainer),
    DeepClubRouteTier.standard => (
      dot: scheme.primary,
      bg: scheme.onSurface.withValues(alpha: 0.06),
      fg: scheme.onSurface,
    ),
    DeepClubRouteTier.enterprise => (dot: dsh.warning, bg: dsh.warningContainer, fg: dsh.onWarningContainer),
  };
}

/// Compact semantic route-tier pill rendered beside the model selector on the
/// LOCAL DeepClub Agent only (mirrors Desktop PR #84 Plan B):
/// - Hidden on paired remote computers, non-DeepClub models, and single-tier standard models.
/// - Shows a quiet read-only `特价` tag on sale-only models (e.g. `gemini-3.8-flash`).
/// - Opens a CNY unit-price comparison bottom sheet on 2/3-tier models.
class RouteTierPill extends ConsumerWidget {
  const RouteTierPill({
    super.key,
    required this.sessionId,
    required this.selection,
    this.compact = false,
    this.margin = EdgeInsets.zero,
  });

  final String? sessionId;
  final ModelSelection? selection;
  final bool compact;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(activeHostProvider).isLocal) return const SizedBox.shrink();
    final modelCatalog = ref.watch(currentModelCatalogProvider);
    final effectiveModel = selection ?? modelCatalog?.defaultSelection;
    if (effectiveModel == null || !isDeepClubRouteProvider(effectiveModel.provider)) {
      return const SizedBox.shrink();
    }
    final tierCatalog = ref.watch(deepClubRouteTierCatalogProvider);
    final info = tierCatalog[effectiveModel.model];
    if (info == null || !info.showsPill) return const SizedBox.shrink();

    final prefs = ref.watch(deepClubRouteTiersProvider.select((s) => s.prefs));
    final pending = ref.watch(pendingRouteTierProvider);
    final preferred = sessionId == null ? (pending ?? prefs.defaultTier) : prefs.preferredFor(sessionId);
    final activeTier = info.effectiveTier(preferred);
    if (activeTier == null) return const SizedBox.shrink();

    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = _tierPalette(context, activeTier);
    final label = _tierShortLabel(l10n, activeTier);
    final minHeight = compact ? 32.0 : 36.0;
    final hPad = compact ? 6.0 : AppSpace.md;

    final content = Container(
      key: ValueKey('route-tier-pill-${activeTier.wireValue}'),
      constraints: BoxConstraints(minHeight: minHeight, maxWidth: compact ? 70 : double.infinity),
      padding: EdgeInsets.symmetric(horizontal: hPad),
      decoration: ShapeDecoration(color: colors.bg, shape: const StadiumBorder()),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: colors.dot, shape: BoxShape.circle),
            ),
            const SizedBox(width: AppSpace.xs),
            Text(
              label,
              maxLines: 1,
              softWrap: false,
              style: theme.textTheme.labelMedium?.copyWith(
                fontSize: compact ? 12 : 12.5,
                color: colors.fg,
                fontWeight: FontWeight.w500,
              ),
            ),
            if (info.isMultiTier) ...[
              const SizedBox(width: 2),
              Icon(AppIcons.expand, size: 13, color: colors.fg.withValues(alpha: 0.78)),
            ],
          ],
        ),
      ),
    );

    if (info.isSaleOnly) {
      return Padding(
        padding: margin,
        child: Semantics(
          label: l10n.deepClubRouteTierSaleOnly,
          excludeSemantics: true,
          child: content,
        ),
      );
    }

    void openSheet() {
      Feel.tick();
      Composer.prepareFooterAction(context);
      unawaited(
        showRouteTierSheet(
          context,
          modelLabel: modelShortName(effectiveModel, modelCatalog),
          info: info,
          currentTier: activeTier,
          onSelect: (tier) => _handleSelect(context, ref, tier),
        ),
      );
    }

    return Padding(
      padding: margin,
      child: Semantics(
        button: true,
        label: l10n.deepClubRouteTierTriggerSemantics(label),
        excludeSemantics: true,
        onTap: openSheet,
        child: Pressable(
          behavior: HitTestBehavior.translucent,
          child: InkResponse(
            key: const ValueKey('route-tier-trigger'),
            onTap: openSheet,
            highlightShape: BoxShape.rectangle,
            borderRadius: AppShape.radiusLg,
            child: content,
          ),
        ),
      ),
    );
  }

  Future<bool> _handleSelect(BuildContext context, WidgetRef ref, DeepClubRouteTier tier) async {
    final id = sessionId;
    if (id == null) {
      ref.read(pendingRouteTierProvider.notifier).select(tier);
      return true;
    }
    final ok = await ref.read(deepClubRouteTiersProvider.notifier).setSessionTier(id, tier);
    if (!ok && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(context.l10n.deepClubRouteTierSaveFailed)),
      );
    }
    return ok;
  }
}

/// Modal bottom sheet showing concrete CNY unit prices for every available tier
/// of the active DeepClub model (never internal multipliers).
Future<void> showRouteTierSheet(
  BuildContext context, {
  required String modelLabel,
  required DeepClubModelRouteTiers info,
  required DeepClubRouteTier currentTier,
  required Future<bool> Function(DeepClubRouteTier tier) onSelect,
}) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (sheetContext) => _RouteTierSheet(
    modelLabel: modelLabel,
    info: info,
    currentTier: currentTier,
    onSelect: onSelect,
  ),
);

class _RouteTierSheet extends StatefulWidget {
  const _RouteTierSheet({
    required this.modelLabel,
    required this.info,
    required this.currentTier,
    required this.onSelect,
  });

  final String modelLabel;
  final DeepClubModelRouteTiers info;
  final DeepClubRouteTier currentTier;
  final Future<bool> Function(DeepClubRouteTier tier) onSelect;

  @override
  State<_RouteTierSheet> createState() => _RouteTierSheetState();
}

class _RouteTierSheetState extends State<_RouteTierSheet> {
  bool _saving = false;
  late DeepClubRouteTier _selected = widget.currentTier;

  Future<void> _pick(DeepClubRouteTier tier) async {
    if (_saving) return;
    if (tier == _selected) {
      Navigator.of(context).pop();
      return;
    }
    Feel.tap();
    setState(() {
      _saving = true;
      _selected = tier;
    });
    final ok = await widget.onSelect(tier);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _saving = false;
        _selected = widget.currentTier;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final zh = Localizations.localeOf(context).languageCode.startsWith('zh');
    final tiers = widget.info.availableTiers;
    final hasTokenTier = tiers.any((tier) => !(widget.info.tiers[tier]?.isPerCall ?? false));

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.only(bottom: AppSpace.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(l10n.deepClubRouteTierSheetTitle(widget.modelLabel)),
            Padding(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, AppSpace.md),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.deepClubRouteTierSheetSubtitle(tiers.length),
                      style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                    ),
                  ),
                  if (hasTokenTier) ...[
                    const SizedBox(width: AppSpace.sm),
                    Text(
                      l10n.deepClubRouteTierPriceUnit,
                      style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                    ),
                  ],
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < tiers.length; i++) ...[
                    if (i > 0) const SizedBox(height: AppSpace.sm),
                    _TierOptionCard(
                      tier: tiers[i],
                      price: widget.info.tiers[tiers[i]],
                      selected: tiers[i] == _selected,
                      disabled: _saving,
                      zh: zh,
                      scheme: scheme,
                      dsh: dsh,
                      onTap: () => unawaited(_pick(tiers[i])),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TierOptionCard extends StatelessWidget {
  const _TierOptionCard({
    required this.tier,
    required this.price,
    required this.selected,
    required this.disabled,
    required this.zh,
    required this.scheme,
    required this.dsh,
    required this.onTap,
  });

  final DeepClubRouteTier tier;
  final DeepClubTierPrice? price;
  final bool selected;
  final bool disabled;
  final bool zh;
  final ColorScheme scheme;
  final DshColors dsh;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final palette = _tierPalette(context, tier);
    final priceText = formatRouteTierPrice(price, zh: zh);
    final cacheText = formatRouteTierCachePrice(price);
    final borderColor = selected ? palette.dot : scheme.outlineVariant.withValues(alpha: 0.65);
    final bgColor = selected
        ? (tier == DeepClubRouteTier.standard
              ? scheme.primaryContainer.withValues(alpha: 0.45)
              : palette.bg.withValues(alpha: 0.65))
        : scheme.surfaceContainerLow;

    return Semantics(
      button: true,
      selected: selected,
      enabled: !disabled,
      child: Material(
        color: bgColor,
        shape: RoundedRectangleBorder(
          borderRadius: AppShape.radiusMd,
          side: BorderSide(color: borderColor, width: selected ? 1.5 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('route-tier-option-${tier.wireValue}'),
          onTap: disabled ? null : onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg, vertical: AppSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: AppSpace.xs,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(color: palette.dot, shape: BoxShape.circle),
                              ),
                              const SizedBox(width: AppSpace.sm),
                              Flexible(
                                child: Text(
                                  _tierFullName(l10n, tier),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                                ),
                              ),
                            ],
                          ),
                          if (selected)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: AppSpace.sm, vertical: 2),
                              decoration: ShapeDecoration(
                                color: tier == DeepClubRouteTier.standard ? scheme.primaryContainer : palette.bg,
                                shape: const StadiumBorder(),
                              ),
                              child: Text(
                                l10n.deepClubRouteTierCurrent,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: tier == DeepClubRouteTier.standard ? scheme.onPrimaryContainer : palette.fg,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: AppSpace.sm),
                    if (priceText.isNotEmpty)
                      Text(
                        priceText,
                        style: AppType.tabular(
                          (theme.textTheme.labelLarge ?? const TextStyle(fontSize: 13.5)).copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                    if (selected) ...[
                      const SizedBox(width: AppSpace.xs),
                      Icon(AppIcons.selected, size: 16, color: palette.dot),
                    ],
                  ],
                ),
                const SizedBox(height: AppSpace.xs),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Text(
                        _tierDescription(l10n, tier),
                        style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                      ),
                    ),
                    if (cacheText != null) ...[
                      const SizedBox(width: AppSpace.sm),
                      Text(
                        l10n.deepClubRouteTierCacheRead(cacheText),
                        style: AppType.tabular(
                          (theme.textTheme.labelSmall ?? const TextStyle(fontSize: 11)).copyWith(
                            color: dsh.textTertiary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
