"""sources/apple_catalog.py: Apple Music's public catalog (music.apple.com's own developer token), offline with a
fake session: token from the page or its JS bundle, search, one song's tags + ISRC, art, retries, body caps,
host checks, off = no request."""
import base64
import json
import time

import pytest
import requests

import settings
from sources import apple_catalog as ap
from sources import catalog_matching as cm

SID = "1773293184"
ART = "https://is1-ssl.mzstatic.com/image/thumb/Music221/v4/db/x.jpg/{w}x{h}bb.jpg"
HEADER = "eyJhbGciOiJFUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6IldlYlBsYXlLaWQifQ"


def jwt(exp):
    claims = base64.urlsafe_b64encode(json.dumps({"iss": "x", "exp": exp}).encode()).decode().rstrip("=")
    return f"{HEADER}.{claims}.c2lnbmF0dXJl"


TOKEN = jwt(int(time.time()) + 86400)
SONG = {"id": SID, "type": "songs", "attributes": {
    "name": "Never Gonna Give You Up", "artistName": "Rick Astley", "albumName": "The Best Of Me",
    "durationInMillis": 213573, "artwork": {"url": ART, "width": 3000, "height": 3000}, "isrc": "GBARL9300135",
    "previews": [{"url": "https://audio-ssl.itunes.apple.com/preview.m4a"}]}}
SEARCH = {"results": {"songs": {"data": [SONG, {"id": "x", "type": "songs", "attributes": {}}, SONG]}}}


class Resp:
    def __init__(self, status=200, body=b"", headers=None, url="", history=()):
        self.status_code, self.url, self.history = status, url, list(history)
        self._body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.headers = headers or {}

    def iter_content(self, size):
        for i in range(0, len(self._body), size):
            yield self._body[i:i + size]

    def close(self):
        pass


class FakeSession:
    """Answers by URL prefix from `routes` ({prefix: [Resp | Exception, ...]}, the last one repeats)."""

    def __init__(self, routes):
        self.routes = {k: list(v) for k, v in routes.items()}
        self.calls = []

    def get(self, url, headers=None, **kw):
        self.calls.append((url, headers or {}, kw))
        for prefix, answers in self.routes.items():
            if url.startswith(prefix):
                a = answers.pop(0) if len(answers) > 1 else answers[0]
                if isinstance(a, Exception):
                    raise a
                a.url = a.url or url
                return a
        raise AssertionError(f"unexpected request {url}")

    def hits(self, prefix):
        return [c for c in self.calls if c[0].startswith(prefix)]


def page(token=TOKEN):
    return f'<html><meta name="desktop-music-app/config/environment" content="devToken={token}"></html>'.encode()


def routes(**over):
    base = {"https://music.apple.com/us/browse": [Resp(body=page())],
            "https://amp-api.music.apple.com/v1/catalog/us/search": [Resp(body=SEARCH)],
            "https://amp-api.music.apple.com/v1/catalog/us/songs/": [Resp(body={"data": [SONG]})]}
    base.update(over)
    return base


@pytest.fixture
def src(monkeypatch):
    monkeypatch.setitem(settings.SCHEMA, ap.FLAG, {"type": "bool", "default": lambda: True, "label": "", "help": ""})
    monkeypatch.setattr(ap.time, "sleep", lambda s: None)
    s = ap.AppleCatalog()
    s._session = FakeSession(routes())
    return s


def test_enabled_follows_the_flag_and_is_off_until_registered(monkeypatch):
    s = ap.AppleCatalog()
    monkeypatch.delitem(settings.SCHEMA, ap.FLAG, raising=False)
    assert s.enabled() is False
    monkeypatch.setitem(settings.SCHEMA, ap.FLAG, {"type": "bool", "default": lambda: False, "label": "", "help": ""})
    assert s.enabled() is False


def test_off_makes_no_request(monkeypatch):
    monkeypatch.delitem(settings.SCHEMA, ap.FLAG, raising=False)
    s = ap.AppleCatalog()
    s._session = FakeSession({})
    with pytest.raises(cm.SourceUnavailable):
        s.search("rick", 5)
    with pytest.raises(cm.SourceUnavailable):
        s.resolve(SID)
    assert s.info(SID) == {} and s.art(SID, 300) is None
    assert s._session.calls == []


def test_describe_says_catalog_only_matched_playback():
    d = ap.SOURCE.describe()
    assert d["key"] == "ap" and d["name"] == "Apple Music" and d["can_keep"] is False
    assert d["catalog_only"] is True and d["playback"] == "matched"


def test_search_maps_songs_with_isrc_and_never_the_preview(src):
    out = src.search("never gonna give you up", 5)
    assert out == [{"id": f"ap:{SID}", "title": "Never Gonna Give You Up", "channel": "Rick Astley", "duration": 214,
                    "thumb": ART.format(w=300, h=300), "art": ART.format(w=600, h=600), "source": "ap",
                    "album": "The Best Of Me", "isrc": "GBARL9300135", "explicit": False}]
    assert "preview" not in json.dumps(out)
    url, headers, _ = src._session.hits("https://amp-api.music.apple.com/")[0]
    assert "types=songs" in url and "limit=5" in url and headers["Authorization"] == f"Bearer {TOKEN}"
    assert headers["Origin"] == "https://music.apple.com"
    src.search("never gonna give you up", 5)  # cached
    src.search("other", 5)
    assert len(src._session.hits("https://music.apple.com/us/browse")) == 1
    assert len(src._session.hits("https://amp-api.music.apple.com/")) == 2


def test_token_from_the_js_bundle_when_the_page_has_none(src):
    shell = b'<script src="/assets/index-legacy-abc.js"></script><script src="/assets/index-abc.js"></script>'
    src._session = FakeSession(routes(**{
        "https://music.apple.com/us/browse": [Resp(body=shell)],
        "https://music.apple.com/assets/index-abc.js": [Resp(body=f'x="{TOKEN}";'.encode())]}))
    assert len(src.search("rick", 5)) == 1
    assert not src._session.hits("https://music.apple.com/assets/index-legacy")


def test_no_token_anywhere_or_an_expired_one_is_unavailable(src):
    src._session = FakeSession(routes(**{"https://music.apple.com/us/browse": [Resp(body=b"<html></html>")]}))
    with pytest.raises(cm.SourceUnavailable):
        src.search("rick", 5)
    src._session = FakeSession(routes(**{"https://music.apple.com/us/browse": [Resp(body=page(jwt(1000)))]}))
    with pytest.raises(cm.SourceUnavailable):
        src.search("rick", 5)


def test_empty_and_blank_searches(src):
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [
        Resp(body={"results": {}})]}))
    assert src.search("zzzz", 5) == []
    assert src.search("  ", 5) == []


@pytest.mark.parametrize("body,err", [(b"<html>", ValueError), (b"[]", ValueError), ({"data": []}, cm.SourceUnavailable)])
def test_malformed_answers_raise(src, body, err):
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [Resp(body=body)]}))
    with pytest.raises(err):
        src.search("rick", 5)


def test_retries_then_succeeds_and_gives_up_after_the_attempts(src):
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [
        Resp(502), requests.ConnectionError("reset"), Resp(body=SEARCH)]}))
    assert len(src.search("rick", 5)) == 1
    src.clear()
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [Resp(500)]}))
    with pytest.raises(requests.HTTPError):
        src.search("rick", 5)
    assert len(src._session.hits("https://amp-api.music.apple.com/")) == ap.ATTEMPTS


def test_401_reads_the_page_again_once(src):
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [
        Resp(401), Resp(body=SEARCH)]}))
    assert len(src.search("rick", 5)) == 1
    assert len(src._session.hits("https://music.apple.com/us/browse")) == 2
    src.clear()
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [Resp(401)]}))
    with pytest.raises(cm.SourceUnavailable):
        src.search("rick", 5)


def test_body_caps(src, monkeypatch):
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [
        Resp(body=SEARCH, headers={"Content-Length": str(ap.BODY_MAX + 1)})]}))
    with pytest.raises(ValueError, match="too large"):
        src.search("rick", 5)
    monkeypatch.setattr(ap, "BODY_MAX", 10)
    src.clear()
    src._session = FakeSession(routes())
    with pytest.raises(ValueError, match="too large"):
        src.search("rick", 5)


def test_hosts_are_checked_redirects_included(src):
    assert ap._allowed("https://amp-api.music.apple.com/v1", ap.HOSTS)
    assert not ap._allowed("http://amp-api.music.apple.com/v1", ap.HOSTS)
    assert not ap._allowed("https://music.apple.com.evil.example/", ap.HOSTS)
    assert ap._art_ok("https://is1-ssl.mzstatic.com/a.jpg") and not ap._art_ok("https://mzstatic.com.evil.example/")
    moved = Resp(body=SEARCH, url="https://evil.example/", history=[Resp(301, url="https://amp-api.music.apple.com/")])
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [moved]}))
    with pytest.raises(ValueError, match="redirected"):
        src.search("rick", 5)
    bad = {**SONG, "attributes": {**SONG["attributes"], "artwork": {"url": "https://evil.example/{w}x{h}.jpg"}}}
    assert ap._meta(bad)["art"] == ""


def test_cold_info_after_clear(src):
    info = src.info(SID)
    assert info == {"title": "Never Gonna Give You Up", "artist": "Rick Astley", "album": "The Best Of Me",
                    "duration": 214, "art": ART.format(w=1000, h=1000), "isrc": "GBARL9300135"}
    assert src._session.hits("https://amp-api.music.apple.com/v1/catalog/us/songs/" + SID)
    calls = len(src._session.calls)
    assert src.info(SID) == info and len(src._session.calls) == calls
    src.clear()
    assert src.info(SID) == info and len(src._session.hits("https://music.apple.com/us/browse")) == 2


def test_unknown_or_invalid_song(src):
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/songs/": [Resp(404)]}))
    assert src.info(SID) == {} and src.lookup(SID) is None
    assert len(src._session.hits("https://amp-api.music.apple.com/")) == 1  # remembered as missing
    assert src.info("12/../34") == {} and src.art("abc", 300) is None
    with pytest.raises(cm.SourceUnavailable):
        src.resolve("abc")


def test_info_when_apple_is_down_is_empty_not_an_error(src):
    src._session = FakeSession(routes(**{"https://music.apple.com/us/browse": [requests.Timeout("slow")]}))
    assert src.info(SID) == {}


def test_art_sizes(src):
    src.search("rick", 5)
    assert src.art(SID, 120) == ("redirect", ART.format(w=120, h=120))
    assert src.art(SID, 10) == ("redirect", ART.format(w=ap.ART_MIN, h=ap.ART_MIN))
    assert src.art(SID, 99999) == ("redirect", ART.format(w=ap.ART_MAX, h=ap.ART_MAX))


def test_resolve_goes_through_the_shared_matcher(src, monkeypatch):
    seen = []
    monkeypatch.setattr(ap, "resolve_catalog", lambda source, native_id, turn=None: seen.append(
        (source, native_id, turn)) or {"url": "https://audio.example/x"})
    turn = object()
    assert src.resolve(SID, turn) == {"url": "https://audio.example/x"}
    assert seen == [(src, SID, turn)]


def test_logs_never_carry_queries_or_tokens(src, caplog):
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [
        Resp(503), Resp(body=SEARCH)]}))
    src.search("secret song words", 5)
    assert "secret" not in caplog.text and TOKEN not in caplog.text and "Bearer" not in caplog.text
    assert "amp-api.music.apple.com/v1/catalog/us/search" in caplog.text


def test_ports_user_info_and_malformed_urls_are_refused():
    assert ap._allowed("https://amp-api.music.apple.com:443/v1", ap.HOSTS)
    for url in ("https://@amp-api.music.apple.com/v1", "https://u:p@amp-api.music.apple.com/v1",
                "https://amp-api.music.apple.com:8443/v1", "https://amp-api.music.apple.com:99999/v1",
                "https://amp-api.music.apple.com:abc/v1", "https://[::1/v1"):
        assert not ap._allowed(url, ap.HOSTS), url


@pytest.mark.parametrize("location", [
    "https://evil.example/x", "//evil.example/x", "http://amp-api.music.apple.com/x",
    "https://@amp-api.music.apple.com/x", "https://amp-api.music.apple.com:8443/x",
    "https://amp-api.music.apple.com:bad/x"])
def test_a_redirect_is_checked_before_it_is_followed(src, location):
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [
        Resp(301, headers={"Location": location})]}))
    with pytest.raises(ValueError, match="redirected"):
        src.search("rick", 5)
    assert all(kw["allow_redirects"] is False for *_, kw in src._session.calls)
    assert all(c[0].startswith("https://") and "evil" not in c[0] and ":8443" not in c[0] and "@" not in c[0]
               for c in src._session.calls)


def test_redirects_keep_the_token_on_its_host_only_and_are_bounded(src):
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [
        Resp(302, headers={"Location": "/v1/catalog/us/search/moved?term=x"}), Resp(body=SEARCH)]}))
    assert src.search("rick", 5)
    hop = src._session.hits("https://amp-api.music.apple.com/")[1]
    assert hop[0].endswith("/search/moved?term=x") and hop[1]["Authorization"] == f"Bearer {TOKEN}"
    src.clear()
    src._session = FakeSession(routes(**{
        "https://amp-api.music.apple.com/v1/catalog/us/search": [
            Resp(302, headers={"Location": "https://music.apple.com/us/search-moved"})],
        "https://music.apple.com/us/search-moved": [Resp(body=SEARCH)]}))
    assert src.search("rick", 5)
    assert "Authorization" not in src._session.hits("https://music.apple.com/us/search-moved")[0][1]
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [
        Resp(302, headers={"Location": "https://amp-api.music.apple.com/v1/catalog/us/search?again"})]}))
    with pytest.raises(ValueError, match="too many"):
        src.search("rick again", 5)
    assert len(src._session.hits("https://amp-api.music.apple.com/")) == ap.MAX_REDIRECTS + 1


def test_an_answer_asked_before_clear_never_overwrites_a_newer_one(src):
    titles = iter(["OLD", "NEW"])
    state = []

    def api(path, params):
        title = next(titles)
        if title == "OLD":
            src.clear()
            state.append(src.lookup(SID)["title"])  # a newer ask, after the clear
        return {"data": [{**SONG, "attributes": {**SONG["attributes"], "name": title}}]}
    src._api = api
    assert src.lookup(SID)["title"] == "OLD"  # that caller still gets its own answer
    assert state == ["NEW"] and src.lookup(SID)["title"] == "NEW"


def test_searches_misses_and_tokens_asked_before_clear_are_not_kept(src):
    def api(path, params):
        src.clear()
        return SEARCH if path == "search" else {"data": [{**SONG, "id": "999"}]}  # another song: a miss
    src._api = api
    assert src.search("rick", 5) and src._searches.get(("rick", 5)) is None and src._tracks.get(SID) is None
    assert src.lookup(SID) is None and src._misses.get(SID) is None
    del src._api
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/songs/": [Resp(404)]}))
    real = src._fetch_token
    src._fetch_token = lambda: (src.clear(), real())[1]
    assert src.lookup(SID) is None
    assert src._token == (None, 0.0) and src._misses.get(SID) is None  # this lookup began before the clear
    del src._fetch_token
    assert src.lookup(SID) is None and src._token[0] == TOKEN and src._misses.get(SID) is True


def hooks(monkeypatch):
    """Record the shared stream hooks the source hands its tracks to."""
    calls = []
    monkeypatch.setattr(ap, "usable", lambda source, native_id, e: calls.append(("usable", native_id)) or True)
    monkeypatch.setattr(ap, "failed", lambda source, native_id, e, verdict: calls.append(("failed", native_id)))
    monkeypatch.setattr(ap, "forget", lambda source, native_id: calls.append(("forget", native_id)))
    return calls


def test_turning_off_hides_cached_songs_misses_and_playback(src, monkeypatch):
    calls = hooks(monkeypatch)
    src.search("rick", 5)
    src._misses.put("999", True)
    assert src.lookup(SID) and src.info(SID) and src.art(SID, 300) and src.usable(SID, {}) is True
    src.failed(SID, {}, "expired")
    src.forget(SID)
    assert calls == [("usable", SID), ("failed", SID), ("forget", SID)]
    calls.clear()
    asked = len(src._session.calls)
    monkeypatch.setitem(settings.SCHEMA, ap.FLAG, {"type": "bool", "default": lambda: False, "label": "", "help": ""})
    for native_id in (SID, "999"):  # a cached song and a cached miss alike
        with pytest.raises(cm.SourceUnavailable, match="off"):
            src.lookup(native_id)
        with pytest.raises(cm.SourceUnavailable, match="off"):
            src.resolve(native_id)
        assert src.info(native_id) == {} and src.art(native_id, 300) is None
    with pytest.raises(cm.SourceUnavailable, match="off"):
        src.search("rick", 5)
    assert src.usable(SID, {}) is False
    assert src.failed(SID, {}, "expired") is None and src.forget(SID) is None
    assert calls == [] and len(src._session.calls) == asked


@pytest.mark.parametrize("bad", [SID + "\n", "１７７３", "١٢٣", " " + SID, SID + "x",
                                 "1" * 21])
def test_non_canonical_ids_are_refused_everywhere(src, monkeypatch, bad):
    calls = hooks(monkeypatch)
    assert src.lookup(bad) is None and src.info(bad) == {} and src.art(bad, 300) is None
    with pytest.raises(cm.SourceUnavailable, match="Not an Apple"):
        src.resolve(bad)
    assert src.usable(bad, {}) is False and src.failed(bad, {}, "x") is None and src.forget(bad) is None
    assert calls == [] and src._session.calls == []
    src._session = FakeSession(routes(**{"https://amp-api.music.apple.com/v1/catalog/us/search": [
        Resp(body={"results": {"songs": {"data": [{**SONG, "id": bad}]}}})]}))
    assert src.search("rick", 5) == [] and src._tracks.get(bad) is None


@pytest.mark.parametrize("value", ["GBARL9300135\n", "GBARL930013５", "ſBARL9300135"])
def test_isrc_must_be_canonical_ascii(value):
    assert ap._meta({**SONG, "attributes": {**SONG["attributes"], "isrc": value}})["isrc"] == ""


@pytest.mark.parametrize("url", [
    "https://user@is1-ssl.mzstatic.com:8443/x/{w}x{h}bb.jpg", "https://user@is1-ssl.mzstatic.com/x/{w}x{h}bb.jpg",
    "https://@is1-ssl.mzstatic.com/x/{w}x{h}bb.jpg", "https://:@is1-ssl.mzstatic.com/x/{w}x{h}bb.jpg",
    "https://is1-ssl.mzstatic.com:8443/x/{w}x{h}bb.jpg", "https://is1-ssl.mzstatic.com:bad/x/{w}x{h}bb.jpg",
    "https://is1-ssl.mzstatic.com:99999/x/{w}x{h}bb.jpg", "https://[is1-ssl.mzstatic.com/x/{w}x{h}bb.jpg",
    "http://is1-ssl.mzstatic.com/x/{w}x{h}bb.jpg", "https://is1-ssl.mzstatic.com.evil.example/x/{w}x{h}bb.jpg",
    "https://evilmzstatic.com/x/{w}x{h}bb.jpg"])
def test_art_must_be_plain_https_on_the_mzstatic_cdn(url):
    assert ap._art_ok(url) is False
    assert ap._meta({**SONG, "attributes": {**SONG["attributes"], "artwork": {"url": url}}})["art"] == ""


def test_art_on_the_default_port_is_kept():
    assert ap._art_ok(ART) and ap._art_ok(ART.replace(".com/", ".com:443/", 1))
    assert ap._art_ok("https://mzstatic.com/x/{w}x{h}bb.jpg")
