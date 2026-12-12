"""/api/match + "Wrong song?" override, /api/replace (dead-track recovery), offline."""
import json

import pytest
import requests

import app
import config
import history
import sources
import ytmusic

DESPACITO = {"id": "kJQP7kiw5Fk", "title": "Despacito", "channel": "Luis Fonsi, Daddy Yankee",
             "artists": [{"name": "Luis Fonsi", "id": None}, {"name": "Daddy Yankee", "id": None}],
             "duration": 229, "thumb": "x", "source": "yt"}
REMIX = {**DESPACITO, "id": "aaaaaaaaaaa", "title": "Despacito - Remix", "duration": 230}
OTHER = {**DESPACITO, "id": "bbbbbbbbbbb", "title": "Despacito", "duration": 228}
UNRELATED = {"id": "ccccccccccc", "title": "Gangnam Style", "channel": "PSY", "duration": 219, "source": "yt"}


class Search:
    """Stands in for ytmusic.search / a Monochrome search: answers per query, records what was asked."""

    def __init__(self, answers=None, default=(), error=None):
        self.answers, self.default, self.error, self.asked = answers or {}, list(default), error, []

    def __call__(self, q, limit=10):
        self.asked.append(q)
        if self.error:
            raise self.error
        return [dict(t) for t in self.answers.get(q, self.default)]


@pytest.fixture
def env(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "MATCHES_FILE", tmp_path / "matches.json")
    monkeypatch.setattr(config, "SETTINGS_FILE", tmp_path / "settings.json")
    monkeypatch.setattr(config, "YTMUSIC", True)
    monkeypatch.setattr(ytmusic, "YTMusic", object)  # enabled() also needs the package
    search = Search()
    monkeypatch.setattr(ytmusic, "search", search)
    history.HISTORY_FILE.unlink(missing_ok=True)
    yield search
    history.HISTORY_FILE.unlink(missing_ok=True)


@pytest.fixture
def client():
    return app.app.test_client()


def post(client, path, body):
    return client.post(path, data=json.dumps(body), content_type="application/json")


# ---------- /api/match ----------

def test_match_returns_best_song_and_caches_it(client, env):
    env.default = [REMIX, OTHER, UNRELATED]
    r = post(client, "/api/match", {"title": "Despacito", "artist": "Luis Fonsi", "duration": 229})
    assert r.status_code == 200
    body = r.get_json()
    assert body["track"]["id"] == "bbbbbbbbbbb" and body["track"]["kept"] is False
    assert body["score"] == pytest.approx(1.0) and body["manual"] is False and body["cached"] is False
    assert body["key"] == "q:luis fonsi|despacito"
    assert env.asked == ["Despacito Luis Fonsi"]
    again = post(client, "/api/match", {"title": "Despacito (feat. Daddy Yankee)", "artist": "Luis Fonsi"}).get_json()
    assert again["cached"] is True and again["track"]["id"] == "bbbbbbbbbbb"
    assert env.asked == ["Despacito Luis Fonsi"]  # same normalised key: no second search


def test_match_tries_title_alone_then_404(client, env):
    env.answers = {"Despacito": [OTHER]}
    r = post(client, "/api/match", {"title": "Despacito", "artist": "L. Fonsi", "duration": 228, "key": "imp:1"})
    assert r.status_code == 200 and r.get_json()["track"]["id"] == "bbbbbbbbbbb"
    assert env.asked == ["Despacito L. Fonsi", "Despacito"]
    env.default, env.answers = [UNRELATED], {}
    r = post(client, "/api/match", {"title": "Nothing like it", "artist": "Nobody"})
    assert r.status_code == 404 and r.get_json()["key"] == "q:nobody|nothing like it"


@pytest.mark.parametrize("body", [{}, {"title": ""}, {"title": 3}, {"title": "x", "artist": 5}, [1],
                                  {"title": "x", "key": "a/b"}, {"title": "x", "key": ""}])
def test_match_validates(client, env, body):
    assert post(client, "/api/match", body).status_code == 400


def test_match_errors_and_off(client, env, monkeypatch):
    env.error = RuntimeError("HTTP 429")
    assert post(client, "/api/match", {"title": "x"}).status_code == 502
    monkeypatch.setattr(config, "YTMUSIC", False)
    assert post(client, "/api/match", {"title": "x"}).status_code == 502


def test_manual_fix_with_pasted_link_wins(client, env, monkeypatch):
    env.default = [OTHER]
    key = post(client, "/api/match", {"title": "Despacito", "artist": "Luis Fonsi"}).get_json()["key"]
    looked = []
    monkeypatch.setattr(app, "_link_track", lambda vid: looked.append(vid) or {**DESPACITO, "id": vid})
    r = client.put(f"/api/match/{key}", json={"id": "https://music.youtube.com/watch?v=kJQP7kiw5Fk&si=abc"})
    assert r.status_code == 200
    body = r.get_json()
    assert body["track"]["id"] == "kJQP7kiw5Fk" and body["manual"] is True and looked == ["kJQP7kiw5Fk"]
    # the automatic matcher answers from the fix from now on, and can't overwrite it
    again = post(client, "/api/match", {"title": "Despacito", "artist": "Luis Fonsi"}).get_json()
    assert again["track"]["id"] == "kJQP7kiw5Fk" and again["manual"] is True and again["cached"] is True
    assert post(client, "/api/replace", {"track": OTHER, "key": key}).status_code in (200, 404)
    assert post(client, "/api/match", {"title": "Despacito", "artist": "Luis Fonsi"}).get_json()["track"]["id"] == \
        "kJQP7kiw5Fk"


def test_manual_fix_without_lookup_and_bad_input(client, env, monkeypatch):
    def boom(vid):
        raise RuntimeError("offline")
    monkeypatch.setattr(app, "_link_track", boom)
    r = client.put("/api/match/imp:7", json={"id": "youtu.be/dQw4w9WgXcQ", "title": "Never", "artist": "Rick"})
    assert r.status_code == 200 and r.get_json()["track"]["id"] == "dQw4w9WgXcQ"
    assert r.get_json()["track"]["title"] == "Never"
    assert client.put("/api/match/imp:7", json={"id": "nd:123"}).get_json()["track"]["id"] == "nd:123"
    assert client.put("/api/match/imp:7", json={"id": "mc:123"}).status_code == 400  # nothing plays it any more
    assert client.put("/api/match/imp:7", json={"id": "https://example.com/x"}).status_code == 400
    assert client.put("/api/match/imp:7", json={}).status_code == 400
    assert client.put("/api/match/" + "x" * 201, json={"id": "dQw4w9WgXcQ"}).status_code == 404


# ---------- /api/replace ----------

DEAD = {**DESPACITO, "id": "deaddeadead"}


def test_replace_excludes_dead_id_and_picks_same_song(client, env):
    env.default = [{**DEAD}, REMIX, OTHER]
    r = post(client, "/api/replace", {"track": DEAD})
    assert r.status_code == 200
    body = r.get_json()
    assert body["track"]["id"] == "bbbbbbbbbbb" and body["source"] == "yt" and body["replaced"] == "deaddeadead"
    assert body["score"] >= app.REPLACE_ACCEPT
    # ids already tried come back excluded too
    r = post(client, "/api/replace", {"track": DEAD, "exclude": ["bbbbbbbbbbb", 5, "nope"]})
    assert r.get_json()["track"]["id"] == "aaaaaaaaaaa"  # the remix is all that's left (ranked lower, still a match)


def test_replace_threshold_is_stricter_than_match(client, env):
    weak = {"id": "eeeeeeeeeee", "title": "Despacitos", "channel": "Street Band", "duration": 400}
    env.default = [weak]
    import matching
    raw, _ = matching.score(matching.query_of(DEAD), weak)
    assert matching.ACCEPT <= raw < app.REPLACE_ACCEPT  # good enough for a match, not for a replacement
    assert post(client, "/api/replace", {"track": DEAD}).status_code == 404


def test_replace_asks_youtube_music_only(client, env, monkeypatch):
    env.default = []

    class FakeMC:
        key, name, can_keep = "mc", "Monochrome", True
        search = Search(default=[{"id": "mc:42", "title": "Despacito", "channel": "Luis Fonsi, Daddy Yankee",
                                  "duration": 229, "source": "mc"}])
    monkeypatch.setitem(sources.SOURCES, "mc", FakeMC())
    assert post(client, "/api/replace", {"track": DEAD}).status_code == 404
    env.default = [OTHER]
    old = {**DEAD, "id": "mc:42"}  # a song of a retired provider plays as YouTube's recording of it
    body = post(client, "/api/replace", {"track": old}).get_json()
    assert body["track"]["id"] == "bbbbbbbbbbb" and body["source"] == "yt" and body["replaced"] == "mc:42"
    assert FakeMC.search.asked == []


def test_replace_errors(client, env, monkeypatch):
    assert post(client, "/api/replace", {"track": {"id": "nope", "title": "x"}}).status_code == 400
    assert post(client, "/api/replace", {"track": {"id": "dQw4w9WgXcQ", "title": ""}}).status_code == 400
    assert post(client, "/api/replace", {"track": {"id": "nd:1", "title": "x"}}).status_code == 400
    assert post(client, "/api/replace", {}).status_code == 400
    env.error = requests.ConnectionError("offline")
    assert post(client, "/api/replace", {"track": DEAD}).status_code == 502  # couldn't ask: not "no such song"


def test_replace_updates_an_import_key(client, env):
    env.default = [OTHER]
    r = post(client, "/api/replace", {"track": DEAD, "key": "imp:9"})
    assert r.status_code == 200
    assert post(client, "/api/match", {"title": "whatever", "key": "imp:9"}).get_json()["track"]["id"] == "bbbbbbbbbbb"


# ---------- retired: SponsorBlock segments ----------

def test_segments_route_is_gone(client, env):
    """Reef never looks up parts to skip: an old cached page asking gets a plain 404 and plays everything."""
    assert client.get("/api/segments/kJQP7kiw5Fk").status_code == 404
    assert not [r.rule for r in app.app.url_map.iter_rules() if "segment" in r.rule]


def test_replace_never_plays_another_artists_song(client, env):
    cover = {**OTHER, "id": "fffffffffff", "channel": "Some Cover Band", "artists": [{"name": "Some Cover Band"}]}
    env.default = [cover]
    assert post(client, "/api/replace", {"track": DEAD}).status_code == 404
    assert post(client, "/api/match", {"title": "Despacito", "artist": "Luis Fonsi"}).status_code == 200  # a match may
