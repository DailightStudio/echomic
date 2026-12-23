import 'dart:async';

import 'package:flutter/material.dart';

import 'ads.dart';
import 'analytics.dart';
import 'audio_engine.dart';
import 'mr.dart';
import 'notice.dart';
import 'premium.dart';
import 'purchases.dart';
import 'ui_colors.dart';
import 'ui_kit.dart';

/// Gate for a premium-only feature. True when Premium is entitled (owned or a
/// rewarded trial still running by the clock); otherwise logs the gate, opens
/// the sheet, and answers with the entitlement after it closes (false unless
/// the user bought or earned it there). Works during a mic session as well: the
/// sheet is for reading and buying, and its rewarded-ad button stays disabled
/// then (an ad would play over the live mic; [RewardedUnlock.show] refuses too).
///
/// [label] names what was tapped (a style's name), for the sheet's headline.
///
/// A trial ends on its own. A feature gated through here must keep listening
/// to [Premium.active] and switch itself off when it turns false.
Future<bool> requirePremium(BuildContext context, String feature,
    {String? label}) async {
  Premium.refresh(); // the expiry timer does not run while the device sleeps
  if (Premium.entitled) return true;
  Analytics.premiumGate(feature);
  await showPremiumSheet(context, feature: feature, label: label);
  Premium.refresh();
  return Premium.entitled;
}

/// [feature] is what the user was reaching for ('menu' from the app bar);
/// [label] its name, when it has one (a style). [watchAd] replaces the
/// rewarded ad in tests.
Future<void> showPremiumSheet(
  BuildContext context, {
  String feature = 'menu',
  String? label,
  Future<bool> Function()? watchAd,
}) async {
  if (Ads.removed.value || ModalRoute.isCurrentOf(context) == false) return;
  Analytics.iapShown();
  // A previous listing query may have run while the device was offline.
  if (Purchases.state.value == StoreState.unavailable) Purchases.init();
  final message = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
    // The sheet draws its own handle inside the warm glow: the built-in strip
    // was a flat band with a hard edge above the gradient.
    showDragHandle: false,
    clipBehavior: Clip.antiAlias,
    builder: (_) =>
        PremiumSheet(feature: feature, label: label, watchAd: watchAd),
  );
  // Closed mid-song with nothing earned: the ad button was off, so the trial is offered again at the end.
  if (message == null && _micLive && !Premium.entitled && Ads.enabled) {
    _trialReoffer = true;
  }
  if (message == null || !context.mounted) return;
  showNotice(ScaffoldMessenger.of(context), Notice.message, Text(message));
}

/// The ad would play over the live mic, so it waits for the session to end.
bool get _micLive => AudioEngine.instance.isRunning;

bool _trialReoffer = false;

/// The offer [takeTrialReoffer] allowed was never on screen: the next session
/// end makes it.
void giveBackTrialReoffer() => _trialReoffer = true;

/// True once after the Premium sheet was closed during a live session without a trial or a purchase, while
/// the user can still earn one: the session is over now, so the rewarded ad can be offered again.
bool takeTrialReoffer() {
  // No loaded ad, no offer: the snackbar's action would open a sheet without the button.
  final again = _trialReoffer &&
      Ads.enabled &&
      !Premium.entitled &&
      RewardedUnlock.available.value;
  _trialReoffer = false;
  return again;
}

class PremiumSheet extends StatefulWidget {
  const PremiumSheet(
      {super.key, this.feature = 'menu', this.label, this.watchAd});

  final String feature;
  final String? label;
  final Future<bool> Function()? watchAd;

  @override
  State<PremiumSheet> createState() => _PremiumSheetState();
}

class _PremiumSheetState extends State<PremiumSheet> {
  bool _restoring = false;
  bool _offered = false;
  bool _watching = false;

  bool get _canWatch =>
      Ads.enabled &&
      _trialPerks().isNotEmpty && // nothing to unlock, nothing to offer
      !Premium.active.value &&
      RewardedUnlock.available.value;

  @override
  void initState() {
    super.initState();
    Ads.removed.addListener(_onEntitlement);
    RewardedUnlock.available.addListener(_onAdAvailable);
    Premium.active.addListener(_onAdAvailable);
    RewardedUnlock.preload();
    _onAdAvailable();
    // A launch restore can finish between opening the route and its first frame.
    if (Ads.removed.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onEntitlement());
    }
  }

  /// What the tapped thing is called in the headline; null for the app bar.
  String? get _headline => switch (widget.feature) {
        'style' => widget.label == null
            ? '에코 스타일은 프리미엄이에요'
            : '${widget.label} 스타일은 프리미엄이에요',
        'tone' => '에코 음색 조절은 프리미엄이에요',
        'file_echo' => '파일 전체에 에코 넣기는 프리미엄이에요',
        'mr_rec' => '반주가 들어간 녹음을 $kMrFreeRecordSeconds초 넘게 저장하려면 프리미엄이 필요해요',
        _ => null,
      };

  @override
  void dispose() {
    Ads.removed.removeListener(_onEntitlement);
    RewardedUnlock.available.removeListener(_onAdAvailable);
    Premium.active.removeListener(_onAdAvailable);
    super.dispose();
  }

  /// Log the offer once, when the rewarded button first becomes visible.
  void _onAdAvailable() {
    if (_offered || !_canWatch) return;
    _offered = true;
    Analytics.rewardedOffer(widget.feature);
  }

  Future<void> _watch() async {
    if (_watching || _micLive) return;
    setState(() => _watching = true);
    final earned = await (widget.watchAd ?? RewardedUnlock.show)();
    if (!mounted) return;
    setState(() => _watching = false);
    if (earned) _finish('15분 동안 ${_trialUnlocks()} 쓸 수 있어요.');
  }

  void _finish(String message) {
    if (!mounted) return;
    final sheet = ModalRoute.of(context);
    if (sheet == null || !sheet.isActive) return;
    if (sheet.isCurrent) {
      Navigator.of(context).pop(message);
    } else {
      // A dialog may cover the sheet when the store delivers the result.
      Navigator.of(context).removeRoute(sheet, message);
    }
  }

  void _onEntitlement() {
    if (Ads.removed.value) {
      _finish(_restoring ? '프리미엄을 복원했습니다.' : '프리미엄이 적용되었습니다.');
    }
  }

  Future<void> _restore() async {
    if (_restoring) return;
    _restoring = true;
    final result = await Purchases.restore();
    _restoring = false;
    // The entitlement listener handles success before restore() completes.
    if (!mounted || Ads.removed.value) return;
    // StoreKit omits unapproved Ask to Buy requests from restored purchases.
    if (Purchases.state.value == StoreState.pending) return;
    _finish(result == 'none' ? '복원할 구매가 없습니다.' : '스토어에 연결하지 못했습니다.');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final tt = theme.textTheme;
    final compact = _headline != null;
    final title = Semantics(
      header: true,
      child: Text('에코마이크 프리미엄',
          textAlign: compact ? TextAlign.start : TextAlign.center,
          style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
    );
    final headline = _headline == null
        ? null
        : Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(_headline!,
                key: const Key('premiumHeadline'),
                textAlign: TextAlign.start,
                style: tt.titleMedium
                    ?.copyWith(color: kPremium, fontWeight: FontWeight.w600)),
          );
    final subtitle = Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Text(
        '한 번만 결제하면 계속 쓸 수 있어요.',
        textAlign: compact ? TextAlign.start : TextAlign.center,
        style: tt.bodyLarge?.copyWith(color: cs.onSurfaceVariant, height: 1.5),
      ),
    );
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Stack(
          children: [
            // Warm glow behind the hero.
            const Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: 220,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: Alignment(0, -1),
                      radius: 1.1,
                      colors: [Color(0x995A2E4E), Color(0x005A2E4E)],
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(24, compact ? 28 : 36, 24, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (compact)
                    Padding(
                      padding: const EdgeInsets.only(right: 44),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                title,
                                if (headline != null) headline,
                                subtitle
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          MockupImage(
                            name: 'premium_crown.webp',
                            width: 88,
                            height: 77,
                            fallback: crownFallback(72),
                          ),
                        ],
                      ),
                    )
                  else ...[
                    const _CrownHero(),
                    const SizedBox(height: 12),
                    title,
                    subtitle,
                  ],
                  const SizedBox(height: 18),
                  Panel(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final line in _perks) _Perk(line),
                        for (final line in _trialPerks()) _Perk(line),
                      ],
                    ),
                  ),
                  const SizedBox(height: 22),
                  ValueListenableBuilder<StoreState>(
                    valueListenable: Purchases.state,
                    builder: (context, state, _) => _actions(context, state),
                  ),
                ],
              ),
            ),
            Positioned(
              top: 10,
              left: 0,
              right: 0,
              child: Center(
                child: ExcludeSemantics(
                  child: Container(
                    width: 32,
                    height: 4,
                    decoration: BoxDecoration(
                      color: cs.onSurfaceVariant.withValues(alpha: 0.4),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
            ),
            const Positioned(top: 8, right: 12, child: SheetCloseButton()),
          ],
        ),
      ),
    );
  }

  Widget _actions(BuildContext context, StoreState state) {
    final theme = Theme.of(context);
    final price = Purchases.product?.price;
    final ready = state == StoreState.ready && price != null;
    final pending = state == StoreState.pending;
    final loading = state == StoreState.loading || state == StoreState.busy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!loading && !ready)
          Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: Semantics(
              liveRegion: true,
              child: Text(
                pending
                    ? '결제 대기 중입니다.\n완료되면 자동으로 적용됩니다.'
                    : '지금은 스토어에 연결할 수 없어요.\n잠시 후 다시 시도해 주세요.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                    color: pending
                        ? theme.colorScheme.primary
                        : theme.colorScheme.error),
              ),
            ),
          ),
        if (!loading && !ready && !pending)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: OutlinedButton.icon(
              onPressed: Purchases.init,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('다시 시도'),
              style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(48)),
            ),
          ),
        GradientButton(
          colors: kPremiumGradient,
          foreground: kPremiumOn,
          icon: loading ? null : Icons.workspace_premium_rounded,
          onPressed: ready ? Purchases.buy : null,
          label: loading ? null : (ready ? '${price}에 프리미엄 시작' : '구매하기'),
          child: loading
              ? SizedBox.square(
                  dimension: 22,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.5,
                    color: kPremiumOn,
                    semanticsLabel: state == StoreState.loading
                        ? '상품 정보 불러오는 중'
                        : '스토어 응답 대기 중',
                  ),
                )
              : null,
        ),
        // Also rebuilds when a trial ends while the sheet is open.
        ListenableBuilder(
          listenable:
              Listenable.merge([RewardedUnlock.available, Premium.active]),
          builder: (context, _) => !_canWatch
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _watching || _micLive ? null : _watch,
                        icon: const Icon(Icons.movie_outlined),
                        label: const Text('광고 보고 15분 체험하기'),
                        style: OutlinedButton.styleFrom(
                            backgroundColor: kWatchFill,
                            side: BorderSide(
                                color: kNeonA.withValues(alpha: 0.5)),
                            minimumSize: const Size.fromHeight(48)),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          keepWords(_micLive
                              ? '노래를 끝낸 뒤에 광고를 볼 수 있어요. 광고 소리가 마이크로 들어가요.'
                              : '광고를 보면 15분 동안 ${_trialUnlocks()} 써 볼 수 있어요.\n'
                                  '배너 광고는 그대로 보여요. 광고 제거는 구매하면 적용돼요.'),
                          key: const Key('trialNote'),
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant),
                        ),
                      ),
                    ],
                  ),
                ),
        ),
        const SizedBox(height: 6),
        TextButton(
          onPressed: ready || pending ? _restore : null,
          // Readable grey (the default disabled/low-emphasis colour was too faint).
          // Also disabled (store unavailable): styleFrom's foregroundColor is ignored then.
          style: TextButton.styleFrom(
              foregroundColor: theme.colorScheme.onSurfaceVariant,
              disabledForegroundColor: theme.colorScheme.onSurfaceVariant),
          // Disabled drops the underline: same grey, so only the underline tells a link from plain text.
          child: Text('구매 복원',
              style: ready || pending
                  ? const TextStyle(decoration: TextDecoration.underline)
                  : null),
        ),
      ],
    );
  }
}

/// Perks that ship today and only a purchase gives (a trial never hides ads).
const _perks = <String>[
  '광고가 모두 사라져요',
];

/// Perks that ship today and that the 15-minute trial unlocks too. Keep
/// [_trialUnlocks] (the sentence the button and the toast use) in step.
/// The MR perk is listed only where the MR exists ([MrController.available]).
List<String> _trialPerks() => [
      '에코 스타일 3가지 추가',
      '에코 음색 조절',
      if (MrController.available) '반주가 들어간 녹음 $kMrFreeRecordSeconds초 넘게 저장',
    ];

String _trialUnlocks() => MrController.available
    ? '에코 스타일 3가지와 에코 음색 조절, 긴 반주 녹음을'
    : '에코 스타일 3가지와 에코 음색 조절을';

IconData _perkIcon(String text) => switch (text) {
      '광고가 모두 사라져요' => Icons.block_rounded,
      '에코 스타일 3가지 추가' => Icons.waves_rounded,
      '에코 음색 조절' => Icons.tune_rounded,
      _ => Icons.mic_external_on_outlined,
    };

class _Perk extends StatelessWidget {
  const _Perk(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      key: const Key('premiumPerk'),
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Icon(_perkIcon(text), size: 22, color: const Color(0xFFC9A8FF)),
          const SizedBox(width: 14),
          Expanded(
              child: Text(text, style: Theme.of(context).textTheme.bodyLarge)),
        ],
      ),
    );
  }
}

/// App bar entry to the Premium sheet: hidden for owners; while a rewarded
/// trial runs it also shows the minutes left.
class PremiumAction extends StatelessWidget {
  const PremiumAction({super.key, required this.enabled});

  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: Ads.removed,
      builder: (_, removed, __) => removed
          ? const SizedBox.shrink()
          : ValueListenableBuilder<bool>(
              valueListenable: Premium.active,
              builder: (_, trial, __) => trial
                  ? _TrialAction(enabled: enabled)
                  : _button(context, '프리미엄'),
            ),
    );
  }

  Widget _button(BuildContext context, String tooltip) =>
      _premiumPill(context, tooltip, '프리미엄', enabled);
}

/// Outlined gold pill that opens the Premium sheet.
Widget _premiumPill(
        BuildContext context, String tooltip, String label, bool enabled) =>
    Tooltip(
      message: tooltip,
      child: OutlinedButton.icon(
        icon: const Icon(Icons.workspace_premium_outlined, size: 18),
        label: Text(label),
        style: OutlinedButton.styleFrom(
          foregroundColor: kPremium,
          backgroundColor: kPremiumTint,
          side: BorderSide(color: kPremium.withValues(alpha: 0.45)),
          shape: const StadiumBorder(),
          minimumSize: const Size(48, 36),
          padding: const EdgeInsets.symmetric(horizontal: 12),
        ),
        onPressed: enabled ? () => showPremiumSheet(context) : null,
      ),
    );

class _TrialAction extends StatefulWidget {
  const _TrialAction({required this.enabled});

  final bool enabled;

  @override
  State<_TrialAction> createState() => _TrialActionState();
}

class _TrialActionState extends State<_TrialAction> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final left = Premium.trialLeft;
    final minutes = left == null ? 0 : (left.inSeconds + 59) ~/ 60;
    return _premiumPill(
        context, '프리미엄 · $minutes분 남음', '$minutes분', widget.enabled);
  }
}

/// Gold waveform on both sides of the crown.
class _CrownHero extends StatelessWidget {
  const _CrownHero();

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: Stack(
        alignment: Alignment.center,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              children: [
                _wave(),
                const SizedBox(width: 140),
                _wave(reverse: true),
              ],
            ),
          ),
          MockupImage(
            name: 'premium_crown.webp',
            width: 128,
            height: 112,
            fallback: crownFallback(96),
          ),
        ],
      ),
    );
  }

  Widget _wave({bool reverse = false}) {
    const heights = <double>[4, 8, 14, 8, 22, 36, 16, 10, 28, 46, 24, 12];
    return Row(
      textDirection: reverse ? TextDirection.rtl : TextDirection.ltr,
      children: [
        for (final (i, height) in heights.indexed)
          Container(
            width: 4,
            height: height,
            margin: const EdgeInsets.symmetric(horizontal: 2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              color: kPremium.withValues(alpha: 0.25 + 0.35 * i / 11),
            ),
          ),
      ],
    );
  }
}
