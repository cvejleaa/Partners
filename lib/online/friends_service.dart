import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'online_service.dart';

/// Letvægts-data for en ven (kopi i vores eget `users/{uid}/friends/{x}`-doc).
class FriendRef {
  FriendRef({
    required this.uid,
    required this.displayName,
    required this.email,
    this.avatar,
    this.addedAt,
  });

  final String uid;
  final String displayName;
  final String email;
  final String? avatar;
  final DateTime? addedAt;

  factory FriendRef.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final d = doc.data() ?? const <String, dynamic>{};
    final ts = d['addedAt'];
    return FriendRef(
      uid: doc.id,
      displayName: (d['displayName'] as String?) ?? 'Spiller',
      email: (d['email'] as String?) ?? '',
      avatar: d['avatar'] as String?,
      addedAt: ts is Timestamp ? ts.toDate() : null,
    );
  }
}

/// Ligner [q] en HEL e-mail? Så slås den op præcist — man kan ikke længere
/// søge på begyndelsen af en adresse (#67).
bool looksLikeEmail(String q) =>
    RegExp(r'^[^\s@/]+@[^\s@/]+\.[^\s@/]+$').hasMatch(q.trim());

/// Letvægts-data for en bruger fundet i søgning (læser fra `users/{uid}`).
class UserRef {
  UserRef({
    required this.uid,
    required this.displayName,
    required this.email,
    this.avatar,
    this.photoURL,
  });

  final String uid;
  final String displayName;

  /// Kun udfyldt, når brugeren blev fundet på netop den adresse — altså når
  /// den, der søger, allerede kendte den.
  final String email;
  final String? avatar;
  final String? photoURL;

  factory UserRef.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc,
      {String email = ''}) {
    final d = doc.data() ?? const <String, dynamic>{};
    return UserRef(
      uid: doc.id,
      displayName: (d['displayName'] as String?) ?? 'Spiller',
      email: email,
      avatar: d['avatar'] as String?,
      photoURL: d['photoURL'] as String?,
    );
  }
}

/// En invitation i indbakken (`users/{uid}/inbox/{inviteId}`).
class InboxInvite {
  InboxInvite({
    required this.id,
    required this.type,
    required this.fromUid,
    required this.fromName,
    required this.gameCode,
    required this.seen,
    this.createdAt,
  });

  final String id;
  final String type;
  final String fromUid;
  final String fromName;
  final String gameCode;
  final bool seen;
  final DateTime? createdAt;

  factory InboxInvite.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final d = doc.data() ?? const <String, dynamic>{};
    final ts = d['createdAt'];
    return InboxInvite(
      id: doc.id,
      type: (d['type'] as String?) ?? 'gameInvite',
      fromUid: (d['fromUid'] as String?) ?? '',
      fromName: (d['fromName'] as String?) ?? 'Spiller',
      gameCode: (d['gameCode'] as String?) ?? '',
      seen: (d['seen'] as bool?) ?? false,
      createdAt: ts is Timestamp ? ts.toDate() : null,
    );
  }
}

/// Service for venner og in-app invitationer.
///
/// Datamodel:
///  * `users/{uid}` — offentlig profil til søgning (læsbar af alle signed-in).
///  * `users/{uid}/friends/{friendUid}` — den lokale vennekopi (kun ejer).
///  * `users/{uid}/inbox/{inviteId}` — invitationer; ejer læser/sletter,
///    andre signed-in må oprette.
class FriendsService {
  FriendsService({FirebaseFirestore? db}) : _dbOverride = db;

  /// Kun sat i test.
  final FirebaseFirestore? _dbOverride;

  FirebaseAuth get _auth => FirebaseAuth.instance;
  FirebaseFirestore get _db => _dbOverride ?? firestore;

  CollectionReference<Map<String, dynamic>> get _users => _db.collection('users');

  User? get currentUser => _auth.currentUser;
  String? get _uid => currentUser?.uid;

  /// Sørg for at den aktuelle brugers profil-doc findes/er opdateret. Skriver
  /// navnet i den læsbare profil og e-mailen i `emailIndex` (#67), så søgning
  /// på begge virker. Fejler stille — login skal stadig kunne
  /// gennemføres selv hvis Firestore-skriv slår fejl (offline, regler osv.).
  Future<void> ensureUserDoc() async {
    final user = currentUser;
    if (user == null) return;
    final email = user.email ?? '';
    final name = (user.displayName ?? '').isNotEmpty
        ? user.displayName!
        : (email.isNotEmpty ? email.split('@').first : 'Spiller');
    try {
      await moveEmailToIndex(user.uid, email);
    } catch (e) {
      debugPrint('[profil] e-mail-indekset kunne ikke skrives: $e');
    }
    try {
      await _users.doc(user.uid).set(<String, dynamic>{
        'displayName': name,
        'displayNameLower': name.toLowerCase(),
        if (user.photoURL != null) 'photoURL': user.photoURL,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (_) {
      // Ignorér — login må ikke fejle pga. dette skriv.
    }
  }

  /// Læg [email] i indekset og FJERN den fra den læsbare profil (#67).
  /// Rækkefølgen er vigtig: indekset først, så brugeren altid kan findes.
  Future<void> moveEmailToIndex(String uid, String email) async {
    final String key = email.trim().toLowerCase();
    if (looksLikeEmail(key)) {
      await _db
          .collection('emailIndex')
          .doc(key)
          .set(<String, dynamic>{'uid': uid});
    }
    await _users.doc(uid).set(<String, dynamic>{
      'email': FieldValue.delete(),
      'emailLower': FieldValue.delete(),
    }, SetOptions(merge: true));
  }

  /// Ved app-start: flyt min e-mail, hvis min profil stadig bærer den fra før
  /// #67. Ét dokument-læs; skriver kun den ene gang.
  Future<void> moveOwnEmailIfNeeded() async {
    final User? user = currentUser;
    if (user == null) return;
    final Map<String, dynamic>? d = (await _users.doc(user.uid).get()).data();
    if (d == null ||
        !(d.containsKey('email') || d.containsKey('emailLower'))) {
      return;
    }
    await moveEmailToIndex(user.uid, user.email ?? '');
  }

  /// Slå en bruger op på sin HELE e-mail.
  Future<UserRef?> findByEmail(String email) async {
    final String key = email.trim().toLowerCase();
    if (!looksLikeEmail(key)) return null;
    String? uid;
    try {
      final hit = await _db.collection('emailIndex').doc(key).get();
      uid = hit.data()?['uid'] as String?;
    } on FirebaseException catch (e) {
      // Reglerne rulles ud lidt efter appen; indtil da gælder den gamle vej.
      if (e.code != 'permission-denied') rethrow;
    }
    if (uid != null) {
      final profile = await _users.doc(uid).get();
      if (profile.exists) return UserRef.fromDoc(profile, email: key);
    }
    // Overgang: brugere, hvis profil endnu ikke er flyttet
    // (functions/scripts/migrate_emails.js). Finder intet, når alle er.
    final old =
        await _users.where('emailLower', isEqualTo: key).limit(1).get();
    return old.docs.isEmpty
        ? null
        : UserRef.fromDoc(old.docs.first, email: key);
  }

  /// Søgning på begyndelsen af et navn eller på en HEL e-mail. Max 10
  /// resultater, store/små bogstaver er ligegyldige.
  /// Returnerer en tom liste hvis søgestrengen er for kort.
  Future<List<UserRef>> searchUsers(String query) async {
    final q = query.trim().toLowerCase();
    if (q.length < 2) return const <UserRef>[];

    if (looksLikeEmail(q)) {
      final UserRef? u = await findByEmail(q);
      return <UserRef>[if (u != null && u.uid != _uid) u];
    }

    // Prefix-søgning a la "begynder med".
    final snap = await _users
        .orderBy('displayNameLower')
        .startAt(<dynamic>[q])
        .endAt(<dynamic>['$q\uf8ff'])
        .limit(10)
        .get();
    return <UserRef>[
      for (final d in snap.docs)
        if (d.id != _uid) UserRef.fromDoc(d), // ikke vis sig selv
    ];
  }

  /// Stream over alle venner for den aktuelle bruger.
  Stream<List<FriendRef>> watchFriends() {
    final uid = _uid;
    if (uid == null) return Stream<List<FriendRef>>.value(const <FriendRef>[]);
    return _users
        .doc(uid)
        .collection('friends')
        .orderBy('addedAt', descending: true)
        .snapshots()
        .map((q) => q.docs.map(FriendRef.fromDoc).toList());
  }

  /// Tilføj en ven (kopi af basal profil-info i vores eget friends-subcollection).
  /// Slår profilen op først, så vi får navnet med.
  /// [email] følger kun med, hvis jeg selv fandt vennen på den.
  Future<void> addFriend(String friendUid, {String email = ''}) async {
    final uid = _uid;
    if (uid == null) throw 'Du er ikke logget ind';
    if (friendUid == uid) throw 'Du kan ikke tilføje dig selv';
    final profile = await _users.doc(friendUid).get();
    final p = profile.data() ?? const <String, dynamic>{};
    await _users
        .doc(uid)
        .collection('friends')
        .doc(friendUid)
        .set(<String, dynamic>{
      'displayName': (p['displayName'] as String?) ?? 'Spiller',
      if (email.isNotEmpty) 'email': email,
      if (p['avatar'] != null) 'avatar': p['avatar'],
      'addedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  /// Fjern en ven fra vennelisten.
  Future<void> removeFriend(String friendUid) async {
    final uid = _uid;
    if (uid == null) return;
    await _users.doc(uid).collection('friends').doc(friendUid).delete();
  }

  /// Send en spil-invitation til en bruger. Lægger et dokument i modtagerens
  /// `inbox`-subcollection. Bruger auto-id så flere invitationer ikke skriver
  /// oven i hinanden.
  Future<void> sendGameInvite(String toUid, String gameCode) async {
    final user = currentUser;
    if (user == null) throw 'Du er ikke logget ind';
    final rawName = (user.displayName ?? '').isNotEmpty
        ? user.displayName!
        : (user.email ?? 'Spiller');
    // Trim til ≤60 tegn — matcher Firestore-reglens grænse, så lange emails
    // ikke får invitationen afvist.
    final fromName =
        rawName.length > 60 ? rawName.substring(0, 60) : rawName;
    await _users.doc(toUid).collection('inbox').add(<String, dynamic>{
      'type': 'gameInvite',
      'fromUid': user.uid,
      'fromName': fromName,
      'gameCode': gameCode,
      'seen': false,
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  /// Stream over indbakken for den aktuelle bruger (nyeste først).
  Stream<List<InboxInvite>> watchInbox() {
    final uid = _uid;
    if (uid == null) return Stream<List<InboxInvite>>.value(const <InboxInvite>[]);
    return _users
        .doc(uid)
        .collection('inbox')
        .orderBy('createdAt', descending: true)
        .limit(20)
        .snapshots()
        .map((q) => q.docs.map(InboxInvite.fromDoc).toList());
  }

  /// Marker en invitation som set (`seen: true`).
  Future<void> markSeen(String inviteId) async {
    final uid = _uid;
    if (uid == null) return;
    try {
      await _users
          .doc(uid)
          .collection('inbox')
          .doc(inviteId)
          .update(<String, dynamic>{'seen': true});
    } catch (_) {
      // Doc kan være slettet samtidigt — ignorér.
    }
  }

  /// Slet en invitation fra indbakken.
  Future<void> deleteInvite(String inviteId) async {
    final uid = _uid;
    if (uid == null) return;
    try {
      await _users.doc(uid).collection('inbox').doc(inviteId).delete();
    } catch (_) {
      // Ignorér — er måske allerede slettet.
    }
  }
}

final Provider<FriendsService> friendsServiceProvider =
    Provider<FriendsService>((ref) => FriendsService());

/// Live-stream af venner for den aktuelle bruger.
final StreamProvider<List<FriendRef>> friendsStreamProvider =
    StreamProvider<List<FriendRef>>((ref) {
  // Re-resolve når auth ændrer sig så vi rammer den korrekte uid.
  ref.watch(authStateProvider);
  return ref.read(friendsServiceProvider).watchFriends();
});

/// Live-stream af indbakke (invitationer) for den aktuelle bruger.
final StreamProvider<List<InboxInvite>> inboxStreamProvider =
    StreamProvider<List<InboxInvite>>((ref) {
  ref.watch(authStateProvider);
  return ref.read(friendsServiceProvider).watchInbox();
});
