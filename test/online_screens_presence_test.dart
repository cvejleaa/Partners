// De RIGTIGE skærme, mod en falsk database: heartbeat, online-markør og
// "Mine spil" (#96/#97/#99/#101/#109). Hjælpeklasserne har egne tests; her
// bevises det, at skærmene bruger dem.
import 'dart:async';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:partners/game/card_rules.dart';
import 'package:partners/models/variant_config.dart';
import 'package:partners/online/friends_service.dart';
import 'package:partners/online/online_service.dart';
import 'package:partners/online/push_service.dart';
import 'package:partners/online/serialize.dart';
import 'package:partners/state/variant_card_rules_controller.dart';
import 'package:partners/ui/screens/online_game_screen.dart';
import 'package:partners/ui/screens/online_screens.dart';
import 'package:partners/ui/widgets/game_play_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Svc extends OnlineService {
  _Svc(FirebaseFirestore db) : super(db: db);
  int beats = 0;
  @override
  User? get currentUser => null;
  @override
  String? get uid => 'mig';
  @override
  Future<void> heartbeat(String code) async => beats++;
  @override
  Future<void> markSeen(String code, int count) async {}
}

void main() {
  late FakeFirebaseFirestore db;
  late _Svc svc;
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    db = FakeFirebaseFirestore();
    svc = _Svc(db);
  });

  Future<void> show(WidgetTester t, Widget screen) async {
    t.view.physicalSize = const Size(1200, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: <Override>[
        onlineServiceProvider.overrideWithValue(svc),
        friendsStreamProvider
            .overrideWith((_) => Stream<List<FriendRef>>.value(<FriendRef>[])),
        selectableVariantsProvider
            .overrideWith((_) => const <VariantConfig>[classicVariant]),
      ],
      child: MaterialApp(home: screen),
    ));
    await t.pump();
    await t.pump();
  }

  const List<String> names = <String>['Mig', 'Bo', 'Cai', 'Dan'];
  const List<String> uids = <String>['mig', 'bo', 'cai', 'dan'];

  Map<String, dynamic> playing({required String host}) => <String, dynamic>{
        'status': 'playing',
        'hostUid': host,
        'hostName': 'X',
        'names': names,
        'uids': uids,
        'members': uids,
        'colors': kLobbyColors,
        'log': <dynamic>[],
        'state': gameStateToMap(onlineInitialState(names, kLobbyColors, uids,
            CardRules.defaults(), classicVariant,
            rng: Random(1))),
      };

  for (final (String label, Widget screen) in <(String, Widget)>[
    ('spilskærm', const OnlineGameScreen(code: 'VÆK')),
    ('lobby', const LobbyScreen(code: 'VÆK')),
  ]) {
    testWidgets('$label: et slettet spil stemples ikke mere',
        (WidgetTester t) async {
      await show(t, screen);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      final int before = svc.beats;
      await t.pump(kPresenceInterval * 3);
      expect(svc.beats, before);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('lobby: et åbent spil stemples — men ikke i baggrunden',
      (WidgetTester t) async {
    await db.doc('games/LOB').set(<String, dynamic>{
      'status': 'lobby',
      'hostUid': 'bo',
      'hostName': 'Bo',
      'names': <String>['Bo', 'Åben', 'Åben', 'Åben'],
      'uids': <String?>['bo', null, null, null],
      'members': <String>['bo'],
      'colors': kLobbyColors,
      'aiSeats': <bool>[false, false, false, false],
    });
    await show(t, const LobbyScreen(code: 'LOB'));
    await t.pump(kPresenceInterval);
    expect(svc.beats, 2);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await t.pump(kPresenceInterval * 2);
    expect(svc.beats, 2);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('en GÆST ser markøren slukke, når stemplet bliver gammelt — '
      'uden at der kommer noget nyt fra databasen', (WidgetTester t) async {
    await db.doc('games/SPIL').set(playing(host: 'bo'));
    final int now = DateTime.now().millisecondsSinceEpoch;
    // Bo's stempel udløber om 1,5 sekund (rigtig tid).
    await db.doc('games/SPIL/presence/bo').set(<String, dynamic>{
      't': Timestamp.fromMillisecondsSinceEpoch(
          now - kAiTakeoverTimeout.inMilliseconds + 1500),
    });
    await show(t, const OnlineGameScreen(code: 'SPIL'));
    Set<int>? online() =>
        t.widget<GamePlayView>(find.byType(GamePlayView)).onlineSeats;
    expect(online(), <int>{1});
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1700)));
    await t.pump(kPresenceInterval);
    await t.pump();
    expect(online(), <int>{});
    await t.pumpWidget(const SizedBox());
  });

  group('"Mine spil"', () {
    Future<void> put(String code, String status) =>
        db.doc('games/$code').set(<String, dynamic>{
          'status': status,
          'hostName': code,
          'names': names,
          'uids': uids,
          'members': uids,
          if (status == 'over') 'finishedAt': Timestamp.now(),
        });

    testWidgets('holder pause bag et åbent spil, og er frisk bagefter',
        (WidgetTester t) async {
      await put('A', 'playing');
      List<GameSummary> last = <GameSummary>[];
      final StreamSubscription<List<GameSummary>> sub =
          svc.myGamesFor('mig').listen((List<GameSummary> g) => last = g);
      await t.pump();
      await t.pump();
      expect(last.map((GameSummary g) => g.code), <String>['A']);

      openOnlineGameCode.value = 'A';
      await t.pump(kMyGamesKeepAlive);
      await put('B', 'playing');
      await t.pump();
      expect(last, hasLength(1), reason: 'pause: intet nyt læses');

      openOnlineGameCode.value = null;
      await t.pump();
      await t.pump();
      expect(last.map((GameSummary g) => g.code).toSet(), <String>{'A', 'B'});
      unawaited(sub.cancel());
      await t.pump();
    });
  });

  testWidgets('lytterne lukkes, når ingen bruger dem', (WidgetTester t) async {
    int games = 0;
    int mine = 0;
    final ProviderContainer c = ProviderContainer(overrides: <Override>[
      onlineServiceProvider.overrideWithValue(_Counting(db,
          onGame: (int d) => games += d, onMine: (int d) => mine += d)),
      authStateProvider.overrideWith((_) => Stream<User?>.value(_User())),
    ]);
    c.listen(authStateProvider, (_, __) {});
    await t.pump(); // login først, så listen kun bygges én gang
    final ProviderSubscription<Object?> a =
        c.listen(gameStreamProvider('X'), (_, __) {});
    final ProviderSubscription<Object?> b = c.listen(myGamesProvider, (_, __) {});
    for (int i = 0; i < 5; i++) {
      await t.pump();
    }
    expect(c.read(gameStreamProvider('X')).hasValue, isTrue);
    expect(<int>[games, mine], <int>[1, 1]);
    a.close();
    b.close();
    await t.pump(const Duration(minutes: 1));
    await t.pump();
    expect(<int>[games, mine], <int>[0, 1], reason: 'listen venter lidt');
    await t.pump(const Duration(minutes: 1, seconds: 1));
    await t.pump();
    expect(<int>[games, mine], <int>[0, 0]);
    c.dispose();
  });
}

const List<int> kLobbyColors = <int>[
  0xFFE53935,
  0xFF1E88E5,
  0xFF43A047,
  0xFFFDD835,
];

class _User extends Fake implements User {
  @override
  String get uid => 'mig';
}

class _Counting extends _Svc {
  _Counting(this.db, {required this.onGame, required this.onMine}) : super(db);
  final FirebaseFirestore db;
  final void Function(int) onGame;
  final void Function(int) onMine;

  /// Leverer én værdi: Riverpod lukker først en lytter, der har fået svar.
  Stream<T> _count<T>(void Function(int) on, Future<T> first) {
    late final StreamController<T> c;
    c = StreamController<T>(
        onListen: () {
          on(1);
          unawaited(first.then(c.add));
        },
        onCancel: () => on(-1));
    return c.stream;
  }

  Future<DocumentSnapshot<Map<String, dynamic>>> _snap(String code) =>
      db.doc('games/$code').get();

  @override
  Stream<DocumentSnapshot<Map<String, dynamic>>> watch(String code) =>
      _count(onGame, _snap(code));
  @override
  Stream<List<GameSummary>> myGamesFor(String uid) =>
      _count(onMine, Future<List<GameSummary>>.value(<GameSummary>[]));
}
