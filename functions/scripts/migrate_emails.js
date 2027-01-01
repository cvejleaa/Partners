// Flyt e-mails fra de læsbare profiler (users) til emailIndex (#67).
//
// Klienten flytter sin EGEN e-mail ved næste app-start; dette script tager de
// brugere, der ikke åbner appen. Skriver kun TAL ud — loggen kan være offentlig.
//
//   node functions/scripts/migrate_emails.js                       (tør-kørsel)
//   node functions/scripts/migrate_emails.js --apply --project=<id>
const {getAuth} = require("firebase-admin/auth");
const {FieldValue} = require("firebase-admin/firestore");
const {openDb, paged, fail} = require("./_guard");

async function main() {
  const {db, apply} = openDb();
  let total = 0;
  let withEmail = 0;
  let moved = 0;
  let mismatch = 0;
  let noAccount = 0;
  let unindexed = 0;
  for await (const d of paged(db.collection("users"))) {
    total++;
    const exposed = d.get("email") !== undefined ||
      d.get("emailLower") !== undefined;
    // Feltet er skrevet af klienten og kan være løgn. Login-kontoen er
    // sandheden — ellers kunne en falsk profil kapre en andens adresse.
    let email = "";
    try {
      email = ((await getAuth().getUser(d.id)).email || "").toLowerCase();
    } catch (e) {
      if (e.code !== "auth/user-not-found") throw e;
      if (exposed) noAccount++;
    }
    if (exposed) {
      withEmail++;
      if (email && email !== `${d.get("emailLower") || ""}`) mismatch++;
    }
    // ALLE profiler, ikke kun dem med feltet: en indeks-skrivning, der fejlede
    // ved oprettelsen, ville ellers gøre brugeren umulig at finde for altid.
    const ref = email && !email.includes("/") ?
      db.collection("emailIndex").doc(email) : null;
    const missing = ref !== null && (await ref.get()).get("uid") !== d.id;
    if (missing) unindexed++;
    if (!apply || (!exposed && !missing)) continue;
    const batch = db.batch();
    if (missing) batch.set(ref, {uid: d.id});
    if (exposed) {
      batch.update(d.ref,
        {email: FieldValue.delete(), emailLower: FieldValue.delete()});
    }
    await batch.commit();
    moved++;
  }
  console.log(`Profiler i alt:                    ${total}`);
  console.log(`Bærer stadig e-mail:               ${withEmail}`);
  console.log(`  heraf afviger fra login-kontoen: ${mismatch}`);
  console.log(`  heraf uden login-konto:          ${noAccount}`);
  console.log(`Mangler i emailIndex:              ${unindexed}`);
  console.log(apply ? `Rettet:                            ${moved}` :
    "TØR-KØRSEL — intet skrevet.");
}

main().catch(fail);
