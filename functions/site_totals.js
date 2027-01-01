// Rene hjælpere til site-tallene og spil-størrelsen — uden firebase-admin, så
// de kan testes med `node --test` (samme mønster som game_over.js).

/**
 * "Hele siden"-tallene. AI-solospil (mode 'ai') tæller IKKE med; de er alle
 * status 'over', så de trækkes fra det samlede antal og gennemsnit.
 * @param {{live: number, over: {n: number, hands: number|null},
 *   ai: {n: number, hands: number|null}}} agg
 * @return {{live: number, finished: number, avgHands: number|null}}
 */
function siteTotals({live, over, ai}) {
  const finished = Math.max(0, over.n - ai.n);
  let avgHands = null;
  if (finished > 0 && typeof over.hands === "number") {
    // Kan AI-gennemsnittet ikke læses, vises intet tal frem for et forkert.
    if (ai.n === 0) avgHands = over.hands;
    else if (typeof ai.hands === "number") {
      avgHands = (over.hands * over.n - ai.hands * ai.n) / finished;
    }
  }
  return {live, finished, avgHands};
}

/** Advar i god tid: reglerne stopper loggen ved 3000, Firestore ved 1 MiB. */
const WARN_LOG_ENTRIES = 2000;

/**
 * Måling af spil-dokumentets størrelse ved spil-slut (#98). Intet uid og ingen
 * spil-kode — samme grænse som push_log.js.
 * @param {object} game spil-dokumentet
 * @return {{event: string, logEntries: number, approxBytes: number,
 *   large: boolean}}
 */
function gameSizeLogFields(game) {
  const log = Array.isArray((game || {}).log) ? game.log : [];
  return {
    event: "game-over",
    logEntries: log.length,
    // JSON-længden er en tilnærmelse til Firestores egen opgørelse.
    approxBytes: Buffer.byteLength(JSON.stringify(game || {})),
    large: log.length >= WARN_LOG_ENTRIES,
  };
}

module.exports = {siteTotals, gameSizeLogFields, WARN_LOG_ENTRIES};
