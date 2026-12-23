import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'home_screen.dart' show kPinnedTextScaleMax;

/// The rank of the notices that only say or offer something.
const int _plain = 3;

/// What a notice is: how long it stays, and whether it must be read.
enum Notice {
  /// Says that something did not work.
  message(Duration(seconds: 4), _plain),

  /// Something to act on: a permission, a share, the ad offer.
  choice(Duration(seconds: 8), _plain),

  /// A reset that can still be taken back.
  undo(Duration(seconds: 8), 2),

  /// The trial ended. Said once.
  lapse(Duration(seconds: 6), 1),

  /// A take is gone, and nothing else reports it.
  lostTake(Duration(seconds: 5), 0),

  /// Record was pressed and nothing is recording.
  recordFailed(Duration(seconds: 3), 0);

  const Notice(this.duration, this.rank);

  final Duration duration;

  /// Waiting notices come in this order, one of each rank.
  final int rank;

  /// Never replaced by a lesser one.
  bool get urgent => rank == 0;

  /// Only put off by an urgent one, or by a sheet.
  bool get kept => !urgent && rank < _plain;
}

/// Goes in the app's navigatorObservers: it says when a sheet or a dialog lies
/// over the page, where a bar of the app's own messenger cannot be seen.
final NavigatorObserver noticeRoutes = _routes;

final _routes = _Routes();

class _Routes extends NavigatorObserver {
  final covered = ValueNotifier(false);

  @override
  void didChangeTop(
          Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) =>
      covered.value = topRoute is PopupRoute;
}

/// True while a bar is on screen, its way in and out included: what a bar lies
/// over (the ad banner) listens.
final ValueListenable<bool> noticeOnScreen = _onScreen;

final _onScreen = ValueNotifier(false);

/// The bar contents that are in the tree.
int _bars = 0;

class _Counted extends StatefulWidget {
  const _Counted({required this.child});

  final Widget child;

  @override
  State<_Counted> createState() => _CountedState();
}

class _CountedState extends State<_Counted> {
  @override
  void initState() {
    super.initState();
    _bars++;
    _tell();
  }

  @override
  void dispose() {
    _bars--;
    _tell();
    super.dispose();
  }

  // Not at once: the tree is being built or torn down.
  void _tell() => scheduleMicrotask(() => _onScreen.value = _bars > 0);

  @override
  Widget build(BuildContext context) => widget.child;
}

class _Entry {
  _Entry(this.notice, this.valid, this.unshown);

  final Notice notice;
  late final SnackBar bar;
  final bool Function()? valid;
  final VoidCallback? unshown;

  /// The messenger's handle of the bar, once it was handed over.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? controller;

  /// Set when the bar's content is built, that is once it is on screen.
  Animation<double>? animation;
  bool shown = false;

  /// Timed out, swiped away or its action pressed: it has had its turn.
  bool get leaving =>
      animation?.status == AnimationStatus.reverse ||
      animation?.status == AnimationStatus.dismissed;
}

class _Queue {
  _Queue(this.messenger)
      // A messenger inside a sheet or a dialog is not under it.
      : ownRoute = ModalRoute.of(messenger.context) != null {
    if (!ownRoute) _routes.covered.addListener(_onCovered);
  }

  final ScaffoldMessengerState messenger;
  final bool ownRoute;

  /// The one handed to the messenger, until it closes.
  _Entry? up;

  /// The ones held back, the best rank first, one of each.
  final waiting = <_Entry>[];

  bool get held =>
      !ownRoute && _routes.navigator != null && _routes.covered.value;

  void add(_Entry entry) {
    final old = up;
    final of = entry.notice;
    final blocked = held ||
        (old == null
            ? waiting.any((w) => w.notice.rank < of.rank)
            : old.notice.urgent
                ? !of.urgent
                // A plain one must not get between a kept one and those behind.
                : old.notice.kept && of.rank == _plain && waiting.isNotEmpty);
    if (blocked) {
      _wait(entry);
      pump();
      return;
    }
    if (entry.valid?.call() == false) return _drop(entry);
    waiting.removeWhere((w) {
      final replaced =
          w.notice.rank == of.rank || (!of.urgent && w.notice.rank == _plain);
      if (replaced) _drop(w);
      return replaced;
    });
    if (old != null) {
      if (of.urgent && old.notice.kept && !old.leaving) {
        _wait(old);
      } else {
        _drop(old);
      }
    }
    _put(entry);
  }

  void _wait(_Entry entry) {
    waiting.removeWhere((w) {
      final replaced = w.notice.rank == entry.notice.rank;
      if (replaced) _drop(w);
      return replaced;
    });
    waiting
      ..add(entry)
      ..sort((a, b) => a.notice.rank - b.notice.rank);
  }

  /// Gives up on [entry]: tells its owner if it was never seen.
  void _drop(_Entry entry) {
    if (!entry.shown) entry.unshown?.call();
  }

  void _put(_Entry entry) {
    up = entry;
    entry.animation = null;
    messenger.clearSnackBars();
    final controller = messenger.showSnackBar(entry.bar);
    entry.controller = controller;
    controller.closed.then((_) {
      // Taken down here, not closed by itself.
      if (!identical(up, entry) || !identical(entry.controller, controller)) {
        return;
      }
      up = null;
      pump();
    });
  }

  /// Puts up the best waiting one that is still true, if there is room.
  void pump() {
    if (held || up != null || !messenger.mounted) return;
    while (waiting.isNotEmpty) {
      final next = waiting.removeAt(0);
      if (next.valid?.call() ?? true) return _put(next);
      _drop(next);
    }
  }

  /// Takes [entry] back, wherever it is by now.
  void remove(_Entry entry) {
    if (waiting.remove(entry)) return _drop(entry);
    if (!identical(up, entry)) return;
    up = null;
    // Not `close()`: the bar before it may still be leaving.
    messenger.clearSnackBars();
    _drop(entry);
    pump();
  }

  void _onCovered() {
    if (!messenger.mounted) return _routes.covered.removeListener(_onCovered);
    // Not at once: the navigator is in the middle of its change, and the action
    // that opened a sheet has yet to dismiss its bar.
    scheduleMicrotask(() {
      if (!messenger.mounted) return;
      if (!held) return pump();
      final entry = up;
      if (entry == null) return;
      up = null;
      final again = entry.notice.rank < _plain &&
          !entry.leaving &&
          !waiting.any((w) => w.notice.rank == entry.notice.rank);
      again ? _wait(entry) : _drop(entry);
      messenger.clearSnackBars();
    });
  }
}

final _queues = Expando<_Queue>();

/// The one way to put up a snack bar, so that no call site sets a policy of its
/// own or forgets that a bar with an action stays for ever and that a second
/// bar queues behind the first:
///
/// * every bar closes by itself after [Notice.duration];
/// * its text and action grow no further than [kPinnedTextScaleMax]: it lies
///   over the bottom of the screen, and would cover the main button;
/// * a new one replaces the one on screen, and a plain one that waits;
/// * but one that is not [Notice.urgent] never replaces an urgent one still
///   unread: it waits for that one, and for the urgent ones after it, to close;
/// * a [Notice.kept] one waits like that too if an urgent one replaces it, and
///   is not replaced by a later one while it waits;
/// * while a [Notice.kept] one is up and another waits, a plain one waits too;
/// * under a sheet or a dialog ([noticeRoutes]) they all wait, and one already
///   up that is urgent or kept comes again;
/// * the waiting ones come in the order of [Notice.rank], the latest of each.
///
/// [valid] is asked when the bar is really put up, at once or after waiting:
/// false drops it. [unshown] is called if it is dropped without ever having
/// been on screen.
///
/// Returns a call that takes this notice back, wherever it is by then.
VoidCallback showNotice(
  ScaffoldMessengerState messenger,
  Notice notice,
  Widget content, {
  SnackBarAction? action,
  bool Function()? valid,
  VoidCallback? unshown,
}) {
  final queue = _queues[messenger] ??= _Queue(messenger);
  final entry = _Entry(notice, valid, unshown);
  entry.bar = SnackBar(
    content: _Counted(
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: kPinnedTextScaleMax,
        child: Builder(builder: (context) {
          entry.animation =
              context.findAncestorWidgetOfExactType<SnackBar>()?.animation;
          entry.shown = true;
          return content;
        }),
      ),
    ),
    duration: notice.duration,
    persist: false,
    action: action == null
        ? null
        : _CappedAction(label: action.label, onPressed: action.onPressed),
  );
  queue.add(entry);
  return () => queue.remove(entry);
}

/// A [SnackBarAction] is built outside the content: its own text cap.
class _CappedAction extends SnackBarAction {
  const _CappedAction({required super.label, required super.onPressed});

  @override
  State<SnackBarAction> createState() => _CappedActionState();
}

class _CappedActionState extends State<SnackBarAction> {
  @override
  Widget build(BuildContext context) => MediaQuery.withClampedTextScaling(
        maxScaleFactor: kPinnedTextScaleMax,
        child: SnackBarAction(label: widget.label, onPressed: widget.onPressed),
      );
}
