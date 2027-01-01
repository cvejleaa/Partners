// E-mails ligger ikke længere i den læsbare profil (#67).
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:partners/online/friends_service.dart';

void main() {
  late FakeFirebaseFirestore db;
  late FriendsService svc;
  setUp(() {
    db = FakeFirebaseFirestore();
    svc = FriendsService(db: db);
  });

  test('looksLikeEmail: kun hele adresser', () {
    expect(looksLikeEmail('anna@eksempel.dk'), isTrue);
    expect(looksLikeEmail(' Anna@Eksempel.dk '), isTrue);
    for (final String q in <String>['anna', 'anna@', 'anna@eks', 'a/b@c.dk']) {
      expect(looksLikeEmail(q), isFalse, reason: q);
    }
  });

  test('moveEmailToIndex: indekset peger på mig, og profilen er ren', () async {
    await db.doc('users/u1').set(<String, dynamic>{
      'displayName': 'Anna',
      'email': 'Anna@x.dk',
      'emailLower': 'anna@x.dk',
      'fcmTokens': <String>['t'],
    });
    await svc.moveEmailToIndex('u1', 'Anna@x.dk');
    expect((await db.doc('emailIndex/anna@x.dk').get()).data(),
        <String, dynamic>{'uid': 'u1'});
    expect((await db.doc('users/u1').get()).data(), <String, dynamic>{
      'displayName': 'Anna',
      'fcmTokens': <String>['t'],
    });
  });

  test('findByEmail: via indekset, uanset store bogstaver', () async {
    await db.doc('users/u1').set(<String, dynamic>{'displayName': 'Anna'});
    await db.doc('emailIndex/anna@x.dk').set(<String, dynamic>{'uid': 'u1'});
    final UserRef? u = await svc.findByEmail('ANNA@x.dk ');
    expect(u?.uid, 'u1');
    expect(u?.displayName, 'Anna');
    expect(u?.email, 'anna@x.dk');
    expect(await svc.findByEmail('anna@x.d'), isNull);
    expect(await svc.findByEmail('bo@x.dk'), isNull);
  });

  test('findByEmail: en profil, der endnu ikke er flyttet, findes stadig',
      () async {
    await db.doc('users/u2').set(<String, dynamic>{
      'displayName': 'Bo',
      'emailLower': 'bo@x.dk',
    });
    expect((await svc.findByEmail('bo@x.dk'))?.uid, 'u2');
  });

  test('UserRef viser aldrig en e-mail, der ligger i en fremmed profil',
      () async {
    await db.doc('users/u2').set(<String, dynamic>{
      'displayName': 'Bo',
      'email': 'bo@x.dk',
    });
    final DocumentSnapshot<Map<String, dynamic>> d =
        await db.doc('users/u2').get();
    expect(UserRef.fromDoc(d).email, '');
  });

  group('som indlogget bruger', () {
    late _Signed me;
    setUp(() => me = _Signed(db));

    test('ensureUserDoc: profilen får navnet, aldrig e-mailen', () async {
      await me.ensureUserDoc();
      final Map<String, dynamic> d = (await db.doc('users/mig').get()).data()!;
      expect(d['displayName'], 'Mig');
      expect(d.keys, isNot(contains('email')));
      expect(d.keys, isNot(contains('emailLower')));
      expect((await db.doc('emailIndex/mig@x.dk').get()).data()?['uid'], 'mig');
    });

    test('moveOwnEmailIfNeeded: flytter en gammel profil', () async {
      await db.doc('users/mig').set(<String, dynamic>{'email': 'Mig@x.dk'});
      await me.moveOwnEmailIfNeeded();
      expect((await db.doc('users/mig').get()).data(), isEmpty);
      expect((await db.doc('emailIndex/mig@x.dk').get()).exists, isTrue);
    });

    test('søgning: begyndelsen af et navn, hele e-mailen — aldrig mig selv',
        () async {
      await db.doc('users/a').set(<String, dynamic>{
        'displayName': 'Anna',
        'displayNameLower': 'anna',
      });
      await db.doc('emailIndex/anna@x.dk').set(<String, dynamic>{'uid': 'a'});
      await me.ensureUserDoc();
      Future<List<String>> ids(String q) async =>
          <String>[for (final UserRef u in await me.searchUsers(q)) u.uid];
      expect(await ids('an'), <String>['a']);
      expect(await ids('Anna@x.dk'), <String>['a']);
      expect(await ids('anna@'), isEmpty);
      expect(await ids('mi'), isEmpty);
      expect(await ids('mig@x.dk'), isEmpty);
    });
  });
}

class _Signed extends FriendsService {
  _Signed(FirebaseFirestore db) : super(db: db);
  @override
  User? get currentUser => _User();
}

class _User extends Fake implements User {
  @override
  String get uid => 'mig';
  @override
  String? get email => 'Mig@x.dk';
  @override
  String? get displayName => 'Mig';
  @override
  String? get photoURL => null;
}
