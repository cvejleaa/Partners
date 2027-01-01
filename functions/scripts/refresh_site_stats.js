// Beregn "Hele siden"-tallene nu (config/siteStats) — fx lige efter første
// deploy, hvor dokumentet endnu ikke findes, og skærmen viser "–".
//
//   node functions/scripts/refresh_site_stats.js                   (tør-kørsel)
//   node functions/scripts/refresh_site_stats.js --apply --project=<id>
const {openDb, fail} = require("./_guard");
const {readSiteStats, writeSiteStats} = require("../site_stats_store");

async function main() {
  const {db, apply} = openDb();
  console.log(await (apply ? writeSiteStats(db) : readSiteStats(db)));
  console.log(apply ? "Skrevet." : "TØR-KØRSEL — intet skrevet.");
}

main().catch(fail);
