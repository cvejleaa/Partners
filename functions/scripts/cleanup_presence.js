// Ryd forældreløse presence-stempler op (#52/#109): spillet er slettet eller
// afsluttet. Nye ryddes af onGameDeleted/onGameTurn; dette tager de gamle.
// Skriver kun TAL ud.
//
//   node functions/scripts/cleanup_presence.js                     (tør-kørsel)
//   node functions/scripts/cleanup_presence.js --apply --project=<id>
//
// Spørger på STEMPLERNE (collectionGroup), ikke på spillene: første udgave gik
// gennem games.listDocuments() og skrev "Slettet.", mens hundredvis stod
// tilbage (målt i produktion 2/1 2027: 501, 389, 347 i tre kørsler i træk).
// Årsagen er ikke bevist. Derfor tælles der også EFTER, og rester er en fejl —
// dog kan et enkelt stempel komme fra en gammel fane; så kør igen.
const {openDb, fail} = require("./_guard");

const BATCH = 400;

async function survey(db) {
  const byGame = new Map();
  const stamps = await db.collectionGroup("presence").select().get();
  for (const d of stamps.docs) {
    const game = d.ref.parent.parent;
    if (!game || game.parent.id !== "games") continue;
    if (!byGame.has(game.path)) byGame.set(game.path, {game, refs: []});
    byGame.get(game.path).refs.push(d.ref);
  }
  const out = {deletedGame: 0, overGame: 0, kept: 0, orphans: []};
  const groups = [...byGame.values()];
  for (let i = 0; i < groups.length; i += BATCH) {
    const part = groups.slice(i, i + BATCH);
    const games = await db.getAll(...part.map((g) => g.game),
      {fieldMask: ["status"]});
    games.forEach((snap, k) => {
      const {refs} = part[k];
      if (snap.exists && snap.get("status") !== "over") {
        out.kept += refs.length;
        return;
      }
      out[snap.exists ? "overGame" : "deletedGame"] += refs.length;
      out.orphans.push(...refs);
    });
  }
  return out;
}

async function main() {
  const {db, apply} = openDb();
  const found = await survey(db);
  console.log(`Stempler under slettede spil:   ${found.deletedGame}`);
  console.log(`Stempler under afsluttede spil: ${found.overGame}`);
  console.log(`Stempler i aktive spil (røres ikke): ${found.kept}`);
  if (!apply) {
    console.log("TØR-KØRSEL — intet slettet.");
    return;
  }
  for (let i = 0; i < found.orphans.length; i += BATCH) {
    const batch = db.batch();
    found.orphans.slice(i, i + BATCH).forEach((ref) => batch.delete(ref));
    await batch.commit();
  }
  const left = (await survey(db)).orphans.length;
  console.log(`Slettet: ${found.orphans.length}. Tilbage: ${left}.`);
  if (left) process.exitCode = 1;
}

main().catch(fail);
