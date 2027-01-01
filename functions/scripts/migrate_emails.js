// Flyt e-mails fra de læsbare profiler (users) til emailIndex (#67).
//
// Klienten flytter sin EGEN e-mail ved næste app-start; dette script tager de
// brugere, der ikke åbner appen. Skriver kun TAL ud — loggen kan være offentlig.
//
//   node functions/scripts/migrate_emails.js                       (tør-kørsel)
//   node functions/scripts/migrate_emails.js --apply --project=<id>
const {getAuth} = require("firebase-admin/auth");
const {FieldValue} = require("firebase-admin/firestore");
const {openDb, paged} = require("./_guard");

async function main() {
  const {db, apply} = openDb();
  let total = 0;
  let withEmail = 0;
  let moved = 0;
  let mismatch = 0;
  let noAccount = 0;
  for await (const d of paged(db.collection("users"))) {
    total++;
    if (d.get("email") === undefined && d.get("emailLower") === undefined) {
      continue;
    }
    withEmail++;
    // Feltet er skrevet af klienten og kan være løgn. Login-kontoen er
    // sandheden — ellers kunne en falsk profil kapre en andens adresse.
    let email = null;
    try {
      email = ((await getAuth().getUser(d.id)).email || "").toLowerCase();
    } catch (e) {
      if (e.code !== "auth/user-not-found") throw e;
      noAccount++;
    }
    if (email !== null && email !== `${d.get("emailLower") || ""}`) mismatch++;
    if (!apply) continue;
    const batch = db.batch();
    if (email && !email.includes("/")) {
      batch.set(db.collection("emailIndex").doc(email), {uid: d.id});
    }
    batch.update(d.ref,
      {email: FieldValue.delete(), emailLower: FieldValue.delete()});
    await batch.commit();
    moved++;
  }
  console.log(`Profiler i alt:                    ${total}`);
  console.log(`Bærer stadig e-mail:               ${withEmail}`);
  console.log(`  heraf afviger fra login-kontoen: ${mismatch}`);
  console.log(`  heraf uden login-konto:          ${noAccount}`);
  console.log(apply ? `Flyttet:                           ${moved}` :
    "TØR-KØRSEL — intet skrevet.");
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
