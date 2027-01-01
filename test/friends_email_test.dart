// E-mails ligger ikke længere i den læsbare profil (#67).
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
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
}
