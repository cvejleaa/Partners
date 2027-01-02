import {test} from "node:test";
import assert from "node:assert/strict";
import pkg from "../functions/game_cleanup.js";

function setup({deleteFails = false} = {}) {
  const seen = {deleted: [], stats: 0, info: [], errors: []};
  const ref = (path) => ({
    path,
    doc: (id) => ref(`${path}/${id}`),
    collection: (id) => ref(`${path}/${id}`),
    limit: () => ref(path),
    get: async () => {
      const docs = ["a", "b"].map((u) => ({ref: {path: `${path}/${u}`}}));
      return {docs, empty: false};
    },
  });
  const cleanup = pkg.gameCleanup({
    db: {
      collection: ref,
      batch: () => {
        const paths = [];
        return {
          delete: (r) => paths.push(r.path),
          commit: async () => {
            if (deleteFails) {
              throw Object.assign(new Error("games/KODE"), {code: 7});
            }
            seen.deleted.push(...paths);
          },
        };
      },
    },
    logger: {
      info: (...a) => seen.info.push(a),
      error: (...a) => seen.errors.push(a),
    },
    refreshSiteStats: async () => { seen.stats += 1; },
  });
  return {cleanup, seen};
}

test("slettet og afsluttet spil: presence ryddes, og tallene genberegnes", async () => {
  for (const run of [(c) => c.onDeleted("KODE"),
    (c) => c.onOver("KODE", {log: [1]})]) {
    const {cleanup, seen} = setup();
    await run(cleanup);
    assert.deepEqual(seen.deleted, ["games/KODE/presence/a", "games/KODE/presence/b"]);
    assert.equal(seen.stats, 1);
  }
});

test("afsluttet spil: størrelsen logges", async () => {
  const {cleanup, seen} = setup();
  await cleanup.onOver("KODE", {log: [1, 2, 3]});
  assert.equal(seen.info[0][1].logEntries, 3);
});

test("nyt spil: kun tallene — presence røres ikke", async () => {
  const {cleanup, seen} = setup();
  await cleanup.onCreated();
  assert.deepEqual(seen.deleted, []);
  assert.equal(seen.stats, 1);
});

test("fejler oprydningen, kommer tallene stadig — og spil-koden logges ikke", async () => {
  const {cleanup, seen} = setup({deleteFails: true});
  await cleanup.onDeleted("KODE");
  assert.equal(seen.stats, 1);
  assert.equal(seen.errors.length, 1);
  assert.ok(!JSON.stringify(seen.errors).includes("KODE"));
});
