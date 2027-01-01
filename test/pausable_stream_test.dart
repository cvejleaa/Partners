// "Mine spil"-lytteren holder pause bag et åbent spil (#96).
import 'dart:async';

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
    // Efter afmelding rører et skift intet.
    paused.value = true;
    paused.value = false;
    expect(subs, 2);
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
