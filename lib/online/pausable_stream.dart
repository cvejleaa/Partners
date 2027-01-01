import 'dart:async';

import 'package:flutter/foundation.dart';

/// [source], men uden abonnement mens [paused] er sand (#96).
///
/// Pausen begynder først efter [grace]. Et genabonnement koster én læsning pr.
/// dokument i listen, så et kort besøg (åbn spillet, læg ét kort, tilbage) er
/// billigst UDEN pause; først et længere ophold, hvor hvert træk ellers
/// leveres hertil også, tjener den hjem.
Stream<T> pausableStream<T>(
  Stream<T> Function() source, {
  required ValueListenable<bool> paused,
  required Duration grace,
}) {
  late final StreamController<T> out;
  StreamSubscription<T>? sub;
  Timer? timer;

  void subscribe() => sub ??= source().listen(out.add, onError: out.addError);

  void onChange() {
    timer?.cancel();
    timer = null;
    if (!paused.value) {
      subscribe();
      return;
    }
    timer = Timer(grace, () {
      unawaited(sub?.cancel());
      sub = null;
    });
  }

  out = StreamController<T>(
    onListen: () {
      subscribe();
      paused.addListener(onChange);
      if (paused.value) onChange();
    },
    onCancel: () {
      paused.removeListener(onChange);
      timer?.cancel();
      return sub?.cancel();
    },
  );
  return out.stream;
}
