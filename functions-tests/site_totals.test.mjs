import {test} from "node:test";
import assert from "node:assert/strict";
import pkg from "../functions/site_totals.js";

const {siteTotals, gameSizeLogFields, WARN_LOG_ENTRIES} = pkg;

test("siteTotals — AI-solospil trækkes ud af både antal og gennemsnit", () => {
  // 10 afsluttede à 8 hænder i snit, heraf 4 mod AI à 5: (80 - 20) / 6 = 10.
  // Glemmes fradraget, bliver tallene 10 og 8.
  assert.deepEqual(
      siteTotals({live: 3, over: {n: 10, hands: 8}, ai: {n: 4, hands: 5}}),
      {live: 3, finished: 6, avgHands: 10});
});

test("siteTotals — ingen AI-spil: gennemsnittet bruges direkte", () => {
  assert.equal(siteTotals({live: 0, over: {n: 2, hands: 7},
    ai: {n: 0, hands: null}}).avgHands, 7);
});

test("siteTotals — ingen rigtige spil, eller ukendt AI-snit: intet tal", () => {
  assert.deepEqual(siteTotals({live: 0, over: {n: 2, hands: 7},
    ai: {n: 2, hands: 7}}), {live: 0, finished: 0, avgHands: null});
  assert.equal(siteTotals({live: 0, over: {n: 3, hands: 7},
    ai: {n: 1, hands: null}}).avgHands, null);
});

test("gameSizeLogFields — måler loggen, og lækker hverken navne eller uid", () => {
  const game = {names: ["Anna"], uids: ["uid-anna"], log: [{a: 1}, {a: 2}]};
  const f = gameSizeLogFields(game);
  assert.deepEqual(Object.keys(f).sort(),
      ["approxBytes", "event", "large", "logEntries"]);
  assert.equal(f.logEntries, 2);
  assert.equal(f.large, false);
  assert.equal(f.approxBytes, JSON.stringify(game).length);
  assert.equal(gameSizeLogFields({log: Array(WARN_LOG_ENTRIES).fill(0)}).large, true);
  assert.equal(gameSizeLogFields(undefined).logEntries, 0);
});
