// "Hele siden"-tallene i config/siteStats.
//
// Klienten talte dem selv, men det krævede, at enhver konto måtte LISTE alle
// spil (#66). Nu tæller serveren med aggregat-forespørgsler (~1 read pr. 1000
// docs), og kun når tallene kan have ændret sig: et spil oprettes, slutter
// eller slettes (index.js). Kan også startes i hånden:
// scripts/refresh_site_stats.js.
const {AggregateField, FieldValue} = require("firebase-admin/firestore");
const {siteTotals} = require("./site_totals");

async function readSiteStats(db) {
  const games = db.collection("games");
  const over = games.where("status", "==", "over");
  // over OG ai: en klient kan oprette mode:"ai" med en anden status, og så
  // ville fradraget blive for stort (security-fund).
  const ai = over.where("mode", "==", "ai");
  const count = async (q) => (await q.count().get()).data().count;
  // Gennemsnittet kan kræve et sammensat indeks (se firestore.indexes.json).
  // Bygges det stadig, udelades tallet — antallene må ikke falde med det.
  const hands = async (q) => {
    try {
      const a = AggregateField.average("state.hn");
      return (await q.aggregate({a}).get()).data().a;
    } catch (e) {
      console.warn(`siteStats: intet gennemsnit (${e.code})`);
      return null;
    }
  };
  const [live, overN, aiN, overHands, aiHands] = await Promise.all([
    count(games.where("status", "in", ["lobby", "playing"])),
    count(over), count(ai), hands(over), hands(ai),
  ]);
  return siteTotals({
    live,
    over: {n: overN, hands: overHands},
    ai: {n: aiN, hands: aiHands},
  });
}

async function writeSiteStats(db) {
  const totals = await readSiteStats(db);
  await db.collection("config").doc("siteStats")
    .set({...totals, updatedAt: FieldValue.serverTimestamp()});
  return totals;
}

module.exports = {readSiteStats, writeSiteStats};
