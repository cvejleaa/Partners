// Slutrapport og "Sidste spil" må ikke hente hele historikken (#114) — og skal
// give PRÆCIS samme svar som før.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:partners/game/card_rules.dart';
import 'package:partners/stats/records.dart';
import 'package:partners/stats/stats_repository.dart';

const String me = 'me';

void main() {
  late FakeFirebaseFirestore db;
  late StatsRepository repo;
  setUp(() {
    db = FakeFirebaseFirestore();
    repo = StatsRepository(db: db);
  });

  Future<void> game(String code, int day,
      {int hands = 10,
      int winner = 0,
      String? mode,
      bool dated = true,
      String vid = 'classic'}) {
    final Timestamp t = Timestamp(86400 * day, 123456000);
    return db.collection('games').doc(code).set(<String, dynamic>{
      'status': 'over',
      'uids': <String?>[me, 'b', 'c', 'd'],
      'names': <String>['Mig', 'B', 'C', 'D'],
      'winningTeamIndex': winner,
      'state': <String, dynamic>{'hn': hands, 'vid': vid},
      'hostUid': me,
      'cardRules': CardRules.defaults().toJson(),
      'log': <dynamic>[],
      'createdAt': t,
      if (dated) 'finishedAt': t,
      if (mode != null) 'mode': mode,
    });
  }

  List<String> show(GameReport r) => <String>[
        for (final GameRecord x in r.records) '${x.id}|${x.message}',
        'anker:${r.anchor?.gamesPlayed}/${r.anchor?.gamesWon}',
      ];

  test('"Sidste spil": nyeste spil, uden at hente historikken', () async {
    for (int i = 1; i <= 12; i++) {
      await game('G$i', i, hands: i);
    }
    final LastGameStats? last = await repo.lastGameStatsFor(me);
    expect(last?.stats.gamesPlayed, 1);
    expect(last?.stats.shortestWin, 12);
    expect(repo.fullHistoryReads, 0);
  });

  test('"Sidste spil": springer nyere solospil over (flere sider)', () async {
    await game('RIGTIG', 1, hands: 3);
    for (int i = 2; i <= 9; i++) {
      await game('AI$i', i, hands: 99, mode: 'ai');
    }
    expect((await repo.lastGameStatsFor(me))?.stats.shortestWin, 3);
    expect(repo.fullHistoryReads, 0);
  });

  test('"Sidste spil": gammelt spil uden finishedAt findes stadig', () async {
    await game('GAMMEL', 1, hands: 4, dated: false);
    expect((await repo.lastGameStatsFor(me))?.stats.shortestWin, 4);
  });

  test('kun solospil: cachen svarer, intet gennemløb', () async {
    await game('AI1', 1, mode: 'ai');
    await repo.recomputeAndSaveOwn(me);
    repo.fullHistoryReads = 0;
    expect(await repo.lastGameStatsFor(me), isNull);
    expect(repo.fullHistoryReads, 0);
  });

  test('frisk slutrapport: samme svar som af hele historikken', () async {
    for (int i = 1; i <= 6; i++) {
      await game('G$i', i, hands: 20 - i, winner: i.isEven ? 0 : 1);
    }
    await repo.recomputeAndSaveOwn(me); // cachen før det nye spil
    await game('NYT', 7, hands: 2);
    repo.fullHistoryReads = 0;
    // Cachen er BAGUD, når rapporten åbner — præcis som i appen.
    final GameReport fresh = await repo.recordsForGame(me, 'NYT');
    expect(repo.fullHistoryReads, 0);
    expect(fresh.anchor?.gamesPlayed, 7);

    // Facit: tving den gamle vej ved at lade cachen løbe forbi spillet.
    await db.doc('userStats/$me').update(<String, dynamic>{
      kStatsCursorField: Timestamp(86400 * 99, 0),
    });
    final GameReport full = await repo.recordsForGame(me, 'NYT');
    expect(repo.fullHistoryReads, 1);
    expect(show(fresh), show(full));
    expect(fresh.records, isNotEmpty, reason: 'ellers beviser det intet');
  });

  test('ankeret er variantens, ikke det samlede, og mærket opløses', () async {
    await game('K1', 1);
    await game('K2', 2);
    await game('P1', 3, vid: 'p25', hands: 5);
    await repo.recomputeAndSaveOwn(me);
    repo.fullHistoryReads = 0;
    final GameReport r =
        await repo.recordsForGame(me, 'P1', labelFor: (_) => 'MÆRKE');
    expect(repo.fullHistoryReads, 0);
    expect(r.anchor?.gamesPlayed, 1);
    expect(r.records.map((GameRecord x) => x.message).join(),
        contains('MÆRKE'));
  });

  test('cachen siger 0 spil, men er FORÆLDET → spillet findes alligevel',
      () async {
    await game('AI1', 1, mode: 'ai');
    await repo.recomputeAndSaveOwn(me);
    await game('G1', 2, hands: 6);
    await db.doc('userStats/$me').update(
        <String, dynamic>{'staleSince': Timestamp(1, 0)});
    expect((await repo.lastGameStatsFor(me))?.stats.shortestWin, 6);
    // Et doc uden cursor (kun markøren, skrevet af serveren) tæller heller ikke.
    await db.doc('userStats/$me').set(<String, dynamic>{'gamesPlayed': 0});
    expect((await repo.lastGameStatsFor(me))?.stats.shortestWin, 6);
  });

  test('ÆLDRE rapport bruger ikke cachen — den viser tallene fra dengang',
      () async {
    await game('G1', 1, hands: 2);
    await game('G2', 2, hands: 1);
    await repo.recomputeAndSaveOwn(me);
    repo.fullHistoryReads = 0;
    final GameReport r = await repo.recordsForGame(me, 'G1');
    expect(repo.fullHistoryReads, 1);
    expect(r.anchor?.gamesPlayed, 2);
  });

  test('ukendt spil, solospil og et spil uden mig giver en tom rapport',
      () async {
    await game('AI1', 1, mode: 'ai');
    await game('G1', 2);
    expect((await repo.recordsForGame(me, 'NEJ')).anchor, isNull);
    expect((await repo.recordsForGame(me, 'AI1')).anchor, isNull);
    expect((await repo.recordsForGame('z', 'G1')).anchor, isNull);
    expect(repo.fullHistoryReads, 0, reason: 'afvist FØR det dyre kald');
  });
}
