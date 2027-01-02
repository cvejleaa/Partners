// Scripts og site-tal mod Firestore- og Auth-emulatoren: de skriver i
// produktionsdata, så de skal være kørt, ikke kun læst. Køres med
// `npm run test:backend` (kræver `npm --prefix functions install`).
import {beforeEach, test} from "node:test";
import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {createRequire} from "node:module";
import {fileURLToPath} from "node:url";

const root = fileURLToPath(new URL("../functions/", import.meta.url));
const req = createRequire(root);
const PROJECT = "demo-partners";
// Aldrig mod noget ægte: uden emulatorerne stopper vi her.
assert.ok(process.env.FIRESTORE_EMULATOR_HOST);
assert.ok(process.env.FIREBASE_AUTH_EMULATOR_HOST);

req("firebase-admin/app").initializeApp({projectId: PROJECT});
const db = req("firebase-admin/firestore").getFirestore("partners");
const {Timestamp} = req("firebase-admin/firestore");
const auth = req("firebase-admin/auth").getAuth();
const {readSiteStats} = req("./site_stats_store.js");

const get = async (path) => (await db.doc(path).get()).data();
const APPLY = ["--apply", `--project=${PROJECT}`];
function run(script, args = [], env = {}) {
  const r = spawnSync("node", [`${root}scripts/${script}.js`, ...args],
      {encoding: "utf8", env: {...process.env, GCLOUD_PROJECT: PROJECT, ...env}});
  return {status: r.status, out: r.stdout + r.stderr};
}

beforeEach(async () => {
  for (const c of await db.listCollections()) await db.recursiveDelete(c);
  const {users} = await auth.listUsers();
  await auth.deleteUsers(users.map((u) => u.uid));
});

test("--apply uden det rigtige --project skriver intet", async () => {
  await db.doc("games/VÆK/presence/u").set({t: Timestamp.now()});
  for (const args of [["--apply"], ["--apply", "--project=andet"]]) {
    assert.equal(run("cleanup_presence", args).status, 1);
  }
  assert.ok(await get("games/VÆK/presence/u"));
});

test("cleanup_presence: kun slettede og afsluttede spil", async () => {
  await db.doc("games/GANG").set({status: "playing"});
  await db.doc("games/SLUT").set({status: "over"});
  for (const g of ["GANG", "SLUT", "VÆK"]) {
    await db.doc(`games/${g}/presence/u`).set({t: Timestamp.now()});
  }
  assert.equal(run("cleanup_presence").status, 0);
  assert.ok(await get("games/VÆK/presence/u"), "tør-kørsel skriver intet");
  assert.equal(run("cleanup_presence", APPLY).status, 0);
  assert.ok(await get("games/GANG/presence/u"));
  assert.ok(await get("games/SLUT"), "selve spillet bliver");
  assert.equal(await get("games/SLUT/presence/u"), undefined);
  assert.equal(await get("games/VÆK/presence/u"), undefined);
});

test("cleanup_presence: ALT ryddes, også over flere batches", async () => {
  const writer = db.bulkWriter();
  for (let i = 0; i < 450; i++) {
    for (const u of ["u1", "u2"]) {
      writer.set(db.doc(`games/G${i}/presence/${u}`), {t: Timestamp.now()});
    }
  }
  await writer.close();
  const r = run("cleanup_presence", APPLY);
  assert.equal(r.status, 0, r.out);
  assert.match(r.out, /Slettet: 900\. Tilbage: 0\./);
  assert.equal((await db.collectionGroup("presence").count().get()).data().count, 0);
});

test("cleanup_presence: sletter databasen ikke, siger scriptet det højt", async () => {
  // Præcis fejlen fra produktion: "Slettet.", mens alt stod der endnu.
  await db.doc("games/VÆK/presence/u").set({t: Timestamp.now()});
  const sabotage = fileURLToPath(new URL("no_commit.cjs", import.meta.url));
  const r = run("cleanup_presence", APPLY,
      {NODE_OPTIONS: `--require=${sabotage}`});
  assert.match(r.out, /Tilbage: 1\./);
  assert.equal(r.status, 1);
});

test("spil-slut/-slet rydder spillets egne stempler — ikke naboens", async () => {
  const {gameCleanup} = req("./game_cleanup.js");
  for (const g of ["A", "B"]) {
    await db.doc(`games/${g}/presence/u`).set({t: Timestamp.now()});
  }
  const errors = [];
  await gameCleanup({db, refreshSiteStats: async () => {},
    logger: {info() {}, error: (...a) => errors.push(a)}}).onDeleted("A");
  assert.deepEqual(errors, []);
  assert.equal(await get("games/A/presence/u"), undefined);
  assert.ok(await get("games/B/presence/u"));
});

test("migrate_emails: login-kontoen er sandheden, og loggen er ren", async () => {
  await auth.createUser({uid: "anna", email: "Anna@x.dk"});
  await auth.createUser({uid: "snyd", email: "snyd@x.dk"});
  await auth.createUser({uid: "uindekseret", email: "ui@x.dk"});
  await db.doc("users/anna").set(
      {displayName: "A", email: "Anna@x.dk", emailLower: "anna@x.dk"});
  await db.doc("users/snyd").set({emailLower: "anna@x.dk"});
  await db.doc("users/uindekseret").set({displayName: "U"});
  await db.doc("users/spøgelse").set({emailLower: "g@x.dk"});

  const dry = run("migrate_emails");
  assert.equal(dry.status, 0, dry.out);
  assert.ok((await get("users/anna")).email, "tør-kørsel skriver intet");
  const r = run("migrate_emails", APPLY);
  assert.equal(r.status, 0, r.out);
  assert.deepEqual(await get("users/anna"), {displayName: "A"});
  assert.deepEqual(await get("users/snyd"), {});
  assert.deepEqual(await get("users/spøgelse"), {});
  assert.deepEqual(await get("emailIndex/anna@x.dk"), {uid: "anna"});
  assert.deepEqual(await get("emailIndex/snyd@x.dk"), {uid: "snyd"});
  assert.deepEqual(await get("emailIndex/ui@x.dk"), {uid: "uindekseret"});
  assert.equal(await get("emailIndex/g@x.dk"), undefined);
  for (const secret of ["anna", "snyd", "x.dk"]) {
    assert.ok(!(dry.out + r.out).includes(secret), `loggen røber ${secret}`);
  }
});

test("backfill_finished_at: dato sættes, og statistikken tælles FORFRA", async () => {
  // Uden nulstillingen af cursoren blev spillet talt to gange: det er allerede
  // talt med, men får nu en dato efter cursoren (QC-fund).
  await db.doc("games/GAMMEL").set({status: "over", uids: ["spiller1", null]});
  await db.doc("userStats/spiller1").set(
      {gamesPlayed: 1, lastCountedFinishedAt: Timestamp.fromMillis(0)});
  await db.doc("userStats/spiller2").set(
      {gamesPlayed: 1, lastCountedFinishedAt: Timestamp.fromMillis(0)});
  const ci = {GITHUB_ACTIONS: "true"};
  const dry = run("backfill_finished_at", [], ci);
  assert.equal((await get("games/GAMMEL")).finishedAt, undefined);
  assert.ok(!dry.out.includes("GAMMEL"), "spil-koden må ikke stå i loggen");
  const r = run("backfill_finished_at", APPLY, ci);
  assert.equal(r.status, 0, r.out);
  assert.ok((await get("games/GAMMEL")).finishedAt);
  const s = await get("userStats/spiller1");
  assert.equal(s.lastCountedFinishedAt, undefined);
  assert.ok(s.staleSince);
  assert.equal(s.gamesPlayed, 1);
  assert.ok((await get("userStats/spiller2")).lastCountedFinishedAt,
      "andre spillere røres ikke");
});

test("count_abandoned tæller på seneste handling", async () => {
  const ago = (d) => Timestamp.fromMillis(Date.now() - d * 864e5);
  await db.doc("games/A").set({status: "playing", createdAt: ago(99), lastActionAt: ago(1)});
  await db.doc("games/B").set({status: "playing", lastActionAt: ago(40)});
  await db.doc("games/C").set({status: "lobby", createdAt: ago(20)});
  const r = run("count_abandoned");
  assert.match(r.out, /lobby: 1 i alt — 1 {2}0 {2}0 {2}0/);
  assert.match(r.out, /playing: 2 i alt — 1 {2}1 {2}0 {2}0/);
});

test("site-tallene: lobby + i gang, uden solospil — og kan ikke forfalskes", async () => {
  await db.doc("games/L").set({status: "lobby"});
  await db.doc("games/P").set({status: "playing"});
  await db.doc("games/O1").set({status: "over", state: {hn: 10}});
  await db.doc("games/O2").set({status: "over", state: {hn: 20}});
  await db.doc("games/AI").set({status: "over", mode: "ai", state: {hn: 3}});
  await db.doc("games/FALSK").set({status: "playing", mode: "ai"});
  const want = {live: 3, finished: 2, avgHands: 15};
  assert.deepEqual(await readSiteStats(db), want);
  assert.equal(run("refresh_site_stats").status, 0);
  assert.equal(await get("config/siteStats"), undefined);
  assert.equal(run("refresh_site_stats", APPLY).status, 0);
  const {updatedAt, ...rest} = await get("config/siteStats");
  assert.ok(updatedAt);
  assert.deepEqual(rest, want);
});
