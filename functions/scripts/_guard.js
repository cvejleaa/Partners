// Fælles sikkerhedsnet for engangs-scripts: tør-kørsel er standard, og --apply
// kræver --project=<id>, der matcher legitimationsoplysningerne.
const {initializeApp, getApp} = require("firebase-admin/app");
const {getFirestore} = require("firebase-admin/firestore");

class GuardError extends Error {}

/** Kun fejlKODEN: Admin SDK's tekster kan rumme uid og stier, og loggen i
 * GitHub Actions er offentlig. */
function fail(e) {
  console.error(e instanceof GuardError ? e.message :
    `FEJL: ${e.code || e.name || "ukendt"}`);
  process.exit(1);
}

function openDb() {
  initializeApp(process.env.GCLOUD_PROJECT ?
    {projectId: process.env.GCLOUD_PROJECT} : undefined);
  const apply = process.argv.includes("--apply");
  if (apply) {
    if (!process.env.GCLOUD_PROJECT) {
      throw new GuardError("Sæt GCLOUD_PROJECT=<id> først. Intet er skrevet.");
    }
    const arg = process.argv.find((a) => a.startsWith("--project="));
    const expected = arg && arg.slice("--project=".length);
    const actual = getApp().options.projectId;
    if (!expected || expected !== actual) {
      throw new GuardError("--apply kræver --project=<id>, der matcher projektet " +
        `(${actual}). Intet er skrevet.`);
    }
  }
  return {db: getFirestore("partners"), apply};
}

/** Alle docs i en forespørgsel, i sider — ét kald ad gangen. */
async function* paged(query, size = 300) {
  let after = null;
  for (;;) {
    let q = query.orderBy("__name__").limit(size);
    if (after) q = q.startAfter(after);
    const page = await q.get();
    yield* page.docs;
    if (page.size < size) return;
    after = page.docs[page.docs.length - 1];
  }
}

module.exports = {openDb, paged, fail};
