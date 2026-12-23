import 'package:flutter/material.dart';

/// What a notice is: how long it stays, and whether it must be read.
enum Notice {
  /// Says that something did not work.
  message(Duration(seconds: 4)),

  /// Something to act on: undo, a permission, a share, the ad offer.
  choice(Duration(seconds: 8)),

  /// The trial ended. Said once, so an urgent one only puts it off.
  lapse(Duration(seconds: 6), kept: true),

  /// A take is gone, and nothing else reports it.
  lostTake(Duration(seconds: 5), urgent: true),

  /// Record was pressed and nothing is recording.
  recordFailed(Duration(seconds: 3), urgent: true);

  const Notice(this.duration, {this.urgent = false, this.kept = false});

  final Duration duration;
  final bool urgent;
  final bool kept;
}

class _Queue {
  /// The bar last handed to the messenger, until it closes.
  SnackBar? up;
  late Notice notice; // [up]'s

  /// A lesser bar held back until the urgent one in [up] has closed.
  (Notice, SnackBar)? waiting;

  /// A [Notice.kept] bar that an urgent one pushed off: it comes before
  /// [waiting], and a later bar in [waiting] does not take its place.
  (Notice, SnackBar)? keptBack;

  void show(ScaffoldMessengerState messenger, Notice of, SnackBar bar) {
    up = bar;
    notice = of;
    messenger.clearSnackBars();
    messenger.showSnackBar(bar).closed.then((_) {
      if (!identical(up, bar)) return; // replaced, not closed by itself
      up = null;
      final next = keptBack ?? waiting;
      if (keptBack != null) {
        keptBack = null; // [waiting] follows when this one has closed
      } else {
        waiting = null;
      }
      if (next != null && messenger.mounted) {
        show(messenger, next.$1, next.$2);
      }
    });
  }
}

final _queues = Expando<_Queue>();

/// The one way to put up a snack bar, so that no call site sets a policy of its
/// own or forgets that a bar with an action stays for ever and that a second
/// bar queues behind the first:
///
/// * every bar closes by itself after [Notice.duration];
/// * a new one replaces the one on screen and whatever is queued;
/// * but one that is not [Notice.urgent] never replaces an urgent one still
///   unread: it waits for that one, and for the urgent ones after it, to close
///   (the latest of them, if several come);
/// * a [Notice.kept] one that an urgent one replaces waits for it in the same
///   way, and comes before the others that wait.
///
/// Returns a call that takes this notice back, wherever it is by then.
VoidCallback showNotice(
  ScaffoldMessengerState messenger,
  Notice notice,
  Widget content, {
  SnackBarAction? action,
}) {
  final queue = _queues[messenger] ??= _Queue();
  final bar = SnackBar(
    content: content,
    duration: notice.duration,
    persist: false,
    action: action,
  );
  final up = queue.up;
  if (up != null && queue.notice.urgent && !notice.urgent) {
    if (notice.kept) {
      queue.keptBack = (notice, bar);
    } else {
      queue.waiting = (notice, bar);
    }
  } else {
    if (up != null && notice.urgent && queue.notice.kept) {
      queue.keptBack = (queue.notice, up);
    }
    if (!notice.urgent) queue.waiting = null; // replaced with the rest
    queue.show(messenger, notice, bar);
  }
  return () {
    if (identical(queue.keptBack?.$2, bar)) {
      queue.keptBack = null;
    } else if (identical(queue.waiting?.$2, bar)) {
      queue.waiting = null;
    } else if (identical(queue.up, bar)) {
      // Not `close()`: the bar before it may still be leaving.
      messenger.clearSnackBars();
    }
  };
}
