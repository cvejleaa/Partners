import 'dart:async';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../utils/date_labels.dart';
import '../game/ai/ai_player.dart';
import '../game/ai/heuristic_ai.dart';
import '../game/card_rules.dart';
import '../game/deck.dart';
import '../game/game_engine.dart';
import '../models/board.dart';
import '../models/game_state.dart';
import '../models/move.dart';
import '../models/piece.dart';
import '../models/player.dart';
import '../models/playing_card.dart';
import '../models/variant_config.dart';
import 'friends_service.dart';
import 'lobby_seats.dart';
import 'pausable_stream.dart';
import 'push_service.dart' show openOnlineGameCode;
import 'serialize.dart';

/// Navnet på Firestore-databasen i projekt partners-8d4aa.
/// (Standardværdien er "(default)" — vores database er oprettet med navn
/// "partners", så vi targeter den eksplicit).
const String firestoreDatabaseId = 'partners';

/// Fælles Firestore-instans der targeter den navngivne database.
FirebaseFirestore get firestore =>
    FirebaseFirestore.instanceFor(
        app: Firebase.app(), databaseId: firestoreDatabaseId);

/// Email-adresser der har admin-rettigheder (kan ændre kortregler).
const Set<String> kAdminEmails = <String>{
  'cvejleaa@gmail.com',
};

bool isAdmin(User? user) {
  final email = user?.email?.toLowerCase();
  return email != null && kAdminEmails.contains(email);
}

final onlineServiceProvider = Provider<OnlineService>((ref) => OnlineService());

/// Strøm der følger den aktuelle loginstatus.
final authStateProvider = StreamProvider<User?>(
    (ref) => ref.read(onlineServiceProvider).authChanges());

/// Den aktuelle brugers profil (navn + avatar). Genberegnes når login skifter,
/// så et logout/skift ikke efterlader en gammel profil-strøm.
final myProfileProvider =
    StreamProvider<({String displayName, String? avatar})>((ref) {
  ref.watch(authStateProvider);
  return ref.read(onlineServiceProvider).myProfileStream();
});

/// Live-stream af ét online-spil.
///
/// autoDispose (#101): uden den levede lytteren videre efter skærmen var
/// lukket, og et forladt spil blev ved med at koste læsninger resten af
/// sessionen. Gælder også [presenceStreamProvider].
final gameStreamProvider = StreamProvider.autoDispose.family<
    DocumentSnapshot<Map<String, dynamic>>, String>(
  (ref, code) => ref.read(onlineServiceProvider).watch(code),
);

/// Live-stream af presence-stempler for et online-spil: uid → millisekunder
/// (epoch) for seneste heartbeat.
///
/// Presence ligger i subcollection `games/{code}/presence/{uid}`, IKKE i selve
/// spil-dokumentet. Derfor trigger de hyppige heartbeats ([kPresenceInterval])
/// hverken `onGameTurn` (Cloud Function på `games/{code}`) eller et snapshot på
/// [gameStreamProvider] — kun denne lette, separate stream opdateres.
final presenceStreamProvider =
    StreamProvider.autoDispose.family<Map<String, int>, String>(
  (ref, code) => ref.read(onlineServiceProvider).presenceStream(code),
);

/// Spil jeg er inviteret til eller deltager i (lobby/igangværende).
///
/// Bygges oven på [authStateProvider], så forespørgslen FØRST abonneres når
/// login er bekræftet (og auth-token'et er koblet på Firestore). Ellers kunne
/// et abonnement, der startede før token'et var propageret, få et forbigående
/// `permission-denied` ved allerførste snapshot — det var årsagen til
/// "Missing or insufficient permissions" lige efter login.
///
/// Lytteren lukkes, når ingen skærm har brugt den i [kMyGamesKeepAlive] (#101)
/// — ikke straks, for en tur til forsiden og tilbage ville så læse hele listen
/// forfra.
final myGamesProvider = StreamProvider.autoDispose<List<GameSummary>>((ref) {
  final KeepAliveLink link = ref.keepAlive();
  Timer? close;
  ref.onCancel(() => close = Timer(kMyGamesKeepAlive, link.close));
  ref.onResume(() => close?.cancel());
  ref.onDispose(() => close?.cancel());
  final User? user = ref.watch(authStateProvider).valueOrNull;
  if (user == null) {
    return Stream<List<GameSummary>>.value(const <GameSummary>[]);
  }
  return ref.read(onlineServiceProvider).myGamesFor(user.uid);
});

/// En ny spilkode: 6 tegn uden 0/O og 1/I, så den kan læses højt.
///
/// Koden er det eneste, der holder en fremmed ude af et spil: enhver indlogget
/// må slå ÉT spil op på den. Med 4 tegn (ca. 1 mio. koder) kunne alle prøves af
/// på få timer; 6 tegn giver ca. 1 mia. Derfor også [Random.secure] — en
/// almindelig [Random] kan forudsiges. Gamle spil beholder deres kode.
String newGameCode() {
  const String chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  final Random r = Random.secure();
  return List<String>.generate(6, (_) => chars[r.nextInt(chars.length)])
      .join();
}

/// [bounded] med genforsøg, og [unbounded] hvis indekset mangler. Kernen i
/// [OnlineService.myGamesFor].
Stream<T> resilientStream<T>({
  required Stream<T> Function() bounded,
  required Stream<T> Function() unbounded,
}) async* {
  int attempt = 0;
  while (true) {
    try {
      // `await for`, IKKE `yield*`: yield* sender en fejl direkte videre til
      // skærmen uden om catch herunder, så hverken genforsøget eller
      // indeks-faldet tilbage nogensinde kørte.
      await for (final T value in bounded()) {
        yield value;
      }
      return; // snapshots() afsluttes normalt aldrig.
    } on FirebaseException catch (e) {
      if (e.code == 'permission-denied' && attempt < 3) {
        attempt++;
        await Future<void>.delayed(const Duration(milliseconds: 400));
        continue; // forbigående lige efter login — abonnér igen.
      }
      if (e.code == 'failed-precondition') {
        // Det sammensatte indeks (members, status, finishedAt) findes endnu
        // ikke/er ikke færdigbygget — `firebase deploy` opretter indekset, men
        // BYGNINGEN sker asynkront efter deploy. Samme data, bare uden
        // 14-dages-afgrænsningen. Næste abonnement prøver indekset igen.
        yield* unbounded();
        return;
      }
      rethrow;
    }
  }
}

/// Er et online-spil åbent ovenpå listen? Følger [openOnlineGameCode].
final ValueNotifier<bool> gameIsOpen = () {
  final ValueNotifier<bool> n =
      ValueNotifier<bool>(openOnlineGameCode.value != null);
  openOnlineGameCode
      .addListener(() => n.value = openOnlineGameCode.value != null);
  return n;
}();

/// Vandt sædet [mySeat] for hold [winningTeamIndex]? Ren funktion — makkerne
/// sidder diagonalt (plads 0+2 = hold 0, plads 1+3 = hold 1). Null når det
/// ikke kan afgøres.
bool? didIWin(int mySeat, int? winningTeamIndex) {
  if (winningTeamIndex == null || mySeat < 0) return null;
  return mySeat % 2 == winningTeamIndex;
}

/// Arkivet: de afsluttede ONLINE-spil, nyeste først.
///
/// Solospil mod computeren (isAi) holdes UDE — de gemmes også i
/// games-collectionen, og de er i flertal, så de ville skubbe de rigtige
/// partier ud af listen. De ses i profilen i stedet.
List<GameSummary> archiveOf(List<GameSummary> all) {
  // `limit:` er fjernet: skærmen afkortede selv med take(), så parameteren var
  // død kode — og dens test dækkede en gren, produktionen aldrig gik ad
  // (QC-fund).
  return all.where((GameSummary g) => g.isOver && !g.isAi).toList()
    ..sort((GameSummary a, GameSummary b) =>
        (b.finishedAtMs ?? 0).compareTo(a.finishedAtMs ?? 0));
}

/// Slår "aktive" og "afsluttede for nylig"-listerne bag [myGamesFor] sammen
/// til visningslisten — ren funktion (ingen Firestore), så selve
/// sammenlægningen kan unit-testes uden emulator. Rækkefølgen her er
/// ligegyldig: [archiveOf]/UI-laget sorterer og filtrerer selv videre.
///
/// Den afsluttede udgave vinder: slutter et spil, mens den aktive lytter holder
/// pause (#96), står den gamle "i gang"-kopi der stadig et øjeblik, og spillet
/// ville ellers stå på listen to gange.
List<GameSummary> combineMyGames(
  List<GameSummary> active,
  List<GameSummary> recentlyOver,
) =>
    <GameSummary>[
      for (final GameSummary g in active)
        if (!recentlyOver.any((GameSummary o) => o.code == g.code)) g,
      ...recentlyOver,
    ];

class GameSummary {
  GameSummary(this.code, this.hostName, this.status, this.playerNames,
      {this.hostUid,
      this.phase,
      this.currentName,
      this.isMyTurn = false,
      this.needsExchange = false,
      this.variantId = 'classic',
      this.variantLabel = '',
      this.variant = classicVariant,
      this.finishedAtMs,
      this.finishedAtExactMs,
      this.winningTeamIndex,
      this.mySeat = -1,
      this.unseen = false,
      this.isAi = false,
      this.lastActionAtMs,
      this.lobbyNeed,
      this.openSeats = 0,
      this.notReadyCount = 0,
      this.waitingForName,
      this.createdAtMs});
  /// Hvornår der sidst skete noget i spillet. Sammen med nu giver det
  /// ventetiden — se [waitedSince].
  final int? lastActionAtMs;

  final String code;
  final String hostName;
  final String status;
  final List<String> playerNames;
  final String? hostUid;

  /// Variant-identitet til "Mine spil"-badgen (kende forskel i LISTEN — det
  /// eneste sted man ser flere spil samtidig). [variantLabel] er det RESOLVEDE
  /// navn (admins evt. eget navn fra doc'ets cardRulesVariants-kopi).
  final String variantId;
  final String variantLabel;

  /// Den MATERIALISEREDE variant (navn/tema fra doc'ets cardRulesVariants-
  /// kopi) — badgen i listen skal vise custom-varianters farve/mærke uden
  /// registry-opslag.
  final VariantConfig variant;

  /// Deltagernes navne — én gang pr. SPILLER (Duo: ikke "Anna, Bo, Anna,
  /// Bo") og uden tomme pladser.
  List<String> get participants => playerNamesOnce(variant, playerNames)
      .where((String n) => n.trim().isNotEmpty)
      .toList();

  /// Spil-fase for igangværende spil ('play', 'exchange', …). Null = ukendt.
  final String? phase;

  /// Navnet på den spiller hvis tur det er (i play-fasen). Null hvis ukendt.
  final String? currentName;

  /// True hvis det er DENNE brugers tur netop nu (kun i play-fasen).
  final bool isMyTurn;

  /// True hvis spillet er i byttefasen OG brugeren endnu ikke har afgivet sit
  /// bytte-kort (dvs. brugeren skal handle).
  final bool needsExchange;

  /// Hvornår spillet sluttede (epoch-ms). Null for spil der ikke er slut.
  ///
  /// BEMÆRK: falder tilbage på `createdAt`, når `finishedAt` mangler — brugt
  /// til sortering, hvor et omtrentligt tal er bedre end ingenting. Skal en
  /// DATO VISES, så spørg [finishedAtExactMs] om den er ægte.
  final int? finishedAtMs;

  /// Den EKSAKTE afslutningsdato, uden fallback. Null når vi kun kender
  /// oprettelsen.
  ///
  /// To grunde til at herkomsten skal være synlig i stedet for gemt i et `??`:
  /// `finishedAt` er først blevet skrevet siden 26. aug. 2026, så ældre spil
  /// har den ikke — og feltet sættes med et SERVER-tidsstempel, så klientens
  /// eget snapshot har det tomt i sekundet, hvor partiet slutter. Uden dette
  /// felt ville skærmen roligt påstå en oprettelsesdato som afslutningsdato
  /// (QC-fund).
  final int? finishedAtExactMs;

  /// Vinderholdet (0/1) for et afsluttet spil; null hvis ukendt.
  final int? winningTeamIndex;

  /// Min plads i spillet (-1 hvis jeg ikke sad med).
  final int mySeat;

  /// Sluttede spillet uden at jeg så det? (færre sete log-indlæg end der er).
  /// Bruges til at vise "Ny slutrapport" i stedet for at SPOILE udfaldet.
  final bool unseen;

  /// Solospil mod computeren (mode:'ai'). De gemmes også i games-collectionen,
  /// men hører hjemme i profilen — ikke i online-arkivet.
  final bool isAi;

  /// Lobby-felter. Alle er null/0 for et spil, der IKKE er en lobby — de
  /// beregnes kun inde i status=='lobby'-grenen, så ingen af dem kan bære et
  /// tal, der er meningsløst for et spil i gang. (`ready`-mappet slettes fx
  /// aldrig ved start, så "jeg er klar" ville stå true i et afsluttet spil.)

  /// Hvad lobbyen venter på, set fra MIG. Rangklassen i [lobbiesSorted].
  final LobbyNeed? lobbyNeed;

  /// Antal pladser der hverken har et menneske eller er markeret som computer.
  final int openSeats;

  /// Hvor mange tiltrådte spillere der mangler at melde sig klar.
  ///
  /// Nødvendigt ved siden af [waitingForName]: navnet sættes kun når der er
  /// PRÆCIS én, og uden et antal ville "to mangler at melde klar" falde
  /// tilbage til teksten om tomme pladser — altså samme fejl som den, denne
  /// rettelse handler om, blot ét skridt længere inde.
  final int notReadyCount;

  /// Navnet på den ENE spiller, der mangler at melde sig klar. Null når det er
  /// nul eller flere end én — "Venter på Bo" kan man handle på, "Venter på 2"
  /// kan man ikke.
  final String? waitingForName;

  /// Hvornår lobbyen blev oprettet. En lobby har ingen `lastActionAt`, så det
  /// er dette stempel ventetiden på rækken kommer fra — se [createdLabel] for
  /// hvorfor etiketten ikke må sige "ventet".
  final int? createdAtMs;

  bool get isLobby => status == 'lobby';
  bool get isPlaying => status == 'playing';

  /// Venter spillet på MIG? ÉN definition — sorteringen, rækkens grønne chip
  /// OG rækkens ikon spørger alle om det samme. Uden den fælles kilde fik
  /// lobby-rækker grøn chip ved siden af et gråt ikon, mens de igangværende
  /// havde begge dele grønne (QC-fund).
  ///
  /// For en lobby gælder det de to klasser, hvor jeg kan handle NU. En
  /// invitation tæller IKKE med: den ligger nederst, og en grøn "det venter
  /// på dig" på sidens sidste række ville modsige sig selv.
  bool get needsMyAction =>
      isMyTurn ||
      needsExchange ||
      lobbyNeed == LobbyNeed.canStart ||
      lobbyNeed == LobbyNeed.notReady;
  bool get isOver => status == 'over';

  /// Vandt jeg? Null når det ikke kan afgøres (ukendt vinder eller jeg sad
  /// ikke med). Makkerne sidder diagonalt: plads 0+2 mod 1+3.
  bool? get iWon => didIWin(mySeat, winningTeamIndex);
}

/// Hvor længe der maks. må gå uden handling/heartbeat fra en spiller, før en
/// AI overtager dennes tur. Holdes konfigurerbar ét sted.
///
/// Gælder KUN spil med mindst én AI-plads. I et spil med 4 rigtige spillere
/// er der ingen timeout overhovedet — der ventes på spilleren uanset hvor
/// længe de er væk (håndhævet både i _maybeHostAct og i aiTakeoverMove).
const Duration kAiTakeoverTimeout = Duration(seconds: 35);

/// Hvor længe har turen ligget hos den aktuelle spiller?
///
/// [lastActionAtMs] nulstilles ved HVER handling i spillet
/// (`startGameFromLobby`, `mutate`, `_aiSeatMoveInternal`), og motoren
/// afslutter altid turen ved et træk — så i play-fasen er nu minus
/// lastActionAt PRÆCIS hvor længe turen har ligget hos den spiller, det er
/// tur for. At kigge på spillet (`markSeen`, `heartbeat`) rører den ikke.
///
/// null = vis ingenting: enten mangler feltet (spil fra før det fandtes),
/// eller også ligger tidsstemplet i fremtiden. Det sidste er ikke en
/// mistanke om forkerte ure — det er bare, at et negativt tal ikke er en
/// ventetid og ikke skal på skærmen.
///
/// NAVNGIVET GRÆNSE, byttefasen: der ventes på op til fire spillere samtidig,
/// og `lastActionAt` er ét felt for hele spillet. Tallet er derfor "siden
/// nogen sidst bød ind", ikke "siden DU fik bolden". Et pr-sæde-stempel ville
/// kræve en ny skrivning ved hvert bytte.
Duration? waitedSince(int? lastActionAtMs, DateTime now) {
  if (lastActionAtMs == null) return null;
  final Duration d =
      now.difference(DateTime.fromMillisecondsSinceEpoch(lastActionAtMs));
  return d.isNegative ? null : d;
}

/// De igangværende spil, sorteret som man leder efter dem.
///
/// To spørgsmål stilles til listen, og de har hver sit svar:
///  1. "Hvad venter på MIG?" → spil hvor jeg skal handle ligger ØVERST.
///  2. "Hvad er gået i stå?" → derefter det der har ventet længst.
///
/// Ventetælleren alene svarer kun på det andet, og kræver at man læser alle
/// rækker og sammenligner tal i hovedet.
///
/// Rækkefølgen SKAL være entydig: listen bygges om hvert halve minut af
/// ventetællerens ur, og Darts sort er ikke stabil — uden en sidste
/// tie-break på koden kunne to rækker med samme ventetid bytte plads, mens
/// man kigger på dem.
///
/// Spil uden [GameSummary.lastActionAtMs] (fra før feltet fandtes) har ingen
/// kendt ventetid og lægges sidst i deres gruppe frem for at blive gættet
/// øverst.
List<GameSummary> playingSorted(List<GameSummary> all) {
  final List<GameSummary> out =
      all.where((GameSummary g) => g.isPlaying).toList();
  int rank(GameSummary g) => g.needsMyAction ? 0 : 1;
  out.sort((GameSummary a, GameSummary b) {
    final int byAct = rank(a).compareTo(rank(b));
    if (byAct != 0) return byAct;
    // Ukendt ventetid håndteres EKSPLICIT, ikke med en stor sentinel-værdi:
    // appen kører på web, hvor heltal er JavaScript-tal, og et skift som
    // `1 << 62` regnes i 32 bit. Sentinelen ville da blive LILLE — altså se
    // ud som det ældste tidsstempel af alle — og sende netop de spil ØVERST
    // i stedet for nederst. Og testene ville aldrig fange det, fordi de
    // kører på Dart-VM'en med rigtige 64-bit heltal (QC-fund).
    final int? am = a.lastActionAtMs;
    final int? bm = b.lastActionAtMs;
    if (am == null || bm == null) {
      if (am != bm) return am == null ? 1 : -1; // ukendt sidst
    } else if (am != bm) {
      // Ældste handling = længst ventetid = øverst.
      return am.compareTo(bm);
    }
    return a.code.compareTo(b.code);
  });
  return out;
}

/// Hvad venter en lobby på? Rækkefølgen af værdierne ER rangordenen på
/// "Mine spil": den første står øverst.
///
/// [invitation] ligger BEVIDST nederst. Den oprindelige plan havde den
/// øverst (en ubesvaret invitation blokerer jo de andre), men brugeren valgte
/// om: mine egne spil først — en invitation er endnu ikke mit spil. Det
/// afværger samtidig, at en invitation man aldrig svarer på, ville sidde fast
/// som sidens øverste række for evigt; der findes nemlig ingen måde at afvise
/// en invitation på i dag (navngivet hul, ikke løst her).
enum LobbyNeed {
  /// Jeg er vært, og spillet kan startes NU. Ét tryk fra et spil.
  canStart,

  /// Jeg sidder med, men har ikke markeret mig klar. Ét tryk fra at frigive
  /// de andre.
  notReady,

  /// Alle er klar — der ventes kun på at værten trykker start. Egen klasse,
  /// fordi "Venter på at alle er klar" ville være direkte usandt her: alle
  /// ER klar (QC-fund).
  hostToStart,

  /// Der ventes på andre: flere spillere, eller at nogen melder sig klar.
  waiting,

  /// Jeg er inviteret, men er ikke gået ind i lobbyen.
  invitation,
}

/// Kan lobbyen startes? ÉN regel, kaldt BEGGE steder — lobby-skærmens
/// Start-knap og listens rangordning må aldrig kunne være uenige om det.
/// (To vagter om samme regel betyder, at den ene kan fjernes med grøn suite.)
///
/// [anyHuman] er ikke pynt: `.every` på en TOM liste er `true` i Dart, så en
/// lobby uden et eneste menneske ville ellers regnes som "alle er klar" og
/// kunne startes. Det kan ikke nås i dag (værten står altid i `uids`), men
/// reglen genkendes på positiv tilstedeværelse frem for på fravær (QC-fund).
///
/// Robust over for skæve docs: listen læses kun så langt den rækker, og
/// `aiSeats` må mangle. Lobby-skærmen indekserede hårdt `uids[i]` for i<4 —
/// det var sikkert dér, men denne funktion kaldes for HVERT doc i
/// "Mine spil"-forespørgslen, også gamle og skæve.
///
/// Kun pladser MED en hånd tæller ([variant]; Duo: 0 og 1). Talt pr. plads
/// ville en Duo-vært alene ([a, null, a, null]) have "to udfyldte pladser"
/// og kunne starte en tom lobby.
bool lobbyCanStart(
    List<dynamic> uids, List<dynamic> aiSeats, Map<String, dynamic> ready,
    {VariantConfig variant = classicVariant}) {
  final int filled = lobbyFilledSeats(variant, uids, aiSeats);
  bool anyHuman = false;
  bool allHumansReady = true;
  for (final int i in lobbyPlayableSeats(variant)) {
    if (i >= uids.length) continue;
    final dynamic u = uids[i];
    if (u != null) {
      anyHuman = true;
      if (ready['$u'] != true) allHumansReady = false;
    }
  }
  return anyHuman && filled >= 2 && allHumansReady;
}

/// Rangklassen for ét lobby-doc, set fra [uid]. Null når doc'et ikke er en
/// lobby — genkendt på positiv tilstedeværelse af status 'lobby', så
/// felterne aldrig bærer et tal, der er meningsløst for et spil i gang.
LobbyNeed? lobbyNeedFromDoc(Map<String, dynamic> d, String uid) {
  if ((d['status'] as String? ?? 'lobby') != 'lobby') return null;
  final List<dynamic> uids = (d['uids'] as List?) ?? const <dynamic>[];
  final List<dynamic> aiSeats = (d['aiSeats'] as List?) ?? const <dynamic>[];
  final Map<String, dynamic> ready = d['ready'] is Map
      ? Map<String, dynamic>.from(d['ready'] as Map)
      : <String, dynamic>{};
  // Sidder jeg overhovedet med? Ellers er det en invitation.
  if (!uids.contains(uid)) return LobbyNeed.invitation;
  final bool canStart =
      lobbyCanStart(uids, aiSeats, ready, variant: lobbyVariantFromDoc(d));
  if (canStart && d['hostUid'] == uid) return LobbyNeed.canStart;
  // Rækkefølgen her er ikke tilfældig: canStart kræver at ALLE mennesker er
  // klar — mig selv iberegnet — så "jeg er ikke klar" og "kan startes" kan
  // aldrig gælde samtidig.
  if (ready['$uid'] != true) return LobbyNeed.notReady;
  if (canStart) return LobbyNeed.hostToStart;
  return LobbyNeed.waiting;
}

/// Datoen på en arkiv-række: "6. sep." — eller "ca. 14. aug.", når vi kun
/// kender spillets oprettelse.
///
/// "ca." er ikke pynt. Uden det står en oprettelsesdato som en
/// afslutningsdato, og det sker i to virkelige tilfælde: spil fra før
/// `finishedAt` blev skrevet (26. aug. 2026), og de sekunder hvor server-
/// tidsstemplet endnu ikke er landet i klientens eget snapshot.
String archiveRowDate(GameSummary g, DateTime now) {
  final int? ms = g.finishedAtMs;
  if (ms == null) return 'Ukendt dato';
  final String d = danishDate(ms, now);
  return g.finishedAtExactMs == null ? 'ca. $d' : d;
}

/// Perioden arkivet spænder over: "14. aug. – 6. sep.". Null når ingen af
/// spillene har en dato overhovedet.
///
/// Min/max regnes over de KENDTE datoer i stedet for at læse enderne af den
/// sorterede liste: ét dokument uden dato ligger sidst i sorteringen og ville
/// ellers slukke etiketten for alle de øvrige (QC-fund).
String? archivePeriodLabel(List<GameSummary> archive, DateTime now) {
  int? oldest;
  int? newest;
  bool oldestApprox = false;
  bool newestApprox = false;
  for (final GameSummary g in archive) {
    final int? ms = g.finishedAtMs;
    if (ms == null) continue;
    final bool approx = g.finishedAtExactMs == null;
    if (oldest == null || ms < oldest) {
      oldest = ms;
      oldestApprox = approx;
    }
    if (newest == null || ms > newest) {
      newest = ms;
      newestApprox = approx;
    }
  }
  if (oldest == null || newest == null) return null;
  // "ca." sættes ved PRÆCIS den ende, der er omtrentlig — ikke som ét fælles
  // forbehold foran hele perioden. Det er enderne, etiketten påstår noget om,
  // og et forbehold, der ikke siger HVAD der er usikkert, er ingen oplysning.
  return danishPeriod(oldest, newest, now,
      fromApprox: oldestApprox, toApprox: newestApprox);
}

/// Overskriften over arkivet: hvilken periode dækker den?
///
/// BRUGERØNSKET: "der må ikke længere stå alle afsluttet, men skal angives for
/// hvilken periode det er … enten at det er for de sidste 14 dage eller
/// præcist hvilken periode det drejer sig om."
///
/// Normalt er svaret VINDUET, ikke spændet: listen henter kun spil afsluttet
/// inden for [OnlineService.kMyGamesArchiveWindow], så "seneste 14 dage"
/// forklarer hvorfor der ikke står mere. Et spænd ("2.–6. sep.") beskriver
/// derimod kun, hvad man tilfældigvis fik spillet, og lader brugeren tro at
/// det er alt, hun nogensinde har spillet.
///
/// Men vinduet må kun påstås, når det HOLDER. Falder forespørgslen tilbage til
/// den ubundne udgave (det sammensatte indeks er ikke bygget endnu efter et
/// deploy), kommer der ældre spil med — og så skrives det præcise spænd i
/// stedet. Afgøres på DATA, ikke på hvilken forespørgsel vi tror der kørte.
///
/// [window] gives af kalderen sammen med [now], så antallet af dage står ét
/// sted (konstanten) og ikke som "14" i en tekststreng.
String archiveHeaderLabel(
    List<GameSummary> archive, DateTime now, Duration window) {
  final String? period = archivePeriodLabel(archive, now);
  if (period == null) return 'Afsluttede spil';
  final int cutoff = now.subtract(window).millisecondsSinceEpoch;
  final bool allWithinWindow = archive.every(
      (GameSummary g) => g.finishedAtMs == null || g.finishedAtMs! >= cutoff);
  if (allWithinWindow) {
    return 'Afsluttede spil · seneste ${window.inDays} dage';
  }
  return 'Afsluttede spil · $period';
}

/// Knappen under de nyeste: "Vis 3 ældre".
///
/// Ordet "alle" er væk efter brugerens ønske — og teksten svarer nu på det,
/// man faktisk spørger om før trykket: hvor meget mere er der? Perioden står i
/// overskriften, så knappen behøver ikke gentage en dato.
/// "ældre" bøjes ikke i tal på dansk, så der er ingen ental/flertal-gren at
/// tage fejl af: "Vis 1 ældre spil", "Vis 3 ældre spil". Og "spil" skal med —
/// "Vis 3 ældre" læner sig helt på at stå lige under en liste (QC-fund).
String archiveMoreLabel(int hidden) => 'Vis $hidden ældre spil';

/// Hvor mange afsluttede spil der vises, før man folder ud.
const int kArchivePreview = 5;

/// Udsnittet af arkivet, der vises lige nu.
///
/// Afkortningen lå før som `archiveAll.take(_kArchivePreview)` inde i
/// skærmens build og var derfor HELT udækket — det blev synligt, da den døde
/// `archiveOf(limit:)` blev fjernet og Test Manager ledte efter, hvad dens
/// test egentlig dækkede. Som ren funktion kan den mutationstestes.
List<GameSummary> archivePreview(List<GameSummary> all,
        {required bool showAll, int limit = kArchivePreview}) =>
    showAll ? all : all.take(limit).toList();

/// Lobbyerne på "Mine spil", mest presserende først.
///
/// Samme to principper som [playingSorted]: rangklassen først, derefter
/// længst ventende (her: ældst oprettet), og til sidst en entydig tie-break
/// på koden, fordi Darts sort ikke er stabil og listen bygges om hvert halve
/// minut af ventetællerens ur.
List<GameSummary> lobbiesSorted(List<GameSummary> all) {
  final List<GameSummary> out =
      all.where((GameSummary g) => g.isLobby).toList();
  out.sort((GameSummary a, GameSummary b) {
    final int byNeed = (a.lobbyNeed ?? LobbyNeed.waiting)
        .index
        .compareTo((b.lobbyNeed ?? LobbyNeed.waiting).index);
    if (byNeed != 0) return byNeed;
    // Ukendt oprettelsestid håndteres EKSPLICIT — ingen sentinel-værdi. Se
    // den lange forklaring i playingSorted: på web regnes `1 << 62` i 32 bit.
    // Her betyder null desuden noget ANDET end i playingSorted: `createdAt`
    // er et serverTimestamp, så værtens eget lokale snapshot har feltet tomt
    // i det sekund, før serveren svarer. Et doc uden stempel er altså det
    // NYESTE — og nyest hører sidst, når vi sorterer ældste først. Rækken
    // hopper derfor ikke, når stemplet lander: den lå allerede, hvor den
    // skulle.
    final int? am = a.createdAtMs;
    final int? bm = b.createdAtMs;
    if (am == null || bm == null) {
      if (am != bm) return am == null ? 1 : -1; // ukendt = nyest = sidst
    } else if (am != bm) {
      return am.compareTo(bm); // ældst oprettet = længst ventet = øverst
    }
    return a.code.compareTo(b.code);
  });
  return out;
}

/// Teksten på en lobby-række, når den ikke er en grøn chip. Null betyder
/// "brug chippen" — de to klasser hvor man kan handle NU.
///
/// Ren funktion med vilje: den lå før inde i skærmens `_gameTile`, hvor den
/// var utestbar (den første linje dér kalder FirebaseAuth), og netop dét lod
/// en fejl slippe igennem — se prioriteringen nedenfor.
///
/// [age] hægtes IKKE på her; kalderen føjer den til. Så kan teksten
/// efterprøves for sig, og chippen kan bære tiden i sin trailing i stedet for
/// midt i en sætning.
String? lobbyStatusText(GameSummary g, {required bool iAmHost}) {
  final LobbyNeed need = g.lobbyNeed ?? LobbyNeed.waiting;
  if (need == LobbyNeed.canStart || need == LobbyNeed.notReady) return null;
  if (need == LobbyNeed.hostToStart) {
    return 'Venter på at ${g.hostName} starter';
  }
  if (need == LobbyNeed.invitation) {
    // Samme ord som det grønne banner på forsiden, så de to overflader kendes
    // som samme sag — og afsenderen NAVNGIVES: det er dét, der gør en
    // invitation til en beslutning.
    //
    // Er der ingen ledig plads, er der ingen knap at trykke på inde i lobbyen
    // ('Tag plads' kræver en fri, ikke-AI plads). Sig det på rækken frem for
    // at sende folk ind i en blindgyde. NAVNGIVET, IKKE LØST: at en inviteret
    // kan overtage en computer-plads er en selvstændig opgave.
    return g.openSeats > 0
        ? '${g.hostName} inviterede dig'
        : 'Inviteret · lobbyen er fuld';
  }
  // En tiltrådt spiller, der mangler at melde sig klar, VINDER over tomme
  // pladser — og rækkefølgen her er hele pointen (QC-fund):
  //
  // De to tilstande udelukker ikke hinanden. "Vært klar + Bo tiltrådt men
  // ikke klar + to tomme pladser" er normaltilstanden lige efter nogen
  // joiner (joinGame sætter udtrykkeligt ready.$uid = false). Blev de tomme
  // pladser nævnt først, sagde rækken "Mangler 2 spillere — eller fyld med
  // computer": den fortav det, der FAKTISK blokerer, og gav et råd, der
  // beviseligt ikke virker — AI-pladser hæver `filled`, men `allHumansReady`
  // er stadig falsk, så længe Bo ikke er klar. Værten ville følge rådet og se
  // ingenting ske.
  if (g.notReadyCount == 1 && g.waitingForName != null) {
    // Én, man kan skrive til. Det er det handlingsanvisende.
    return 'Venter på at ${g.waitingForName} er klar';
  }
  if (g.notReadyCount > 1) {
    return 'Venter på at ${g.notReadyCount} spillere melder klar';
  }
  if (g.openSeats > 0) {
    // Herunder er ingen tiltrådt uklar, så det ER kun pladser der mangler —
    // og dér virker computer-rådet faktisk: med alle klar gør en AI-plads
    // `filled >= 2` opfyldt, og spillet kan startes.
    //
    // Værten "venter" ikke: værten kan handle. Gæsten kan kun se tallet.
    return iAmHost
        ? 'Invitér nogen, eller fyld med computer'
        : 'Mangler ${g.openSeats} ${g.openSeats == 1 ? 'spiller' : 'spillere'}';
  }
  // Alle pladser fyldt og ingen uklar ville betyde canStart — så hertil når
  // man ikke i praksis. Står som et ærligt fald tilbage, ikke som en påstand.
  return 'Venter på at alle er klar';
}

/// "ventet 3 timer" — datid, og om SPILLET, ikke om personen.
///
/// "venter i 3 timer" ville på dansk læses som resttid ("jeg venter tre timer
/// endnu"), og "Carin har ikke spillet i 3 timer" flytter fra faktum til
/// person. Tælleren er til for at man kan drille hinanden med at være længe om
/// at bestemme sig — så den skal beskrive brættet, ikke dømme spilleren.
String waitedLabel(Duration d) => 'ventet ${durationLabel(d)}';

/// "oprettet for 3 dage siden" — om en LOBBY, der aldrig har haft et træk.
///
/// Bevidst ikke "ventet 3 dage": en lobby har ingen `lastActionAt` (feltet
/// skrives først ved start og ved hvert træk), så tallet kan kun komme fra
/// `createdAt` — og `createdAt` rykker sig IKKE, når nogen tiltræder eller
/// melder sig klar. Ordet "ventet" ville derfor betyde to forskellige ting på
/// den samme skærm, 40 pixels fra hinanden: "siden sidste træk" på en
/// igangværende række og "siden oprettelsen" på en lobby-række. Etiketten
/// siger i stedet præcis dét, tallet er (QC-fund).
String createdLabel(Duration d) => 'oprettet for ${durationLabel(d)} siden';

/// "3 dage" / "2 timer" / "42 min" / "under 1 min".
///
/// ÉT formateringssted for begge etiketter ovenfor: to kopier kunne drive fra
/// hinanden, og så ville den ene kunne ændres uden at nogen test blev rød.
String durationLabel(Duration d) {
  final int days = d.inDays;
  if (days >= 1) return '$days ${days == 1 ? 'dag' : 'dage'}';
  final int hours = d.inHours;
  if (hours >= 1) return '$hours ${hours == 1 ? 'time' : 'timer'}';
  final int mins = d.inMinutes;
  if (mins >= 1) return '$mins min';
  return 'under 1 min';
}

/// Hvor længe "Mine spil"-lytteren lever, efter at skærmen er lukket — og hvor
/// længe et spil skal have været åbent ovenpå, før den sættes på pause (#96).
const Duration kMyGamesKeepAlive = Duration(minutes: 2);

/// Hvor ofte en aktiv klient opdaterer sit "presence"-stempel. Bruges kun til
/// (a) "online"-markøren pr. sæde i UI'en og (b) AI-overtagelse efter
/// [kAiTakeoverTimeout]. Serveren bruger desuden stemplet til at springe
/// byttefase-push over for dem, der sidder i spillet (PRESENT_WINDOW_MS i
/// functions/game_turn.js); "din tur"-push sendes altid, og dér MÅLES presence
/// kun. Tre udeblevne heartbeats er margin nok før AI-overtagelse
/// (forbrugs-fund #19/#50).
const Duration kPresenceInterval = Duration(seconds: 12);

/// Heuristisk AI til at drive computer-pladser fra værtens enhed.
final HeuristicAi onlineAi = HeuristicAi();

class OnlineService {
  OnlineService({FirebaseFirestore? db}) : _dbOverride = db;

  /// Kun sat i test.
  final FirebaseFirestore? _dbOverride;

  FirebaseAuth get _auth => FirebaseAuth.instance;
  FirebaseFirestore get _db => _dbOverride ?? firestore;

  CollectionReference<Map<String, dynamic>> get _games => _db.collection('games');
  CollectionReference<Map<String, dynamic>> get _users => _db.collection('users');

  Stream<User?> authChanges() => _auth.authStateChanges();
  User? get currentUser => _auth.currentUser;
  String? get uid => currentUser?.uid;

  // -------------------------------------------------------------------------
  // Auth + profil
  // -------------------------------------------------------------------------

  Future<void> signUp(String email, String password, String displayName) async {
    final cred = await _auth.createUserWithEmailAndPassword(
        email: email.trim(), password: password);
    final user = cred.user!;
    try {
      await user.updateDisplayName(displayName.trim());
      await _writeProfile(user.uid, displayName: displayName.trim());
      // Sørg for at de søgbare felter også er sat på den nye bruger.
      try {
        await FriendsService().ensureUserDoc();
      } catch (_) {}
    } catch (e) {
      // Profilen kunne ikke skrives — slet auth-brugeren igen, så samme
      // email kan bruges til at prøve igen (i stedet for at sidde fast i
      // "email already in use" uden profil).
      try {
        await user.delete();
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> signIn(String email, String password) async {
    final cred = await _auth.signInWithEmailAndPassword(
        email: email.trim(), password: password);
    // Backfill profil hvis den mangler (fx hvis en tidligere signup fejlede
    // efter Auth blev oprettet, eller hvis brugeren blev oprettet i konsollen).
    await _ensureProfile(cred.user!);
  }

  Future<UserCredential> signInWithGoogleViaPopup() async {
    final provider = GoogleAuthProvider();
    final cred = await _auth.signInWithPopup(provider);
    await _ensureProfile(cred.user!);
    return cred;
  }

  Future<void> signOut() => _auth.signOut();

  Future<void> _ensureProfile(User user) async {
    final doc = await _users.doc(user.uid).get();
    if (!doc.exists) {
      final email = user.email ?? '';
      final name = (user.displayName ?? '').isNotEmpty
          ? user.displayName!
          : (email.isNotEmpty ? email.split('@').first : 'Spiller');
      await _writeProfile(user.uid, displayName: name);
    }
    // Sørg også for at de søgbare felter (email, displayNameLower osv.) er
    // friske, så venne-søgning kan finde brugeren. Fejler stille.
    try {
      await FriendsService().ensureUserDoc();
    } catch (_) {
      // Ignorér — login må ikke fejle pga. dette skriv.
    }
  }

  Future<void> _writeProfile(String uid,
      {required String displayName}) async {
    await _users.doc(uid).set(<String, dynamic>{
      'displayName': displayName,
      'displayNameLower': displayName.toLowerCase(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  /// Opdater brugerens visningsnavn og/eller avatar. Skriver til user-doc'et
  /// (kun ejeren må, jf. Firestore-reglerne) og synkroniserer Auth-displayName
  /// så navnet også slår igennem hvor vi læser fra Auth.
  Future<void> updateProfile({String? displayName, String? avatar}) async {
    final u = _auth.currentUser;
    if (u == null) return;
    final Map<String, dynamic> data = <String, dynamic>{
      'updatedAt': FieldValue.serverTimestamp(),
    };
    final String? name = displayName?.trim();
    if (name != null && name.isNotEmpty) {
      data['displayName'] = name;
      data['displayNameLower'] = name.toLowerCase();
      await u.updateDisplayName(name);
    }
    if (avatar != null) data['avatar'] = avatar;
    await _users.doc(u.uid).set(data, SetOptions(merge: true));
  }

  /// Live-stream af den aktuelle brugers profil (navn + avatar).
  Stream<({String displayName, String? avatar})> myProfileStream() {
    final u = _auth.currentUser;
    if (u == null) {
      return Stream<({String displayName, String? avatar})>.value(
          (displayName: 'Spiller', avatar: null));
    }
    return _users.doc(u.uid).snapshots().map((s) {
      final d = s.data() ?? const <String, dynamic>{};
      final name = (d['displayName'] as String?) ??
          (u.displayName ?? '').trim();
      return (
        displayName: name.isEmpty ? 'Spiller' : name,
        avatar: d['avatar'] as String?,
      );
    });
  }

  Future<String> myDisplayName() async {
    final u = _auth.currentUser;
    if (u == null) return 'Spiller';
    if ((u.displayName ?? '').isNotEmpty) return u.displayName!;
    final doc = await _users.doc(u.uid).get();
    return (doc.data()?['displayName'] as String?) ?? 'Spiller';
  }

  Future<String?> myAvatar() async {
    final u = _auth.currentUser;
    if (u == null) return null;
    final doc = await _users.doc(u.uid).get();
    return doc.data()?['avatar'] as String?;
  }

  /// Slå en oprettet spiller op via email. Returnerer {uid, displayName}.
  Future<Map<String, String>?> findUserByEmail(String email) async {
    final UserRef? u = await FriendsService().findByEmail(email);
    return u == null
        ? null
        : <String, String>{'uid': u.uid, 'displayName': u.displayName};
  }

  // -------------------------------------------------------------------------
  // Spil: opret / invitér / join / start
  // -------------------------------------------------------------------------

  /// Standard-paletten (rød, blå, grøn, gul).
  static const List<int> kPalette = kLobbyPalette;

  /// Farverne på de fire pladser, med værtens [hostColor] på plads 0.
  ///
  /// Rækkefølgen er en ROTATION af paletten — aldrig en indsættelse. Makkerne
  /// sidder diagonalt (plads 0+2 og 1+3), og kun en rotation bevarer de par,
  /// spillerne kender fra bordet: rød+grøn og blå+gul. Skubbede man i stedet
  /// værtens farve forrest og fyldte resten på i palet-rækkefølge (som før),
  /// fik en vært med blå pladserne [blå, rød, grøn, gul] → makkerne blev
  /// blå+grøn og rød+gul. Det sker i praksis ved REVANCHE, hvor værten
  /// beholder sin farve fra forrige parti.
  ///
  /// Er [hostColor] ikke en af paletten (fx en fremtidig fri farvevælger),
  /// overtager den plads 0's rolle, og de tre øvrige følger paletten — så det
  /// andet par (blå+gul) stadig holder sammen. Resultatet er altid fire
  /// FORSKELLIGE farver (en vært med blå gav før to blå ved revanche).
  static List<int> seatColors(int hostColor) {
    final int i = kPalette.indexOf(hostColor);
    if (i < 0) {
      return <int>[hostColor, kPalette[1], kPalette[2], kPalette[3]];
    }
    return <int>[for (int k = 0; k < 4; k++) kPalette[(i + k) % 4]];
  }

  Future<String> createGame({
    required int colorValue,
    required CardRules rules,
    int aiLevel = kAiLevelDefault,
  }) async {
    final uid = _auth.currentUser!.uid;
    final name = await myDisplayName();
    final code = newGameCode();
    // Læs den autoritative kort-konfiguration direkte fra Firestore i stedet
    // for at stole på den lokale [cardRulesProvider]. Provideren starter med
    // defaults og loader async, så hvis værten opretter et spil før loaden er
    // færdig, ville defaults blive gemt i spil-dokumentet — bug rapporteret
    // hvor en 8 ikke kunne rykke ud og en 7 ikke kunne deles selv om admin-
    // konfigurationen tilsagde det modsatte. Det globale doc i config/
    // cardRules er kilden til sandheden; vi falder tilbage til [rules] hvis
    // doc'et ikke findes eller fejler.
    CardRules effective = rules;
    // Admins variant-regler (variants-mappet) kopieres MED over i lobby-doc'et,
    // så startGameFromLobby kan opløse variantens kort af doc'et alene — også
    // hvis værten skifter variant i lobbyen efter oprettelsen. Fejler read'et,
    // skrives feltet ikke, og starten falder til variantens kode-seed (fx
    // Hopsakortet) — acceptabelt og navngivet.
    Map<String, dynamic>? variantsRaw;
    try {
      final snap = await firestore.collection('config').doc('cardRules').get();
      final data = snap.data();
      final remote = data?['rules'];
      if (remote is Map) {
        effective = CardRules.fromJson(Map<String, dynamic>.from(remote));
      }
      final vr = data?['variants'];
      if (vr is Map) {
        variantsRaw = Map<String, dynamic>.from(vr);
      }
    } catch (_) {
      // Tabt netværk / regel-fejl: behold værtens lokale rules som fallback.
    }
    await _games.doc(code).set(<String, dynamic>{
      'status': 'lobby',
      'hostUid': uid,
      'hostName': name,
      'names': <String>[name, 'Åben', 'Åben', 'Åben'],
      // Pladsernes farver: en ROTATION af paletten med værtens farve på
      // plads 0 — se seatColors (den bevarer makkerparrene rød+grøn og
      // blå+gul, som en indsættelse brød ved revanche).
      'colors': seatColors(colorValue),
      'uids': <String?>[uid, null, null, null],
      // Pladser markeret som AI fra lobbyen (true = computer-spiller).
      'aiSeats': <bool>[false, false, false, false],
      'invitedUids': <String>[],
      'members': <String>[uid],
      // Klar-markering pr. uid i lobbyen (vært tæller altid som klar).
      'ready': <String, dynamic>{uid: true},
      // Presence (heartbeat) ligger nu i subcollection games/{code}/presence,
      // ikke i selve doc'et — se heartbeat(). Værtens første stempel skrives af
      // lobby-skærmens heartbeat ved åbning.
      'cardRules': effective.toJson(),
      // Admins variant-regler/tekster (kopi af config-doc'ets variants-map),
      // så variantens kort kan opløses offline ved start. Udeladt hvis
      // config-read'et fejlede — så gælder kode-seedet.
      if (variantsRaw != null) 'cardRulesVariants': variantsRaw,
      // Valgt variant (default klassisk). Værten kan ændre den i lobbyen via
      // setVariant; startGameFromLobby resolver den defensivt (ukendt → klassisk).
      'variantId': classicVariant.id,
      // Spillerens valgte AI-sværhedsgrad (0=Begynder,1=Normal,2=Skarp).
      // Parametrene bag graderne sættes af admin (config/ai).
      'aiLevel': aiLevel,
      'seq': 0,
      'log': <dynamic>[],
      'createdAt': FieldValue.serverTimestamp(),
    });
    return code;
  }

  Future<void> invite(String code, String invitedUid) async {
    await _games.doc(code).update(<String, dynamic>{
      'invitedUids': FieldValue.arrayUnion(<String>[invitedUid]),
      'members': FieldValue.arrayUnion(<String>[invitedUid]),
    });
  }

  /// Revanche: opret et NYT spil med de samme menneskelige deltagere som
  /// [oldCode]. Kalderen (mig) bliver vært; de andre menneskelige spillere
  /// inviteres (så de får det i deres "Mine spil" + evt. push). Returnerer
  /// den nye spil-kode. AI-pladser genskabes ikke — de fyldes fra lobbyen.
  Future<String> createRematch(String oldCode) async {
    final me = _auth.currentUser;
    if (me == null) throw 'Du er ikke logget ind';
    final old = await _games.doc(oldCode).get();
    final d = old.data() ?? const <String, dynamic>{};
    final oldUids = (d['uids'] as List?)?.cast<dynamic>() ?? const <dynamic>[];
    final oldColors =
        (d['colors'] as List?)?.map((e) => (e as num).toInt()).toList() ??
            <int>[0xFFE53935, 0xFF1E88E5, 0xFF43A047, 0xFFFDD835];
    final rulesMap = d['cardRules'];
    final rules = rulesMap is Map
        ? CardRules.fromJson(Map<String, dynamic>.from(rulesMap))
        : CardRules.defaults();

    // Min farve fra det gamle spil (fallback: første i paletten).
    int myColor = oldColors.isNotEmpty ? oldColors.first : 0xFFE53935;
    for (int i = 0; i < oldUids.length; i++) {
      if (oldUids[i] == me.uid && i < oldColors.length) myColor = oldColors[i];
    }

    final int oldAiLevel = (d['aiLevel'] as num?)?.toInt() ?? kAiLevelDefault;
    final code = await createGame(
        colorValue: myColor, rules: rules, aiLevel: oldAiLevel);

    // Bevar variant fra det gamle spil (en revanche af et 25 år-spil er 25
    // år; en custom forbliver den custom). Entryen tages med fra det GAMLE
    // docs kopi, så revanchen også virker for en variant der siden er
    // arkiveret/ændret. Skævt felt → klassisk.
    final String? oldVid =
        d['variantId'] is String ? d['variantId'] as String : null;
    if (oldVid != null && oldVid != classicVariant.id) {
      try {
        final dynamic oldCopy = d['cardRulesVariants'];
        final dynamic oldEntry = oldCopy is Map ? oldCopy[oldVid] : null;
        await setVariant(code, oldVid,
            entry: oldEntry is Map
                ? Map<String, dynamic>.from(oldEntry)
                : null);
      } catch (_) {
        // En fejlet variant-kopiering må ikke forhindre revanchen (falder til
        // klassisk, som createGame allerede har sat).
      }
    }

    // Invitér de øvrige menneskelige spillere fra det gamle spil.
    final friends = FriendsService();
    // Én invitation pr. SPILLER: i Duo står modstanderen på to pladser.
    for (final u in oldUids.toSet()) {
      if (u == null || u == me.uid) continue;
      try {
        await invite(code, u as String);
        await friends.sendGameInvite(u, code);
      } catch (_) {
        // Én fejlet invitation må ikke forhindre revanchen.
      }
    }
    return code;
  }

  Future<void> joinGame({
    required String code,
    required int seat,
    required int colorValue,
  }) async {
    final uid = _auth.currentUser!.uid;
    final name = await myDisplayName();
    await _db.runTransaction((tx) async {
      final ref = _games.doc(code);
      final snap = await tx.get(ref);
      if (!snap.exists) throw 'Spillet findes ikke';
      final d = snap.data()!;
      // Pladsskift, AI-ophævelse og Duo-spejlet ligger i LobbySeats.join —
      // ét sted, testet uden Firestore. Kaster LobbyError med en tekst til
      // brugeren (fx Duos spejl-plads eller en taget plads).
      final LobbySeats seats = LobbySeats.fromDoc(d)
          .join(lobbyVariantFromDoc(d), seat, uid, name, colorValue);
      tx.update(ref, <String, dynamic>{
        ...seats.toUpdate(),
        'members': FieldValue.arrayUnion(<String>[uid]),
        'ready.$uid': false,
      });
    });
    // Skriv et presence-stempel med det samme (subcollection), så pladsen
    // straks ser "online" ud hos de andre — uden at røre spil-doc'et.
    await heartbeat(code);
  }

  Stream<DocumentSnapshot<Map<String, dynamic>>> watch(String code) =>
      _games.doc(code).snapshots();

  /// Tving web-SDK'en til at droppe en (evt. død) forbindelse og genoprette den
  /// STRAKS. Efter appen har været i baggrunden (fx åbnet fra en notifikation)
  /// kan Firestores WebChannel være død, og SDK'en bruger ellers 30-60s på selv
  /// at opdage det — imens leverer lytterne kun den cachede (frosne) state. Et
  /// disable+enable-toggle river den døde forbindelse ned og henter frisk
  /// server-state igen med det samme. Fejler stille (offline er ikke kritisk).
  bool _reconnecting = false;
  Future<void> reconnect() async {
    // Reentrancy-værn: to overlappende disable/enable-par kunne i uheldig
    // rækkefølge efterlade instansen disabled. onlineServiceProvider er en
    // cachet single-instans, så dette flag er en effektiv lås.
    if (_reconnecting) return;
    _reconnecting = true;
    try {
      await _db.disableNetwork();
      await _db.enableNetwork();
    } catch (_) {
    } finally {
      _reconnecting = false;
    }
  }

  /// Live-stream af presence for et spil (uid → ms). Læser subcollection
  /// `games/{code}/presence`. Se [presenceStreamProvider].
  Stream<Map<String, int>> presenceStream(String code) {
    return _games.doc(code).collection('presence').snapshots().map((snap) {
      final out = <String, int>{};
      for (final doc in snap.docs) {
        final ts = doc.data()['t'];
        if (ts is Timestamp) out[doc.id] = ts.millisecondsSinceEpoch;
      }
      return out;
    });
  }

  /// Byg en [GameSummary] ud fra spil-dokumentet, inkl. hvis tur det er (for
  /// igangværende spil) set fra [uid]'s perspektiv.
  /// Byg en [GameSummary] ud fra spil-dokumentet, inkl. hvis tur det er (for
  /// igangværende spil) set fra [uid]'s perspektiv. Selve udledningen ligger
  /// i den top-level [gameSummaryFromDoc], så den kan testes uden Firebase.
  GameSummary _summaryFromDoc(String id, Map<String, dynamic> d, String uid) =>
      gameSummaryFromDoc(id, d, uid);

  /// Firestore-tidsstempel (eller rå int) → epoch-ms. Samme klampning som
  /// stats-laget bruger; null når feltet mangler.


  /// Spil hvor [uid] er medlem. Kaldes med et bekræftet uid fra
  /// [myGamesProvider], der venter på login før abonnementet startes.
  ///
  /// Selv efter login kan Firestore i et kort øjeblik afvise det aller-første
  /// snapshot med `permission-denied`, hvis auth-token'et endnu ikke er
  /// propageret til lytteren. Da et fejlet snapshot-listen ellers terminerer
  /// strømmen (og fejlen bliver hængende på skærmen), prøver vi et par gange
  /// igen med kort pause, før en ægte fejl får lov at boble op.
  Stream<List<GameSummary>> myGamesFor(String uid) => resilientStream(
        bounded: () => _myGamesBounded(uid),
        unbounded: () => _myGamesUnbounded(uid),
      );

  /// Hvor langt tilbage AFSLUTTEDE spil vises i "Mine spil"-arkivet.
  /// Aktive spil (lobby/playing) er uberørt — de er i forvejen få og
  /// selv-begrænsede i tid. Uden dette loft henter/genabonnerer forespørgslen
  /// på ALLE spil en bruger nogensinde har afsluttet, hver gang appen åbnes
  /// (forbrugs-fund #18/#52).
  static const Duration kMyGamesArchiveWindow = Duration(days: 14);

  /// To simple forespørgsler slået sammen client-side, i stedet for én stor
  /// ubundet forespørgsel: (a) aktive spil, uanset alder, og (b) afsluttede
  /// spil inden for [kMyGamesArchiveWindow]. Kræver et sammensat indeks pr.
  /// forespørgsel (se firestore.indexes.json) — `myGamesFor` falder tilbage
  /// til [_myGamesUnbounded], hvis et indeks endnu ikke er klart.
  ///
  /// NAVNGIVET FORUDSÆTNING (QC-fund ved commit cb1286f): Firestores
  /// range-filter på `finishedAt` matcher kun dokumenter hvor feltet
  /// FINDES. `finishedAt` blev først indført 2026-08-21 (commit 2cf06df) —
  /// et `status: 'over'`-spil fra FØR den dato uden feltet er derfor
  /// usynligt for BEGGE forespørgsler herunder (hverken aktivt eller inden
  /// for arkiv-vinduet) og forsvinder stille fra "Mine spil". Alle
  /// nuværende skrive-stier sætter status+finishedAt atomart sammen, så
  /// INGEN NY skrivning kan skabe hullet — kun spil afsluttet før 21/8 er
  /// ramt. Engangs-oprydning: `functions/scripts/backfill_finished_at.js`
  /// (dry-run som default, kræver produktions-adgang, IKKE kørt endnu).
  Stream<List<GameSummary>> _myGamesBounded(String uid) {
    final Timestamp cutoff = Timestamp.fromDate(
        DateTime.now().toUtc().subtract(kMyGamesArchiveWindow));
    final Query<Map<String, dynamic>> activeQuery = _games
        .where('members', arrayContains: uid)
        .where('status', whereIn: <String>['lobby', 'playing']);
    final Stream<QuerySnapshot<Map<String, dynamic>>> recentlyOverStream =
        _games
            .where('members', arrayContains: uid)
            .where('status', isEqualTo: 'over')
            .where('finishedAt', isGreaterThanOrEqualTo: cutoff)
            .snapshots();

    final controller = StreamController<List<GameSummary>>();
    QuerySnapshot<Map<String, dynamic>>? active;
    QuerySnapshot<Map<String, dynamic>>? recentlyOver;
    void emit() {
      // Vent på begge sider, så listen ikke først vises ufuldstændig.
      if (active == null || recentlyOver == null) return;
      controller.add(combineMyGames(
        <GameSummary>[
          for (final d in active!.docs) _summaryFromDoc(d.id, d.data(), uid),
        ],
        <GameSummary>[
          for (final d in recentlyOver!.docs)
            _summaryFromDoc(d.id, d.data(), uid),
        ],
      ));
    }

    // Mens et spil er åbent ovenpå listen, ville hvert træk ellers blive
    // leveret to gange: til spilskærmen og hertil (#96). De afsluttede spil
    // ændrer sig ikke undervejs og behøver ingen pause.
    final subA = pausableStream(activeQuery.snapshots,
            paused: gameIsOpen, grace: kMyGamesKeepAlive)
        .listen((s) {
      active = s;
      emit();
    }, onError: controller.addError);
    final subB = recentlyOverStream.listen((s) {
      recentlyOver = s;
      emit();
    }, onError: controller.addError);
    controller.onCancel = () {
      unawaited(subA.cancel());
      unawaited(subB.cancel());
    };
    return controller.stream;
  }

  /// Den oprindelige, ubundne forespørgsel — kun brugt som fallback mens et
  /// nyt sammensat indeks bygger færdigt (se `myGamesFor`).
  Stream<List<GameSummary>> _myGamesUnbounded(String uid) => _games
      .where('members', arrayContains: uid)
      .snapshots()
      .map((q) =>
          q.docs.map((d) => _summaryFromDoc(d.id, d.data(), uid)).toList());

  Future<void> start(String code) => startGameFromLobby(code);

  /// Start spillet fra lobbyen. Tomme pladser (uden uid) bliver automatisk
  /// computer-spillere. Bagudkompatibel med eksisterende kald af [start].
  Future<void> startGameFromLobby(String code) async {
    final ref = _games.doc(code);
    // En transaktion: state bygges af de pladser, der står i doc'et i SAMME
    // øjeblik, som status skifter. Læst uden (som før) kunne en samtidig
    // pladsændring give et spil, hvor state og uids er uenige om, hvem der
    // sidder hvor (security-fund på Duo online).
    await _db.runTransaction((tx) async {
    final snap = await tx.get(ref);
    if (!snap.exists) throw 'Spillet findes ikke';
    final d = snap.data()!;
    if (d['status'] == 'playing' || d['status'] == 'over') {
      // Allerede startet — undgå at nulstille et igangværende spil.
      return;
    }
    final names = (d['names'] as List).map((e) => e as String).toList();
    final colors = (d['colors'] as List).map((e) => (e as num).toInt()).toList();
    final uids = d['uids'] as List;
    final rules =
        CardRules.fromJson(Map<String, dynamic>.from(d['cardRules'] as Map));
    // Materialisér varianten fra doc'ets EGEN cardRulesVariants-kopi
    // (variantFromRaw): en custom variant bevarer sit id ind i state (og
    // dermed 'vid' → statistik-attributionen) og får navn/tema med. Skævt
    // felt fra en fjendtlig deltager → klassisk; velformet-men-ukendt id →
    // klassisk-formet med id bevaret (spilbart, kun navn/farve mangler).
    final VariantConfig variant = lobbyVariantFromDoc(d);
    // Opløs spillets faktiske kortregler ÉN gang her: klassisk (doc'ets
    // cardRules) + variantens overrides (admin-gemte fra cardRulesVariants
    // vinder over kode-seedet; manglende/skævt felt → seed). _initialState
    // opløser ikke selv.
    final CardRules resolved = effectiveCardRules(
      variant,
      rules,
      stored: storedOverridesFor(d['cardRulesVariants'], variant.id),
    );
    final state = onlineInitialState(names, colors, uids, resolved, variant);
    tx.update(ref, <String, dynamic>{
      'status': 'playing',
      'state': gameStateToMap(state),
      'startedAt': FieldValue.serverTimestamp(),
      'lastActionAt': Timestamp.now(),
    });
    });
  }

  /// Marker (eller fjern) klar-status for den aktuelle bruger i lobbyen.
  Future<void> setReady(String code, bool ready) async {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return;
    await _games.doc(code).update(<String, dynamic>{
      'ready.$uid': ready,
    });
    // Presence opdateres separat (subcollection), så klar-markering og
    // heartbeat ikke er koblet sammen.
    await heartbeat(code);
  }

  /// Sæt AI-sværhedsgraden for spillet (vælges i lobbyen). Gemmes i doc'et og
  /// bruges når værtens klient driver AI-pladser.
  Future<void> setAiLevel(String code, int level) async {
    await _games.doc(code).update(<String, dynamic>{
      'aiLevel': level.clamp(0, kDefaultAiLevels.length - 1),
    });
  }

  /// Sæt spillets variant fra lobbyen (kun værten i UI'et). Indbyggede id'er
  /// skrives direkte; en CUSTOM variant skal have sit [entry] (config-doc'ets
  /// variants.{id}-værdi) med, som samtidig kopieres ind i doc'ets
  /// cardRulesVariants — kopien blev taget ved OPRETTELSEN, så en variant
  /// skabt/valgt senere ville ellers mangle navn/tema/regler for gæsterne og
  /// for startGameFromLobby (QC-fund). Vanformet id, eller ukendt id uden
  /// entry, klampes til klassisk, så doc'et aldrig får en variant der ikke
  /// kan resolves. startGameFromLobby læser feltet defensivt.
  ///
  /// NAVNGIVET HUL: kopien opdateres kun her (ved variant-VALG). Redigerer
  /// admin kortreglerne for en variant, der ALLEREDE er valgt i en åben
  /// lobby, slår ændringen ikke igennem i dét spil, før værten genvælger
  /// varianten (eller lobbyen genoprettes) — samme snapshot-semantik som
  /// klassisk cardRules, der også kopieres ved oprettelsen.
  Future<void> setVariant(String code, String variantId,
      {Map<String, dynamic>? entry}) async {
    final bool builtin =
        kAllVariants.any((VariantConfig v) => v.id == variantId);
    final bool valid =
        isWellFormedVariantId(variantId) && (builtin || entry != null);
    final String newId = valid ? variantId : classicVariant.id;
    // En transaktion: skiftet til/fra Duo flytter og spejler pladserne
    // (LobbySeats.switchVariant), og det skal ske på de pladser, der står i
    // doc'et NU — ikke på et snapshot fra før en gæst satte sig.
    await _db.runTransaction((tx) async {
      final ref = _games.doc(code);
      final snap = await tx.get(ref);
      if (!snap.exists) throw 'Spillet findes ikke';
      final d = snap.data()!;
      final VariantConfig from = lobbyVariantFromDoc(d);
      final Map<String, dynamic> after = <String, dynamic>{
        ...d,
        'variantId': newId,
        if (valid && entry != null)
          'cardRulesVariants': <String, dynamic>{
            ...(d['cardRulesVariants'] is Map
                ? Map<String, dynamic>.from(d['cardRulesVariants'] as Map)
                : <String, dynamic>{}),
            newId: entry,
          },
      };
      final VariantConfig to = lobbyVariantFromDoc(after);
      final LobbySeats seats = LobbySeats.fromDoc(d).switchVariant(from, to);
      tx.update(ref, <String, dynamic>{
        'variantId': newId,
        // Transaction.update tager kun streng-stier. Et prik-sti er sikkert
        // her: newId har bestået isWellFormedVariantId ([a-z0-9-], ingen
        // punktum) — ellers er det 'classic', og entry skrives ikke.
        if (valid && entry != null) 'cardRulesVariants.$newId': entry,
        ...seats.toUpdate(),
      });
    });
  }

  /// Værten markerer en åben plads til at blive en AI-spiller (eller fortryder).
  Future<void> fillSeatWithAi(String code, int seat, {bool ai = true}) async {
    await _db.runTransaction((tx) async {
      final ref = _games.doc(code);
      final snap = await tx.get(ref);
      if (!snap.exists) throw 'Spillet findes ikke';
      final d = snap.data()!;
      final LobbySeats seats =
          LobbySeats.fromDoc(d).fillAi(lobbyVariantFromDoc(d), seat, ai);
      tx.update(ref, <String, dynamic>{
        'aiSeats': seats.aiSeats,
        'names': seats.names,
      });
    });
  }

  /// Opdater brugerens tilstedeværelses-stempel (heartbeat). Fejler stille.
  ///
  /// Skriver til subcollection `games/{code}/presence/{uid}` — IKKE til selve
  /// spil-dokumentet. Så et heartbeat hvert [kPresenceInterval] pr. spiller trigger hverken
  /// `onGameTurn` (Cloud Function på `games/{code}`) eller et snapshot på
  /// spil-state'en. Det var den største kilde til unødige Cloud Function-
  /// invocations og rebuilds (forbrugs-fund #4).
  Future<void> heartbeat(String code) async {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return;
    try {
      await _games
          .doc(code)
          .collection('presence')
          .doc(uid)
          .set(<String, dynamic>{'t': Timestamp.now()});
    } catch (_) {}
  }

  /// Afgør om en menneskelig spiller på [seat] regnes som "væk" ud fra
  /// [presenceMs] (uid → ms, fra [presenceStream]). En spiller er væk hvis:
  ///  - der ikke er noget presence-stempel (aldrig set / lige koblet af), ELLER
  ///  - seneste presence er ældre end [kAiTakeoverTimeout].
  /// Bruges sammen med tids-siden-sidste-handling i UI-laget.
  static bool seatIsAway(List<dynamic> uids, Map<String, int> presenceMs,
      int seat) {
    if (seat >= uids.length) return false;
    final uid = uids[seat];
    if (uid == null) return true; // tom plads = AI
    final ms = presenceMs[uid];
    if (ms == null) return true;
    return DateTime.now().millisecondsSinceEpoch - ms >
        kAiTakeoverTimeout.inMilliseconds;
  }

  /// Hjælper til UI: tid siden sidste handling i spillet (eller null).
  ///
  /// Deler definition med ventetids-visningen i "Mine spil" — ÉN vagt, så en
  /// mutation i [waitedSince] gør BEGGE røde.
  ///
  /// Den må ALDRIG sammenligne med `startedAt`: `lastActionAt` skrives med
  /// klientens ur FØR netværksturen, mens `startedAt` sættes af serveren
  /// EFTER den, så "handling før start" er det normale udfald ved spilstart.
  /// En vagt på dét gjorde `since` null indtil første træk — og da
  /// overtagelsen kræver `since != null`, kunne et spil låse fast for evigt,
  /// hvis startspilleren forsvandt før sit første træk (QC-fund).
  static Duration? timeSinceLastAction(Map<String, dynamic> d) =>
      waitedSince(_tsMs(d['lastActionAt']), DateTime.now());

  /// Marker at den aktuelle bruger har set indlæg op til (eksklusivt) [count].
  Future<void> markSeen(String code, int count) async {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return;
    await _games.doc(code).update(<String, dynamic>{
      'seen.$uid': count,
    });
  }

  /// Slet et spil-dokument helt. Tilladt for værten eller en admin — Firestore-
  /// reglerne tjekker det. UI-laget viser kun knappen for relevante brugere.
  Future<void> deleteGame(String code) async {
    await _games.doc(code).delete();
  }

  /// Kør en handling på spillet i en transaktion (sikker mod samtidige skriv).
  /// En handling UDEN logindlæg (byttekort). Træk og pas går gennem
  /// [mutateLogged], så loggen kun får det, motoren faktisk udførte.
  Future<void> mutate(
    String code,
    void Function(GameEngine engine, GameState state) action,
  ) async {
    await _db.runTransaction((tx) async {
      final ref = _games.doc(code);
      final snap = await tx.get(ref);
      final d = snap.data()!;
      final state =
          gameStateFromMap(Map<String, dynamic>.from(d['state'] as Map));
      final wasOver = state.winningTeamIndex != null;
      final engine = GameEngine(state: state);
      action(engine, state);
      _writeAfterAction(tx, ref, d, state, wasOver, null);
    });
  }

  /// Et træk eller et pas, der LOGGES. [play] udfører handlingen på den
  /// friske state og returnerer logindlægget for det, motoren faktisk
  /// udførte (playMoveForLog / passHandForLog) — eller null, hvis motoren
  /// afviste den. Afvist = INTET skrives, hverken state eller log.
  ///
  /// Før skrev [mutate] klientens indsendte træk i loggen, også når motoren
  /// afviste det (forældet klient, samtidige tryk, et træk lige efter en
  /// AI-overtagelse), og ved et accepteret træk klientens version i stedet
  /// for motorens (forældede slag/brænd-oplysninger). Loggen og stillingen
  /// kom ud af trit, og "Mens du var væk"-brættet forsvandt (ejer-fund).
  /// Returnerer true, hvis handlingen blev udført.
  Future<bool> mutateLogged(
    String code,
    Map<String, dynamic>? Function(GameEngine engine) play,
  ) async {
    bool acted = false;
    await _db.runTransaction((tx) async {
      acted = false;
      final ref = _games.doc(code);
      final snap = await tx.get(ref);
      final d = snap.data()!;
      final state =
          gameStateFromMap(Map<String, dynamic>.from(d['state'] as Map));
      final wasOver = state.winningTeamIndex != null;
      final Map<String, dynamic>? entry = play(GameEngine(state: state));
      if (entry == null) return;
      _writeAfterAction(tx, ref, d, state, wasOver, entry);
      acted = true;
    });
    return acted;
  }

  void _writeAfterAction(
      Transaction tx,
      DocumentReference<Map<String, dynamic>> ref,
      Map<String, dynamic> d,
      GameState state,
      bool wasOver,
      Map<String, dynamic>? logEntry) {
    final upd = <String, dynamic>{
      'state': gameStateToMap(state),
      // Nulstil inaktivitets-timeren: der er netop sket en handling.
      'lastActionAt': Timestamp.now(),
    };
    if (state.winningTeamIndex != null) {
      upd['status'] = 'over';
      if (!wasOver) {
        upd['finishedAt'] = FieldValue.serverTimestamp();
        upd['winningTeamIndex'] = state.winningTeamIndex;
      }
    }
    if (logEntry != null) {
      // Tilføj klient-side timestamp (server-timestamp virker ikke inde i
      // array-elementer — vi accepterer mindre clock-skew for stats-formål).
      // Ingen dublet-sortering her: indlægget er et træk, motoren netop
      // UDFØRTE i denne transaktion, og en gentagen handling afviser motoren
      // selv. Det gamle værn kunne smide et ægte træk væk (to pas i hver sin
      // hånd; et identisk træk efter en ny kortgivning) — og så kom loggen
      // ud af trit med stillingen (QC-fund).
      final entry = Map<String, dynamic>.from(logEntry);
      entry['t'] = Timestamp.now();
      upd['log'] = FieldValue.arrayUnion(<dynamic>[entry]);
    }
    tx.update(ref, upd);
  }

  /// Lad en AI tage trækket for [seat] (en fraværende spiller). Hele
  /// beslutningen sker INDE i transaktionen ud fra den friske state, og der
  /// skrives KUN hvis det stadig er [seat]'s tur i play-fasen. Det betyder:
  ///  - intet bogus log-indlæg hvis spilleren selv nåede at handle, og
  ///  - sikker mod at to klienter skriver samme træk (transaktionen aborterer
  ///    for taberen ved samtidig skrivning).
  /// Returnerer true hvis et træk faktisk blev udført.
  Future<bool> aiTakeoverMove(String code, int seat,
      {AiParams params = kAiNormal}) async {
    return _aiSeatMoveInternal(code, seat, asTakeover: true, params: params);
  }

  /// Lad en AI tage trækket for en almindelig AI-plads. Lige som
  /// [aiTakeoverMove] foretages beslutningen INDE i transaktionen ud fra
  /// frisk state — så vi undgår den klassiske "stale move"-fejl hvor AI'en
  /// vælger et træk på baggrund af en gammel snapshot, og applyMoves
  /// runtime-guard afviser det fordi friske state har bevæget sig videre.
  Future<bool> aiSeatMove(String code, int seat,
      {AiParams params = kAiNormal}) async {
    return _aiSeatMoveInternal(code, seat, asTakeover: false, params: params);
  }

  Future<bool> _aiSeatMoveInternal(String code, int seat,
      {required bool asTakeover, AiParams params = kAiNormal}) async {
    bool acted = false;
    await _db.runTransaction((tx) async {
      acted = false;
      final ref = _games.doc(code);
      final snap = await tx.get(ref);
      final d = snap.data();
      if (d == null || d['state'] == null) return;
      final state =
          gameStateFromMap(Map<String, dynamic>.from(d['state'] as Map));
      if (state.winningTeamIndex != null) return;
      if (state.phase != GamePhase.play) return;
      if (state.currentPlayerIndex != seat) return;
      // AI-OVERTAGELSE af et menneske er kun tilladt i spil med mindst én
      // AI-plads. I et spil med 4 rigtige spillere er der ingen timeout —
      // værnet ligger her i transaktionen (ud over UI-tjekket), så selv en
      // gammel/stale klient ikke kan udløse en overtagelse.
      if (asTakeover && state.players.every((p) => p.isHuman)) return;

      final wasOver = state.winningTeamIndex != null;
      final engine = GameEngine(state: state);
      final Move? m = onlineAi.chooseMove(state, seat, params: params);
      // Samme vej som et menneskes træk: log kun det, motoren UDFØRTE.
      final Map<String, dynamic>? logEntry = m != null
          ? playMoveForLog(engine, seat, m)
          : passHandForLog(engine, seat);
      if (logEntry == null) return; // afvist: skriv intet
      final upd = <String, dynamic>{
        'state': gameStateToMap(state),
        'lastActionAt': Timestamp.now(),
      };
      if (state.winningTeamIndex != null && !wasOver) {
        upd['status'] = 'over';
        upd['finishedAt'] = FieldValue.serverTimestamp();
        upd['winningTeamIndex'] = state.winningTeamIndex;
      }
      final entry = Map<String, dynamic>.from(logEntry);
      if (asTakeover) {
        // Marker at trækket blev lavet af AI på vegne af en fraværende spiller.
        entry['ai'] = true;
      }
      // Ingen dublet-sortering: trækket er netop udført af motoren (se
      // _writeAfterAction).
      entry['t'] = Timestamp.now();
      upd['log'] = FieldValue.arrayUnion(<dynamic>[entry]);
      tx.update(ref, upd);
      acted = true;
    });
    return acted;
  }
}

/// Udfør [move] for [seat] og returnér logindlægget for det træk, motoren
/// faktisk UDFØRTE (med motorens slag/brænd-oplysninger) — eller null, hvis
/// motoren afviste det. Håndnummeret læses FØR trækket (et håndafsluttende
/// træk tæller handNumber op). Ren funktion af motoren — testbar uden
/// Firestore; brugt af [OnlineService.mutateLogged] og AI-trækket.
Map<String, dynamic>? playMoveForLog(GameEngine engine, int seat, Move move) {
  final int hn = engine.state.handNumber;
  final Move? applied = engine.applyMove(seat, move);
  return applied == null ? null : moveLogEntry(seat, applied, hn: hn);
}

/// Som [playMoveForLog] for at smide hånden: null, hvis motoren afviste
/// (spilleren KAN spille, eller det er ikke hans tur).
Map<String, dynamic>? passHandForLog(GameEngine engine, int seat) {
  final int hn = engine.state.handNumber;
  final int discarded = engine.state.players[seat].hand.length;
  return engine.passHand(seat) ? passLogEntry(seat, discarded, hn: hn) : null;
}

/// [hn] er håndnummeret. Uden det kan afstanden mellem to log-poster ikke
/// tolkes som svartid: `startNewHand` skriver INGEN post, så gabet hen over
/// et håndskifte rummer kortgivning og fire spilleres byttevalg — hvor der
/// slet ikke blev sendt en "din tur"-besked. Med håndnummeret kan de gab
/// kasseres præcist i stedet for at trække målingen skæv (QC-fund).
///
/// Koster ingen ekstra skrivning, og bryder ikke dublet-værnet:
/// [sameLoggedMove] sammenligner kun player/type/card/steps.
Map<String, dynamic> moveLogEntry(int seat, Move move, {int hn = 0}) =>
    <String, dynamic>{
      'player': seat,
      'type': 'move',
      'hn': hn,
      'card': cardToMap(move.card),
      'steps': move.steps
          .map((s) => <String, dynamic>{
                'pieceId': s.pieceId,
                'from': posToMap(s.from),
                'to': posToMap(s.to),
                // Kun skrevet når steppet slår/brænder — så "mens du var
                // væk"-replayen kan fortælle modstanderen HVAD der skete
                // (fx +2−5's to hjemslag). Gamle entries uden feltet læses
                // som "intet slag" (bagud-kompat).
                if (s.capturedPieceId != null) 'cap': true,
                // ... og HVIS brik det gik ud over. Motoren har altid vidst
                // det (MoveStep.capturedPieceId); før blev navnet smidt væk
                // her, så replayen kun kunne sige "slog en brik hjem" — ikke
                // om det var din. `cap` bliver stående for de gamle entries.
                if (s.capturedPieceId != null) 'capId': s.capturedPieceId,
                if (s.burnsMover) 'burn': true,
              })
          .toList(),
    };

/// Log-entry for når en spiller smider hånden og sidder over runden.
/// [hn]: se [moveLogEntry].
Map<String, dynamic> passLogEntry(int seat, int cardsDiscarded, {int hn = 0}) =>
    <String, dynamic>{
      'player': seat,
      'type': 'pass',
      'hn': hn,
      'cardsDiscarded': cardsDiscarded,
    };

/// Log-entry for kortbytte mellem partnere ved rundens start.
Map<String, dynamic> exchangeLogEntry(int seat, PlayingCard givenCard) =>
    <String, dynamic>{
      'player': seat,
      'type': 'exchange',
      'card': cardToMap(givenCard),
    };

/// Udled en [GameSummary] af et RÅ spil-dokument — top-level, og dermed
/// testbar uden Firebase.
///
/// Her ligger de afledninger, arkivet hviler på: hvem vandt (state'ns 'wt' er
/// autoritet, topniveau-feltet er fallback for ældre docs), hvornår spillet
/// sluttede, og om JEG har set slutningen. De sad før på en privat metode i
/// en klasse, der ikke kan konstrueres i et testmiljø — og var derfor helt
/// udækkede.
GameSummary gameSummaryFromDoc(
    String id, Map<String, dynamic> d, String uid) {
    final List<String> names =
        (d['names'] as List? ?? const <dynamic>[]).map((e) => '$e').toList();
    final String status = d['status'] as String? ?? 'lobby';

    String? phase;
    String? currentName;
    bool isMyTurn = false;
    bool needsExchange = false;
    final state = d['state'];
    if (status == 'playing' && state is Map) {
      phase = state['ph'] as String?;
      final uids = d['uids'] as List?;
      if (phase == 'play') {
        // Kun i play-fasen er currentPlayerIndex en rigtig "tur".
        final int? cp = (state['cp'] as num?)?.toInt();
        if (cp != null) {
          if (cp >= 0 && cp < names.length) currentName = names[cp];
          if (uids != null && cp >= 0 && cp < uids.length) {
            isMyTurn = uids[cp] == uid;
          }
        }
      } else if (phase == 'exchange') {
        // I byttefasen skal brugeren handle hvis de endnu ikke har afgivet et
        // kort (samme signal som spillet selv: exchangeBuffer[seat]).
        final int mySeat = uids?.indexOf(uid) ?? -1;
        final eb = state['eb'];
        if (mySeat >= 0) {
          needsExchange = !(eb is Map && eb.containsKey('$mySeat'));
        }
      }
    }

    // Variant (defensivt; ukendt → klassisk) + resolvet navn — læses HER,
    // hvor doc'et er: GameSummary er det eneste liste-laget ser. Efter start
    // er STATE'ns 'vid' autoriteten (doc-feltet kan i princippet ændres af et
    // medlem midt i spillet uden at røre brættet) — foretræk den.
    // Materialiseret fra doc'ets kopi, så "Mine spil"-badgen viser custom-
    // varianters navn/farve. Under spillet er state.vid autoriteten.
    // En lobby viser den variant, der faktisk startes (lobbyVariantFromDoc,
    // samme funktion som startGameFromLobby).
    final VariantConfig variant =
        // Også for afsluttede spil: lokale Duo-spil (mode 'ai') har intet
        // variantId på topniveau, kun state.vid.
        (status != 'lobby' && state is Map && state['vid'] is String)
            ? variantFromRaw(state['vid'] as String, d['cardRulesVariants'])
            : lobbyVariantFromDoc(d);
    // Arkiv-felter. Vinderen læses fra STATE ('wt') som autoritet: topniveau-
    // feltet skrives kun ved selve overgangen, så ældre docs kan mangle det.
    final List<dynamic> uidsAll = (d['uids'] as List?) ?? const <dynamic>[];
    final int mySeat = uidsAll.indexOf(uid);
    int? winner;
    if (status == 'over') {
      if (state is Map && state['wt'] is num) {
        winner = (state['wt'] as num).toInt();
      } else if (d['winningTeamIndex'] is num) {
        winner = (d['winningTeamIndex'] as num).toInt();
      }
    }
    // "Så jeg slutningen?" — samme kilde som replay'en bruger: har jeg set
    // færre log-indlæg end der findes, sluttede spillet mens jeg var væk.
    final int logLen = (d['log'] as List?)?.length ?? 0;
    // ÉN aflæsning af createdAt: den bruges både som arkivets fallback-dato og
    // som lobbyens ventetid, og to aflæsninger kunne drive fra hinanden.
    final int? createdAtMs = _tsMs(d['createdAt']);
    // Lobby-afledningerne. Beregnes KUN for en lobby (positiv genkendelse) —
    // for et spil i gang ville tallene være vildledende: `ready`-mappet
    // slettes aldrig ved start, og tomme pladser bliver til AI i state'n uden
    // at `uids`/`aiSeats` i doc'et røres.
    final LobbyNeed? lobbyNeed = lobbyNeedFromDoc(d, uid);
    int openSeats = 0;
    int notReadyCount = 0;
    String? waitingForName;
    if (lobbyNeed != null) {
      final List<dynamic> uidsL = (d['uids'] as List?) ?? const <dynamic>[];
      final List<dynamic> aiL = (d['aiSeats'] as List?) ?? const <dynamic>[];
      final Map<String, dynamic> ready = d['ready'] is Map
          ? Map<String, dynamic>.from(d['ready'] as Map)
          : <String, dynamic>{};
      final List<String> notReady = <String>[];
      // Kun pladser med en hånd: en Duo-spiller sidder på to pladser, men
      // er én spiller (og spejl-pladsen er ikke "åben").
      openSeats = lobbyOpenSeats(variant, uidsL, aiL);
      for (final int i in lobbyPlayableSeats(variant)) {
        if (i >= uidsL.length) continue;
        final dynamic u = uidsL[i];
        if (u != null && ready['$u'] != true) {
          notReady.add(i < names.length ? names[i] : '?');
        }
      }
      notReadyCount = notReady.length;
      if (notReady.length == 1) waitingForName = notReady.first;
    }
    final dynamic seenRaw = d['seen'];
    final int mySeen = (seenRaw is Map && seenRaw[uid] is num)
        ? (seenRaw[uid] as num).toInt()
        : 0;
    return GameSummary(
      id,
      d['hostName'] as String? ?? '?',
      status,
      names,
      hostUid: d['hostUid'] as String?,
      phase: phase,
      currentName: currentName,
      isMyTurn: isMyTurn,
      needsExchange: needsExchange,
      variantId: variant.id,
      variantLabel: variantDisplayName(variant, d['cardRulesVariants']),
      variant: variant,
      finishedAtMs: _tsMs(d['finishedAt']) ?? createdAtMs,
      finishedAtExactMs: _tsMs(d['finishedAt']),
      winningTeamIndex: winner,
      mySeat: mySeat,
      unseen: status == 'over' && mySeen < logLen,
      isAi: d['mode'] == 'ai',
      lastActionAtMs: _tsMs(d['lastActionAt']),
      lobbyNeed: lobbyNeed,
      openSeats: openSeats,
      notReadyCount: notReadyCount,
      waitingForName: waitingForName,
      createdAtMs: createdAtMs,
    );
  }

int? _tsMs(dynamic v) {
    if (v is Timestamp) return v.millisecondsSinceEpoch;
    if (v is int) return v;
    return null;
  }

/// Spillets start-state for et online-spil fra lobbyens lister. Top-level
/// (ikke en metode på servicen), så den kan testes uden Firestore.
GameState onlineInitialState(List<String> names, List<int> colors, List uids,
    CardRules rules, VariantConfig variant, {Random? rng}) {
  // NB: online-lobbyen er 4-sædet (names/colors/uids/aiSeats er 4-lange), så
  // spiller-loopet og start-spilleren er hardkodet til 4. Brik-antal og
  // geometri tages fra varianten. Klassisk og p25 er begge 4-spiller; en
  // variant med playerCount≠4 (fx Partners+ 6) kan derfor endnu ikke oprettes
  // online — det kræver en N-sædet lobby (fase 4).
  // Duo: plads 2/3 afledes HELT af den plads, der styrer dem
  // (controllerOf) — doc'ets uids[2]/[3] læses ikke. Så får en fremmed uid
  // på en spejl-plads ingen virkning i spillet, og en AI-modstander hedder
  // det samme på begge sine sæt. Klassisk: controllerOf(i) == i.
  final players = <Player>[
    for (int i = 0; i < 4; i++)
      Player(
        index: i,
        name: uids[variant.controllerOf(i)] != null
            ? names[variant.controllerOf(i)]
            : 'AI ${variant.controllerOf(i) + 1}',
        color: Color(colors[variant.controllerOf(i)]),
        isHuman: uids[variant.controllerOf(i)] != null,
        pieces: <Piece>[
          for (int s = 0; s < variant.piecesPerPlayer; s++)
            Piece(id: 'p$i.$s', ownerIndex: i, position: StartPosition(i, s)),
        ],
      ),
  ];
  // Tilfældig start-spiller — ikke altid værten — blandt pladser MED en
  // hånd. nextInt(4) kunne i Duo give plads 2/3: efter byttet fik den
  // håndløse plads turen, og spillet hang (fund i kortlægningen).
  final int starter = pickStarter(variant, rng ?? Random());
  // [rules] er de FÆRDIGT opløste kortregler (startGameFromLobby har kørt
  // effectiveCardRules). Der opløses BEVIDST ikke igen her — én resolver, ét
  // sted, ellers genanvendes kode-seedet tavst oven på admins gemte valg.
  final s = GameState(
    players: players,
    geometry: variant.geometry,
    deck: Deck.forVariant(variant),
    discard: <PlayingCard>[],
    dealerIndex: starter,
    currentPlayerIndex: starter,
    phase: GamePhase.setup,
    handNumber: 0,
    starterIndex: starter,
    cardRules: rules,
    variant: variant,
  );
  GameEngine(state: s).startNewHand();
  return s;
}
