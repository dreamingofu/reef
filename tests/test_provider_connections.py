"""Reef's own provider connection service (sources/provider_connections.py) as production runs it: the real default
seam (signed_session.default_host()), the real app with its registered connections Blueprint and the four actual
adapters built with no host (so they look the default up themselves), offline.

The boundary is observed, not assumed: a Python audit hook records every filesystem event naming the old
signed_sessions/ directory and every socket connect / DNS lookup, requests.Session.send is a tripwire, and building
the legacy SignedSessionHost fails the test. The old directory holds real legacy records (a valid Amazon session, an
expired Deezer one) written by the legacy host itself; they must stay byte-identical through every operation,
Disconnect included.
"""
import json
import os
import sys
from types import SimpleNamespace

import pytest
import requests

import config
import connection_api
import errors
import settings
import sources
import streamer
from sources import provider_connections as pc
from sources import signed_session
from sources import tidal_direct
from tests.test_signed_integration import AM, DZ, FLAGS, LEAKS, NOW, QB, TD, _build, env  # noqa: F401
from tests.test_signed_session import INSTALL, SECRET, SID, T0, FakeResponse, make_host, session_body

KEYS = ("am", "dz", "qb", "td")
TRACKS = {"am": AM, "dz": DZ, "qb": QB, "td": TD}
REASONS = {"am": "api_access_required", "dz": "playback_contract_unavailable", "qb": "partner_keys_required",
           "td": "client_id_required"}
GRANT = "grant-abc.DEF_123~x"
STATE = "5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea"
STATE43 = "5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5e_"
CODE = "code-abc.DEF_123~x"

_LEGACY_INIT = signed_session.SignedSessionHost.__init__
_watch = {"on": False, "prefix": None, "events": []}


def _audit(event, args):
    if not _watch["on"]:
        return
    if event.startswith("socket.") and event in ("socket.connect", "socket.getaddrinfo", "socket.gethostbyname",
                                                 "socket.sendto", "socket.bind"):
        _watch["events"].append((event, "network"))
        return
    prefix = _watch["prefix"]
    for arg in args if isinstance(args, tuple) else ():
        if isinstance(arg, (str, bytes, os.PathLike)):
            try:
                text = os.fsdecode(arg)
            except (TypeError, ValueError):
                continue
            if prefix and os.path.abspath(text).startswith(prefix):
                _watch["events"].append((event, text))


sys.addaudithook(_audit)  # audit hooks can't be removed: it records only while a test turns it on


def snapshot(directory):
    out = {"dir": sorted(os.listdir(directory)), "dir_mtime": os.stat(directory).st_mtime_ns}
    for name in out["dir"]:
        path = directory / name
        st = os.stat(path)
        out[name] = (path.read_bytes(), st.st_mtime_ns, st.st_ino, st.st_mode)
    return out


@pytest.fixture
def world(env, monkeypatch, tmp_path):  # noqa: F811 (the signed-integration env fixture)
    """The integration env (temp settings, faked streamer pools) with the REAL default seam: no injected host, the
    four adapters built with host=None, and legacy records seeded where the old default kept them."""
    monkeypatch.setattr(config, "HISTORY_FILE", tmp_path / "history.json")
    legacy_dir = tmp_path / "signed_sessions"
    old, http, _ = make_host(tmp_path, FakeResponse(200, session_body()), FakeResponse(200, session_body()))
    assert old.state_dir == legacy_dir
    old.connect("am")
    old.connect("dz")
    dz_file = next(p for p in legacy_dir.iterdir() if json.loads(p.read_text()).get("app_version") == "deezer@1.3.5")
    record = json.loads(dz_file.read_text())
    record["expires_at"] = "2020-01-01T00:00:00Z"
    dz_file.write_text(json.dumps(record))
    os.chmod(dz_file, 0o600)
    seeded = {k: old.status(k)["state"] for k in KEYS}
    assert seeded == {"am": "connected", "dz": "expired", "qb": "not_connected", "td": "not_connected"}
    assert len(http.calls) == 2  # the seeding host's own scripted bootstraps; the real default starts now

    def refuse(*a, **k):
        raise AssertionError("production built the legacy SignedSessionHost")

    monkeypatch.setattr(signed_session.SignedSessionHost, "__init__", refuse)
    monkeypatch.setattr(signed_session, "_default", None)
    sent = []

    def no_network(self, request, **kw):
        sent.append(request.url)
        raise AssertionError("a production connection path used requests")

    monkeypatch.setattr(requests.Session, "send", no_network)
    store_dir = tmp_path / "prod-stores"
    store_dir.mkdir()
    built = {}
    for key in KEYS:
        src = _build(key, None, str(store_dir / key), {})
        monkeypatch.setitem(sources.SOURCES, key, src)
        monkeypatch.setitem(sources.SIGNED, key, (src, sources.SIGNED[key][1]))
        settings.update({FLAGS[key]: True})
        built[key] = src
    invalidated = []
    real_invalidate = streamer.invalidate_source

    def spy(key):
        invalidated.append(key)
        return real_invalidate(key)

    monkeypatch.setattr(streamer, "invalidate_source", spy)
    before = snapshot(legacy_dir)
    _watch.update(on=True, prefix=os.path.abspath(legacy_dir), events=[])
    try:
        yield SimpleNamespace(client=env.client, legacy_dir=legacy_dir, before=before, sent=sent, built=built,
                              invalidated=invalidated)
    finally:
        _watch["on"] = False
        for src in built.values():
            src.clear()


def finish(world):
    """The boundary after the test's requests: nothing touched the old records, nothing reached the network."""
    events = list(_watch["events"])
    _watch["on"] = False
    assert events == [] and world.sent == []
    assert snapshot(world.legacy_dir) == world.before
    assert isinstance(signed_session.default_host(), pc.ProviderConnections)


def assert_safe(response):
    text = response.get_data(as_text=True)
    for leak in (*LEAKS, SECRET, SID, INSTALL, GRANT, "auth_url", "session-grant", "mornye"):
        assert leak not in text, leak


# ---- the service itself ----

_WRITES = os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC | os.O_APPEND


def test_building_and_asking_the_service_writes_nothing_and_sends_nothing(tmp_path, monkeypatch):
    """Without TIDAL set up: building the default touches nothing; asking it anything only looks (read-only opens of
    TIDAL's own missing directory); nothing is created, written, renamed or removed anywhere, and no network."""
    monkeypatch.setattr(config, "HISTORY_FILE", tmp_path / "history.json")
    monkeypatch.setattr(signed_session, "_default", None)
    monkeypatch.setattr(requests.Session, "send", lambda *a, **k: pytest.fail("network"))
    _watch.update(on=True, prefix=os.path.abspath(tmp_path), events=[])
    seen = []

    def any_change(event, args):
        if not _watch["on"]:
            return
        if event in ("os.mkdir", "os.remove", "os.rename", "os.rmdir", "os.chmod", "os.symlink", "os.link",
                     "os.truncate", "os.utime", "shutil.rmtree"):
            seen.append((event, args))
        if event == "open" and len(args) >= 3 and isinstance(args[2], int) and args[2] & _WRITES:
            seen.append((event, args))
        if event == "open" and isinstance(args[0], (str, bytes, os.PathLike)) \
                and "signed_sessions" in os.fsdecode(args[0]):
            seen.append((event, args))

    sys.addaudithook(any_change)
    try:
        host = signed_session.default_host()
        assert _watch["events"] == []  # building looked at nothing
        for key in KEYS:
            host.status(key)
            host.clear(key)
            host.cancel_pending(key, STATE43)
            for call in (lambda: host.connect(key), lambda: host.complete(key, STATE43, CODE),
                         lambda: host.complete(key, STATE, grant=GRANT),
                         lambda: host.signed_json(key, "POST", "/tickets", body={})):
                with pytest.raises((pc.ProviderConnectionError, tidal_direct.TidalDirectError)):
                    call()
        with pytest.raises(tidal_direct.SetupRequired):
            host.tidal_manifest("12345", "LOSSLESS", expected_s=200)
        assert host.tidal_is_current(0) is False
    finally:
        _watch["on"] = False
    assert seen == [] and os.listdir(tmp_path) == []
    assert host.status("td") == {"provider": "td", "state": "unavailable", "connected": False,
                                 "authorization": "none", "playback": "unverified", "expires_at": "",
                                 "pending_expires_at": "", "error": "setup_required",
                                 "setup_reason": "client_id_required"}


@pytest.mark.parametrize("key", KEYS)
def test_every_answer_is_typed_and_provider_bound(key):
    host = pc.ProviderConnections()
    status = host.status(key)
    assert status["state"] == "unavailable" and status["state"] in connection_api.STATES
    assert status["connected"] is False and status["error"] == "setup_required"
    assert status["setup_reason"] == REASONS[key] == pc.SETUP[key]["reason"]
    assert pc.SETUP[key]["full_audio"] is False and "auth_url" not in status
    assert host.clear(key) == status and host.cancel_pending(key, STATE) == {**status, "cancelled": False}
    with pytest.raises(pc.SetupRequired) as connect:
        host.connect(key)
    assert (connect.value.code, connect.value.provider, connect.value.reason) == ("setup_required", key, REASONS[key])
    with pytest.raises(pc.SetupRequired) as complete:
        host.complete(key, STATE, GRANT)
    assert complete.value.reason == "grant_refused" and GRANT not in str(complete.value)
    with pytest.raises(pc.ConnectionRequired) as signed:
        host.signed_json(key, "POST", "/tickets", body={"x": 1}, headers={"X-Zarz-Ticket": "t"})
    assert (signed.value.code, signed.value.provider, signed.value.reason) == \
        ("connection_required", key, "setup_required")


def test_unknown_providers_are_refused():
    host = pc.ProviderConnections()
    for call in (host.status, host.connect, host.clear, lambda k: host.signed_json(k, "GET", "/x")):
        with pytest.raises(pc.UnknownProvider):
            call("yt")


def test_only_catalog_reads_are_claimed_never_full_audio():
    assert {k: (v["catalog"], v["full_audio"]) for k, v in pc.SETUP.items()} == {
        "am": (True, False), "dz": (True, False), "qb": (False, False), "td": (True, False)}


# ---- production through the real app ----

def test_connection_routes_on_the_production_default(world):
    rows = world.client.get("/api/connections")
    assert rows.status_code == 200 and rows.headers["Cache-Control"] == "no-store"
    listed = {r["key"]: r for r in rows.get_json()["connections"]}
    for key in KEYS:
        setup = pc.SETUP[key]
        assert listed[key] == {"key": key, "name": connection_api.PROVIDERS[key], "state": "unavailable",
                               "connected": False, "expires_at": "", "pending_expires_at": "",
                               "connection_service": "reef-direct-v1", "authorization": "none",
                               **({"playback": "unverified"} if key == "td" else {}),
                               "error": "setup_required",
                               "setup": {k: setup[k] for k in ("reason", "catalog", "full_audio", "message", "hint")}}
    assert listed["td"]["setup"]["reason"] == "client_id_required"
    assert_safe(rows)

    for key in KEYS:
        connect = world.client.post(f"/api/connections/{key}/connect")
        body = connect.get_json()
        assert connect.status_code == 409 and connect.headers["Cache-Control"] == "no-store"
        assert body == {"error": pc.SETUP[key]["message"], "code": "setup_required", "provider": key,
                        "reason": REASONS[key], "status": 0, "retry_after": 0, "retryable": False,
                        "hint": pc.SETUP[key]["hint"]}
        assert_safe(connect)

        stale = world.client.post(f"/api/connections/{key}/complete", json={"state": STATE, "grant": GRANT})
        assert stale.status_code == 400 and stale.get_json()["code"] == "bad_request"  # a legacy grant
        assert_safe(stale)
        done = world.client.post(f"/api/connections/{key}/complete", json={"state": STATE43, "code": CODE})
        assert done.status_code == 409 and done.get_json()["code"] == "setup_required"
        assert done.get_json()["reason"] == REASONS[key] and done.get_json()["retryable"] is False
        assert_safe(done)

        for _ in range(2):
            cancel = world.client.delete(f"/api/connections/{key}/pending", json={"state": STATE43})
            assert cancel.status_code == 200 and cancel.get_json()["cancelled"] is False
            assert cancel.get_json()["connection"]["state"] == "unavailable"
            assert_safe(cancel)
    assert world.invalidated == []  # nothing above changed a connection
    finish(world)


def test_disconnect_fences_old_work_and_keeps_old_records_byte_identical(world):
    for key in KEYS:
        tid = sources.track_id(key, TRACKS[key])
        with streamer._lock:
            streamer._cache[tid] = {"url": "https://x", "expires": NOW + 300, "expire": None, "duration": 1,
                                    "gen": 1, "sgen": streamer._src_gen.get(key, 0)}
        gen = streamer._src_gen.get(key, 0)
        gone = world.client.delete(f"/api/connections/{key}")
        assert gone.status_code == 200 and gone.headers["Cache-Control"] == "no-store"
        row = gone.get_json()["connection"]
        assert (row["key"], row["state"], row["connected"], row["error"]) == (key, "unavailable", False,
                                                                              "setup_required")
        assert tid not in streamer._cache and streamer._src_gen.get(key, 0) > gen  # monotonic source fence
        assert_safe(gone)
    assert world.invalidated == [k for k in KEYS for _ in range(2)]  # streamer fenced on both sides of the clear
    finish(world)


@pytest.mark.parametrize("key", KEYS)
def test_adapter_signed_entry_is_refused_bound_to_its_source(world, key):
    response = world.client.get(f"/api/stream/{sources.track_id(key, TRACKS[key])}")
    body = response.get_json()
    assert response.status_code == 409 and response.headers["Cache-Control"] == "no-store"
    assert (body["provider"], body["code"], body["reason"], body["retryable"]) == \
        (key, "connection_required", "setup_required", False)
    # Not set up on this server: the text says what to set up (or which access is missing), never "Connect".
    assert body["error"] == errors._SETUP_MESSAGES[key] and body["hint"] == errors._SETUP_HINTS[key]
    assert "Connect" not in body["error"] + body["hint"]
    if key == "td":
        assert "configure_tidal.py" in body["hint"]
    assert_safe(response)
    if key == "qb":  # Qobuz search is signed too: refused the same way
        search = world.client.get("/api/search", query_string={"q": "noise", "src": "qb"})
        assert search.status_code == 409 and search.get_json()["provider"] == "qb"
        assert search.get_json()["reason"] == "setup_required"
        assert_safe(search)
    finish(world)


def test_connect_after_disconnect_still_offers_no_page(world):
    for key in KEYS:
        assert world.client.delete(f"/api/connections/{key}").status_code == 200
        again = world.client.post(f"/api/connections/{key}/connect")
        assert again.status_code == 409 and again.get_json()["code"] == "setup_required"
        assert_safe(again)
    assert world.client.get("/api/connections").get_json()["connections"][0]["state"] == "unavailable"
    finish(world)


def test_legacy_records_remain_readable_by_the_offline_reference(world):
    finish(world)
    old = object.__new__(signed_session.SignedSessionHost)  # the reference class, only to read what is on disk
    _LEGACY_INIT(old, world.legacy_dir, clock=lambda: T0)
    assert old.status("am")["state"] == "connected" and old.status("dz")["state"] == "expired"
