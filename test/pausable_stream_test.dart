// "Mine spil"-lytteren holder pause bag et åbent spil (#96).
import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:partners/online/online_service.dart';
import 'package:partners/online/pausable_stream.dart';
import 'package:partners/online/push_service.dart';

void main() {
  const Duration grace = Duration(minutes: 2);

  testWidgets('pause efter grace, frisk abonnement ved tilbagevenden',
      (WidgetTester t) async {
    int subs = 0;
    int cancels = 0;
    late StreamController<int> src;
    final ValueNotifier<bool> paused = ValueNotifier<bool>(false);
    final List<int> got = <int>[];
    final StreamSubscription<int> sub = pausableStream<int>(() {
      subs++;
      src = StreamController<int>(onCancel: () {
        cancels++;
      });
      return src.stream;
    }, paused: paused, grace: grace)
        .listen(got.add);
    src.add(1);
    await t.pump();
    expect(got, <int>[1]);

    // Kort besøg: INGEN pause (et genabonnement ville koste hele listen).
    paused.value = true;
    await t.pump(grace - const Duration(seconds: 1));
    paused.value = false;
    await t.pump(grace);
    expect(<int>[subs, cancels], <int>[1, 0]);

    // Langt besøg: lytteren lukkes.
    paused.value = true;
    await t.pump(grace);
    expect(<int>[subs, cancels], <int>[1, 1]);

    // Tilbage: nyt abonnement, og listen er frisk.
    paused.value = false;
    expect(subs, 2);
    src.add(7);
    await t.pump();
    expect(got, <int>[1, 7]);

    unawaited(sub.cancel());
    await t.pump();
    expect(cancels, 2);
  });

  testWidgets('afmeldt UNDER pausen: intet abonnement genopstår',
      (WidgetTester t) async {
    int subs = 0;
    final ValueNotifier<bool> paused = ValueNotifier<bool>(true);
    final StreamSubscription<int> sub = pausableStream<int>(() {
      subs++;
      return StreamController<int>().stream;
    }, paused: paused, grace: grace)
        .listen((_) {});
    // Begyndte vi på pause, gælder den også — efter grace.
    await t.pump(grace);
    unawaited(sub.cancel());
    await t.pump();
    paused.value = false;
    expect(subs, 1);
  });

  testWidgets('på pause fra START: lukkes efter grace', (WidgetTester t) async {
    int cancels = 0;
    final StreamSubscription<int> sub = pausableStream<int>(
            () => StreamController<int>(onCancel: () {
                  cancels++;
                }).stream,
            paused: ValueNotifier<bool>(true),
            grace: grace)
        .listen((_) {});
    await t.pump(grace);
    expect(cancels, 1);
    unawaited(sub.cancel());
    await t.pump();
  });

  group('resilientStream', () {
    FirebaseException err(String code) =>
        FirebaseException(plugin: 'test', code: code);

    test('manglende indeks → den ubundne liste, ingen fejl', () async {
      expect(
          await resilientStream<int>(
            bounded: () => Stream<int>.error(err('failed-precondition')),
            unbounded: () => Stream<int>.value(7),
          ).toList(),
          <int>[7]);
    });

    test('permission-denied lige efter login → prøver igen', () async {
      int tries = 0;
      expect(
          await resilientStream<int>(
            bounded: () => ++tries < 3
                ? Stream<int>.error(err('permission-denied'))
                : Stream<int>.value(1),
            unbounded: () => throw 'nej',
          ).toList(),
          <int>[1]);
      expect(tries, 3);
    });

    test('en vedvarende fejl når skærmen', () {
      expect(
          resilientStream<int>(
            bounded: () => Stream<int>.error(err('permission-denied')),
            unbounded: () => throw 'nej',
          ).toList(),
          throwsA(isA<FirebaseException>()));
    });
  });

  testWidgets('fejl fra kilden når frem', (WidgetTester t) async {
    final List<Object> errors = <Object>[];
    final StreamSubscription<int> sub = pausableStream<int>(
            () => Stream<int>.error('nej'),
            paused: ValueNotifier<bool>(false),
            grace: grace)
        .listen((_) {}, onError: errors.add);
    await t.pump();
    expect(errors, <Object>['nej']);
    unawaited(sub.cancel());
    await t.pump();
  });

  test('gameIsOpen følger det åbne spil', () {
    expect(gameIsOpen.value, isFalse);
    openOnlineGameCode.value = 'ABCD';
    expect(gameIsOpen.value, isTrue);
    openOnlineGameCode.value = null;
    expect(gameIsOpen.value, isFalse);
  });
}
