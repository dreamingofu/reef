"""Amazon Music (sources/amazon.py), offline: a fake signed-session host stands in for api.zarz.moe/v2, fake sessions
answer music.amazon.com's public config, the skill endpoints and Amazon's CloudFront CDN. The encrypted media is the
root's independent fixture (/tmp/reef-amazon-root-fixture: a real 5 s FLAC-in-MP4 that FFmpeg encrypted as CENC
AES-CTR with a public fixture key); the adapter must decrypt and decode it into a FLAC whose decoded PCM is the root's
(SHA-256), Range-servable by Flask's send_file. Other media is made here by FFmpeg. The JSON shapes follow the amazon
2.3.14 extension's parsers (docs/sources/amazon.md); the config values are made up, never an owner's; nothing reaches
the network.
"""
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import threading
from pathlib import Path

import pytest
import requests
from requests.structures import CaseInsensitiveDict

import settings
import sources
from sources import amazon
from sources import gateway_audio as audio
from sources import signed_session
from sources.amazon import AmazonError, ConnectionNeeded, DependencyMissing, StreamRefused, VerificationNeeded

ROOT = Path(__file__).resolve().parent.parent
FIXTURE = Path("/tmp/reef-amazon-root-fixture")
FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"
needs_ffmpeg = pytest.mark.skipif(not (os.path.exists(FFMPEG) and os.path.exists(FFPROBE)), reason="needs ffmpeg")

AM = "B0CXYZ1234"
ALBUM = "B0ALBUM123"
OTHER = "B0OTHER999"
CDN = "https://d2a8k1x9w3mq7z.cloudfront.net/v/flac/abcdef0123456789"
TOKEN = "Policy=eyJTdGF0ZW1lbnQiOltdfQ__&Signature=c2VjcmV0LXNpZw__&Key-Pair-Id=K2ABCDEF"
TICKET = "tkt_9f8e7d6c5b4a"
FIXTURE_KEY = "00112233445566778899aabbccddeeff"   # the root fixture's public key, never an owner's
ART = "https://m.media-amazon.com/images/I/71AbCdEfGhL._AA256_.jpg"
ART_FULL = "https://m.media-amazon.com/images/I/71AbCdEfGhL.jpg"
WIDGETS = "Web.TemplatesInterface.v1_0.Touch.WidgetsInterface."
CONFIG = {"deviceId": "13580682357914716", "sessionId": "132-1234567-7654321", "version": "1.0.9678.0",
          "displayLanguage": "en_US", "musicTerritory": "US",
          "csrf": {"token": "gU8bQ2Vh0fXz3pYk9mN1rS4tW6uA8cE0iK2oL5qD7sF=", "ts": "1792700000", "rnd": "1234567890"}}


def row(asin=AM, title="Pink Noise Study", artist="Test Artist", duration="0:05", album=ALBUM, kind=amazon.ROW,
        image=ART, **extra):
    """A song row as the skill endpoints send it (parseDescriptiveRows / parseSearchResults read these fields)."""
    return {"interface": kind, "primaryText": {"observer": {"defaultValue": {"text": title}}},
            "primaryTextLink": {"interface": "Web.TemplatesInterface.v1_0.Touch.InteractionInterface.NavigateDeeplink",
                                "deeplink": f"/albums/{album}?trackAsin={asin}"},
            "primaryLink": {"deeplink": f"/albums/{album}?trackAsin={asin}"},
            "secondaryText1": artist, "secondaryText2": "", "secondaryText3": duration, "image": image, "tags": [],
            **extra}


def schema_album(asins=(AM,), name="Studies", isrc="USAM12500001"):
    tracks = [{"@type": "MusicRecording", "@id": f"https://music.amazon.com/tracks/{a}", "name": f"Song {a}",
               "url": f"https://music.amazon.com/albums/{ALBUM}?trackAsin={a}", "duration": "PT5S",
               "isrcCode": isrc if a == AM else "", "position": i + 1, "isFamilyFriendly": True,
               "byArtist": {"@type": "MusicGroup", "name": "Schema Artist",
                            "@id": "https://music.amazon.com/artists/B0ARTIST11"}} for i, a in enumerate(asins)]
    return {"@context": "https://schema.org", "@type": "MusicAlbum", "@id": f"https://music.amazon.com/albums/{ALBUM}",
            "name": name, "numTracks": len(tracks), "datePublished": "2026-01-02", "image": ART,
            "byArtist": {"@type": "MusicGroup", "name": "Album Artist"}, "track": tracks}


def page(rows=(), schemas=(), header="Studies (the album's header)"):
    """A showHome answer: a detail template whose header is the album's, a row table and the SEO JSON-LD."""
    return {"methods": [{"interface": "TemplateListInterface.v1_0.CreateAndBindTemplateMethod", "forked": False,
                         "template": {"interface": "Web.TemplatesInterface.v1_0.Touch.DetailTemplateInterface."
                                                   "DetailTemplate", "headerLabel": "ALBUM",
                                      "headerText": {"text": header}, "headerImage": ART,
                                      "widgets": [{"interface": WIDGETS + "DescriptiveTableWidgetElement",
                                                   "items": list(rows)}],
                                      "seoHead": {"interface": "Web.TemplatesInterface.v1_0.Touch.SEOInterface."
                                                               "SEOHead",
                                                  "script": [{"interface": "Web.TemplatesInterface.v1_0.Touch."
                                                                           "SEOInterface.ScriptElement",
                                                              "innerHTML": json.dumps(s)} for s in schemas]}}}]}


def search_page(items):
    return {"methods": [{"interface": "TemplateListInterface.v1_0.CreateAndBindTemplateMethod", "template": {
        "interface": "Web.TemplatesInterface.v1_0.Touch.SearchTemplateInterface.SearchTemplate",
        "widgets": [{"interface": WIDGETS + "VisualShovelerWidgetElement", "header": "Songs", "items": items},
                    {"interface": WIDGETS + "DescriptiveShowcaseWidgetElement", "header": "Top Result",
                     "items": [row(asin="B0SHOWCASE", title="Showcase", kind=amazon.ROW)]}]}}]}


def dl_answer(url=f"{CDN}/a.mp4?{TOKEN}", key=FIXTURE_KEY, codec="flac", rate=44100, bits=16, as_list=True, **extra):
    """A /dl/amazeamazeamaze answer as callZarzMedia reads it."""
    data = {"audio": {"url": url, "key": key, "codec": codec, "sampleRate": rate, "bitDepth": bits},
            "meta": {"title": "Pink Noise Study", "artist": "Test Artist", "isrc": "USAM12500001"},
            "cover": "https://m.media-amazon.com/images/I/71AbCdEfGhL._SX{size}_.jpg", **extra}
    return [data] if as_list else data


# ---------- media ----------

@pytest.fixture(scope="session")
def root():
    if not (FIXTURE / "vector.json").exists():
        pytest.skip("needs the root fixture /tmp/reef-amazon-root-fixture")
    vector = json.loads((FIXTURE / "vector.json").read_text())
    enc = (FIXTURE / "encrypted.mp4").read_bytes()
    assert hashlib.sha256(enc).hexdigest() == vector["encrypted_sha256"] and len(enc) == vector["encrypted_bytes"]
    assert vector["key_hex"] == FIXTURE_KEY and vector["fixture_only"] is True
    return {"vector": vector, "encrypted": enc, "flac": (FIXTURE / "decrypted.flac").read_bytes()}


def _ff(*args, cwd):
    subprocess.run([FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", *args], cwd=cwd, check=True)


@pytest.fixture(scope="session")
def media(tmp_path_factory):
    """Other real media: a 1 s CENC FLAC-in-MP4 (same scheme, fixture key), an AAC MP4, a two-track MP4, and the root
    file with its scheme rewritten to cbcs."""
    if not os.path.exists(FFMPEG):
        pytest.skip("needs ffmpeg")
    d = tmp_path_factory.mktemp("am-media")
    noise = ["-f", "lavfi", "-i", "anoisesrc=color=pink:seed=3:sample_rate=44100:duration={}"]
    one = [a.format(1) for a in noise]
    _ff(*one, "-ac", "2", "-c:a", "flac", "-sample_fmt", "s16", "-strict", "-2", "-encryption_scheme",
        "cenc-aes-ctr", "-encryption_key", FIXTURE_KEY, "-encryption_kid", "102132435465768798a9bacbdcedfe0f",
        "-f", "mp4", "one.mp4", cwd=d)
    _ff(*[a.format(5) for a in noise], "-ac", "2", "-c:a", "flac", "-sample_fmt", "s16", "-strict", "-2",
        "-encryption_scheme", "cenc-aes-ctr", "-encryption_key", FIXTURE_KEY, "-encryption_kid",
        "102132435465768798a9bacbdcedfe0f", "-movflags", "+faststart", "-f", "mp4", "front.mp4", cwd=d)
    _ff(*one, "-ac", "2", "-c:a", "aac", "-f", "mp4", "aac.mp4", cwd=d)
    _ff(*one, *one, "-map", "0:a", "-map", "1:a", "-c:a", "flac", "-strict", "-2", "-f", "mp4", "two.mp4", cwd=d)
    out = {n: (d / f"{n}.mp4").read_bytes() for n in ("one", "aac", "two", "front")}
    # The moov-first file cut to 40 %, its mdat box resized to what's left: every box is whole, the samples aren't.
    front = out["front"]
    i = front.find(b"mdat") - 4
    cut = bytearray(front[:int(len(front) * 0.4)])
    cut[i:i + 4] = (len(cut) - i).to_bytes(4, "big")
    out["front_cut"] = bytes(cut)
    enc = (FIXTURE / "encrypted.mp4").read_bytes() if (FIXTURE / "encrypted.mp4").exists() else b""
    i = enc.find(b"schm")
    out["cbcs"] = enc[:i + 8] + b"cbcs" + enc[i + 12:] if i > 0 else b""
    return out


def pcm_sha(path):
    out = subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-i", f"file:{path}", "-map", "0:a:0", "-f",
                          "s16le", "-"], check=True, capture_output=True).stdout
    return hashlib.sha256(out).hexdigest()


# ---------- fakes ----------

class Resp:
    def __init__(self, status=200, body=b"", headers=None, on_chunk=None, length=True):
        self.status_code = status
        self.headers = CaseInsensitiveDict(headers or {})
        if length and body and "Content-Length" not in self.headers and status in (200, 206):
            self.headers["Content-Length"] = str(len(body))
        self._body = body
        self._on_chunk = on_chunk

    def iter_content(self, size):
        for i in range(0, len(self._body), size):
            if self._on_chunk:
                self._on_chunk(i, size, len(self._body))
            yield self._body[i:i + size]

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


class FakeWeb:
    """POST routes (by URL) for config.json and the skill endpoints, GET routes for the CDN. A route is a dict/list
    (JSON), bytes, a Resp, an exception, a list of those (taken in turn) or a callable(url, headers, body)."""

    def __init__(self, routes=None):
        self.routes = {k: (list(v) if isinstance(v, tuple) else v) for k, v in (routes or {}).items()}
        self.calls = []

    def _answer(self, url, headers, body):
        route = self.routes.get(url, self.routes.get(url.split("?")[0]))
        if isinstance(route, tuple):
            route = list(route)
        if isinstance(route, list) and route and isinstance(route[0], tuple):
            route = route.pop(0)[0]
        if route is None:
            return Resp(404)
        if isinstance(route, BaseException):
            raise route
        if callable(route):
            return route(url, headers, body)
        if isinstance(route, Resp):
            return route
        if isinstance(route, (dict, list)):
            return Resp(200, json.dumps(route).encode(), {"Content-Type": "application/json"})
        return Resp(200, route)

    def post(self, url, data=None, headers=None, timeout=None, stream=False, allow_redirects=True):
        assert allow_redirects is False and stream is True and timeout
        self.calls.append(("POST", url, dict(headers or {}), data))
        return self._answer(url, headers or {}, data)

    def get(self, url, headers=None, timeout=None, stream=False, allow_redirects=True):
        assert allow_redirects is False and stream is True and timeout
        self.calls.append(("GET", url, dict(headers or {}), None))
        return self._answer(url, headers or {}, None)

    def urls(self, method=None):
        return [u for m, u, _, _ in self.calls if method in (None, m)]


def queue(*answers):
    """Answers taken one per call."""
    return [(a,) for a in answers]


class FakeHost:
    """The signed-session host's signed_json. `script` maps a path to a queue of answers or exceptions."""

    def __init__(self, script=None):
        self.script = {k: list(v) for k, v in (script or {}).items()}
        self.calls = []

    def signed_json(self, provider, method, path, *, body=None, query=None, headers=None, cancel=None,
                    deadline_s=30):
        self.calls.append({"provider": provider, "method": method, "path": path, "body": body,
                           "headers": dict(headers or {}), "deadline_s": deadline_s})
        q = self.script.get(path) or []
        if not q:
            raise AssertionError(f"unexpected signed call {path}")
        answer = q.pop(0)
        if isinstance(answer, BaseException):
            raise answer
        return answer(body, headers) if callable(answer) else answer

    def connect(self, *a, **k):
        raise AssertionError("a source must never Connect by itself")

    complete = clear = connect

    def paths(self):
        return [c["path"] for c in self.calls]


def ticket():
    return {"ticket_id": TICKET, "expires_at": "2026-10-23T00:00:00Z"}


SHOW_HOME = f"{amazon.SKILL}/showHome"
SHOW_SEARCH = f"{amazon.SKILL}/showSearch"


def make(monkeypatch, tmp_path, *, script=None, cdn=None, web=None, track_page=None, limits=None):
    w = FakeWeb({amazon.CONFIG_URL: CONFIG, SHOW_HOME: track_page or page([row()], [schema_album()]),
                 **(web or {})})
    c = FakeWeb(cdn or {})
    host = FakeHost(script or {})
    store = audio.Store(base_dir=str(tmp_path))
    src = amazon.Amazon(host=host, store=store, session=w, cdn=c, limits=limits)
    monkeypatch.setattr(src, "enabled", lambda: True)
    src.fake_web, src.fake_cdn, src.fake_host, src.fake_store = w, c, host, store
    return src


def encrypted(root, **kw):
    return {"script": {"/tickets": [ticket()], "/dl/amazeamazeamaze": [dl_answer()]},
            "cdn": {f"{CDN}/a.mp4": root["encrypted"]}, **kw}


def private_files(tmp_path):
    return [p for p in tmp_path.rglob("*") if p.is_file()]


# ---------- registration, gates, no I/O on import ----------

def test_off_unregistered_and_described_truthfully():
    src = amazon.SOURCE
    assert settings.SCHEMA[amazon.FLAG]["type"] == "bool" and settings.get(amazon.FLAG) is False and src.enabled() is False
    assert "am" not in sources.SOURCES and [s for s in sources.ALL if s.key == "am"] == [src]
    d = src.describe()
    assert d["key"] == "am" and d["name"] == "Amazon Music" and d["can_keep"] is False and d["codec_label"] == "FLAC"
    assert d["requires_connection"] is True and d["playback"] == "direct" and d["catalog_only"] is False
    with pytest.raises(AmazonError) as e:
        src.search("anything", 5)
    assert e.value.reason == "off"
    with pytest.raises(AmazonError):
        src.resolve(AM)


def test_import_and_construction_do_no_network_or_disk(tmp_path):
    code = (
        "import socket, os, sys, tempfile\n"
        "def no(*a, **k): raise SystemExit('network on import')\n"
        "socket.socket.connect = no\nsocket.create_connection = no\n"
        "before = set(os.listdir(tempfile.gettempdir()))\n"
        "import sources.amazon as a\n"
        "a.Amazon()\n"
        "after = set(os.listdir(tempfile.gettempdir()))\n"
        "assert not [n for n in after - before if n.startswith('reef-audio-')], after - before\n"
        "print('ok')\n")
    env = {**os.environ, "REEF_HISTORY_FILE": str(tmp_path / "h.json"), "REEF_TMP_DIR": str(tmp_path / "tmp"),
           "TMPDIR": str(tmp_path), "REEF_BROWSE_FILE": str(tmp_path / "b.json")}
    r = subprocess.run([sys.executable, "-c", code], cwd=ROOT, env=env, capture_output=True, text=True, timeout=60)
    assert r.returncode == 0 and r.stdout.strip() == "ok", r.stderr


@pytest.mark.parametrize("bad", ["b0cxyz1234", "B0CXYZ123", "A0CXYZ1234", "B0CXYZ12345", "B0CXYZ1234\n",
                                 " B0CXYZ1234", "Ｂ0CXYZ1234", "B0CXYZ123١", "B0CXYZ-234", "", None, 1234])
def test_non_canonical_asins_are_refused_before_any_request(monkeypatch, tmp_path, bad):
    src = make(monkeypatch, tmp_path)
    with pytest.raises(AmazonError) as e:
        src.resolve(bad)
    assert e.value.reason == "bad_id"
    assert src.fake_web.calls == [] and src.fake_host.calls == []
    assert src.info(bad) == {} and src.art(bad, 300) is None


# ---------- the anonymous public config and the skill requests ----------

def test_config_and_show_home_requests_are_exactly_the_pinned_ones(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path)
    src.track(AM)
    (m1, u1, h1, b1), (m2, u2, h2, b2) = src.fake_web.calls
    assert (m1, u1, b1) == ("POST", "https://music.amazon.com/config.json?skipToken=false&clientApplication=skyfire",
                            None)
    assert h1 == {"User-Agent": amazon.USER_AGENT, "Accept": "application/json"}
    assert (m2, u2) == ("POST", "https://na.mesk.skill.music.a2z.com/api/showHome")
    assert h2 == {"Content-Type": "text/plain;charset=UTF-8", "User-Agent": amazon.USER_AGENT,
                  "Origin": "https://music.amazon.com", "Referer": f"https://music.amazon.com/tracks/{AM}"}
    body = json.loads(b2)
    assert set(body) == {"deeplink", "headers"}
    assert json.loads(body["deeplink"]) == {"interface": "DeeplinkInterface.v1_0.DeeplinkClientInformation",
                                            "deeplink": f"/tracks/{AM}"}
    headers = json.loads(body["headers"])
    assert json.loads(headers["x-amzn-authentication"]) == {
        "interface": "ClientAuthenticationInterface.v1_0.ClientTokenElement", "accessToken": ""}
    assert json.loads(headers["x-amzn-csrf"]) == {"interface": "CSRFInterface.v1_0.CSRFHeaderElement",
                                                  "token": CONFIG["csrf"]["token"], "timestamp": "1792700000",
                                                  "rndNonce": "1234567890"}
    assert (headers["x-amzn-device-id"], headers["x-amzn-session-id"], headers["x-amzn-application-version"]) == (
        CONFIG["deviceId"], CONFIG["sessionId"], "1.0.9678.0")
    assert headers["x-amzn-page-url"] == f"https://music.amazon.com/tracks/{AM}"
    assert headers["x-amzn-music-domain"] == "music.amazon.com" and headers["x-amzn-device-family"] == "WebPlayer"
    assert all("Cookie" not in h and "Authorization" not in h for _, _, h, _ in src.fake_web.calls)
    src.track(AM, fresh=True)  # the config is reused, not fetched per request
    assert src.fake_web.urls().count(amazon.CONFIG_URL) == 1


def test_search_request_body_is_the_pinned_one(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, web={SHOW_SEARCH: search_page([row(kind=amazon.SQUARE)])})
    src.search("pink  noise", 5)
    _, url, headers, raw = src.fake_web.calls[-1]
    assert url == "https://na.mesk.skill.music.a2z.com/api/showSearch"
    assert headers["Referer"] == "https://music.amazon.com/search/pink%20noise"
    body = json.loads(raw)
    assert set(body) == {"filter", "keyword", "suggestedKeyword", "userHash", "headers"}
    assert json.loads(body["filter"]) == {"IsLibrary": ["false"]} and body["suggestedKeyword"] == "pink noise"
    assert json.loads(body["keyword"]) == {"interface": "Web.TemplatesInterface.v1_0.Touch.SearchTemplateInterface."
                                                        "SearchKeywordClientInformation", "keyword": "pink noise"}
    assert json.loads(body["userHash"]) == {"level": "LIBRARY_MEMBER"}


@pytest.mark.parametrize("answer", [
    {**CONFIG, "csrf": None}, {k: v for k, v in CONFIG.items() if k != "deviceId"},
    {**CONFIG, "sessionId": ""}, {**CONFIG, "csrf": {"token": "t", "ts": "1"}}, {**CONFIG, "deviceId": "a b"},
    {**CONFIG, "deviceId": 13580682357914716}, Resp(200, b"<html>robot check</html>"), Resp(503), [],
])
def test_an_unusable_public_config_is_a_typed_failure_never_made_up(monkeypatch, tmp_path, answer):
    src = make(monkeypatch, tmp_path, web={amazon.CONFIG_URL: answer})
    with pytest.raises(AmazonError) as e:
        src.track(AM)
    assert e.value.reason in ("config_unavailable", "network")
    assert SHOW_HOME not in src.fake_web.urls() and src._config is None


def test_config_refreshes_once_after_a_refused_skill_answer_and_clear_drops_it(monkeypatch, tmp_path):
    fresh = {**CONFIG, "sessionId": "132-7654321-1234567"}
    src = make(monkeypatch, tmp_path, web={amazon.CONFIG_URL: queue(CONFIG, fresh),
                                           SHOW_HOME: queue(Resp(403), page([row()]))})
    assert src.track(AM)["title"] == "Pink Noise Study"
    sessions = [json.loads(json.loads(b)["headers"])["x-amzn-session-id"] for m, u, _, b in src.fake_web.calls
                if u == SHOW_HOME]
    assert sessions == [CONFIG["sessionId"], fresh["sessionId"]]
    src.clear()
    assert src._config is None
    src = make(monkeypatch, tmp_path, web={SHOW_HOME: Resp(429)})
    with pytest.raises(AmazonError) as e:
        src.track(AM)
    assert e.value.reason == "rate_limited" and src.fake_web.urls().count(SHOW_HOME) == 2


def test_mesk_failure_falls_back_once_to_the_exact_web_endpoint(monkeypatch, tmp_path):
    web = f"{amazon.SKILL_WEB}/showHome"
    src = make(monkeypatch, tmp_path, web={SHOW_HOME: requests.ConnectionError("x"), web: page([row()])})
    assert src.track(AM)["title"] == "Pink Noise Study"
    (_, _, _, b1), (_, _, _, b2) = [c for c in src.fake_web.calls if "skill" in c[1]]
    assert [c[1] for c in src.fake_web.calls if "skill" in c[1]] == [SHOW_HOME, web] and b1 == b2
    src = make(monkeypatch, tmp_path, web={SHOW_HOME: Resp(502), web: Resp(503)})
    with pytest.raises(AmazonError) as e:
        src.track(AM)
    assert e.value.reason == "http_503" and src.fake_web.urls().count(amazon.CONFIG_URL) == 1


# ---------- metadata parsers ----------

def test_search_takes_song_rows_only_in_order(monkeypatch, tmp_path):
    items = [row(kind=amazon.SQUARE),
             {"interface": WIDGETS + "SquareVerticalItemElement", "primaryText": "An Album",
              "primaryLink": {"deeplink": f"/albums/{ALBUM}"}},
             row(asin=OTHER, title="Second", duration="3:21", image="https://evil.example/i.jpg",
                 explicitAriaLabel="Explicit Content"),
             row(kind=amazon.SQUARE),                                         # repeat
             {**row(asin="B0ARTISTXX"), "primaryTextLink": {"deeplink": "/artists/B0ARTISTXX/x"},
              "primaryLink": {"deeplink": "/artists/B0ARTISTXX/x"}},
             row(asin="b0lowercas"), {"interface": WIDGETS + "TextRowItemElement", "primaryText": "x"}]
    src = make(monkeypatch, tmp_path, web={SHOW_SEARCH: search_page(items)})
    got = src.search("pink", 10)
    assert [t["id"] for t in got] == ["am:B0CXYZ1234", "am:B0OTHER999", "am:B0SHOWCASE"]
    assert (got[0]["title"], got[0]["channel"], got[0]["duration"], got[0]["art"]) == (
        "Pink Noise Study", "Test Artist", 5, ART_FULL)
    assert "art" not in got[1] and got[1]["explicit"] is True and got[1]["duration"] == 201
    src.search("pink", 10)
    assert src.fake_web.urls().count(SHOW_SEARCH) == 1
    assert src._meta == {}  # a search row isn't the song's page: track() still looks the song up by its ASIN


def test_track_exact_row_wins_and_the_album_header_never_becomes_the_song(monkeypatch, tmp_path):
    rows = [row(asin=OTHER, title="Neighbour"), row(title="Pink Noise Study")]
    src = make(monkeypatch, tmp_path, track_page=page(rows, [schema_album((OTHER, AM))]))
    meta = src.track(AM)
    assert meta == {"id": AM, "title": "Pink Noise Study", "artist": "Test Artist", "album": "Studies",
                    "art": ART_FULL, "duration": 5, "isrc": "USAM12500001", "explicit": False}
    # Only the JSON-LD names the song: its record's own fields, the album's name, the header's art; never the
    # header text as a title, nor the album artist as the song's.
    src = make(monkeypatch, tmp_path, track_page=page([], [schema_album((OTHER, AM))]))
    meta = src.track(AM)
    assert (meta["title"], meta["artist"], meta["album"], meta["duration"], meta["isrc"]) == (
        f"Song {AM}", "Schema Artist", "Studies", 5, "USAM12500001")
    rec = schema_album()["track"][0]
    src = make(monkeypatch, tmp_path, track_page=page([], [{**rec, "@context": "https://schema.org"}]))
    meta = src.track(AM)
    assert meta["title"] == f"Song {AM}" and meta["album"] == "" and meta["art"] == ""


@pytest.mark.parametrize("track_page, reason", [
    (page([row(asin=OTHER)], [schema_album((OTHER,))]), "other_id"),   # a regional/foreign ASIN: refused, not relabelled
    (page([], []), "not_found"),
    (page([{**row(), "primaryTextLink": {"deeplink": f"/albums/{ALBUM}?trackAsin={OTHER}"}}]), "not_found"),
    ({"no": "methods"}, "malformed"),
    (page([row(title="https://music.amazon.com/x")]), "not_found"),
])
def test_track_refusals(monkeypatch, tmp_path, track_page, reason):
    src = make(monkeypatch, tmp_path, track_page=track_page)
    with pytest.raises(AmazonError) as e:
        src.track(AM)
    assert e.value.reason == reason
    assert src.info(AM, hint={"title": "Hint", "artist": "Hint"}) == {}


# ---------- skeleton song pages: one displayCatalogTrack fallback ----------

CATALOG = "https://na.mesk.skill.music.a2z.com/api/cosmicTrack/displayCatalogTrack"
LIVE = "B000SNWG5Q"        # a public catalog song (Daft Punk, "Around the World"); the shapes below are cut down
LIVE_NEXT = "B000SNWG42"   # from the root's public captures of 2026-10-23, keeping only what the parser reads
LIVE_ALBUM = "B000SNW0HA"
WEBSITE = {"@context": "https://schema.org", "@type": "WebSite", "name": "Amazon Music",
           "alternateName": "Amazon Music Unlimited", "url": "https://music.amazon.com"}


def ld(obj):
    return {"interface": "Web.PageInterface.v1_0.SEOHeadElement",
            "script": [{"interface": "Web.PageInterface.v1_0.SEOHeadLDJSONScriptElement", "innerHTML": json.dumps(obj)}]}


def skeleton(asin=LIVE):
    """showHome /tracks/<ASIN> as it answers now: the chrome (WebSite JSON-LD only) and an empty gallery whose
    onCreated asks the client for displayCatalogTrack; no song row or record."""
    gallery = {"interface": "Web.TemplatesInterface.v1_0.Touch.GalleryTemplateInterface.GalleryTemplate",
               "widgets": [], "templateData": {"interface": "Web.PageInterface.v1_0.TemplateDataElement",
                                               "deeplink": f"/tracks/{asin}", "title": "", "seoHead": ld(WEBSITE)}}
    return {"methods": [
        {"interface": "TemplateListInterface.v1_0.BindTemplateMethod",
         "template": {"interface": "Web.TemplatesInterface.v1_0.Touch.ChromeTemplateInterface.ChromeTemplate",
                      "logoOnItemSelected": [{"interface": "TemplateListInterface.v1_0.CreateTemplateMethod",
                                              "template": gallery}]}},
        {"interface": "TemplateListInterface.v1_0.CreateTemplateMethod", "template": {
            **gallery, "onCreated": [{"interface": "InteractionInterface.v1_0.InvokeHttpSkillMethod",
                                      "url": f"{CATALOG}?id={asin}&userHash=%7B%22level%22%3A%22LIBRARY_MEMBER%22%7D"}]}}]}


def catalog_page(asin=LIVE):
    """displayCatalogTrack: the song's detail template, its album's tracklist rows (/tracks/<ASIN> deeplinks, no
    artist on the row) and the song's MusicRecording."""
    def track_row(a, title, length):
        link = {"interface": "Web.PageInterface.v1_0.LinkElement", "deeplink": f"/tracks/{a}"}
        return {"interface": amazon.ROW, "primaryText": title, "primaryTextLink": link, "primaryLink": link,
                "secondaryText2": "", "secondaryText3": length}
    recording = {"@context": "https://schema.org", "@id": f"https://music.amazon.com/tracks/{asin}",
                 "@type": "MusicRecording", "name": "Around the World", "duration": "PT7M10S",
                 "isrcCode": "GBDUW0600009", "url": f"https://music.amazon.com/tracks/{asin}",
                 "byArtist": {"@id": "https://music.amazon.com/artists/B000S9ULT8/daft-punk", "@type": "MusicGroup",
                              "name": "Daft Punk"},
                 "inAlbum": {"@id": f"https://music.amazon.com/albums/{LIVE_ALBUM}", "@type": "MusicAlbum",
                             "name": "Homework"}}
    return {"methods": [{"interface": "TemplateListInterface.v1_0.BindTemplateMethod", "template": {
        "interface": "Web.TemplatesInterface.v1_0.Touch.DetailTemplateInterface.DetailTemplate",
        "headerText": {"interface": WIDGETS + "TextElement", "text": "Around the World"},
        "widgets": [{"interface": WIDGETS + "DescriptiveTableWidgetElement", "header": "Album Tracklist",
                     "items": [track_row(LIVE_NEXT, "Fresh", "04:04"), track_row(asin, "Around the World", "07:10")]}],
        "templateData": {"interface": "Web.PageInterface.v1_0.TemplateDataElement", "deeplink": f"/tracks/{asin}",
                         "seoHead": ld(recording)}}}]}


LIVE_META = {"id": LIVE, "title": "Around the World", "artist": "Daft Punk", "album": "", "art": "",
             "duration": 430, "isrc": "GBDUW0600009", "explicit": False}


def test_a_skeleton_song_page_falls_back_once_to_the_same_asins_catalog_page(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, track_page=skeleton(), web={CATALOG: catalog_page()})
    assert src.track(LIVE) == LIVE_META
    assert src.fake_web.urls() == [amazon.CONFIG_URL, SHOW_HOME, CATALOG]   # one config, mesk only, no loop
    _, _, headers, data = src.fake_web.calls[-1]
    body = json.loads(data)
    assert set(body) == {"id", "userHash", "headers"} and body["id"] == LIVE
    assert json.loads(body["userHash"]) == {"level": "LIBRARY_MEMBER"}
    sent = json.loads(body["headers"])
    assert sent["x-amzn-page-url"] == f"{amazon.MUSIC}/tracks/{LIVE}"
    assert json.loads(sent["x-amzn-authentication"])["accessToken"] == ""
    assert headers["Referer"] == f"{amazon.MUSIC}/tracks/{LIVE}" and "Cookie" not in headers
    assert src.fake_host.calls == []   # public metadata only: never the signed host, never Connect
    assert src.track(LIVE) == LIVE_META and len(src.fake_web.calls) == 3   # remembered like any song page
    assert src.info(LIVE)["title"] == "Around the World"


def test_search_then_a_skeleton_song_page_gives_the_exact_song(monkeypatch, tmp_path):
    hit = row(asin=LIVE, title="Around the World", artist="Daft Punk", duration="7:10", album=LIVE_ALBUM)
    src = make(monkeypatch, tmp_path, track_page=skeleton(), web={SHOW_SEARCH: search_page([hit]),
                                                                  CATALOG: catalog_page()})
    assert src.search("daft punk around the world")[0]["id"] == src.track_id(LIVE)
    assert src.track(LIVE) == LIVE_META and src.fake_web.urls()[-2:] == [SHOW_HOME, CATALOG]


def test_an_identified_song_page_never_falls_back(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, web={CATALOG: catalog_page(AM)})
    assert src.track(AM)["title"] == "Pink Noise Study" and CATALOG not in src.fake_web.urls()


@pytest.mark.parametrize("answer, reason", [
    (catalog_page(OTHER), "other_id"),    # a regional/foreign page: refused, never relabelled as the asked ASIN
    (page([], []), "not_found"),
    ({"no": "methods"}, "malformed"),
    (b"not json", "malformed"),
    (Resp(404), "not_found"),
    (Resp(429), "rate_limited"),
])
def test_catalog_fallback_refusals_fail_closed(monkeypatch, tmp_path, answer, reason):
    src = make(monkeypatch, tmp_path, track_page=skeleton(), web={CATALOG: answer})
    with pytest.raises(AmazonError) as e:
        src.track(LIVE)
    assert e.value.reason == reason and CATALOG in src.fake_web.urls()
    assert src._meta == {} and src.info(LIVE) == {}


@pytest.mark.parametrize("answer, reason", [
    (page([row(asin=OTHER)], [schema_album((OTHER,))]), "other_id"),
    ({"no": "methods"}, "malformed"),
    (Resp(404), "not_found"),
    (Resp(429), "rate_limited"),
    (requests.ConnectionError("down"), "network"),
])
def test_no_fallback_after_any_other_first_answer(monkeypatch, tmp_path, answer, reason):
    src = make(monkeypatch, tmp_path, track_page=answer,
               web={f"{amazon.SKILL_WEB}/showHome": answer, CATALOG: catalog_page()})
    with pytest.raises(AmazonError) as e:
        src.track(LIVE)
    assert e.value.reason == reason and CATALOG not in src.fake_web.urls() and src._meta == {}


@pytest.mark.parametrize("action", ["forget", "clear", "off"])
def test_no_fallback_once_the_song_is_dropped_or_amazon_is_off(monkeypatch, tmp_path, action):
    src = make(monkeypatch, tmp_path, web={CATALOG: catalog_page()})

    def then_drop(url, headers, body):
        if action == "off":
            monkeypatch.setattr(src, "enabled", lambda: False)
        else:
            src.forget(LIVE) if action == "forget" else src.clear()
        return Resp(200, json.dumps(skeleton()).encode())
    src.fake_web.routes[SHOW_HOME] = then_drop
    with pytest.raises(AmazonError) as e:
        src.track(LIVE)
    assert e.value.reason == "superseded" and CATALOG not in src.fake_web.urls() and src._meta == {}


@pytest.mark.parametrize("action", ["forget", "clear", "off", "aba"])
def test_a_dropped_fallback_answer_is_never_published(monkeypatch, tmp_path, action):
    src = make(monkeypatch, tmp_path, track_page=skeleton())
    newer = []

    def then_drop(url, headers, body):
        if not newer:
            newer.append(None)
            if action == "off":
                monkeypatch.setattr(src, "enabled", lambda: False)
            elif action == "clear":
                src.clear()
            else:
                src.forget(LIVE)
                if action == "aba":   # a newer lookup of the same song finishes first; the old one must not win
                    newer[0] = src.track(LIVE)
        return Resp(200, json.dumps(catalog_page()).encode())
    src.fake_web.routes[CATALOG] = then_drop
    with pytest.raises(AmazonError) as e:
        src.track(LIVE)
    assert e.value.reason == "superseded"
    if action == "aba":
        assert newer[0] == LIVE_META and src._meta[LIVE][0] is newer[0]
    else:
        assert src._meta == {}


def test_info_and_art_cold_by_id_without_hint_fabrication(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path)
    assert src.info(AM, hint={"title": "Wrong", "artist": "Hint"}) == {
        "title": "Pink Noise Study", "artist": "Test Artist", "album": "Studies", "art": ART_FULL, "duration": 5,
        "isrc": "USAM12500001"}
    assert src.art(AM, 300) == ("redirect", ART_FULL)
    src = make(monkeypatch, tmp_path, track_page=page([row(duration="", image="https://evil.example/a.jpg")]))
    info = src.info(AM)
    assert "duration" not in info and info["art"] == "" and src.art(AM, 300) is None


@pytest.mark.parametrize("answer, reason", [
    (Resp(200, b"x" * (4 * 1024 * 1024 + 1)), "size"),
    (Resp(200, b"[" * 60 + b"]" * 60), "malformed"),
    (Resp(302, headers={"Location": "https://evil.example/"}), "http_302"),
    (Resp(404), "not_found"),
])
def test_metadata_bodies_are_bounded_and_typed(monkeypatch, tmp_path, answer, reason):
    src = make(monkeypatch, tmp_path, track_page=answer)
    with pytest.raises(AmazonError) as e:
        src.track(AM)
    assert e.value.reason == reason and "evil.example" not in "".join(src.fake_web.urls())


HUGE = 10 ** 400   # JSON allows it (401 digits, under the body and int-digit limits); float() of it overflows


def raw_page(data, **literals):
    """`data` as a JSON body with each "@NAME@" string (in the body or inside a schema's innerHTML) replaced by a raw
    JSON literal Python's encoder doesn't write: 1e400 (parsed as an infinity), NaN."""
    body = json.dumps(data)
    for name, literal in literals.items():
        body = body.replace(f'\\"@{name}@\\"', literal).replace(f'"@{name}@"', literal)
    return body.encode()


@pytest.mark.parametrize("value, text", [
    (HUGE, ""), (-HUGE, ""), (10 ** 15 + 1, ""), (float("inf"), ""), (float("-inf"), ""), (float("nan"), ""),
    (1e300, ""), (True, ""), (False, ""), (None, ""),
    (1999, "1999"), (-7, "-7"), (0, "0"), (10 ** 15, str(10 ** 15)), (3.5, "3.5"),
    ({"observer": {"defaultValue": HUGE}}, ""), ({"defaultValue": 1999}, "1999"),
])
def test_text_value_numbers_are_bounded(value, text):
    assert amazon.text_value(value) == text
    assert amazon._mmss(value) is None


def test_huge_or_nonfinite_numbers_in_a_song_page_are_typed_never_a_crash(monkeypatch, tmp_path):
    # A row whose title is a huge number (or 1e400, an infinity) is no song row; the schema record still names it.
    for title in (HUGE, "@INF@", {"observer": {"defaultValue": HUGE}}, {"defaultValue": "@INF@"}):
        src = make(monkeypatch, tmp_path, track_page=raw_page(page([row(primaryText=title)], [schema_album()]),
                                                              INF="1e400"))
        meta = src.track(AM)
        assert (meta["id"], meta["title"], meta["artist"], meta["album"]) == (AM, f"Song {AM}", "Schema Artist",
                                                                              "Studies")
        src = make(monkeypatch, tmp_path, track_page=raw_page(page([row(primaryText=title)]), INF="1e400"))
        with pytest.raises(AmazonError) as e:
            src.track(AM)
        assert e.value.reason == "not_found" and src.info(AM) == {} and src.art(AM, 300) is None
    # A huge artist is no artist; the next field (or the record's) stands in, never a made-up one.
    meta = make(monkeypatch, tmp_path, track_page=page([row(artist=HUGE)])).track(AM)
    assert meta["title"] == "Pink Noise Study" and meta["artist"] == ""
    meta = make(monkeypatch, tmp_path, track_page=page([row(artist=HUGE, secondaryText2="-1e400")])).track(AM)
    assert meta["artist"] == "-1e400"  # a string is text as it is
    meta = make(monkeypatch, tmp_path, track_page=page([row(artist=HUGE)], [schema_album()])).track(AM)
    assert meta["artist"] == "Schema Artist"
    meta = make(monkeypatch, tmp_path, track_page=page([row(duration=HUGE)])).track(AM)
    assert meta["duration"] is None
    # The schema record's own name, artist and album name: huge or infinite is no text.
    album = schema_album()
    album["track"][0]["name"] = HUGE
    with pytest.raises(AmazonError) as e:
        make(monkeypatch, tmp_path, track_page=page([], [album])).track(AM)
    assert e.value.reason == "malformed"
    album = schema_album()
    album["track"][0]["name"] = "@INF@"
    with pytest.raises(AmazonError) as e:
        make(monkeypatch, tmp_path, track_page=raw_page(page([], [album]), INF="1e400")).track(AM)
    assert e.value.reason == "malformed"
    album = schema_album(name=HUGE)
    album["track"][0]["byArtist"]["name"] = "@INF@"
    meta = make(monkeypatch, tmp_path, track_page=raw_page(page([], [album]), INF="-1e400")).track(AM)
    assert (meta["title"], meta["artist"], meta["album"]) == (f"Song {AM}", "", "")
    # NaN isn't JSON: the whole answer (or schema) is refused.
    with pytest.raises(AmazonError) as e:
        make(monkeypatch, tmp_path, track_page=raw_page(page([row(primaryText="@NAN@")]), NAN="NaN")).track(AM)
    assert e.value.reason == "malformed"
    album = schema_album()
    album["track"][0]["name"] = "@NAN@"
    with pytest.raises(AmazonError) as e:
        make(monkeypatch, tmp_path, track_page=raw_page(page([], [album]), NAN="NaN")).track(AM)
    assert e.value.reason == "not_found"
    # A reasonable number is still the song's text, and identity still decides which row is the song.
    rows = [row(asin=OTHER, primaryText=HUGE), row(primaryText=1999, artist=42)]
    meta = make(monkeypatch, tmp_path, track_page=page(rows, [schema_album((OTHER, AM))])).track(AM)
    assert (meta["id"], meta["title"], meta["artist"]) == (AM, "1999", "42")
    foreign = page([row(asin=OTHER, primaryText=1999)], [schema_album((OTHER,))])
    with pytest.raises(AmazonError) as e:
        make(monkeypatch, tmp_path, track_page=foreign).track(AM)
    assert e.value.reason == "other_id"


def test_huge_or_nonfinite_numbers_in_search_rows_skip_the_row(monkeypatch, tmp_path):
    items = [row(asin="B0HUGE0001", primaryText=HUGE), row(asin="B0INF00001", primaryText={"defaultValue": "@INF@"}),
             row(asin="B0ARTIST01", title="Huge Artist", artist=HUGE, duration=HUGE),
             row(asin="B0NUMBER01", primaryText=1999, artist=3.5), row()]
    src = make(monkeypatch, tmp_path, web={SHOW_SEARCH: raw_page(search_page(items), INF="1e400")})
    got = src.search("numbers", 10)
    assert [t["id"] for t in got] == ["am:B0ARTIST01", "am:B0NUMBER01", "am:B0CXYZ1234", "am:B0SHOWCASE"]
    assert (got[0]["title"], got[0]["channel"], got[0]["duration"]) == ("Huge Artist", "", 0)
    assert (got[1]["title"], got[1]["channel"]) == ("1999", "3.5")
    src = make(monkeypatch, tmp_path, web={SHOW_SEARCH: raw_page(search_page([row(primaryText="@NAN@")]), NAN="NaN")})
    with pytest.raises(AmazonError) as e:
        src.search("numbers", 10)
    assert e.value.reason == "malformed"


def test_art_and_deeplink_and_codec_rules():
    assert amazon.art_url(ART) == ART_FULL and amazon.art_url("https://m.media-amazon.com/images/I/a.jpg") == ""
    assert amazon.art_url("https://m.media-amazon.com/images/G/01/x.jpg") == ""
    assert amazon.art_url("http://m.media-amazon.com/images/I/71AbCdEfGhL.jpg") == ""
    assert amazon.art_url("https://images-na.ssl-images-amazon.com/images/I/71AbCdEfGhL.jpg") == ""
    assert amazon.deeplink_track(f"/albums/{ALBUM}?trackAsin={AM}") == ("track", AM, ALBUM)
    assert amazon.deeplink_track(f"/tracks/{AM}") == ("tracks", AM, "")
    assert amazon.deeplink_track(f"https://music.amazon.com/tracks/{AM}") == ("tracks", AM, "")
    for bad in (f"https://evil.example/tracks/{AM}", f"/albums/{ALBUM}", f"/tracks/{AM.lower()}", f"/artists/{AM}",
                f"/albums/{ALBUM}?trackAsin={AM}x", None, 5):
        assert amazon.deeplink_track(bad) is None
    assert [amazon.normalize_codec(c) for c in ("FLAC", "fLaC", "", None, "ec-3", "ac-4.02.01.00", "opus")] == [
        "flac", "flac", "flac", "flac", "eac3", "ac4", "opus"]


# ---------- the signed gateway ----------

@needs_ffmpeg
def test_ticket_and_download_requests_are_exactly_the_pinned_ones(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, **encrypted(root))
    src.resolve(AM)
    t, dl = src.fake_host.calls
    assert (t["provider"], t["method"], t["path"]) == ("am", "POST", "/tickets")
    assert t["body"] == {"capability": "download_ticket", "provider": "amazeamazeamaze", "resource_hash":
                         hashlib.sha256(b"amazeamazeamaze:track:b0cxyz1234").hexdigest()} and t["headers"] == {}
    assert (dl["provider"], dl["method"], dl["path"]) == ("am", "POST", "/dl/amazeamazeamaze")
    assert dl["body"] == {"asin": AM, "codec": "flac"} and dl["headers"] == {"X-Zarz-Ticket": TICKET}
    assert [(m, u, set(h)) for m, u, h, _ in src.fake_cdn.calls] == [("GET", f"{CDN}/a.mp4?{TOKEN}", {"User-Agent"})]


@pytest.mark.parametrize("error, kind, reason", [
    (signed_session.ConnectionRequired("am", "no session", reason="not_connected"), ConnectionNeeded, "not_connected"),
    (signed_session.VerificationRequired("am", "verify", reason="verify"), VerificationNeeded, "verify"),
    (signed_session.Cancelled("am", "cancelled"), AmazonError, "cancelled"),
    (signed_session.DeadlineExceeded("am", "late"), AmazonError, "deadline"),
    (signed_session.Superseded("am", "cleared", reason="cleared"), AmazonError, "superseded"),
    (signed_session.ProviderUnavailable("am", "provider", status=503, contract=signed_session.ErrorContract(
        code="PROVIDER_UNAVAILABLE", origin="provider", retryable=True, retry_mode="same_operation"), retry_after=7),
     AmazonError, "provider_unavailable"),
    (signed_session.GatewayError("am", "rate", status=429, contract=signed_session.ErrorContract(), retry_after=30),
     AmazonError, "rate_limited"),
])
def test_host_errors_stay_typed_and_never_connect(monkeypatch, tmp_path, error, kind, reason):
    src = make(monkeypatch, tmp_path, script={"/tickets": [error]})
    with pytest.raises(kind) as e:
        src.resolve(AM)
    assert type(e.value) is kind and e.value.reason == reason
    assert src.fake_host.paths() == ["/tickets"] and src.fake_cdn.calls == []
    if reason == "provider_unavailable":
        assert e.value.status == 503 and e.value.retry_after == 7 and e.value.retry_mode == "same_operation"
    if reason == "rate_limited":
        assert e.value.status == 429 and e.value.retry_after == 30
    assert TICKET not in str(e.value) and "zarz" not in str(e.value).lower()


def test_missing_signed_helper_is_actionable_connect(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path)
    src._host = None
    monkeypatch.setitem(sys.modules, "sources.signed_session", None)
    monkeypatch.delattr(sources, "signed_session", raising=False)
    with pytest.raises(ConnectionNeeded) as e:
        src.resolve(AM)
    assert e.value.reason == "helper_missing"


@needs_ffmpeg
def test_retryable_answers_take_a_new_ticket_or_poll_the_same_one(monkeypatch, tmp_path, root):
    monkeypatch.setattr(amazon, "_RETRY_SLEEP_MAX", 0.01)
    cdn = {f"{CDN}/a.mp4": root["encrypted"]}
    new_ticket = signed_session.GatewayError("am", "busy", status=409, contract=signed_session.ErrorContract(
        code="TICKET_BUSY", retryable=True, retry_mode="new_ticket"))
    src = make(monkeypatch, tmp_path, cdn=cdn, script={"/tickets": [{"ticket_id": "t1"}, {"ticket_id": "t2"}],
                                                       "/dl/amazeamazeamaze": [new_ticket, dl_answer()]})
    src.resolve(AM)
    assert [c["headers"].get("X-Zarz-Ticket") for c in src.fake_host.calls if c["path"] != "/tickets"] == ["t1", "t2"]
    poll = signed_session.GatewayError("am", "pending", status=202, contract=signed_session.ErrorContract(
        code="PENDING", retryable=True, retry_mode="poll_existing"))
    src = make(monkeypatch, tmp_path, cdn=cdn, script={"/tickets": [{"ticket_id": "t1"}],
                                                       "/dl/amazeamazeamaze": [poll, dl_answer()]})
    src.resolve(AM)
    assert src.fake_host.paths() == ["/tickets", "/dl/amazeamazeamaze", "/dl/amazeamazeamaze"]
    for code in ("TRACK_NOT_FOUND", "CODEC_UNAVAILABLE"):
        gone = signed_session.GatewayError("am", "gone", status=404, contract=signed_session.ErrorContract(
            code=code, retryable=True, retry_mode="new_ticket"))
        src = make(monkeypatch, tmp_path, cdn=cdn, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [gone]})
        with pytest.raises(AmazonError) as e:
            src.resolve(AM)
        assert e.value.reason == "not_found" and src.fake_host.paths() == ["/tickets", "/dl/amazeamazeamaze"]


# ---------- descriptor gates ----------

def with_audio(answer, **fields):
    """`answer` with these audio fields set (a list answer's first item)."""
    (answer[0] if isinstance(answer, list) else answer)["audio"].update(fields)
    return answer


@pytest.mark.parametrize("answer, reason", [
    ([], "descriptor"), (["x"], "descriptor"), ({"audio": None}, "descriptor"),
    (dl_answer(url=None), "url"), (dl_answer(url="http://d2a8k1x9w3mq7z.cloudfront.net/a.mp4"), "url"),
    (dl_answer(url="https://cloudfront.net/a.mp4"), "url"),
    (dl_answer(url="https://d2a8k1x9w3mq7z.cloudfront.net.evil.example/a.mp4"), "url"),
    (dl_answer(url="https://u:p@d2a8k1x9w3mq7z.cloudfront.net/a.mp4"), "url"),
    (dl_answer(url="https://d2a8k1x9w3mq7z.cloudfront.net:8443/a.mp4"), "url"),
    (dl_answer(url="https://d2a8k1x9w3mq7z.cloudfront.net/a.mp4#x"), "url"),
    (dl_answer(url="https://api.zarz.moe/v2/media/a.mp4"), "url"),
    (dl_answer(codec="opus"), "unsupported_quality"), (dl_answer(codec="ec-3"), "unsupported_quality"),
    (dl_answer(codec="ac-4"), "unsupported_quality"), (dl_answer(codec="mp4a.40.2"), "unsupported_quality"),
    (dl_answer(key="0011"), "key"), (dl_answer(key="zz112233445566778899aabbccddeeff"), "key"),
    (dl_answer(key=FIXTURE_KEY + "00"), "key"), (dl_answer(key=f"102132435465768798a9bacbdcedfe0f:{FIXTURE_KEY}"),
                                                "key"),
    (dl_answer(key=123), "key"),
    (dl_answer(asin=OTHER), "other_id"), (dl_answer(meta={"asin": OTHER}), "other_id"),
    (dl_answer(preview=True), "preview"), (dl_answer(isPreview=True), "preview"),
    (dl_answer(rate="44100"), "descriptor"), (dl_answer(bits=True), "descriptor"), (dl_answer(bits=-16), "descriptor"),
    (dl_answer(rate=False), "descriptor"), (dl_answer(rate=True), "descriptor"), (dl_answer(bits=False), "descriptor"),
    (dl_answer(rate=HUGE), "descriptor"), (dl_answer(bits=HUGE), "descriptor"), (dl_answer(rate=-HUGE), "descriptor"),
    (dl_answer(rate=float("nan")), "descriptor"), (dl_answer(rate=float("inf")), "descriptor"),
    (dl_answer(bits=float("-inf")), "descriptor"), (dl_answer(rate=44100.0), "descriptor"),
    (dl_answer(rate=0.0), "descriptor"), (dl_answer(bits=16.0), "descriptor"),
    (dl_answer(rate=1_000_001), "descriptor"),
    (dl_answer(bits=65), "descriptor"), (dl_answer(bits="16"), "descriptor"), (dl_answer(bits=[16]), "descriptor"),
    (dl_answer(rate={"value": 44100}), "descriptor"),
    (with_audio(dl_answer(), sampleRate=False, bitDepth=16, bitsPerSample=24), "descriptor"),  # the root's repro
    (with_audio(dl_answer(), bitsPerSample=24), "descriptor"),                # bitDepth 16 vs bitsPerSample 24
    (with_audio(dl_answer(bits=False), bitsPerSample=16), "descriptor"),
    (with_audio(dl_answer(bits=16), bitsPerSample=True), "descriptor"),
    (with_audio(dl_answer(bits=16), bitsPerSample="16"), "descriptor"),
    (with_audio(dl_answer(bits=16), bitsPerSample=HUGE), "descriptor"),
])
def test_descriptor_gates(monkeypatch, tmp_path, answer, reason):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [answer]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(AM)
    assert e.value.reason == reason and src.fake_cdn.calls == [] and private_files(tmp_path) == []
    assert FIXTURE_KEY not in str(e.value)


def test_descriptor_shapes():
    p = amazon.parse_download
    assert p(dl_answer(), AM) == {"url": f"{CDN}/a.mp4?{TOKEN}", "key": FIXTURE_KEY, "sample_rate": 44100,
                                  "bit_depth": 16}
    assert p(dl_answer(as_list=False, key=FIXTURE_KEY.upper()), AM)["key"] == FIXTURE_KEY
    assert p(dl_answer(key="  ", rate=0, bits=0), AM) == {"url": f"{CDN}/a.mp4?{TOKEN}", "key": None,
                                                          "sample_rate": None, "bit_depth": None}
    alt = dl_answer(as_list=False)
    del alt["audio"]["bitDepth"]
    alt["audio"]["bitsPerSample"] = 24
    assert p(alt, AM)["bit_depth"] == 24
    assert p([dl_answer(as_list=False), {"audio": {"url": "https://evil.example/"}}], AM)["key"] == FIXTURE_KEY
    # 0 or null is unknown; matching aliases are one claim; one alias given with the other unknown is that one.
    for fields, bits in (({"bitDepth": 16, "bitsPerSample": 16}, 16), ({"bitDepth": 0, "bitsPerSample": 24}, 24),
                         ({"bitDepth": None, "bitsPerSample": 24}, 24), ({"bitDepth": 24, "bitsPerSample": 0}, 24),
                         ({"bitDepth": None, "bitsPerSample": None}, None), ({"bitDepth": 0}, None)):
        a = dl_answer(as_list=False)
        del a["audio"]["bitDepth"]
        assert p(with_audio(a, **fields), AM)["bit_depth"] == bits
    assert p(dl_answer(rate=None, bits=None), AM)["sample_rate"] is None
    a = dl_answer(as_list=False)
    del a["audio"]["sampleRate"], a["audio"]["bitDepth"]
    assert (p(a, AM)["sample_rate"], p(a, AM)["bit_depth"]) == (None, None)
    with pytest.raises(StreamRefused) as e:
        p({"audio": {"url": "https://root-fixture.cloudfront.net/song", "codec": "flac", "sampleRate": False,
                     "bitDepth": 16, "bitsPerSample": 24}}, "B000ROOT01")
    assert e.value.reason == "descriptor"


# ---------- the CENC song, decrypted and decoded ----------

@needs_ffmpeg
def test_cenc_song_becomes_real_flac_with_the_roots_pcm(monkeypatch, tmp_path, root):
    seen = []
    real_run = audio.run_tool

    def spy(argv, **k):
        seen.append(list(argv))
        return real_run(argv, **k)
    monkeypatch.setattr(audio, "run_tool", spy)
    src = make(monkeypatch, tmp_path, **encrypted(root))
    entry = src.resolve(AM)
    path = entry["file"]
    assert pcm_sha(path) == root["vector"]["decoded_pcm_sha256"]  # the root's oracle: unchanged decoded samples
    data = Path(path).read_bytes()
    assert data[:4] == b"fLaC" and entry["bytes"] == len(data) and entry["sha256"] == hashlib.sha256(data).hexdigest()
    assert (entry["protocol"], entry["mime"], entry["ext"], entry["codec"], entry["quality"]) == (
        "file", "audio/flac", "flac", "flac", "FLAC")
    assert (entry["bit_depth"], entry["sample_rate"], entry["channels"]) == (16, 44100, 2)
    assert abs(entry["duration"] - 5) < 0.01 and "url" not in entry
    si = audio.flac_streaminfo(data[:64])
    assert si["total_samples"] == 5 * 44100  # the real length, not a stream-copy's 0
    probe = json.loads(subprocess.run([FFPROBE, "-v", "error", "-show_entries", "stream=codec_name,sample_rate,"
                                       "channels,bits_per_raw_sample:format=duration,format_name", "-of", "json", path],
                                      check=True, capture_output=True).stdout)
    s = probe["streams"][0]
    assert (s["codec_name"], s["sample_rate"], s["channels"], s["bits_per_raw_sample"]) == ("flac", "44100", 2, "16")
    assert probe["format"]["format_name"] == "flac"
    # The key is one FFmpeg option value for that run and nowhere else; inputs are local files only.
    (decode,) = [a for a in seen if "-decryption_key" in a]
    i = decode.index("-decryption_key")
    assert decode[i + 1] == FIXTURE_KEY and decode.count(FIXTURE_KEY) == 1 and "-xerror" in decode
    assert decode[decode.index("-protocol_whitelist") + 1] == "file" and decode[decode.index("-i") + 1].startswith(
        "file:" + os.path.dirname(path))
    assert not any("http" in a for argv in seen for a in argv)
    assert all(FIXTURE_KEY not in a for argv in seen if argv is not decode for a in argv)
    assert FIXTURE_KEY not in json.dumps(entry) and FIXTURE_KEY not in path
    # Private: 0700 directory, 0600 file, a random name; the encrypted download is gone.
    assert stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode) == 0o700
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    assert re.fullmatch(r"[0-9a-f]{32}\.flac", os.path.basename(path)) and AM not in path
    assert private_files(tmp_path) == [Path(path)]
    assert src.usable(AM, entry) and not src.usable(OTHER, entry)
    assert not src.usable(AM, {**entry, "protocol": "progressive", "url": f"{CDN}/a.mp4"})
    src.forget(AM)
    assert not os.path.exists(path) and not src.usable(AM, entry)


@needs_ffmpeg
def test_materialized_file_serves_http_range_and_seeks(monkeypatch, tmp_path, root):
    from flask import Flask, send_file
    src = make(monkeypatch, tmp_path, **encrypted(root))
    entry = src.resolve(AM)
    app = Flask("range-proof")

    @app.get("/s")
    def serve():
        return send_file(entry["file"], mimetype=entry["mime"], conditional=True, max_age=0)

    data = Path(entry["file"]).read_bytes()
    c = app.test_client()
    full = c.get("/s")
    assert full.status_code == 200 and full.data == data and full.headers["Accept-Ranges"] == "bytes"
    mid = len(data) // 2
    r = c.get("/s", headers={"Range": f"bytes={mid}-{mid + 9999}"})
    assert r.status_code == 206 and r.data == data[mid:mid + 10000]
    assert r.headers["Content-Range"] == f"bytes {mid}-{mid + 9999}/{len(data)}"
    tail = c.get("/s", headers={"Range": "bytes=-4096"})
    assert tail.status_code == 206 and tail.data == data[-4096:]
    assert c.get("/s", headers={"Range": f"bytes={len(data) + 10}-"}).status_code == 416
    served = tmp_path / "served.flac"
    served.write_bytes(full.data)
    out = subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-xerror", "-ss", "2.5", "-i", str(served),
                          "-f", "null", "-"], capture_output=True)
    assert out.returncode == 0 and pcm_sha(served) == root["vector"]["decoded_pcm_sha256"]


@needs_ffmpeg
def test_unprotected_flac_without_a_key_is_decoded_the_same(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [dl_answer(key="")]},
               cdn={f"{CDN}/a.mp4": Resp(200, root["flac"], length=False)})
    entry = src.resolve(AM)
    assert pcm_sha(entry["file"]) == root["vector"]["decoded_pcm_sha256"]


@needs_ffmpeg
@pytest.mark.parametrize("case, key, reason", [
    ("encrypted_without_key", "", "encrypted"),
    ("key_for_raw_flac", FIXTURE_KEY, "key"),
    ("wrong_key", "ffeeddccbbaa99887766554433221100", "not_flac"),
    ("cut_no_length", FIXTURE_KEY, "format"),            # the cut takes the mdat's end and the moov after it
    ("cut_whole_boxes", FIXTURE_KEY, "not_flac"),        # the moov promises 5 s, the samples stop early
    ("cut_short_of_its_length", FIXTURE_KEY, "network"),
    ("one_second_song", FIXTURE_KEY, "duration"),         # a real, whole 1 s song is not this 5 s song
    ("aac", "", "unsupported_quality"),
    ("two_tracks", "", "format"),
    ("cbcs", FIXTURE_KEY, "encrypted"),
    ("html", FIXTURE_KEY, "format"),
    ("redirect_off_cdn", FIXTURE_KEY, "redirect"),
    ("expired", FIXTURE_KEY, "expired"),
])
def test_media_refusals_leave_no_file(monkeypatch, tmp_path, root, media, case, key, reason):
    enc = root["encrypted"]
    body = {"encrypted_without_key": enc, "key_for_raw_flac": root["flac"], "wrong_key": enc,
            "cut_no_length": Resp(200, enc[:200_000], length=False),
            "cut_whole_boxes": Resp(200, media["front_cut"], length=False),
            "cut_short_of_its_length": Resp(200, enc[:200_000], {"Content-Length": str(len(enc))}),
            "one_second_song": media["one"], "aac": media["aac"], "two_tracks": media["two"], "cbcs": media["cbcs"],
            "html": Resp(200, b"<html><body>AccessDenied</body></html>" * 50, {"Content-Type": "text/html"}),
            "redirect_off_cdn": Resp(302, headers={"Location": "https://evil.example/a.mp4"}),
            "expired": Resp(403)}[case]
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [dl_answer(key=key)]},
               cdn={f"{CDN}/a.mp4": (lambda u, h, b: body) if isinstance(body, Resp) else body})
    with pytest.raises(AmazonError) as e:
        src.resolve(AM)
    assert e.value.reason == reason, (case, e.value.reason)
    assert private_files(tmp_path) == [] and src.fake_store.keys() == []
    assert FIXTURE_KEY not in str(e.value) and "evil.example" not in "".join(src.fake_cdn.urls())


@needs_ffmpeg
def test_claims_must_be_the_decoded_audio(monkeypatch, tmp_path, root):
    for claim in ({"bits": 24}, {"rate": 96000}):
        src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [dl_answer(**claim)]},
                   cdn={f"{CDN}/a.mp4": root["encrypted"]})
        with pytest.raises(StreamRefused) as e:
            src.resolve(AM)
        assert e.value.reason == "quality" and private_files(tmp_path) == []


@needs_ffmpeg
def test_coherent_quality_claims_still_play_the_roots_song(monkeypatch, tmp_path, root):
    for answer in (with_audio(dl_answer(), bitsPerSample=16),
                   with_audio(dl_answer(rate=0, bits=None), bitsPerSample=16), dl_answer(rate=None, bits=0)):
        src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [answer]},
                   cdn={f"{CDN}/a.mp4": root["encrypted"]})
        entry = src.resolve(AM)
        assert (entry["bit_depth"], entry["sample_rate"]) == (16, 44100)
        assert pcm_sha(entry["file"]) == root["vector"]["decoded_pcm_sha256"]
        src.clear()
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [
        with_audio(dl_answer(bits=24), bitsPerSample=24)]}, cdn={f"{CDN}/a.mp4": root["encrypted"]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(AM)
    assert e.value.reason == "quality" and private_files(tmp_path) == []  # the file still decides


def test_a_song_without_a_catalog_length_is_refused_before_the_gateway(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, track_page=page([row(duration="")]))
    with pytest.raises(StreamRefused) as e:
        src.resolve(AM)
    assert e.value.reason == "duration" and src.fake_host.calls == []


def test_full_length_tolerates_rounding_not_missing_audio():
    assert amazon.full_length(5.0, 5)[0] and amazon.full_length(4.6, 5)[0] and amazon.full_length(5.49, 5)[0]
    assert amazon.full_length(1.0, 5) == (False, "duration") and amazon.full_length(3.0, 5) == (False, "duration")
    assert amazon.full_length(30.0, 240) == (False, "preview") and amazon.full_length(236.0, 240)[0]


@needs_ffmpeg
def test_size_cap_and_missing_ffmpeg(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, **encrypted(root), limits=audio.Limits(max_total_bytes=100_000))
    with pytest.raises(StreamRefused) as e:
        src.resolve(AM)
    assert e.value.reason == "size" and private_files(tmp_path) == []
    src = make(monkeypatch, tmp_path, **encrypted(root))
    monkeypatch.setattr(audio, "find_tool", lambda name, dirs=(): (_ for _ in ()).throw(
        audio.ToolMissing("Reef needs ffmpeg (FFmpeg) on the server to play this: install it")))
    with pytest.raises(DependencyMissing) as e:
        src.resolve(AM)
    assert e.value.reason == "ffmpeg_missing" and "install" in str(e.value) and src.fake_cdn.calls == []


# ---------- fences: clear / forget / cancel / off ----------

@needs_ffmpeg
def test_clear_during_the_final_cdn_chunk_keeps_nothing(monkeypatch, tmp_path, root):
    holder = {}

    def final(url, headers, body):
        def on_chunk(i, size, n):
            if i + size >= n:
                holder["src"].clear()
        return Resp(200, root["encrypted"], on_chunk=on_chunk)
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [dl_answer()]},
               cdn={f"{CDN}/a.mp4": final})
    holder["src"] = src
    with pytest.raises(AmazonError) as e:
        src.resolve(AM)
    assert e.value.reason in ("superseded", "cancelled") and private_files(tmp_path) == []
    assert src.fake_store.keys() == [] and src._config is None


@needs_ffmpeg
@pytest.mark.parametrize("target", ["inspect_media", "run_tool", "probe", "sha256_file"])
def test_forget_after_each_step_cannot_publish_a_stale_file(monkeypatch, tmp_path, root, target):
    src = make(monkeypatch, tmp_path, **encrypted(root))
    owner = amazon if target == "inspect_media" else audio
    real = getattr(owner, target)

    def then_forget(*a, **k):
        out = real(*a, **k)
        src.forget(AM)
        return out
    monkeypatch.setattr(owner, target, then_forget)
    with pytest.raises(AmazonError) as e:
        src.resolve(AM)
    assert e.value.reason == "superseded" and private_files(tmp_path) == [] and src.fake_store.keys() == []


@needs_ffmpeg
def test_switching_off_or_forgetting_at_publish_deletes_the_finished_file(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, **encrypted(root))
    real = audio.sha256_file

    def then_off(*a, **k):
        out = real(*a, **k)
        monkeypatch.setattr(src, "enabled", lambda: False)
        return out
    monkeypatch.setattr(audio, "sha256_file", then_off)
    with pytest.raises(AmazonError) as e:
        src.resolve(AM)
    assert e.value.reason == "superseded" and private_files(tmp_path) == []
    monkeypatch.setattr(audio, "sha256_file", real)
    src = make(monkeypatch, tmp_path, **encrypted(root))
    publish = src.fake_store.publish

    def forget_then_publish(key, path, fence):
        src.forget(AM)
        return publish(key, path, fence)
    monkeypatch.setattr(src.fake_store, "publish", forget_then_publish)
    with pytest.raises(AmazonError) as e:
        src.resolve(AM)
    assert e.value.reason == "superseded" and private_files(tmp_path) == []


@needs_ffmpeg
def test_caller_cancel_stops_the_download(monkeypatch, tmp_path, root):
    cancel = threading.Event()
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [dl_answer()]},
               cdn={f"{CDN}/a.mp4": lambda u, h, b: Resp(200, root["encrypted"],
                                                         on_chunk=lambda i, s, n: i and cancel.set())})
    with pytest.raises(AmazonError) as e:
        src.resolve(AM, cancel=cancel)
    assert e.value.reason == "cancelled" and private_files(tmp_path) == []


def test_late_gateway_answer_after_clear_is_not_used(monkeypatch, tmp_path):
    holder = {}

    def late(body, headers):
        holder["src"].clear()
        return dl_answer()
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [late]})
    holder["src"] = src
    with pytest.raises(AmazonError) as e:
        src.resolve(AM)
    assert e.value.reason == "superseded" and src.fake_cdn.calls == []


def test_resolve_fences_from_before_its_metadata_lookup(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path)
    real = src.track

    def track_then_forget(native_id, fresh=False):
        meta = real(native_id, fresh)
        src.forget(native_id)
        return meta
    monkeypatch.setattr(src, "track", track_then_forget)
    with pytest.raises(AmazonError) as e:
        src.resolve(AM)
    assert e.value.reason == "superseded" and src.fake_host.calls == []


def test_forget_and_clear_during_metadata_or_config_keep_nothing(monkeypatch, tmp_path):
    for action in ("forget", "clear"):
        src = make(monkeypatch, tmp_path)

        def during(url, headers, body, src=src, action=action):
            src.forget(AM) if action == "forget" else src.clear()
            return Resp(200, json.dumps(page([row()])).encode())
        src.fake_web.routes[SHOW_HOME] = during
        with pytest.raises(AmazonError) as e:
            src.track(AM)
        assert e.value.reason == "superseded" and src._meta == {}
    src = make(monkeypatch, tmp_path)

    def config_then_clear(url, headers, body):
        src.clear()
        return Resp(200, json.dumps(CONFIG).encode())
    src.fake_web.routes[amazon.CONFIG_URL] = config_then_clear
    with pytest.raises(AmazonError) as e:
        src.track(AM)
    assert e.value.reason == "superseded" and src._config is None and SHOW_HOME not in src.fake_web.urls()


def test_off_is_checked_before_any_remembered_answer(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path)
    src.track(AM)
    monkeypatch.setattr(src, "enabled", lambda: False)
    with pytest.raises(AmazonError) as e:
        src.track(AM)
    assert e.value.reason == "off" and src.info(AM) == {} and src.art(AM, 300) is None


def test_logs_and_errors_carry_no_url_ticket_key_or_config(monkeypatch, tmp_path, caplog):
    caplog.set_level("DEBUG")
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/amazeamazeamaze": [
        dl_answer(url=f"https://evil.example/x?{TOKEN}")]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(AM)
    text = caplog.text + str(e.value) + repr(e.value)
    for secret in (TOKEN, TICKET, FIXTURE_KEY, "evil.example", CONFIG["csrf"]["token"], CONFIG["sessionId"],
                   CONFIG["deviceId"]):
        assert secret not in text
