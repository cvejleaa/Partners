// Cloud Functions for Partners.
//
// Lytter på nye invitationer i users/{uid}/inbox/{x} og sender en
// push-notifikation via FCM til alle modtagerens registrerede tokens.
// Bruger den navngivne Firestore-database 'partners' (ikke default).
//
// Deploy: `firebase deploy --only functions` — kræver Blaze-plan.

const {onDocumentCreated, onDocumentUpdated, onDocumentDeleted} =
  require("firebase-functions/v2/firestore");
const {getFirestore, AggregateField} = require("firebase-admin/firestore");
const {getMessaging} = require("firebase-admin/messaging");
const {initializeApp} = require("firebase-admin/app");
const {FieldValue} = require("firebase-admin/firestore");
const {handleGameTurnUpdate, GAME_CODE_FORM} = require("./game_turn");
const {siteTotals, gameSizeLogFields} = require("./site_totals");
const {logger} = require("firebase-functions");
const {pushLogFields, skippedLogFields, severityFor, STALE_CODES} =
  require("./push_log");

initializeApp();
const db = getFirestore("partners");

/// Send FCM til alle en brugers tokens, ryd stale tokens op, og LOG udfaldet.
///
/// Loggen er hele maalingen af "kom den frem". Se push_log.js for hvad linjen
/// maa indeholde — og hvorfor den ikke maa indeholde mere.
///
/// [present] gives kun for tur-push: sad modtageren og kiggede paa spillet, da
/// vi sendte? Det er det eneste tidspunkt, spoergsmaalet kan besvares —
/// presence-stemplet overskrives ved hvert heartbeat, saa der findes ingen
/// historik at regne baglaens fra bagefter.
async function pushToUser(uid, message, {present = null} = {}) {
  const type = (message.data || {}).type || "unknown";
  const userSnap = await db.collection("users").doc(uid).get();
  const tokens = (userSnap.data() || {}).fcmTokens || [];
  if (!tokens.length) {
    // Denne gren returnerede foer HELT tavst.
    logger.info("push", skippedLogFields(type));
    return;
  }
  const res = await getMessaging().sendEachForMulticast({
    tokens,
    ...message,
  });
  const fields = pushLogFields({type, responses: res.responses, present});
  if (severityFor(fields) === "error") {
    logger.error("push", fields);
  } else {
    logger.info("push", fields);
  }
  const stale = [];
  res.responses.forEach((r, i) => {
    const err = r.error;
    if (!r.success && err && STALE_CODES.includes(err.code)) {
      stale.push(tokens[i]);
    }
  });
  if (stale.length) {
    await db.collection("users").doc(uid).update({
      fcmTokens: FieldValue.arrayRemove(...stale),
    });
  }
}

exports.onInboxCreate = onDocumentCreated(
  {
    document: "users/{uid}/inbox/{inviteId}",
    database: "partners",
    region: "europe-west1",
    // memory: 256MiB (v2-standard). 128MiB var for lidt til firebase-admin +
    // FCM og fik funktionen til at OOM'e/crashe ved kørsel → push-notifikationer
    // udeblev (selvom deployet lykkedes). timeout + maxInstances beholdes som
    // omkostnings-sikkerhedsnet (#12), men memory må ikke skæres under 256MiB.
    memory: "256MiB",
    timeoutSeconds: 30,
    maxInstances: 20,
  },
  async (event) => {
    const snap = event.data;
    if (!snap) return;
    const invite = snap.data() || {};
    if (invite.type !== "gameInvite") return;

    const uid = event.params.uid;

    // Defensiv validering af klient-leveret indhold, så en manipuleret
    // afsender ikke kan lave vildledende/overlange notifikationer eller
    // manipulere deep-link'et. (Firestore-reglerne validerer også, men
    // functionen bør ikke stole blindt på input.)
    const sanitize = (v, max) =>
      (typeof v === "string" ? v : "").replace(/[\r\n]+/g, " ").slice(0, max);
    const fromName = sanitize(invite.fromName, 60) || "En ven";
    const rawCode = sanitize(invite.gameCode, 12);
    // Kun et gyldigt spil-kode-format (A-Z0-9) må ind i deep-link'et.
    const gameCode = GAME_CODE_FORM.test(rawCode) ? rawCode : "";

    // DATA-only: notifikationen vises af service-workeren (onBackgroundMessage)
    // — IKKE også automatisk af browseren. Ellers fik man to notifikationer.
    await pushToUser(uid, {
      data: {
        type: "invite",
        gameCode,
        title: "Partners — invitation",
        body: `${fromName} har inviteret dig til et spil`,
      },
      webpush: {headers: {Urgency: "high", TTL: "600"}},
    });
  }
);

/// To ting sker på SAMME skrivning til games/{code}, i én invocation
/// (tidligere to separate onDocumentUpdated-triggers på samme sti — dobbelt
/// invocation-count for hver eneste skrivning uden funktionel gevinst,
/// forbrugs-fund #37):
///
/// 1. "Din tur"-push: kun rigtige turn-skift (ændret currentPlayerIndex/hånd
///    i play-fasen) fører til en push. Browseren/FCM afgør selv om beskeden
///    vises i appen (synlig fane) eller som systemnotifikation (baggrund),
///    så vi behøver ikke gætte på presence.
/// 2. Stats-forældelse ved spil-slut: en brugers stats skrives kun af
///    brugerens EGEN klient (Firestore-reglerne tillader kun at skrive sit
///    eget dokument), og kun mens dén klient ser spillet slutte. Lå
///    makkerens app i baggrunden, blev deres tal aldrig opdateret — de
///    manglede så i variant-toplisterne, indtil en admin genberegnede alt.
///    Serveren sætter derfor en markør, og hver klient genberegner sine
///    EGNE tal ved næste app-start (StatsRepository.recomputeOwnIfStale).
///    Genberegningen overskriver dokumentet uden markøren, så den rydder
///    sig selv.

// Selve gren-logikken (hvem skal have en "din tur"-push, hvornår skal stats
// markeres forældet) bor i game_turn.js — udskilt så den kan unit-testes med
// `node --test` UDEN emulator (se functions-tests/game_turn.test.mjs). Kun
// selve Firestore/FCM-arbejdet (markStale herunder, pushToUser ovenfor)
// lever her, hvor firebase-admin er initialiseret.
async function markStale(staleUids) {
  // allSettled, ikke all: én afvist skrivning må ikke koste de ØVRIGE
  // deltagere deres markering (og dermed deres opdaterede statistik).
  const results = await Promise.allSettled(
    staleUids.map((uid) =>
      db
        .collection("userStats")
        .doc(uid)
        .set({staleSince: FieldValue.serverTimestamp()}, {merge: true})
    )
  );
  results.forEach((r, i) => {
    if (r.status === "rejected") {
      // Synlig i Cloud Functions-loggen — ellers kunne markeringen kun
      // fejle tavst.
      console.error(
        // INTET uid i loggen — samme graense som push-maalingen (se
        // push_log.js). Positionen er nok til at finde sagen igen i
        // spillets egen uids-liste, uden at Cloud Logging bliver en ny
        // opbevaring af personoplysninger (GDPR-fund).
        `[onGameTurn:stats] kunne ikke markere spiller #${i} af ` +
        `${staleUids.length}: ${r.reason}`
      );
    }
  });
}

/// Genberegn "Hele siden"-tallene til config/siteStats.
///
/// Klienten talte dem selv, men det kraevede, at enhver konto maatte LISTE
/// alle spil (#66). Nu taeller serveren med aggregat-forespoergsler (~1 read
/// pr. 1000 docs), og kun naar tallene kan have aendret sig: et spil oprettes,
/// slutter eller slettes.
async function refreshSiteStats() {
  const games = db.collection("games");
  const over = games.where("status", "==", "over");
  const ai = games.where("mode", "==", "ai");
  const count = async (q) => (await q.count().get()).data().count;
  // Gennemsnittet kraever et sammensat indeks (status/mode + state.hn). Bygges
  // det stadig, udelades tallet — antallene maa ikke falde med det.
  const hands = async (q) => {
    try {
      const a = AggregateField.average("state.hn");
      return (await q.aggregate({a}).get()).data().a;
    } catch (e) {
      logger.warn("siteStats: intet gennemsnit", {code: e.code});
      return null;
    }
  };
  const [live, overN, aiN, overHands, aiHands] = await Promise.all([
    count(games.where("status", "in", ["lobby", "playing"])),
    count(over), count(ai), hands(over), hands(ai),
  ]);
  await db.collection("config").doc("siteStats").set({
    ...siteTotals({
      live,
      over: {n: overN, hands: overHands},
      ai: {n: aiN, hands: aiHands},
    }),
    updatedAt: FieldValue.serverTimestamp(),
  });
}

/// Presence er en subcollection, og Firestore sletter ikke subcollections
/// sammen med dokumentet — uden dette laa stemplerne tilbage for evigt
/// (#52/#109).
const clearPresence = (code) =>
  db.recursiveDelete(db.collection("games").doc(code).collection("presence"));

/// allSettled: oprydning og tal er uafhaengige, og en fejl i den ene maa ikke
/// koste den anden. Fejl logges (uden spil-kode, se push_log.js).
async function runAll(label, tasks) {
  const results = await Promise.allSettled(tasks);
  for (const r of results) {
    if (r.status === "rejected") logger.error(label, {reason: `${r.reason}`});
  }
}

const SMALL = {
  database: "partners",
  region: "europe-west1",
  memory: "256MiB",
  timeoutSeconds: 30,
  maxInstances: 5,
};

exports.onGameCreated = onDocumentCreated(
  {document: "games/{code}", ...SMALL},
  () => runAll("onGameCreated", [refreshSiteStats()])
);

exports.onGameDeleted = onDocumentDeleted(
  {document: "games/{code}", ...SMALL},
  (event) => runAll("onGameDeleted",
    [clearPresence(event.params.code), refreshSiteStats()])
);

exports.onGameTurn = onDocumentUpdated(
  {
    document: "games/{code}",
    database: "partners",
    region: "europe-west1",
    // memory: 256MiB — se onInboxCreate: 128MiB fik firebase-admin til at OOM'e
    // og slog push-notifikationer ihjel. timeout + maxInstances beholdes (#12).
    memory: "256MiB",
    timeoutSeconds: 30,
    maxInstances: 20,
  },
  (event) => handleGameTurnUpdate({
    before: event.data.before.data() || {},
    after: event.data.after.data() || {},
    code: event.params.code,
    pushToUser,
    markStale,
    onGameOver: (game) => {
      logger.info("game-over", gameSizeLogFields(game));
      return runAll("onGameTurn:over",
        [clearPresence(event.params.code), refreshSiteStats()]);
    },
    // Presence ligger i en subcollection, saa opslaget roerer ikke selve
    // spil-doc'et og udloeser derfor ingen ny onGameTurn-invocation.
    presenceAt: async (gameCode, uid) => {
      const snap = await db
          .collection("games").doc(gameCode)
          .collection("presence").doc(uid).get();
      const t = (snap.data() || {}).t;
      return t && t.toMillis ? t.toMillis() : null;
    },
  })
);
