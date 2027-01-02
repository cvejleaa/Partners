// Hvad der sker, når et spil oprettes, slutter eller slettes. Alt med
// firebase-admin injiceres, så koblingen kan testes med `node --test`.
const {gameSizeLogFields} = require("./site_totals");

/**
 * @param {object} deps
 * @param {object} deps.db Firestore
 * @param {object} deps.logger info/error
 * @param {function(): Promise<*>} deps.refreshSiteStats
 * @return {{onCreated: function, onOver: function, onDeleted: function}}
 */
function gameCleanup({db, logger, refreshSiteStats}) {
  // Presence er en subcollection, og Firestore sletter ikke subcollections
  // sammen med dokumentet — uden dette lå stemplerne for evigt (#52/#109).
  // Højst én side: der er ét stempel pr. person, der har åbnet spillet.
  const clearPresence = async (code) => {
    const stamps = await db.collection("games").doc(code)
      .collection("presence").limit(400).get();
    if (stamps.empty) return;
    const batch = db.batch();
    stamps.docs.forEach((d) => batch.delete(d.ref));
    await batch.commit();
  };

  // allSettled: oprydning og tal er uafhængige, og en fejl i den ene må ikke
  // koste den anden. Fejl logges uden spil-kode (se push_log.js).
  const runAll = async (label, tasks) => {
    for (const r of await Promise.allSettled(tasks)) {
      if (r.status === "rejected") {
        logger.error(label, {code: (r.reason || {}).code || "unknown"});
      }
    }
  };

  return {
    onCreated: () => runAll("onGameCreated", [refreshSiteStats()]),
    onDeleted: (code) => runAll("onGameDeleted",
      [clearPresence(code), refreshSiteStats()]),
    onOver: (code, game) => {
      logger.info("game-over", gameSizeLogFields(game));
      return runAll("onGameOver", [clearPresence(code), refreshSiteStats()]);
    },
  };
}

module.exports = {gameCleanup};
