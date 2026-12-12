"use strict";
// services-core (SV): the Sources sheet's Services block from /api/connections; fixed text, textContent-only DOM.
const { test } = require("node:test");
const assert = require("node:assert/strict");
const { load } = require("./harness");

const SV = load("services-core");

const HOSTILE = '<img src=x onerror=alert(1)> https://evil.example/connect';
const row = (key, extra = {}) => ({
  key, name: "x", state: "unavailable", connected: false, expires_at: "", pending_expires_at: "",
  connection_service: "reef-direct-v1", authorization: "none", ...extra,
});
const gate = (key, reason) => row(key, { error: "setup_required", setup: { reason, catalog: true, full_audio: false, message: HOSTILE, hint: HOSTILE } });
const byKey = (views) => Object.fromEntries(views.map((v) => [v.key, v]));

test("rows: fixed order, fixed text, every server string ignored", () => {
  const views = SV.rows({ connections: [
    gate("qb", "partner_keys_required"), gate("dz", "playback_contract_unavailable"),
    gate("am", "api_access_required"), gate("td", "client_id_required"),
  ] });
  assert.deepEqual(views.map((v) => v.key), ["td", "am", "dz", "qb"]);
  assert.deepEqual(views.map((v) => v.name), ["TIDAL", "Amazon Music", "Deezer", "Qobuz"]);
  const v = byKey(views);
  assert.equal(v.td.status, "Setup required");
  assert.match(v.td.detail, /tools\/configure_tidal\.py/);
  for (const k of ["am", "dz", "qb"]) assert.equal(v[k].status, "Not available");
  for (const x of views) {
    assert.equal(x.tone, "off");
    assert.ok(!JSON.stringify(x).includes("evil") && !JSON.stringify(x).includes("<img"), x.key);
  }
});

test("rows: TIDAL linked is 'Account linked' with playback unverified, never more", () => {
  const linked = row("td", { state: "connected", connected: true, authorization: "linked", playback: "unverified", expires_at: "2026-10-23T10:00:00Z" });
  const v = byKey(SV.rows({ connections: [linked] }));
  assert.equal(v.td.status, "Account linked");
  assert.match(v.td.detail, /^Playback unverified/);
  assert.equal(v.td.tone, "ok");
  // connected without the linked authorization (or contradictory fields) is not shown as linked
  for (const bad of [{ authorization: "none" }, { connected: false }, { authorization: undefined }]) {
    const w = byKey(SV.rows({ connections: [{ ...linked, ...bad }] }));
    assert.notEqual(w.td.status, "Account linked", JSON.stringify(bad));
  }
});

test("rows: TIDAL states point at the iPhone app or the server, never a web sign-in", () => {
  const states = {
    pending: row("td", { state: "pending", pending_expires_at: "2026-10-23T10:10:00Z" }),
    expired: row("td", { state: "expired" }),
    not_connected: row("td", { state: "not_connected" }),
    invalid: gate("td", "config_invalid"),
    store: row("td", { error: "store_error" }),
  };
  const got = Object.fromEntries(Object.entries(states).map(([k, r]) => [k, byKey(SV.rows({ connections: [r] })).td]));
  assert.equal(got.pending.status, "Linking…");
  assert.match(got.pending.detail, /iPhone app/);
  assert.equal(got.expired.status, "Link expired");
  assert.match(got.expired.detail, /iPhone app/);
  assert.equal(got.not_connected.status, "Not linked");
  assert.match(got.not_connected.detail, /iPhone app/);
  assert.equal(got.invalid.status, "Setup unusable");
  assert.match(got.invalid.detail, /configure_tidal/);
  assert.match(got.store.detail, /storage/);
  for (const x of Object.values(got)) assert.ok(!/https?:|browser|web/i.test(x.detail), x.detail);
});

test("rows: missing marker, wrong provider gate, duplicates and junk are never usable", () => {
  const noMarker = byKey(SV.rows({ connections: [{ ...gate("am", "api_access_required"), connection_service: undefined }] }));
  assert.equal(noMarker.am.status, "Server needs an update");
  const oldTd = byKey(SV.rows({ connections: [{ ...row("td", { state: "connected", connected: true, authorization: "linked" }), connection_service: "gateway" }] }));
  assert.equal(oldTd.td.status, "Server needs an update");
  const wrong = byKey(SV.rows({ connections: [gate("am", "partner_keys_required"), gate("td", "api_access_required")] }));
  assert.equal(wrong.am.status, "Unavailable");
  assert.equal(wrong.td.status, "Unavailable");
  const dup = byKey(SV.rows({ connections: [gate("qb", "partner_keys_required"), gate("qb", "partner_keys_required")] }));
  assert.equal(dup.qb.status, "Unavailable");
  for (const payload of [null, {}, { connections: "x" }, { connections: [null, 5, "td"] }]) {
    const views = SV.rows(payload);
    assert.deepEqual(views.map((v) => [v.key, v.status]), [["td", "Unavailable"], ["am", "Unavailable"], ["dz", "Unavailable"], ["qb", "Unavailable"]]);
  }
});

// A minimal document: records what was built; innerHTML / outerHTML are traps.
function fakeDoc() {
  const made = [];
  const node = (tag) => {
    const n = {
      tag, className: "", children: [], attrs: {}, disabled: false, _text: undefined,
      appendChild(c) { this.children.push(c); return c; },
      setAttribute(k, v) { this.attrs[k] = String(v); },
      set textContent(v) { this._text = String(v); },
      get textContent() { return this._text ?? this.children.map((c) => c.textContent).join(""); },
    };
    for (const p of ["innerHTML", "outerHTML", "insertAdjacentHTML"]) {
      Object.defineProperty(n, p, { get() { throw new Error(`${p} read`); }, set() { throw new Error(`${p} written`); } });
    }
    made.push(n);
    return n;
  };
  return { made, createElement: node };
}

test("build: textContent-only rows plus a Refresh action, no links or connect buttons", () => {
  const doc = fakeDoc();
  const views = SV.rows({ connections: [gate("td", "client_id_required"), { ...gate("am", "api_access_required"), name: HOSTILE }] });
  const box = SV.build(doc, views);
  const all = doc.made;
  assert.ok(!all.some((n) => n.tag === "a" || n.tag === "form" || n.tag === "iframe"));
  const buttons = all.filter((n) => n.tag === "button");
  assert.equal(buttons.length, 1);
  assert.equal(buttons[0].attrs["data-st"], "refresh-services");
  assert.equal(buttons[0].textContent, "Refresh");
  const rowsBuilt = all.filter((n) => n.className === "hl-row");
  assert.equal(rowsBuilt.length, 4);
  assert.ok(box.textContent.includes("TIDAL") && box.textContent.includes("Setup required"));
  assert.ok(!box.textContent.includes("evil") && !box.textContent.includes("<img"));
  assert.deepEqual(all.filter((n) => n.tag === "i").map((n) => n.className), ["hl-dot disabled", "hl-dot disabled", "hl-dot offline", "hl-dot offline"]);
});

test("build: busy disables Refresh; a failed first read says so", () => {
  const busy = fakeDoc();
  SV.build(busy, null, { busy: true });
  const b = busy.made.find((n) => n.tag === "button");
  assert.equal(b.disabled, true);
  assert.equal(b.textContent, "Checking…");
  const failed = fakeDoc();
  const box = SV.build(failed, null, { failed: true });
  assert.match(box.textContent, /Couldn't read Reef's services/);
  assert.ok(!failed.made.some((n) => n.className === "hl-row"));
});
