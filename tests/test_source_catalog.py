"""The registry import plan (sources/catalog.py) and the track id grammar it extends (store.KEYS).

The registry file must be the owner's copy byte for byte; only implemented adapters register as sources; every
declared key is a valid stored id prefix while any other two letters stay invalid; Reef's existing ids are
unchanged; with the JioSaavn setting off (the default) /api/sources is what it was.
"""
import hashlib
import json
from pathlib import Path

import pytest

import app
import config
import settings
import sources
import store
from sources import catalog

ROOT = Path(__file__).resolve().parent.parent
REGISTRY = ROOT / "sources" / catalog.REGISTRY_FILE


def test_registry_file_is_the_owners_copy():
    data = REGISTRY.read_bytes()
    assert hashlib.sha256(data).hexdigest() == catalog.REGISTRY_SHA256
    body = json.loads(data)
    assert body["version"] == catalog.REGISTRY_VERSION and body["updated_at"] == catalog.REGISTRY_UPDATED_AT
    assert len(body["extensions"]) == 12


def test_the_upstream_license_and_notice_travel_with_it():
    here = REGISTRY.parent
    assert hashlib.sha256((here / "LICENSE").read_bytes()).hexdigest() == \
        "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"
    assert "Apache License" in (here / "LICENSE").read_text() and "Version 2.0" in (here / "LICENSE").read_text()
    assert (here / "NOTICE").read_text().startswith("Mornye Extension\nCopyright 2026 zarzet")
    readme = (here / "README.md").read_text()
    assert catalog.REGISTRY_SHA256 in readme and "95b42eede6839f406602e54106b28371b6f9133b" in readme


def test_every_registry_entry_is_planned_once_at_its_listed_version():
    listed = {e["id"]: e for e in json.loads(REGISTRY.read_bytes())["extensions"]}
    assert set(catalog.PLAN) == set(listed)
    for rid, plan in catalog.PLAN.items():
        assert plan["version"] == listed[rid]["version"], rid
        assert plan["audio"] in ("existing", "direct", "catalog", "session")
        assert plan["status"] in ("existing", "implemented", "planned")
    keys = [p["key"] for p in catalog.PLAN.values()]
    assert len(keys) == len(set(keys)) and all(len(k) == 2 and k.isascii() and k.islower() for k in keys)
    assert catalog.PLAN["ytmusic-spotiflac"]["key"] == "yt"  # YouTube Music is the existing source
    # Amazon / Deezer / Qobuz / Tidal need the operator's signed session: implemented, each off until switched on
    # and then playing only once connected (tests/test_signed_integration.py).
    for rid in ("amazon", "deezer", "qobuz-web", "tidal-web"):
        assert catalog.PLAN[rid]["audio"] == "session" and catalog.PLAN[rid]["status"] == "implemented"


def test_the_stored_id_allowlist_is_exactly_the_declared_keys():
    assert store.KEYS == catalog.KEYS
    assert store.KEYS[:3] == ("yt", "mc", "nd")  # existing keys first, unchanged
    assert len(store.KEYS) == len(set(store.KEYS)) == 14


def test_only_implemented_adapters_are_sources():
    keys = [s.key for s in sources.ALL]
    assert keys == ["yt", "mc", "nd", "js", "sc", "sp", "ap", "bg", "ml", "gn", "am", "dz", "qb", "td"]
    planned = {p["key"] for p in catalog.PLAN.values() if p["status"] == "planned"}
    assert not planned & set(keys)
    implemented = {p["key"] for p in catalog.PLAN.values() if p["status"] in ("implemented", "existing")}
    assert implemented <= set(keys)


@pytest.mark.parametrize("raw, want", [
    ("dQw4w9WgXcQ", "dQw4w9WgXcQ"),           # existing ids: byte-identical
    ("yt:dQw4w9WgXcQ", "dQw4w9WgXcQ"),
    ("mc:123456", "mc:123456"),
    ("nd:a1B2-c3.d4_e5", "nd:a1B2-c3.d4_e5"),
    ("js:rjkrTnma", "js:rjkrTnma"),
    ("js:a_B-9", "js:a_B-9"),
    ("zz:abc", None),                         # an undeclared key
    ("ab:abc", None),
    ("JS:rjkrTnma", None),
    ("js:", None),
    ("js:a/b", None),
    ("js:a b", None),
    ("js:" + "x" * 129, None),
    ("yt:short", None),
    ("pq:0123456789ab", None),                # placeholders aren't track ids here
])
def test_track_ids(raw, want):
    assert store.track_id(raw) == want


@pytest.mark.parametrize("key", [k for k in catalog.KEYS if k != "yt"])
def test_every_declared_key_round_trips(key):
    tid = f"{key}:Native_1.x-2"
    assert store.track_id(tid) == tid and store.source_of(tid) == key
    t = store.clean_track({"id": tid, "title": "T", "channel": "C", "duration": 61})
    assert t == {"id": tid, "title": "T", "channel": "C", "duration": 61, "source": key}


def test_jiosaavn_is_off_by_default_and_sources_are_unchanged(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "SETTINGS_FILE", tmp_path / "settings.json")
    assert config.JIOSAAVN is False and settings.get("jiosaavn") is False
    assert not sources.jiosaavn.SOURCE.enabled()
    assert "js" not in sources.SOURCES
    body = app.app.test_client().get("/api/sources").get_json()
    assert [s["key"] for s in body] == list(sources.SOURCES)
    assert "js" not in [s["key"] for s in body]
    assert settings.SCHEMA["default_source"]["choices"] == ["yt", "mc", "nd", "js", "sc", "sp", "ap", "bg", "ml", "gn", "am", "dz", "qb", "td"]
    assert app.app.test_client().get("/api/stream/js:rjkrTnma").status_code == 404  # not a source while off
    assert app.app.test_client().get("/api/search?q=x&src=js").status_code == 400


def test_the_setting_turns_the_adapter_on(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "SETTINGS_FILE", tmp_path / "settings.json")
    settings.update({"jiosaavn": True})
    assert sources.jiosaavn.SOURCE.enabled()
    assert sources.jiosaavn.SOURCE.describe() == {"key": "js", "name": "JioSaavn", "can_keep": True,
                                                   "codec_label": "AAC"}


def test_soundcloud_is_off_by_default_and_direct_when_on(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "SETTINGS_FILE", tmp_path / "settings.json")
    sc = sources.soundcloud.SOURCE
    assert catalog.PLAN["soundcloud"] == {"key": "sc", "name": "SoundCloud", "version": "1.0.11", "audio": "direct",
                                          "status": "implemented"}
    assert config.SOUNDCLOUD is False and settings.get("soundcloud") is False and not sc.enabled()
    assert "sc" not in sources.SOURCES  # an older app never sees the new id until the setting is on and Reef restarts
    assert "sc" not in [s["key"] for s in app.app.test_client().get("/api/sources").get_json()]
    assert app.app.test_client().get("/api/stream/sc:242136202").status_code == 404
    assert app.app.test_client().get("/api/search?q=x&src=sc").status_code == 400
    settings.update({"soundcloud": True})
    assert sc.enabled()
    # The native SourceInfo contract: a known key, its own audio (playback direct), not keepable.
    assert sc.describe() == {"key": "sc", "name": "SoundCloud", "can_keep": False, "codec_label": "AAC",
                             "catalog_only": False, "playback": "direct"}
    monkeypatch.setitem(sources.SOURCES, "sc", sc)
    row = next(s for s in app.app.test_client().get("/api/sources").get_json() if s["key"] == "sc")
    assert row == {**sc.describe(), "default": False}
    assert [s.key for s in sources.ALL][:5] == ["yt", "mc", "nd", "js", "sc"]  # existing chip order kept
