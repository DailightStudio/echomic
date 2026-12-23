import 'package:flutter/material.dart';

/// What a notice is: how long it stays, and whether it must be read.
enum Notice {
  /// Says that something did not work.
  message(Duration(seconds: 4)),

  /// Something to act on: undo, a permission, a share, the ad offer.
  choice(Duration(seconds: 8)),

  /// The trial ended.
  lapse(Duration(seconds: 6)),

  /// A take is gone, and nothing else reports it.
  lostTake(Duration(seconds: 5), urgent: true),

  /// Record was pressed and nothing is recording.
  recordFailed(Duration(seconds: 3), urgent: true);

  const Notice(this.duration, {this.urgent = false});

  final Duration duration;
  final bool urgent;
}

class _Queue {
  /// The bar last handed to the messenger, until it closes.
  SnackBar? up;
  bool urgent = false; // [up] is

  /// A patient bar held back until the urgent one in [up] has closed.
  SnackBar? waiting;

  void show(ScaffoldMessengerState messenger, SnackBar bar, bool isUrgent) {
    up = bar;
    urgent = isUrgent;
    messenger.clearSnackBars();
    messenger.showSnackBar(bar).closed.then((_) {
      if (!identical(up, bar)) return; // replaced, not closed by itself
      up = null;
      final next = waiting;
      waiting = null;
      if (next != null && messenger.mounted) show(messenger, next, false);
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
/// * a [patient] one does not replace an urgent one still unread: it waits for
///   that one, and for the urgent ones after it, to close (the latest patient
///   one, if several come).
///
/// Returns a call that takes this notice back, wherever it is by then.
VoidCallback showNotice(
  ScaffoldMessengerState messenger,
  Notice notice,
  Widget content, {
  SnackBarAction? action,
  bool patient = false,
}) {
  final queue = _queues[messenger] ??= _Queue();
  final bar = SnackBar(
    content: content,
    duration: notice.duration,
    persist: false,
    action: action,
  );
  if (patient && queue.up != null && queue.urgent) {
    queue.waiting = bar;
  } else {
    if (!notice.urgent) queue.waiting = null; // replaced with the rest
    queue.show(messenger, bar, notice.urgent);
  }
  return () {
    if (identical(queue.waiting, bar)) {
      queue.waiting = null;
    } else if (identical(queue.up, bar)) {
      // Not `close()`: the bar before it may still be leaving.
      messenger.clearSnackBars();
    }
  };
}
