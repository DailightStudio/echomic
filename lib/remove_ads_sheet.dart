import 'package:flutter/material.dart';

import 'ads.dart';
import 'analytics.dart';
import 'purchases.dart';
import 'ui_colors.dart';

Future<void> showRemoveAdsSheet(BuildContext context) async {
  if (Ads.removed.value || ModalRoute.isCurrentOf(context) == false) return;
  Analytics.iapShown();
  // A previous listing query may have run while the device was offline.
  if (Purchases.state.value == StoreState.unavailable) Purchases.init();
  final message = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
    clipBehavior: Clip.antiAlias,
    builder: (_) => const RemoveAdsSheet(),
  );
  if (message == null || !context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

class RemoveAdsSheet extends StatefulWidget {
  const RemoveAdsSheet({super.key});

  @override
  State<RemoveAdsSheet> createState() => _RemoveAdsSheetState();
}

class _RemoveAdsSheetState extends State<RemoveAdsSheet> {
  bool _restoring = false;

  @override
  void initState() {
    super.initState();
    Ads.removed.addListener(_onEntitlement);
    // A launch restore can finish between opening the route and its first frame.
    if (Ads.removed.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onEntitlement());
    }
  }

  @override
  void dispose() {
    Ads.removed.removeListener(_onEntitlement);
    super.dispose();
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
      _finish(_restoring ? '광고 제거를 복원했습니다.' : '광고가 제거되었습니다.');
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
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 36, 24, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const _MicWave(),
                  const SizedBox(height: 20),
                  Semantics(
                    header: true,
                    child: Text('광고 제거',
                        textAlign: TextAlign.center,
                        style: tt.headlineSmall
                            ?.copyWith(fontWeight: FontWeight.bold)),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '배너와 전면 광고가 모두 사라집니다.\n한 번만 결제하면 계속 적용됩니다.',
                    textAlign: TextAlign.center,
                    style: tt.bodyLarge
                        ?.copyWith(color: cs.onSurfaceVariant, height: 1.5),
                  ),
                  const SizedBox(height: 26),
                  ValueListenableBuilder<StoreState>(
                    valueListenable: Purchases.state,
                    builder: (context, state, _) => _actions(context, state),
                  ),
                ],
              ),
            ),
            Positioned(
              top: 6,
              right: 8,
              child: IconButton(
                tooltip: '닫기',
                icon: const Icon(Icons.close_rounded),
                color: cs.onSurfaceVariant,
                onPressed: () => Navigator.pop(context),
              ),
            ),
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
        FilledButton(
          onPressed: ready ? Purchases.buy : null,
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(54),
            textStyle: theme.textTheme.titleMedium
                ?.copyWith(fontWeight: FontWeight.bold),
          ),
          child: loading
              ? SizedBox.square(
                  dimension: 22,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.5,
                    semanticsLabel: state == StoreState.loading
                        ? '상품 정보 불러오는 중'
                        : '스토어 응답 대기 중',
                  ),
                )
              : Text(ready ? '${price}에 광고 제거' : '구매하기',
                  textAlign: TextAlign.center),
        ),
        const SizedBox(height: 6),
        TextButton(
          onPressed: ready || pending ? _restore : null,
          child: const Text('구매 복원'),
        ),
      ],
    );
  }
}

/// Echo the stage meter on both sides of the microphone.
class _MicWave extends StatelessWidget {
  const _MicWave();

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          children: [
            _wave(kNeonA),
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 14),
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [kNeonA, kNeonB],
                ),
                boxShadow: [
                  BoxShadow(
                      color: kNeonA.withValues(alpha: 0.32), blurRadius: 32),
                ],
              ),
              child:
                  const Icon(Icons.mic_rounded, color: Colors.white, size: 40),
            ),
            _wave(kNeonB, reverse: true),
          ],
        ),
      ),
    );
  }

  Widget _wave(Color color, {bool reverse = false}) {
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
              color: color.withValues(alpha: (i + 1) / heights.length),
            ),
          ),
      ],
    );
  }
}
