"""sources/spotify_catalog.py: Spotify's public web catalog (anonymous web-player session), offline with a fake
session: token flow, search, one song's tags + ISRC, art, retries, body caps, host checks, off = no request."""
import base64
import json

import pytest
import requests
from requests.cookies import RequestsCookieJar

import settings
from sources import catalog_matching as cm
from sources import spotify_catalog as sp

TID = "4PTG3Z6ehGkBFwjybzWkR8"
COVER = "https://i.scdn.co/image/ab67616d0000b27315ebbedaacef61af244262a8"
PAGE = ('<html><script id="appServerConfig" type="text/plain">'
        + base64.b64encode(json.dumps({"clientVersion": "1.2.3.abc"}).encode()).decode() + "</script></html>")
TRACK = {"__typename": "Track", "id": TID, "uri": f"spotify:track:{TID}", "name": "Never Gonna Give You Up",
         "artists": {"items": [{"profile": {"name": "Rick Astley"}}]},
         "albumOfTrack": {"name": "Whenever You Need Somebody", "uri": "spotify:album:6N9PS4QXF1D0OWPk0Sxtb4",
                          "coverArt": {"sources": [{"url": COVER.replace("b273", "1e02"), "width": 300, "height": 300},
                                                   {"url": COVER, "width": 640, "height": 640}]}},
         "duration": {"totalMilliseconds": 213573}, "contentRating": {"label": "NONE"}}
SEARCH = {"data": {"searchV2": {"tracksV2": {"items": [{"item": {"data": TRACK}},
                                                       {"item": {"data": {"name": "no id"}}},
                                                       {"item": {"data": TRACK}}]}}}}
UNION = {"data": {"trackUnion": {**{k: v for k, v in TRACK.items() if k != "artists"},
                                 "firstArtist": {"items": [{"profile": {"name": "Rick Astley"}}]},
                                 "otherArtists": {"items": []}}}}
META = {"name": "Never Gonna Give You Up", "external_id": [{"type": "isrc", "id": "GBARL9300135"}]}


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
        self.cookies = RequestsCookieJar()
        self.calls = []

    def request(self, method, url, headers=None, data=None, **kw):
        self.calls.append((method, url, headers or {}, data, kw))
        for prefix, answers in self.routes.items():
            if url.startswith(prefix):
                a = answers.pop(0) if len(answers) > 1 else answers[0]
                if isinstance(a, Exception):
                    raise a
                if prefix == "https://open.spotify.com/" and url == prefix:
                    self.cookies.set("sp_t", "device-123", domain=".spotify.com")
                a.url = a.url or url
                return a
        raise AssertionError(f"unexpected request {method} {url}")

    def hits(self, prefix):
        return [c for c in self.calls if c[1].startswith(prefix)]


def routes(**over):
    base = {
        "https://open.spotify.com/api/token": [Resp(body={"accessToken": "AT", "isAnonymous": True, "clientId": "cid",
                                                          "accessTokenExpirationTimestampMs": 9e12})],
        "https://open.spotify.com/": [Resp(body=PAGE.encode())],
        "https://clienttoken.spotify.com/": [Resp(body={"response_type": "RESPONSE_GRANTED_TOKEN_RESPONSE",
                                                        "granted_token": {"token": "CT", "expires_after_seconds": 1209600}})],
        "https://api-partner.spotify.com/": [Resp(body=SEARCH)],
        "https://spclient.wg.spotify.com/": [Resp(body=META)],
    }
    base.update(over)
    return base


@pytest.fixture
def src(monkeypatch):
    monkeypatch.setitem(settings.SCHEMA, sp.FLAG, {"type": "bool", "default": lambda: True, "label": "", "help": ""})
    monkeypatch.setattr(sp.time, "sleep", lambda s: None)
    s = sp.SpotifyCatalog()
    s._session = FakeSession(routes())
    return s


def test_enabled_follows_the_flag_and_is_off_until_registered(monkeypatch):
    s = sp.SpotifyCatalog()
    monkeypatch.delitem(settings.SCHEMA, sp.FLAG, raising=False)
    assert s.enabled() is False
    monkeypatch.setitem(settings.SCHEMA, sp.FLAG, {"type": "bool", "default": lambda: False, "label": "", "help": ""})
    assert s.enabled() is False


def test_off_makes_no_request(monkeypatch):
    monkeypatch.delitem(settings.SCHEMA, sp.FLAG, raising=False)
    s = sp.SpotifyCatalog()
    s._session = FakeSession({})
    with pytest.raises(cm.SourceUnavailable):
        s.search("rick", 5)
    with pytest.raises(cm.SourceUnavailable):
        s.resolve(TID)
    assert s.info(TID) == {} and s.art(TID, 300) is None
    assert s._session.calls == []


def test_describe_says_catalog_only_matched_playback():
    d = sp.SOURCE.describe()
    assert d["key"] == "sp" and d["name"] == "Spotify" and d["can_keep"] is False
    assert d["catalog_only"] is True and d["playback"] == "matched"


def test_search_runs_the_anonymous_token_flow_and_maps_tracks(src):
    out = src.search("never gonna give you up", 5)
    assert out == [{"id": f"sp:{TID}", "title": "Never Gonna Give You Up", "channel": "Rick Astley",
                    "duration": 214, "thumb": COVER.replace("b273", "1e02"), "art": COVER, "source": "sp",
                    "album": "Whenever You Need Somebody", "isrc": "", "explicit": False}]
    token_call = src._session.hits("https://open.spotify.com/api/token")[0]
    assert "totpVer=61" in token_call[1] and token_call[2].get("Authorization") is None
    q = src._session.hits("https://api-partner.spotify.com/")[0]
    assert q[2]["Authorization"] == "Bearer AT" and q[2]["Client-Token"] == "CT"
    assert q[2]["Spotify-App-Version"] == "1.2.3.abc"
    body = json.loads(q[3])
    assert body["operationName"] == "searchDesktop" and body["variables"]["limit"] == 5
    assert json.loads(src._session.hits("https://clienttoken.spotify.com/")[0][3])["client_data"]["js_sdk_data"][
        "device_id"] == "device-123"
    # tokens and the search are reused
    src.search("never gonna give you up", 5)
    src.search("something else", 5)
    assert len(src._session.hits("https://open.spotify.com/api/token")) == 1
    assert len(src._session.hits("https://api-partner.spotify.com/")) == 2


def test_empty_and_blank_searches(src):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(body={"data": {"searchV2": {"tracksV2": {"items": []}}}})]}))
    assert src.search("zzzz", 5) == []
    assert src.search("   ", 5) == []


@pytest.mark.parametrize("body,err", [(b"<html>", ValueError), (b"[]", ValueError),
                                      ({"data": {}}, cm.SourceUnavailable),
                                      ({"errors": [{"message": "x"}]}, cm.SourceUnavailable)])
def test_malformed_answers_raise(src, body, err):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(body=body)]}))
    with pytest.raises(err):
        src.search("rick", 5)


def test_page_without_device_cookie_or_version_is_unavailable(src):
    src._session = FakeSession(routes(**{"https://open.spotify.com/": [Resp(body=b"<html></html>")]}))
    with pytest.raises(cm.SourceUnavailable):
        src.search("rick", 5)


def test_non_anonymous_token_is_refused(src):
    src._session = FakeSession(routes(**{"https://open.spotify.com/api/token": [
        Resp(body={"accessToken": "AT", "isAnonymous": False, "clientId": "cid"})]}))
    with pytest.raises(cm.SourceUnavailable):
        src.search("rick", 5)


def test_retries_5xx_429_and_timeouts_then_succeeds(src):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(503), requests.Timeout("slow"), Resp(body=SEARCH)]}))
    assert len(src.search("rick", 5)) == 1
    assert len(src._session.hits("https://api-partner.spotify.com/")) == 3


def test_gives_up_after_the_attempts(src):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(429, headers={"Retry-After": "1"})]}))
    with pytest.raises(requests.HTTPError):
        src.search("rick", 5)
    assert len(src._session.hits("https://api-partner.spotify.com/")) == sp.ATTEMPTS


def test_401_refreshes_tokens_once(src):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(401), Resp(body=SEARCH)]}))
    assert len(src.search("rick", 5)) == 1
    assert len(src._session.hits("https://open.spotify.com/api/token")) == 2
    src.clear()
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(401)]}))
    with pytest.raises(cm.SourceUnavailable):
        src.search("rick", 5)
    assert len(src._session.hits("https://api-partner.spotify.com/")) == 2


def test_body_caps(src, monkeypatch):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(body=SEARCH, headers={"Content-Length": str(sp.BODY_MAX + 1)})]}))
    with pytest.raises(ValueError, match="too large"):
        src.search("rick", 5)
    monkeypatch.setattr(sp, "BODY_MAX", 10)
    src.clear()
    src._session = FakeSession(routes())
    with pytest.raises(ValueError, match="too large"):
        src.search("rick", 5)  # the page itself is over 10 bytes without a Content-Length


def test_hosts_are_checked_redirects_included(src):
    assert sp._allowed("https://api-partner.spotify.com/x", sp.HOSTS)
    assert not sp._allowed("http://api-partner.spotify.com/x", sp.HOSTS)
    assert not sp._allowed("https://evil.example/x", sp.HOSTS)
    assert not sp._allowed("https://user:pw@open.spotify.com/", sp.HOSTS)
    with pytest.raises(ValueError):
        src._request("GET", "https://evil.example/")
    moved = Resp(body=SEARCH, url="https://evil.example/x", history=[Resp(302, url="https://api-partner.spotify.com/")])
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [moved]}))
    with pytest.raises(ValueError, match="redirected"):
        src.search("rick", 5)


def test_cold_info_after_clear_and_isrc(src):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(body=UNION)]}))
    info = src.info(TID)
    assert info == {"title": "Never Gonna Give You Up", "artist": "Rick Astley", "album": "Whenever You Need Somebody",
                    "duration": 214, "art": COVER.replace("b273", "82c1"), "isrc": "GBARL9300135"}
    body = json.loads(src._session.hits("https://api-partner.spotify.com/")[0][3])
    assert body["operationName"] == "getTrack" and body["variables"]["uri"] == f"spotify:track:{TID}"
    assert src._session.hits("https://spclient.wg.spotify.com/")[0][1].endswith(
        f"/metadata/4/track/{sp.gid(TID)}?market=from_token")
    assert src.info(TID) == info  # cached: no new request
    assert len(src._session.calls) == 5
    src.clear()
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(body=UNION)],
                                         "https://spclient.wg.spotify.com/": [Resp(500)]}))
    assert src.info(TID)["isrc"] is None  # the ISRC is optional: the tags still come back


def test_unknown_or_invalid_song(src):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(body={"data": {"trackUnion": {"__typename": "NotFound"}}})]}))
    assert src.info(TID) == {} and src.lookup(TID) is None
    assert len(src._session.hits("https://api-partner.spotify.com/")) == 1  # remembered as missing
    assert src.info("../../etc") == {} and src.art("bad", 300) is None
    with pytest.raises(cm.SourceUnavailable):
        src.resolve("bad id")


def test_info_when_spotify_is_down_is_empty_not_an_error(src):
    src._session = FakeSession(routes(**{"https://open.spotify.com/": [requests.ConnectionError("down")]}))
    assert src.info(TID) == {}


def test_art_sizes(src):
    src.search("rick", 5)
    assert src.art(TID, 120) == ("redirect", COVER.replace("b273", "1e02"))
    assert src.art(TID, 600) == ("redirect", COVER)
    assert src.art(TID, 1200) == ("redirect", COVER.replace("b273", "82c1"))
    assert sp._cover({"coverArt": {"sources": [{"url": "https://evil.example/a.jpg"}]}}) == ""


def test_resolve_goes_through_the_shared_matcher(src, monkeypatch):
    seen = []
    monkeypatch.setattr(sp, "resolve_catalog", lambda source, native_id, turn=None: seen.append(
        (source, native_id, turn)) or {"url": "https://audio.example/x"})
    turn = object()
    assert src.resolve(TID, turn) == {"url": "https://audio.example/x"}
    assert seen == [(src, TID, turn)]


def test_totp_is_six_digits_and_changes_every_30s():
    a, b, c = sp._totp(0), sp._totp(29), sp._totp(30)
    assert len(a) == 6 and a.isdigit() and a == b and a != c


def test_logs_never_carry_queries_or_tokens(src, caplog):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(503), Resp(body=SEARCH)]}))
    src.search("secret song words", 5)
    assert "secret song words" not in caplog.text and "AT" not in caplog.text.split() and "Bearer" not in caplog.text
    assert "api-partner.spotify.com/pathfinder/v2/query" in caplog.text


def test_ports_user_info_and_malformed_urls_are_refused():
    assert sp._allowed("https://api-partner.spotify.com:443/x", sp.HOSTS)
    for url in ("https://@api-partner.spotify.com/x", "https://:@api-partner.spotify.com/x",
                "https://u@api-partner.spotify.com/x", "https://api-partner.spotify.com:8443/x",
                "https://api-partner.spotify.com:99999/x", "https://api-partner.spotify.com:abc/x",
                "https://[::1/x", "https://api-partner.spotify.com.evil.example/x"):
        assert not sp._allowed(url, sp.HOSTS), url


@pytest.mark.parametrize("location", [
    "https://evil.example/x", "//evil.example/x", "http://api-partner.spotify.com/x",
    "https://@api-partner.spotify.com/x", "https://api-partner.spotify.com:8443/x",
    "https://api-partner.spotify.com:bad/x"])
def test_a_redirect_is_checked_before_it_is_followed(src, location):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(302, headers={"Location": location})]}))
    with pytest.raises(ValueError, match="redirected"):
        src.search("rick", 5)
    assert all(kw["allow_redirects"] is False for *_, kw in src._session.calls)
    assert all(c[1].startswith("https://") and "evil" not in c[1] and ":8443" not in c[1] and "@" not in c[1]
               for c in src._session.calls)
    assert len(src._session.hits("https://api-partner.spotify.com/")) == 1


def test_same_host_redirects_keep_requests_method_and_header_rules(src):
    moved = "https://api-partner.spotify.com/pathfinder/v2/moved"
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(307, headers={"Location": moved}), Resp(body=SEARCH)]}))
    assert src.search("rick", 5)
    first, second = src._session.hits("https://api-partner.spotify.com/")
    assert second[0] == "POST" and second[1] == moved and second[3] == first[3]  # 307: method + body kept
    assert second[2]["Authorization"] == "Bearer AT" and second[2]["Client-Token"] == "CT"
    src.clear()
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(302, headers={"Location": "/pathfinder/v2/moved"}), Resp(body=SEARCH)]}))
    assert src.search("rick", 5)
    second = src._session.hits("https://api-partner.spotify.com/")[1]
    assert second[0] == "GET" and second[1] == moved and second[3] is None  # 302: a body-less GET
    assert "Content-Type" not in second[2] and second[2]["Authorization"] == "Bearer AT"


def test_a_redirect_to_another_spotify_host_drops_the_tokens(src):
    src._session = FakeSession(routes(**{
        "https://api-partner.spotify.com/": [Resp(307, headers={"Location": "https://spclient.wg.spotify.com/q"})],
        "https://spclient.wg.spotify.com/": [Resp(body=SEARCH)]}))
    assert src.search("rick", 5)
    hop = src._session.hits("https://spclient.wg.spotify.com/")[0]
    assert "Authorization" not in hop[2] and "Client-Token" not in hop[2] and hop[0] == "POST"


def test_redirects_are_bounded(src):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(302, headers={"Location": "https://api-partner.spotify.com/again"})]}))
    with pytest.raises(ValueError, match="too many"):
        src.search("rick", 5)
    assert len(src._session.hits("https://api-partner.spotify.com/")) == sp.MAX_REDIRECTS + 1


@pytest.mark.parametrize("identity", [
    {"id": "A" * 22, "uri": "spotify:track:" + "A" * 22},   # another song entirely
    {"id": TID, "uri": "spotify:track:" + "A" * 22},         # id and uri disagree
    {"id": "A" * 22, "uri": f"spotify:track:{TID}"},
    {"id": TID, "uri": f"spotify:album:{TID}"},
    {"id": None, "uri": None},                                # names no song at all
    {"id": TID + "x", "uri": None},
    {"id": [TID], "uri": f"spotify:track:{TID}"},
], ids=["other", "uri-other", "id-other", "album-uri", "none", "malformed", "not-a-string"])
def test_a_track_answer_for_another_id_is_never_kept_as_this_one(src, identity):
    union = {**UNION["data"]["trackUnion"], "name": "WRONG", **identity}
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(body={"data": {"trackUnion": union}})]}))
    with pytest.raises(cm.SourceUnavailable, match="another song"):
        src.lookup(TID)
    assert src._tracks.get(TID) is None and src._misses.get(TID) is None
    assert src.info(TID) == {}


def test_search_drops_items_whose_id_and_uri_disagree(src):
    bad = {**TRACK, "uri": "spotify:track:" + "A" * 22}
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(body={"data": {"searchV2": {"tracksV2": {"items": [{"item": {"data": bad}}]}}}})]}))
    assert src.search("rick", 5) == [] and src._tracks.get(TID) is None and src._tracks.get("A" * 22) is None


def test_an_answer_asked_before_clear_never_overwrites_a_newer_one(src):
    titles = iter(["OLD", "NEW"])
    state = []

    def query(operation, variables, sha):
        title = next(titles)
        if title == "OLD":
            src.clear()
            state.append(src.lookup(TID)["title"])  # a newer ask, after the clear
        return {"data": {"trackUnion": {**UNION["data"]["trackUnion"], "name": title}}}
    src._query = query
    assert src.lookup(TID)["title"] == "OLD"  # that caller still gets its own answer
    assert state == ["NEW"] and src.lookup(TID)["title"] == "NEW"


def test_searches_misses_isrc_and_tokens_asked_before_clear_are_not_kept(src):
    def query(operation, variables, sha):
        src.clear()
        return SEARCH if operation == "searchDesktop" else {"data": {"trackUnion": {"__typename": "NotFound"}}}
    src._query = query
    assert src.search("rick", 5) and src._searches.get(("rick", 5)) is None and src._tracks.get(TID) is None
    assert src.lookup(TID) is None and src._misses.get(TID) is None
    del src._query
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(body=UNION)]}))
    src._isrc = lambda native_id: src.clear() or "GBARL9300135"
    assert src.info(TID)["isrc"] == "GBARL9300135" and src._tracks.get(TID) is None
    del src._isrc
    src._session = FakeSession(routes())
    real = src._session_info
    src._session_info = lambda: (src.clear(), real())[1]
    assert src._tokens() == ("AT", "CT", "1.2.3.abc") and src._auth == {}


def hooks(monkeypatch):
    """Record the shared stream hooks the source hands its tracks to."""
    calls = []
    monkeypatch.setattr(sp, "usable", lambda source, native_id, e: calls.append(("usable", native_id)) or True)
    monkeypatch.setattr(sp, "failed", lambda source, native_id, e, verdict: calls.append(("failed", native_id)))
    monkeypatch.setattr(sp, "forget", lambda source, native_id: calls.append(("forget", native_id)))
    return calls


def test_turning_off_hides_cached_songs_misses_and_playback(src, monkeypatch):
    calls = hooks(monkeypatch)
    src.search("rick", 5)
    src._misses.put("A" * 22, True)
    assert src.lookup(TID) and src.info(TID) and src.art(TID, 300) and src.usable(TID, {}) is True
    src.failed(TID, {}, "expired")
    src.forget(TID)
    assert calls == [("usable", TID), ("failed", TID), ("forget", TID)]
    calls.clear()
    asked = len(src._session.calls)
    monkeypatch.setitem(settings.SCHEMA, sp.FLAG, {"type": "bool", "default": lambda: False, "label": "", "help": ""})
    for native_id in (TID, "A" * 22):  # a cached song and a cached miss alike
        with pytest.raises(cm.SourceUnavailable, match="off"):
            src.lookup(native_id)
        with pytest.raises(cm.SourceUnavailable, match="off"):
            src.resolve(native_id)
        assert src.info(native_id) == {} and src.art(native_id, 300) is None
    with pytest.raises(cm.SourceUnavailable, match="off"):
        src.search("rick", 5)
    assert src.usable(TID, {}) is False
    assert src.failed(TID, {}, "expired") is None and src.forget(TID) is None
    assert calls == [] and len(src._session.calls) == asked


@pytest.mark.parametrize("bad", [TID + "\n", "４" + TID[1:], " " + TID[1:], TID[:-1] + "é", TID + "A"])
def test_non_canonical_ids_are_refused_everywhere(src, monkeypatch, bad):
    calls = hooks(monkeypatch)
    assert src.lookup(bad) is None and src.info(bad) == {} and src.art(bad, 300) is None
    with pytest.raises(cm.SourceUnavailable, match="Not a Spotify"):
        src.resolve(bad)
    assert src.usable(bad, {}) is False and src.failed(bad, {}, "x") is None and src.forget(bad) is None
    assert calls == [] and src._session.calls == []
    row = {**TRACK, "id": bad, "uri": f"spotify:track:{bad}"}
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [
        Resp(body={"data": {"searchV2": {"tracksV2": {"items": [{"item": {"data": row}}]}}}})]}))
    assert src.search("rick", 5) == [] and src._tracks.get(bad) is None


@pytest.mark.parametrize("value", ["GBARL9300135\n", "GBARL930013５", "ſBARL9300135"])
def test_isrc_must_be_canonical_ascii(src, value):
    src._session = FakeSession(routes(**{"https://api-partner.spotify.com/": [Resp(body=UNION)],
                                         "https://spclient.wg.spotify.com/": [Resp(body={
                                             "external_id": [{"type": "isrc", "id": value}]})]}))
    assert src.info(TID)["isrc"] is None
