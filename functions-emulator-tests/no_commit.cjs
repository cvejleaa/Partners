// Kun til test: lader som om sletningen lykkes uden at gøre noget.
const req = require("module").createRequire(`${__dirname}/../functions/`);
req("@google-cloud/firestore").WriteBatch.prototype.commit = async () => [];
