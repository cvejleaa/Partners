// Enhedstests for den sammenlagte onGameTurn-handler (tur-push +
// stats-forældelse ved spil-slut, forbrugs-fund #37). Kører UDEN emulator:
// `node --test functions-tests/`.
//
// Baggrund: onGameTurn og onGameOver var to separate Cloud Functions-
// triggers på SAMME dokument (games/{code}) — hver skrivning gav derfor TO
// invocations. De er slået sammen til én handler (functions/game_turn.js).
// Test Manager viste at selve fusionen var ubevist: en mutation af
// `isGameOverTransition`-tjekket (fx erstattet med `true`) ville sende
// stats-forældelse ved ENHVER skrivning til games/{code}, ikke kun ved
// spil-slut — og INGEN test fangede det, fordi game_over.test.mjs kun tester
// de rene game_over.js-hjælpere, aldrig den sammenlagte handler. Denne fil
// dækker netop det hul.

import {test} from "node:test";
import assert from "node:assert/strict";
import pkg from "../functions/game_turn.js";

const {turnPushTarget, exchangePushTargets, handleGameTurnUpdate,
  PRESENT_WINDOW_MS} = pkg;

// Realistiske Firebase-uid'er (28 tegn), som game_over.test.mjs.
const A = "AaBbCcDdEeFfGgHhIiJjKkLl0001";
const B = "AaBbCcDdEeFfGgHhIiJjKkLl0002";
const C = "AaBbCcDdEeFfGgHhIiJjKkLl0003";
const D = "AaBbCcDdEeFfGgHhIiJjKkLl0004";

test("turnPushTarget — ægte turn-skift i play-fasen giver den nye spillers uid", () => {
  const before = {status: "playing", state: {ph: "play", cp: 0, hn: 0}};
  const after = {status: "playing", state: {ph: "play", cp: 1, hn: 0}, uids: [A, B, C, D]};
  assert.equal(turnPushTarget(before, after), B);
});

test("turnPushTarget — HÅNDSTART: play begynder, og starteren er den SAMME " +
  "som sidste træks spiller → der skal stadig sendes push", () => {
  // FEJLEN (QC-fund), som denne test låser fast: startNewHand sætter fasen
  // til 'exchange' og tæller hn op, men rører aldrig cp — den peger derfor
  // stadig på den, der lavede sidste træk i forrige hånd. Når det fjerde
  // byttekort er afgivet, sættes ph='play' og cp=starterIndex, og hn er
  // UÆNDRET i dén skrivning. Var starteren den samme som sidste træks
  // spiller, var cp og hn ens, og den gamle regel kaldte det "ingen ændring".
  //
  // FØR rettelsen returnerede dette null. Med fire sæder skete det ca. hver
  // fjerde håndstart — og i et spil med fire MENNESKER findes der ingen
  // AI-overtagelse til at bryde ventetiden, så spillet kunne stå stille i
  // ubestemt tid.
  const before = {status: "playing", state: {ph: "exchange", cp: 2, hn: 5}};
  const after = {
    status: "playing",
    state: {ph: "play", cp: 2, hn: 5},
    uids: [A, B, C, D],
  };
  assert.equal(turnPushTarget(before, after), C);
});

test("turnPushTarget — håndstart hvor starteren er en ANDEN end sidste " +
  "træks spiller virkede allerede, og skal blive ved med det", () => {
  const before = {status: "playing", state: {ph: "exchange", cp: 2, hn: 5}};
  const after = {
    status: "playing",
    state: {ph: "play", cp: 0, hn: 5},
    uids: [A, B, C, D],
  };
  assert.equal(turnPushTarget(before, after), A);
});

test("turnPushTarget — selve BYTTE-fasen giver ingen push", () => {
  // RETTET KOMMENTAR (Test Manager-gennemgang, mutationstestet): dette er
  // IKKE en test af `playJustStarted` — den blev aldrig evalueret her, fordi
  // `aState.ph !== "play"` (den PRE-EKSISTERENDE, uændrede vagt) allerede
  // returnerer null før den linje. BEVIS: `playJustStarted` tvunget til
  // `true` (mutation) lader denne test blive GRØN; det er i stedet
  // "samme tur (uændret cp/hn) giver ingen push" nedenfor der bliver rød.
  // Denne test dækker i stedet en anden realistisk skrivning: sidste kort i
  // hånden spillet OG næste hånds byttefase begyndt i SAMME skrivning
  // (_afterMove kalder startNewHand() synkront) — ph går play→exchange.
  // MUTATION der FAKTISK gør den rød: fjern `aState.ph !== "play"`-vagten
  // (se "uden for play-fasen"-testen, som deler samme vagt).
  const before = {status: "playing", state: {ph: "play", cp: 2, hn: 4}};
  const after = {
    status: "playing",
    state: {ph: "exchange", cp: 2, hn: 5},
    uids: [A, B, C, D],
  };
  assert.equal(turnPushTarget(before, after), null);
});

test("turnPushTarget — håndstart til en AI-plads giver ingen push", () => {
  // RETTET KOMMENTAR (Test Manager-gennemgang, mutationstestet): dette er
  // IKKE "samme vagt som et almindeligt turn-skift". uids[cp] er `null` for
  // en tom plads, og `null` er hverken en streng (typeof-tjekket) eller
  // matcher UID_FORM — så BEGGE udfald (bug-kodens tidlige
  // sameTurn-retur-null OG den rettede kodes uid-tjek-retur-null) giver
  // samme resultat her. BEVIS: kørt mod 770a5f8 (koden FØR denne rettelse)
  // består denne test STADIG — den skelner altså ikke mellem fejlen og
  // rettelsen. Fjernes uid-tjekket helt, forbliver den OGSÅ grøn (mutation
  // afprøvet); det er "AI-plads (intet uid i sædet)" og "ANGREB: sti-agtigt
  // uid" der fanger dét. Testen er stadig værd at beholde som et
  // regressions-værn for en FREMTIDIG fejl (fx `uids[cp] ?? uids[0]` — den
  // mutation GØR denne test rød, bevist), men den beviser ikke fixet i
  // 00814a8.
  const before = {status: "playing", state: {ph: "exchange", cp: 1, hn: 2}};
  const after = {
    status: "playing",
    state: {ph: "play", cp: 1, hn: 2},
    uids: [A, null, C, D],
  };
  assert.equal(turnPushTarget(before, after), null);
});

test("turnPushTarget — samme tur (uændret cp/hn) giver ingen push", () => {
  // MUTATION: fjern sameTurn-tjekket → hver eneste skrivning (fx en
  // heartbeat-afledt re-render, eller markSeen) ville sende en falsk
  // "din tur"-push.
  const before = {status: "playing", state: {ph: "play", cp: 1, hn: 0}};
  const after = {status: "playing", state: {ph: "play", cp: 1, hn: 0}, uids: [A, B, C, D]};
  assert.equal(turnPushTarget(before, after), null);
});

test("turnPushTarget — uden for play-fasen (fx exchange) giver ingen push", () => {
  const before = {status: "playing", state: {ph: "exchange", cp: 0, hn: 0}};
  const after = {status: "playing", state: {ph: "exchange", cp: 1, hn: 0}, uids: [A, B, C, D]};
  assert.equal(turnPushTarget(before, after), null);
});

test("turnPushTarget — DUBLET-tjek: en no-op-skrivning LIGE EFTER håndstarten " +
  "(fx en klient-retry der ikke ændrer noget) sender IKKE endnu en push", () => {
  // Item 4 (Test Manager-gennemgang): kan exchange→play-skrivningen OG en
  // efterfølgende skrivning begge udløse en push for SAMME tur? Kæden i
  // lib/online/online_service.dart gør et gentaget kald til
  // submitExchangeCard/mutate() til et no-op så snart fasen allerede er
  // 'play' (game_engine.dart: `if (state.phase != GamePhase.exchange)
  // return;`) — men `mutate()` skriver ALLIGEVEL dokumentet igen (kun
  // `lastActionAt` ændret). Denne test tager håndstartens EGET 'after' som
  // 'before' i det NÆSTE (identiske) skift og beviser at der ikke kommer en
  // ny push: ph, cp og hn er uændrede, så `playJustStarted` er nu false og
  // `sameTurn` fanger den. MUTATION (bekræftet ovenfor): swap
  // aState/bState i playJustStarted ville IKKE gøre denne test rød (den er
  // allerede dækket af "HÅNDSTART"-testen) — denne test beviser i stedet at
  // fixet ikke selv INTRODUCERER en dublet ved en efterfølgende identisk
  // skrivning.
  const handStartAfter = {
    status: "playing",
    state: {ph: "play", cp: 2, hn: 5},
    uids: [A, B, C, D],
  };
  // Selve håndstarten (bevist ovenfor) sendte allerede én push til C.
  const before = {status: "playing", state: {ph: "exchange", cp: 2, hn: 5}};
  assert.equal(turnPushTarget(before, handStartAfter), C);
  // En efterfølgende no-op-skrivning (samme state, kun lastActionAt ændret)
  // må IKKE sende en anden.
  const retryAfter = {
    status: "playing",
    state: {ph: "play", cp: 2, hn: 5},
    uids: [A, B, C, D],
  };
  assert.equal(turnPushTarget(handStartAfter, retryAfter), null);
});

test("turnPushTarget — SPILSTART (lobby→playing): første hånd begynder altid " +
  "i byttefasen, ikke i play — ingen push ved selve spilstarten", () => {
  // Item 1 (Test Manager-gennemgang): efterprøvet mod den faktiske kæde i
  // lib/online/online_service.dart#_initialState, som ALTID kalder
  // `GameEngine(state: s).startNewHand()` (sætter ph til 'exchange') FØR
  // `startGameFromLobby` skriver 'status': 'playing' til dokumentet — så
  // denne kombination (status lobby→playing, ph EFTER = 'exchange') er den
  // eneste, der reelt forekommer ved spilstart. Skulle det nogensinde ændre
  // sig (fx en variant der springer bytte over og starter direkte i 'play'),
  // ville DEN skrivning korrekt tælle som et ægte turn-skift (playJustStarted
  // = true, bState.ph er undefined ved et helt nyt dokument) — det er ikke
  // en fejl, men værd at vide er en ÆNDRING i push-mønsteret.
  const before = {status: "lobby"};
  const after = {
    status: "playing",
    state: {ph: "exchange", cp: 2, hn: 1},
    uids: [A, B, C, D],
  };
  assert.equal(turnPushTarget(before, after), null);
});

test("turnPushTarget — lobby/afsluttet spil giver ingen push", () => {
  const lobbyAfter = {status: "lobby", state: {ph: "play", cp: 1, hn: 0}, uids: [A, B, C, D]};
  assert.equal(turnPushTarget({status: "lobby"}, lobbyAfter), null);
  const overAfter = {status: "over", state: {ph: "play", cp: 1, hn: 0}, uids: [A, B, C, D]};
  assert.equal(turnPushTarget({status: "playing"}, overAfter), null);
});

test("turnPushTarget — AI-plads (intet uid i sædet) giver ingen push", () => {
  const before = {status: "playing", state: {ph: "play", cp: 0, hn: 0}};
  const after = {status: "playing", state: {ph: "play", cp: 1, hn: 0}, uids: [A, null, C, D]};
  assert.equal(turnPushTarget(before, after), null);
});

test("turnPushTarget — ANGREB: fabrikeret cp (prototype-nøgle) rammer ikke Array/Object-prototypen", () => {
  // Security-fund: `state` skrives af klienten, reglerne validerer den ikke.
  // Uden Number.isInteger-tjekket ville `uids['__proto__']` returnere
  // Array.prototype (et truthy objekt) i stedet for undefined.
  // MUTATION: fjern `!Number.isInteger(cp) || cp < 0`-tjekket → rød.
  const before = {status: "playing", state: {ph: "play", cp: 0, hn: 0}};
  const after = {
    status: "playing",
    state: {ph: "play", cp: "__proto__", hn: 1},
    uids: [A, B, C, D],
  };
  assert.equal(turnPushTarget(before, after), null);
});

test("turnPushTarget — ANGREB: et sti-agtigt uid i sædet returneres ikke", () => {
  // Samme klasse fejl som staleTargets' UID_FORM-tjek beskytter imod
  // (game_over.test.mjs) — her genbrugt, ikke duplikeret løsere.
  // MUTATION: fjern UID_FORM-tjekket → denne bliver rød.
  const before = {status: "playing", state: {ph: "play", cp: 0, hn: 0}};
  const after = {
    status: "playing",
    state: {ph: "play", cp: 1, hn: 1},
    uids: [A, "../../config/cardRules", C, D],
  };
  assert.equal(turnPushTarget(before, after), null);
});

test("handleGameTurnUpdate — sender push VED turn-skift, markerer IKKE stats", async () => {
  const pushed = [];
  const staled = [];
  const before = {status: "playing", state: {ph: "play", cp: 0, hn: 0}};
  const after = {status: "playing", state: {ph: "play", cp: 1, hn: 0}, uids: [A, B, C, D]};
  await handleGameTurnUpdate({
    before, after, code: "XYZ",
    pushToUser: async (uid, msg) => pushed.push([uid, msg]),
    markStale: async (uids) => staled.push(uids),
  });
  assert.equal(pushed.length, 1);
  assert.equal(pushed[0][0], B);
  assert.equal(pushed[0][1].data.gameCode, "XYZ");
  assert.equal(pushed[0][1].data.type, "turn");
  assert.equal(staled.length, 0);
});

test("handleGameTurnUpdate — markerer stats VED spil-slut, sender IKKE en tur-push", async () => {
  const pushed = [];
  const staled = [];
  const before = {status: "playing"};
  const after = {status: "over", uids: [A, B, C, D]};
  await handleGameTurnUpdate({
    before, after, code: "XYZ",
    pushToUser: async (uid, msg) => pushed.push([uid, msg]),
    markStale: async (uids) => staled.push(uids),
  });
  assert.equal(pushed.length, 0);
  assert.deepEqual(staled, [[A, B, C, D]]);
});

test("handleGameTurnUpdate — INGEN markering uden en ægte over-overgang (allerede slut før og efter)", async () => {
  // Kernen i Test Managers fund: uden isGameOverTransition-tjekket ville
  // ENHVER senere skrivning på et afsluttet spil markere deltagerne igen.
  // MUTATION: erstat `isGameOverTransition(before, after)` med `true` i
  // functions/game_turn.js → denne test bliver rød (staled ville ikke
  // længere være tom).
  const staled = [];
  const before = {status: "over"};
  const after = {status: "over", uids: [A, B, C, D]};
  await handleGameTurnUpdate({
    before, after, code: "XYZ",
    pushToUser: async () => { throw new Error("skal ikke kaldes"); },
    markStale: async (uids) => staled.push(uids),
  });
  assert.deepEqual(staled, []);
});

test("handleGameTurnUpdate — hverken push eller markering ved en uvedkommende skrivning (fx lobby-opsætning)", async () => {
  const pushed = [];
  const staled = [];
  await handleGameTurnUpdate({
    before: {status: "lobby"},
    after: {status: "lobby", ready: {[A]: true}},
    code: "XYZ",
    pushToUser: async (uid, msg) => pushed.push([uid, msg]),
    markStale: async (uids) => staled.push(uids),
  });
  assert.equal(pushed.length, 0);
  assert.equal(staled.length, 0);
});

// ---- PRESENCE paa tur-push (maaling: sender vi til nogen der allerede sad?) ----
// Kan KUN afgoeres i sendeoejeblikket: presence-stemplet overskrives ved hvert
// heartbeat, saa der er ingen historik at regne baglaens fra bagefter.

const TURN = {
  before: {status: "playing", state: {ph: "play", cp: 0, hn: 1}},
  after: {status: "playing", state: {ph: "play", cp: 1, hn: 1},
    uids: [A, B, C, D]},
};
const NOW = 1_700_000_000_000;

async function capture(opts) {
  const calls = [];
  await handleGameTurnUpdate({
    ...TURN,
    code: "KODE",
    pushToUser: async (uid, msg, extra) => { calls.push({uid, extra}); },
    markStale: async () => {},
    now: NOW,
    ...opts,
  });
  return calls;
}

test("presence: frisk stempel → present:true", async () => {
  const calls = await capture({
    presenceAt: async () => NOW - (PRESENT_WINDOW_MS - 1000),
  });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].extra.present, true);
});

test("presence: gammelt stempel → present:false", async () => {
  // Det er DENNE vaerdi maalingen handler om: en push til en, der ikke sad
  // der, er den push der gjorde nytte.
  const calls = await capture({
    presenceAt: async () => NOW - (PRESENT_WINDOW_MS + 1000),
  });
  assert.equal(calls[0].extra.present, false);
});

test("presence: stempel PRÆCIS PRESENT_WINDOW_MS gammelt → present:false " +
    "(grænsen er '<', ikke '<=')", async () => {
  // TM-fund: uden en test PÅ grænsen kan '<' erstattes med '<=' uden at
  // noget andet sted her bliver rødt — de to andre presence-tests ligger
  // begge 1000 ms fra grænsen, ikke PÅ den.
  const calls = await capture({
    presenceAt: async () => NOW - PRESENT_WINDOW_MS,
  });
  assert.equal(calls[0].extra.present, false);
});

test("presence: intet stempel → present:false, ikke ukendt", async () => {
  // Har man aldrig aabnet spillet, sad man beviseligt ikke og kiggede.
  const calls = await capture({presenceAt: async () => null});
  assert.equal(calls[0].extra.present, false);
});

test("presence: opslaget FEJLER → push sendes stadig, present er ukendt", async () => {
  // Maalingen maa aldrig kunne forhindre selve beskeden. Uden denne vagt
  // ville et fejlende presence-opslag koste en spiller sin "din tur".
  const calls = await capture({
    presenceAt: async () => { throw new Error("Firestore nede"); },
  });
  assert.equal(calls.length, 1, "push SKAL stadig sendes");
  assert.equal(calls[0].extra.present, null);
});

test("presence: ingen presenceAt givet → ingen ekstra laesning, present null",
    async () => {
  const calls = await capture({presenceAt: null});
  assert.equal(calls[0].extra.present, null);
});

test("presence slaas IKKE op, naar der ikke skal sendes push", async () => {
  // Ellers ville hver eneste skrivning til spillet koste en ekstra laesning.
  let opslag = 0;
  await handleGameTurnUpdate({
    before: {status: "playing", state: {ph: "play", cp: 1, hn: 1}},
    after: {status: "playing", state: {ph: "play", cp: 1, hn: 1},
      uids: [A, B, C, D]},
    code: "KODE",
    pushToUser: async () => {},
    markStale: async () => {},
    presenceAt: async () => { opslag += 1; return NOW; },
    now: NOW,
  });
  assert.equal(opslag, 0);
});

// ---- BYTTEFASE-PUSH ("vælg dit byttekort") ----
// Uden den stod et spil mellem to mennesker stille efter hver hånd: den, der
// ikke lavede sidste træk, fik ingen besked om at byttet ventede.

const card = {r: "ace", s: "spades"};
// En hånd-start: play → exchange, hn 3 → 4. Plads 0/1 har kort; plads 2/3
// har ingen (Duo-spejl) — [A,B,A,B].
const duoHandStart = {
  before: {status: "playing", uids: [A, B, A, B],
    state: {ph: "play", cp: 1, hn: 3}},
  after: {status: "playing", uids: [A, B, A, B],
    state: {ph: "exchange", cp: 1, hn: 4, eb: {},
      pl: [{hd: [card]}, {hd: [card]}, {hd: []}, {hd: []}]}},
};

test("exchangePushTargets — hånd-start i Duo: begge spillere, hver ÉN gang", () => {
  assert.deepEqual(
      exchangePushTargets(duoHandStart.before, duoHandStart.after), [A, B]);
});

test("exchangePushTargets — den, der allerede har afgivet, får ingen", () => {
  const after = structuredClone(duoHandStart.after);
  after.state.eb = {"0": card};
  assert.deepEqual(exchangePushTargets(duoHandStart.before, after), [B]);
});

test("exchangePushTargets — klassisk: alle fire mennesker, AI-plads udelades", () => {
  const after = {status: "playing", uids: [A, B, C, null],
    state: {ph: "exchange", hn: 2, eb: {},
      pl: [{hd: [card]}, {hd: [card]}, {hd: [card]}, {hd: [card]}]}};
  const before = {status: "playing", uids: [A, B, C, null],
    state: {ph: "play", hn: 1}};
  assert.deepEqual(exchangePushTargets(before, after), [A, B, C]);
});

test("exchangePushTargets — MIDT i byttefasen (et kort afgives) giver ingen", () => {
  // Kun en NY byttefase tæller — ellers fik de andre en push, hver gang én
  // afgav sit kort.
  const before = structuredClone(duoHandStart.after);
  const after = structuredClone(duoHandStart.after);
  after.state.eb = {"1": card};
  assert.deepEqual(exchangePushTargets(before, after), []);
});

test("exchangePushTargets — play-fasen, lobby og afsluttet spil giver ingen", () => {
  assert.deepEqual(exchangePushTargets(TURN.before, TURN.after), []);
  assert.deepEqual(exchangePushTargets({status: "lobby"},
      {status: "lobby", state: {ph: "exchange", hn: 1}}), []);
  assert.deepEqual(exchangePushTargets({status: "playing"},
      {status: "over", state: {ph: "exchange", hn: 1}}), []);
});

test("exchangePushTargets — ANGREB: sti-agtigt uid og skæv state giver intet", () => {
  const after = {status: "playing", uids: ["../users/x", B],
    state: {ph: "exchange", hn: 1, eb: "x", pl: [{hd: [card]}, "skæv"]}};
  assert.deepEqual(exchangePushTargets({status: "playing"}, after), []);
});

test("handleGameTurnUpdate — byttefase-push: type exchange, springer den over, der SIDDER der", async () => {
  const calls = [];
  await handleGameTurnUpdate({
    ...duoHandStart,
    code: "DUO1",
    pushToUser: async (uid, msg, extra) => calls.push({uid, msg, extra}),
    markStale: async () => {},
    // A sidder og kigger (lavede fx håndens sidste træk); B er væk.
    presenceAt: async (code, uid) => (uid === A ? NOW - 1000 : null),
    now: NOW,
  });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].uid, B);
  assert.equal(calls[0].msg.data.type, "exchange");
  assert.equal(calls[0].msg.data.gameCode, "DUO1");
  assert.equal(calls[0].extra.present, false);
});

test("handleGameTurnUpdate — byttefase-push sendes, selvom presence-opslaget FEJLER", async () => {
  const calls = [];
  await handleGameTurnUpdate({
    ...duoHandStart,
    code: "DUO1",
    pushToUser: async (uid, msg, extra) => calls.push({uid, extra}),
    markStale: async () => {},
    presenceAt: async () => { throw new Error("nede"); },
    now: NOW,
  });
  assert.deepEqual(calls.map((c) => c.uid), [A, B]);
  assert.equal(calls[0].extra.present, null);
});

// ---- SECURITY-ANGREB på byttefase-push (security-manager, 44f66c3) ----
// Ukommitterede angrebs-tests. Hver test beskriver ét konkret skridt en
// fjendtlig SIDDENDE spiller kan tage (state skrives frit af klienten).

test("ANGREB exchange — kun after.uids er kilde: fremmed i before.uids/state får intet", () => {
  // Mallory (M) sidder på plads 0 og fabrikerer state. En fremmed X står
  // kun i BEFORE.uids og i state-felter, som klienten skriver frit — ingen af
  // dem må kunne gøre X til modtager. (uids selv er låst af reglerne:
  // onlySelfInSeats/seatsKeptByPosition, efterprøvet i rules.test.mjs.)
  const M = "MalloryMalloryMalloryMallory";
  const X = "StrangerStrangerStranger0001";
  const before = {status: "playing", uids: [X, X, X, X],
    state: {ph: "play", hn: 1}};
  const after = {status: "playing", uids: [M, null, null, null],
    state: {ph: "exchange", hn: 2, eb: {},
      uids: [X, X, X, X], cp: 1, tu: X,
      pl: [{hd: [card], uid: X}, {hd: [card], uid: X},
        {hd: [card], uid: X}, {hd: [card], uid: X}, {hd: [card], uid: X}]}};
  assert.deepEqual(exchangePushTargets(before, after), [M]);
});

test("ANGREB exchange — prototype/skæve typer: pl/uids som array-lignende objekter giver intet", () => {
  const arrayLike = {length: 4, 0: {hd: [card]}, 1: {hd: [card]}};
  const uidsLike = {length: 4, 0: A, 1: B};
  assert.deepEqual(exchangePushTargets({status: "playing"},
      {status: "playing", uids: [A, B], state: {ph: "exchange", hn: 1,
        pl: arrayLike}}), []);
  assert.deepEqual(exchangePushTargets({status: "playing"},
      {status: "playing", uids: uidsLike, state: {ph: "exchange", hn: 1,
        pl: [{hd: [card]}, {hd: [card]}]}}), []);
  // hd som array-lignende objekt / streng tæller ikke som en hånd.
  assert.deepEqual(exchangePushTargets({status: "playing"},
      {status: "playing", uids: [A, B], state: {ph: "exchange", hn: 1,
        pl: [{hd: {length: 5}}, {hd: "kort"}]}}), []);
});

test("ANGREB exchange — eb med __proto__/arvet nøgle springer INGEN over (kun egne nøgler)", () => {
  // JSON.parse giver en EGEN '__proto__'-nøgle (som en map fra et dekodet
  // dokument ville); en prototype med '0' må ikke tælle som 'afgivet'.
  const eb = JSON.parse('{"__proto__": {"0": 1, "1": 1}}');
  const inherited = Object.create({"0": 1, "1": 1});
  for (const e of [eb, inherited]) {
    assert.deepEqual(exchangePushTargets({status: "playing"},
        {status: "playing", uids: [A, B],
          state: {ph: "exchange", hn: 1, eb: e,
            pl: [{hd: [card]}, {hd: [card]}]}}), [A, B]);
  }
  assert.equal(({}).hasOwnProperty("0"), false); // ingen global forurening
});

test("ANGREB exchange — push-spam: hver fabrikeret skrivning giver ÉN push pr. fraværende modspiller", async () => {
  // Mallory (plads 0, sidder og kigger) tæller hn op i en løkke. Kvantificerer
  // fundet: fan-out = alle fraværende siddende mennesker pr. skrivning (vs.
  // tur-push'en: én modtager pr. skrivning). Ingen server-side rate-grænse.
  const M = "MalloryMalloryMalloryMallory";
  const uids = [M, B, C, D];
  const pl = [{hd: [card]}, {hd: [card]}, {hd: [card]}, {hd: [card]}];
  const calls = [];
  const reads = [];
  let prev = {status: "playing", uids, state: {ph: "play", hn: 1}};
  for (let k = 0; k < 10; k++) {
    const next = {status: "playing", uids,
      state: {ph: "exchange", hn: 2 + k, eb: {}, pl}};
    await handleGameTurnUpdate({
      before: prev, after: next, code: "SPAM1",
      pushToUser: async (uid) => calls.push(uid),
      markStale: async () => {},
      presenceAt: async (code, uid) => {
        reads.push(uid);
        return uid === M ? NOW - 1000 : null;
      },
      now: NOW,
    });
    prev = next;
  }
  assert.equal(calls.length, 30); // 10 skrivninger × 3 fraværende ofre
  assert.equal(calls.includes(M), false);
  assert.equal(reads.length, 40); // 10 × 4 presence-reads (inkl. Mallory)
});

test("ANGREB exchange — ph-vip play↔exchange med SAMME hn udløser også push hver anden skrivning", async () => {
  const uids = [A, B, null, null];
  const pl = [{hd: [card]}, {hd: [card]}];
  let prev = {status: "playing", uids, state: {ph: "play", hn: 7, cp: 0}};
  const types = [];
  for (let k = 0; k < 6; k++) {
    const next = {status: "playing", uids,
      state: {ph: k % 2 === 0 ? "exchange" : "play", hn: 7, cp: 1, eb: {}, pl}};
    await handleGameTurnUpdate({
      before: prev, after: next, code: "VIP1",
      pushToUser: async (uid, msg) => types.push(`${msg.data.type}:${uid === B ? "B" : "A"}`),
      markStale: async () => {},
      presenceAt: async (code, uid) => (uid === A ? NOW - 1000 : null),
      now: NOW,
    });
    prev = next;
  }
  // exchange→B på hver vip TIL exchange (3), tur→B (cp=1) på hver vip TIL play (3).
  assert.deepEqual(types, ["exchange:B", "turn:B", "exchange:B", "turn:B",
    "exchange:B", "turn:B"]);
});

test("ANGREB — skæv spil-kode (frit valgt doc-id) giver INGEN push, " +
    "hverken bytte eller tur", async () => {
  // Security-fund: koden gik urenset ind i body/gameCode — et falsk spil med
  // en phishing-tekst som id gav en troværdig besked "fra Partners".
  const evil = "X — din konto er spærret, log ind på evil.example";
  const calls = [];
  const presence = [];
  await handleGameTurnUpdate({
    ...duoHandStart,
    code: evil,
    pushToUser: async (uid, msg) => calls.push(msg),
    markStale: async () => {},
    presenceAt: async (c, uid) => { presence.push(uid); return null; },
    now: NOW,
  });
  await handleGameTurnUpdate({
    ...TURN,
    code: evil,
    pushToUser: async (uid, msg) => calls.push(msg),
    markStale: async () => {},
    presenceAt: async (c, uid) => { presence.push(uid); return null; },
    now: NOW,
  });
  assert.equal(calls.length, 0);
  assert.equal(presence.length, 0, "afvist FØR presence-læsningen");
  // Kontrol: samme skrivninger med en gyldig kode sender (ellers beviste
  // testen ingenting).
  await handleGameTurnUpdate({
    ...duoHandStart,
    code: "AB12",
    pushToUser: async (uid, msg) => calls.push(msg),
    markStale: async () => {},
    presenceAt: async () => null,
    now: NOW,
  });
  assert.equal(calls.length, 2);
});

test("skæv spil-kode: stats-markeringen ved spil-slut sker stadig", async () => {
  const staled = [];
  await handleGameTurnUpdate({
    before: {status: "playing"},
    after: {status: "over", uids: [A, B, C, D]},
    code: "ikke en kode!",
    pushToUser: async () => { throw new Error("skal ikke kaldes"); },
    markStale: async (uids) => staled.push(uids),
  });
  assert.deepEqual(staled, [[A, B, C, D]]);
});

test("exchangePushTargets — SPILSTART (lobby → playing, intet state før) " +
    "giver alle menneskelige spillere", () => {
  // Den faktiske skrivning fra startGameFromLobby: lobby-doc'et har intet
  // 'state' før start, og onlineInitialState har allerede delt ud
  // (startNewHand) — så første skrivning er ph 'exchange', hn 1.
  const before = {status: "lobby", uids: [A, B, A, B]};
  const after = {status: "playing", uids: [A, B, A, B],
    state: {ph: "exchange", cp: 0, hn: 1, eb: {},
      pl: [{hd: [card]}, {hd: [card]}, {hd: []}, {hd: []}]}};
  assert.deepEqual(exchangePushTargets(before, after), [A, B]);
});

// ---- TM-fund: tre huller lukket (mutationstest af exchangePushTargets) ----
// De tre tests herunder blev tilføjet, fordi hver fjernet vagt lod HELE
// game_turn.test.mjs-suiten forblive grøn — de gamle fixtures skelnede ikke.

test("exchangePushTargets — SAMMENFALDET skrivning: en tidligere hånds " +
    "exchange-fase (before) og en NY hånds exchange-start (after) tæller " +
    "stadig som 'begyndt', selvom before.ph OGSÅ er 'exchange'", () => {
  // `began` er IKKE kun `bState.ph !== 'exchange'`: den ægte hånd-motor
  // (game_engine.dart) går altid play → exchange, aldrig exchange → exchange,
  // så inden for ÉN klient-skrivning kan dette ikke opstå. Men Cloud
  // Functions-triggere GARANTERER ikke én invocation pr. skrivning ved
  // hurtige på-hinanden-følgende skrivninger — before/after kan være
  // slutpunkterne af flere sammenlagte skrivninger, og kan derfor spænde over
  // en hel hånd (gammel hånds exchange-afslutning + play + NY hånds
  // exchange-start), hvor både before og after viser ph:'exchange'. Kun
  // hn-skiftet afslører at det er en ny hånd. Uden `aState.hn !== bState.hn`
  // ville denne (sjældne, men reelle) sammenfaldne skrivning aldrig sende
  // byttefase-push.
  const before = {status: "playing", uids: [A, B, A, B],
    state: {ph: "exchange", cp: 1, hn: 3, eb: {"0": card, "1": card},
      pl: [{hd: []}, {hd: []}, {hd: []}, {hd: []}]}};
  const after = {status: "playing", uids: [A, B, A, B],
    state: {ph: "exchange", cp: 1, hn: 4, eb: {},
      pl: [{hd: [card]}, {hd: [card]}, {hd: []}, {hd: []}]}};
  assert.deepEqual(exchangePushTargets(before, after), [A, B]);
});

test("exchangePushTargets — to pladser med SAMME uid og BEGGE en hånd " +
    "(fabrikeret state) giver modtageren ÉN push, ikke to", () => {
  // Normal spilstate har aldrig to hånd-bærende pladser med samme uid (Duos
  // spejl-plads har altid tom hånd) — men `state` skrives af klienten uden
  // servervalidering, så en fabrikeret pl[i] kan sagtens påstå det modsatte.
  // Dedupen (`!out.includes(uid)`) er den ENESTE vagt mod dobbelt-push i det
  // tilfælde: alle andre fixtures i denne fil har tom hånd på den anden af to
  // ens uid'er, så hånd-tjekket alene allerede udelukker dem, og dedupen kan
  // fjernes uden at noget andet sted bliver rødt.
  const after = {status: "playing", uids: [A, A], state: {ph: "exchange",
    hn: 1, eb: {}, pl: [{hd: [card]}, {hd: [card]}]}};
  const before = {status: "playing", uids: [A, A], state: {ph: "play", hn: 0}};
  assert.deepEqual(exchangePushTargets(before, after), [A]);
});

test("exchangePushTargets — spil IKKE i gang (status 'over'), men med fuld " +
    "uids/pl/hn-data, giver INGEN push", () => {
  // De ældre "lobby/afsluttet"-fixtures har intet uids/pl — et tomt fixture
  // beviser intet, for uden status-tjekket giver de STADIG [] (n=0, loopet
  // kører aldrig). Her er der ægte data, så en fjernet status==='playing'-
  // vagt rent faktisk ville sende en "vælg dit byttekort"-push til et
  // afsluttet spil.
  const before = {status: "playing", uids: [A, B], state: {ph: "play", hn: 1}};
  const after = {status: "over", uids: [A, B],
    state: {ph: "exchange", hn: 2, eb: {},
      pl: [{hd: [card]}, {hd: [card]}]}};
  assert.deepEqual(exchangePushTargets(before, after), []);
});

// ---- Oprydning og måling ved spil-slut (#52/#98/#109) ----

const over = (before, after) => {
  const ended = [];
  return handleGameTurnUpdate({
    before, after, code: "KODE",
    pushToUser: async () => {},
    markStale: async () => {},
    onGameOver: async (g) => { ended.push(g); },
  }).then(() => ended);
};

test("onGameOver — kaldes én gang, ved selve overgangen til 'over'", async () => {
  const after = {status: "over", uids: [A, B, C, D], log: [1, 2]};
  assert.deepEqual(await over({status: "playing"}, after), [after]);
});

test("onGameOver — ikke ved træk, og ikke ved senere skrivninger", async () => {
  assert.deepEqual(await over({status: "playing"}, {status: "playing"}), []);
  assert.deepEqual(await over({status: "over"}, {status: "over"}), []);
});
