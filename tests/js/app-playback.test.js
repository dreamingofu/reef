"use strict";
// Playback of a YouTube song moves the playhead only when the user seeks: the shipped load / playAudio / newTrack /
// seekTo and the audio element's `timeupdate` listener run through harness.scope over a fake audio element that logs
// every write to currentTime, and an `api` stub that logs every request.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const { APP, load, scope } = require("./harness");

// static/app.js with its timeupdate listener compiled where it stands, as `const onTimeupdate = () => {` ... `};`.
function appSource() {
  const lines = fs.readFileSync(APP, "utf8").split("\n");
  const at = lines.flatMap((l, i) => (l === '  audio.addEventListener("timeupdate", () => {' ? [i] : []));
  assert.equal(at.length, 1, "one timeupdate listener");
  const end = lines.findIndex((l, i) => i > at[0] && /^  \S/.test(l));
  assert.equal(lines[end], "  });", "the listener closes at its indentation");
  lines[at[0]] = "  const onTimeupdate = () => {";
  lines[end] = "  };";
  return lines.join("\n");
}

const SONG = { id: "kJQP7kiw5Fk", title: "Song", channel: "Artist", duration: 200, source: "yt" };
const flush = () => new Promise((r) => setImmediate(r));

function player({ resume = null } = {}) {
  const asked = [], seeks = [], toasts = [], noop = () => {};
  let at = 0, src = null;
  const audio = {
    paused: true, readyState: 4, duration: 200,
    get currentTime() { return at; },
    set currentTime(t) { seeks.push(t); at = t; },
    get src() { return src; },
    set src(v) { src = v; at = 0; },
    getAttribute: () => src,
    play() { this.paused = false; return Promise.resolve(); },
  };
  const s = scope(["load", "playAudio", "newTrack", "seekTo", "onTimeupdate"], {
    audio, resume, M: load("match-core"), R: load("recovery-core"),
    // Answers any request with a part to skip from the start, as the retired segments API did.
    api: (path) => { asked.push(path); return Promise.resolve([{ start: 0, end: 30, category: "music_offtopic" }]); },
    toast: (m) => toasts.push(m), cur: () => SONG, state: { settings: {}, queue: [SONG], index: 0 },
    rec: { token: 0, busy: false, broken: false, seekTo: null, pos: 0, tries: 0 },
    srcKey: () => "yt", viaLibrary: () => false, streamUrl: (t) => `/api/stream/${t.id}`, duration: () => 200,
    lyr: { times: [] }, sleep: { mode: "" }, posSavedAt: Infinity, pendingPh: null, prefetched: null, prefetchNext: null,
    closeListen: noop, upcomingId: noop, rememberPlay: noop, updatePlayer: noop, markPlaying: noop, setProgress: noop,
    resetLyrics: noop, setMediaMeta: noop, saveSession: noop, renderQueue: noop, autoFill: noop, resolveAhead: noop,
    paintRoute: noop, trackListen: noop, checkSleep: noop, loadPlaceholder: noop, retryNow: noop, setLoading: noop,
    lyrVisible: () => false, syncLyrics: noop, kickLyrics: noop,
  }, { src: appSource() });
  // Plays on from where the playhead is for `secs`, one timeupdate per quarter second.
  const play = async (secs) => {
    for (let k = 0; k < secs * 4; k++) { at += 0.25; s.onTimeupdate(); await flush(); }
  };
  return { s, audio, asked, seeks, toasts, play };
}

test("a song plays straight through: no segment lookup, no automatic seek", async () => {
  const p = player();
  p.s.load();
  await flush();
  await p.play(40);
  assert.equal(p.audio.currentTime, 40);
  assert.deepEqual([p.asked, p.seeks, p.toasts], [[], [], []]);
});

test("a restored session plays on without a segment lookup or an automatic seek", async () => {
  const p = player({ resume: { position: 0 } });
  p.s.playAudio();
  await flush();
  await p.play(40);
  assert.equal(p.audio.currentTime, 40);
  assert.deepEqual([p.asked, p.seeks, p.toasts], [[], [], []]);
});

test("a user's seek lands exactly where asked and playback goes on from there", async () => {
  const p = player();
  p.s.load();
  await flush();
  p.s.seekTo(120);
  await p.play(5);
  p.s.seekTo(5);
  await p.play(10);
  assert.deepEqual(p.seeks, [120, 5]);
  assert.equal(p.audio.currentTime, 15);
});
