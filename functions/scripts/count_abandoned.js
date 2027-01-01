// Hvor mange forladte spil er der? (#102) KUN optælling — scriptet kan ikke
// slette. Om og hvornår et spil må ryddes væk, er ejerens valg, og det skal
// træffes på disse tal.
//
//   node functions/scripts/count_abandoned.js
const {openDb, paged} = require("./_guard");

const DAY = 24 * 60 * 60 * 1000;

async function main() {
  const {db} = openDb();
  const now = Date.now();
  const limits = [14, 30, 60, 90];
  const out = {
    lobby: {total: 0, ...Object.fromEntries(limits.map((d) => [d, 0]))},
    playing: {total: 0, ...Object.fromEntries(limits.map((d) => [d, 0]))},
  };
  const query = db.collection("games")
    .where("status", "in", ["lobby", "playing"])
    .select("status", "lastActionAt", "createdAt");
  for await (const d of paged(query)) {
    const row = out[d.get("status")];
    row.total++;
    const t = d.get("lastActionAt") || d.get("createdAt") || d.updateTime;
    const age = (now - t.toMillis()) / DAY;
    for (const l of limits) if (age > l) row[l]++;
  }
  console.log("Dage uden handling:", limits.map((l) => `>${l}`).join("  "));
  for (const s of ["lobby", "playing"]) {
    console.log(`${s}: ${out[s].total} i alt —`,
      limits.map((l) => out[s][l]).join("  "));
  }
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
