// Ryd forældreløse presence-stempler op (#52/#109): spillet er slettet eller
// afsluttet. Nye ryddes af onGameDeleted/onGameTurn; dette tager de gamle.
// Skriver kun TAL ud.
//
//   node functions/scripts/cleanup_presence.js                     (tør-kørsel)
//   node functions/scripts/cleanup_presence.js --apply --project=<id>
const {openDb} = require("./_guard");

async function main() {
  const {db, apply} = openDb();
  let deletedGame = 0;
  let overGame = 0;
  let kept = 0;
  // listDocuments viser også slettede spil, der kun har en subcollection.
  for (const ref of await db.collection("games").listDocuments()) {
    const stamps = await ref.collection("presence").listDocuments();
    if (!stamps.length) continue;
    const game = await ref.get();
    if (game.exists && game.get("status") !== "over") {
      kept += stamps.length;
      continue;
    }
    if (game.exists) overGame += stamps.length;
    else deletedGame += stamps.length;
    if (apply) await db.recursiveDelete(ref.collection("presence"));
  }
  console.log(`Stempler under slettede spil:   ${deletedGame}`);
  console.log(`Stempler under afsluttede spil: ${overGame}`);
  console.log(`Stempler i aktive spil (røres ikke): ${kept}`);
  console.log(apply ? "Slettet." : "TØR-KØRSEL — intet slettet.");
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
