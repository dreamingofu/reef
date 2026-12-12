"use strict";
// What the web player does with /api/sources and /api/settings: the source picker holds only the four providers (also
// on a server that still lists others, and with a retired one saved as the picked source), while a kept song of any
// origin still streams from the library. The shipped functions run through harness.scope over small stubs.
const test = require("node:test");
const assert = require("node:assert/strict");
const { APP, load, scope } = require("./harness");

const row = (key, isDefault = false) => ({ key, name: key.toUpperCase(), can_keep: key === "yt", codec_label: "", default: isDefault });
const OLD = ["yt", "mc", "nd", "js", "sc", "sp", "ap", "bg", "ml", "gn", "am", "dz", "qb", "td"].map((k) => row(k, k === "mc"));
const NEW = ["yt", "sc", "sp", "ap"].map((k) => row(k, k === "yt"));
const KEPT = { id: "js:rjkrTnma", title: "Old Song", nd_id: "song-9" };

async function app({ sources, settings, picked = null }) {
  const asked = [], noop = () => {};
  const s = scope(["KNOWN", "srcKey", "srcInfo", "canKeep", "currentSource", "isCatalog", "sourceChips", "noResults", "loadSources",
    "loadSettings", "fetchSearch", "libraryOn", "ndIdOf", "playId", "streamUrl", "sourceTag"], {
    L: load("library-core"), M: load("match-core"), DC: load("discovery-core"),
    state: { sources: [NEW[0]], source: picked, settings: {}, library: null, query: "x", view: "home" },
    api: async (path) => { asked.push(path); return path === "/api/sources" ? sources : path === "/api/settings" ? settings : []; },
    esc: String, icon: () => "", emptyState: (...a) => a.join("|"), restoreGen: 0, ndIds: new Map(), cur: () => null, rec: {},
    renderSearch: noop, refreshKeepButtons: noop,
  });
  await Promise.all([s.loadSources(), s.loadSettings()]);
  return { s, asked };
}
const chips = (s) => [...s.sourceChips().matchAll(/data-source="(\w+)"/g)].map((m) => m[1]);

test("the picker holds the four providers on a new server and on one that still lists every old source", async () => {
  for (const sources of [NEW, OLD]) {
    const { s } = await app({ sources, settings: { values: {} } });
    assert.deepEqual(chips(s), ["yt", "sc", "sp", "ap"]);
    assert.match(s.noResults(), /data-source="sc"/); // the way out of an empty YouTube search is a real provider
  }
});

test("a retired source saved as the picked one, or sent as the default, searches YouTube", async () => {
  for (const picked of ["mc", "nd", "td", null]) {
    const { s, asked } = await app({ sources: OLD, settings: { values: {} }, picked });
    assert.equal(s.currentSource(), "yt");
    await s.fetchSearch("q");
    assert.equal(asked.at(-1), "/api/search/all?q=q");
  }
  const { s } = await app({ sources: NEW, settings: { values: {} }, picked: "sp" });
  assert.equal(s.currentSource(), "sp");
});

test("a kept song streams its library copy on new and older servers, whoever it came from", async () => {
  const at = async (sources, settings) => (await app({ sources, settings })).s.streamUrl(KEPT);
  const copy = "/api/stream/nd%3Asong-9", own = "/api/stream/js%3ArjkrTnma";
  assert.equal(await at(NEW, { values: {}, library: { enabled: true } }), copy);
  assert.equal(await at(OLD, { values: {} }), copy); // an older server: "nd" among its sources
  assert.equal(await at(NEW, { values: {}, library: { enabled: false } }), own); // the server plays the saved file
  assert.equal(await at(NEW, { values: { prefer_library: false }, library: { enabled: true } }), own);
  assert.equal(await at(NEW, { values: {} }), own);
});

test("old songs keep their origin's name and can't be kept again; Settings asks for no service connections", async () => {
  const { s } = await app({ sources: NEW, settings: { values: {} } });
  assert.equal(s.sourceTag(KEPT), "JioSaavn");
  for (const id of ["mc:1", "js:1", "td:1", "nd:1", "sp:1"]) assert.equal(s.canKeep(id), false, id);
  assert.equal(s.canKeep("dQw4w9WgXcQ"), true);
  assert.doesNotMatch(require("node:fs").readFileSync(APP, "utf8"), /api\/connections/);
});
