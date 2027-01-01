// Forbruget fra presence-heartbeat (#97/#99/#109). Hver test bliver rød, hvis
// den vagt, den nævner, fjernes.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:partners/online/online_service.dart';
import 'package:partners/online/presence_heartbeat.dart';

void main() {
  group('PresenceHeartbeat', () {
    testWidgets('stempler straks og ved hvert tik, når appen er synlig',
        (WidgetTester t) async {
      int beats = 0;
      final PresenceHeartbeat h =
          PresenceHeartbeat(beat: () => beats++, isVisible: () => true)
            ..start();
      expect(beats, 1);
      await t.pump(kPresenceInterval * 3);
      expect(beats, 4);
      h.dispose();
    });

    testWidgets('skjult app: INTET stempel — men onTick kører stadig',
        (WidgetTester t) async {
      int beats = 0;
      int ticks = 0;
      bool visible = true;
      final PresenceHeartbeat h = PresenceHeartbeat(
          beat: () => beats++,
          onTick: () => ticks++,
          isVisible: () => visible)
        ..start();
      visible = false;
      await t.pump(kPresenceInterval * 3);
      expect(beats, 1, reason: 'kun det første, fra før appen blev skjult');
      expect(ticks, 3, reason: 'værtens AI-sikkerhedsnet må ikke stoppe');
      visible = true;
      await t.pump(kPresenceInterval);
      expect(beats, 2, reason: 'og det genoptages');
      h.dispose();
    });

    testWidgets('standard-synlighed følger appens livscyklus',
        (WidgetTester t) async {
      int beats = 0;
      final PresenceHeartbeat h = PresenceHeartbeat(beat: () => beats++)
        ..start();
      expect(beats, 1);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await t.pump(kPresenceInterval);
      expect(beats, 1, reason: 'hidden (skjult fane) er også væk');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump(kPresenceInterval * 2);
      expect(beats, 1);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump(kPresenceInterval);
      expect(beats, 2);
      h.dispose();
    });

    testWidgets('end(): et slettet spil stemples aldrig igen',
        (WidgetTester t) async {
      int beats = 0;
      final PresenceHeartbeat h =
          PresenceHeartbeat(beat: () => beats++, isVisible: () => true)
            ..start()
            ..end();
      await t.pump(kPresenceInterval * 3);
      h.beatNow(); // tilbage fra baggrunden
      expect(beats, 1);
      h.dispose();
    });
  });

  group('OnlineSeatsTracker', () {
    final int now = DateTime.now().millisecondsSinceEpoch;
    const List<dynamic> uids = <dynamic>['a', 'b', null, null];

    test('nye stempler uden ændring i HVEM der er der → intet rebuild', () {
      final OnlineSeatsTracker s = OnlineSeatsTracker();
      expect(s.update(uids, <String, int>{'a': now, 'b': now}), isTrue);
      expect(s.seats, <int>{0, 1});
      expect(s.update(uids, <String, int>{'a': now + 1, 'b': now + 2}),
          isFalse);
    });

    test('én bliver væk → præcis ét rebuild, og markøren er slukket', () {
      final OnlineSeatsTracker s = OnlineSeatsTracker();
      s.update(uids, <String, int>{'a': now, 'b': now});
      final Map<String, int> gone = <String, int>{
        'a': now,
        'b': now - kAiTakeoverTimeout.inMilliseconds - 1000,
      };
      expect(s.update(uids, gone), isTrue);
      expect(s.seats, <int>{0});
      expect(s.update(uids, gone), isFalse);
    });
  });
}
