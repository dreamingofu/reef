"""The shared plumbing of the Korean catalog sources (sources/korean_catalog.py): bounded fetches, caches, text
helpers, the settings flag and the hand-off to catalog matching. Fakes here are reused by the per-provider tests."""
import logging
import sys
import threading
import types

import pytest
import requests

import settings
from sources import korean_catalog as kc
from sources.bugs_catalog import BugsCatalog

HTML = {"Content-Type": "text/html;charset=UTF-8"}


class FakeResponse:
    def __init__(self, status=200, body="", headers=None, chunk=64 * 1024):
        self.status_code = status
        self._body = body.encode("utf-8") if isinstance(body, str) else body
        self.headers = dict(HTML if headers is None else headers)
        self.encoding = "utf-8"
        self.chunk = chunk
        self.closed = False
        self.read = 0

    def iter_content(self, size):
        for i in range(0, len(self._body), self.chunk):
            self.read += self.chunk
            yield self._body[i:i + self.chunk]

    def close(self):
        self.closed = True


class FakeSession:
    """Answers queued responses (or exceptions) in order and records every request."""

    def __init__(self, *answers):
        self.answers = list(answers)
        self.calls = []
        self.headers = {}

    def get(self, url, **kw):
        self.calls.append((url, kw))
        if not self.answers:
            raise AssertionError(f"unexpected request {url}")
        a = self.answers.pop(0)
        if isinstance(a, Exception):
            raise a
        return a


def enable(monkeypatch, source, on=True):
    """Register the source's flag in settings.SCHEMA (the root adds the real entry at integration)."""
    monkeypatch.setitem(settings.SCHEMA, source.flag, {"type": "bool", "default": lambda: on,
                                                        "label": source.name, "help": ""})


def wired(monkeypatch, cls, *answers):
    src = cls()
    enable(monkeypatch, src)
    src._session = FakeSession(*answers)
    monkeypatch.setattr(kc.time, "sleep", lambda s: None)
    return src


SEARCH = ('<html><table class="list trackList"><tr trackId="2150694"><td><p class="title" adult_yn="N">'
          '<a href="javascript:;">좋은 날</a></p></td><td><p class="artist">'
          '<a href="https://music.bugs.co.kr/artist/80049126">아이유(IU)</a></p></td></tr></table></html>')


# --- flag -------------------------------------------------------------------------------------------------------

def test_enabled_is_false_while_the_flag_is_not_in_the_schema(monkeypatch):
    src = BugsCatalog()
    monkeypatch.delitem(settings.SCHEMA, "bugs_music")  # registered now (settings.py): take it out explicitly
    assert "bugs_music" not in settings.SCHEMA
    assert src.enabled() is False


def test_enabled_follows_the_flag(monkeypatch):
    src = BugsCatalog()
    enable(monkeypatch, src, on=False)
    assert src.enabled() is False
    enable(monkeypatch, src, on=True)
    assert src.enabled() is True


def test_nothing_is_fetched_while_off(monkeypatch):
    src = BugsCatalog()
    src._session = FakeSession()  # any request would fail the test
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "off"
    assert src.art("2150694", 300) is None
    with pytest.raises(kc.CatalogError):
        src.info("2150694")
    assert src._session.calls == []


def test_describe_is_truthful_about_keeping():
    d = BugsCatalog().describe()
    assert d == {"key": "bg", "name": "Bugs", "can_keep": False, "codec_label": "",
                 "catalog_only": True, "playback": "matched"}
    assert BugsCatalog.catalog_only is True and BugsCatalog.can_keep is False


# --- bounded fetches ---------------------------------------------------------------------------------------------

def test_request_is_bounded_and_carries_no_credentials(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=SEARCH))
    src.search("아이유", 5)
    url, kw = src._session.calls[0]
    assert url == "https://music.bugs.co.kr/search/track?q=%EC%95%84%EC%9D%B4%EC%9C%A0"
    assert kw == {"timeout": kc.TIMEOUT, "stream": True, "allow_redirects": False}
    real = BugsCatalog()._session
    assert not {"Cookie", "Authorization"} & set(real.headers) and not real.cookies


def test_one_retry_after_a_dropped_connection(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, requests.ConnectionError("reset"), FakeResponse(body=SEARCH))
    assert [t["id"] for t in src.search("iu", 5)] == ["bg:2150694"]
    assert len(src._session.calls) == 2


def test_network_failure_after_the_retry_is_a_network_error(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, requests.Timeout("read timed out"), requests.Timeout("read timed out"))
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "network" and "timed out" in str(e.value)
    assert len(src._session.calls) == 2


def test_5xx_is_retried_once_then_reported(monkeypatch):
    first = FakeResponse(503)
    src = wired(monkeypatch, BugsCatalog, first, FakeResponse(502))
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "http" and "502" in str(e.value)
    assert first.closed


@pytest.mark.parametrize("status,kind", [(403, "refused"), (401, "refused"), (429, "rate-limited")])
def test_refusal_pauses_the_provider(monkeypatch, status, kind):
    now = [1000.0]
    monkeypatch.setattr(kc, "_clock", lambda: now[0])
    src = wired(monkeypatch, BugsCatalog, FakeResponse(status), FakeResponse(body=SEARCH))
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == kind
    with pytest.raises(kc.CatalogError) as e:  # paused: no second request
        src.search("other", 5)
    assert e.value.kind == "rate-limited" and len(src._session.calls) == 1
    now[0] += kc.REFUSED_PAUSE + 1
    assert src.search("other", 5)
    assert len(src._session.calls) == 2


def test_4xx_is_not_retried(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(404))
    with pytest.raises(kc.CatalogError) as e:
        src.info("2150694")
    assert e.value.kind == "missing" and len(src._session.calls) == 1


def test_redirect_to_a_sign_in_host_is_refused(monkeypatch):
    redirect = FakeResponse(302, headers={"Location": "https://member.bugs.co.kr/login?return=x"})
    src = wired(monkeypatch, BugsCatalog, redirect)
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "refused" and len(src._session.calls) == 1 and redirect.closed


def test_redirect_within_the_provider_is_followed(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(301, headers={"Location": "/search/track?q=iu&page=1"}),
                FakeResponse(body=SEARCH))
    assert src.search("iu", 5)
    assert src._session.calls[1][0] == "https://music.bugs.co.kr/search/track?q=iu&page=1"


def test_redirect_loop_stops(monkeypatch):
    loop = [FakeResponse(302, headers={"Location": "/search/track?q=iu"}) for _ in range(kc.MAX_REDIRECTS + 1)]
    src = wired(monkeypatch, BugsCatalog, *loop)
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "http" and "redirects" in str(e.value)


def test_http_downgrade_redirect_is_refused(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(302, headers={"Location": "http://music.bugs.co.kr/x"}))
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "refused"


def test_body_is_capped(monkeypatch):
    monkeypatch.setattr(kc, "BODY_MAX", 1000)
    big = FakeResponse(body="<html>" + "x" * 5000, chunk=100)
    src = wired(monkeypatch, BugsCatalog, big)
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "too-large" and big.read <= 1100 and big.closed


def test_declared_oversize_body_is_not_read(monkeypatch):
    monkeypatch.setattr(kc, "BODY_MAX", 1000)
    big = FakeResponse(body="<html>", headers={**HTML, "Content-Length": "999999"})
    src = wired(monkeypatch, BugsCatalog, big)
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "too-large" and big.read == 0


def test_non_html_answer_is_rejected(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body='{"error":1}', headers={"Content-Type": "application/json"}))
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "not-html"


def test_logs_never_carry_the_query(monkeypatch, caplog):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(403))
    with caplog.at_level(logging.WARNING), pytest.raises(kc.CatalogError):
        src.search("secret-search-words", 5)
    assert "bg refused" in caplog.text and "path=/search/track" in caplog.text
    assert "secret-search-words" not in caplog.text and "q=" not in caplog.text


def test_query_is_trimmed_and_bounded(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=SEARCH))
    assert src.search("   ", 5) == [] and src._session.calls == []
    src.search("a" * 1000, 5)
    assert src._session.calls[0][0].endswith("q=" + "a" * kc.QUERY_MAX)


def test_search_results_are_cached_per_query(monkeypatch):
    now = [0.0]
    monkeypatch.setattr(kc, "_clock", lambda: now[0])
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=SEARCH), FakeResponse(body=SEARCH))
    a = src.search("IU", 5)
    a[0]["title"] = "changed by a caller"
    assert src.search("iu ", 5)[0]["title"] == "좋은 날"  # same query, a copy, no request
    assert len(src._session.calls) == 1
    now[0] += kc.SEARCH_TTL + 1
    src.search("iu", 5)
    assert len(src._session.calls) == 2


# --- caches -------------------------------------------------------------------------------------------------------

def test_ttl_cache_expires_and_evicts_the_oldest(monkeypatch):
    now = [0.0]
    monkeypatch.setattr(kc, "_clock", lambda: now[0])
    c = kc.TTLCache(10, 2)
    c.put("a", 1)
    now[0] = 1
    c.put("b", 2)
    now[0] = 3
    c.put("c", 3)  # full: "a" (oldest) goes
    assert c.get("a") is None and c.get("b") == 2 and c.get("c") == 3
    now[0] = 12
    assert c.get("b") is None and c.get("c") == 3
    now[0] = 14
    assert c.get("c") is None


# --- text helpers -------------------------------------------------------------------------------------------------

def test_text_decodes_entities_and_keeps_unicode():
    frag = '<a>Tom &amp; Jerry&#39;s &quot;Song&quot; &#x1F3B5; 좋은&nbsp;날 &lt;Live&gt;</a><!-- x --><script>bad()</script>'
    assert kc.text(frag) == "Tom & Jerry's \"Song\" \U0001F3B5 좋은 날 <Live>"


def test_text_drops_hidden_labels_only():
    frag = '<strong class="none">곡명</strong> 좋은 날 <span class="icon icon-title">TITLE</span>'
    assert kc.text(frag, ("none", "icon")) == "좋은 날"
    assert kc.text(frag) == "곡명 좋은 날 TITLE"


@pytest.mark.parametrize("value,expected", [("PT3M53S", 233), ("PT1H2M3S", 3723), ("03:56", 236), ("1:02:03", 3723),
                                            ("", None), ("PT", None), ("abc", None), ("3:7", None), ("0:00", None)])
def test_seconds(value, expected):
    assert kc.seconds(value) == expected


def test_isrc_only_accepts_the_real_shape():
    assert kc.isrc("ISRC: krb201000412") == "KRB201000412"
    assert kc.isrc("KR-B20-10-00412") == "" and kc.isrc("") == ""


def test_structured_finds_typed_objects_and_skips_broken_json():
    page = ('<script type="application/ld+json">{broken</script>'
            '<script type="application/ld+json">{"@graph":[{"@type":"WebPage"},{"@type":["MusicRecording"],"name":"x"}]}'
            '</script>')
    assert kc.structured(page, "MusicRecording")["name"] == "x"
    assert kc.structured(page, "MusicAlbum") == {}


def test_element_counts_nesting():
    page = '<div class="a"><div class="b"><div>in</div></div>tail</div><div class="c"></div>'
    assert kc.element(page, "div", "a") == '<div class="b"><div>in</div></div>tail'
    assert kc.element(page, "div", "missing") == ""


# --- ids and artwork ----------------------------------------------------------------------------------------------

@pytest.mark.parametrize("bad", ["", "abc", "12a", "1/2", "../1", "1" * 13, "bg:1", " ", "-1", "2150694\n",
                                 " 2150694", "2150694 ", "\u0661\u0662\u0663", "\uff11\uff12"])
def test_corrupt_ids_are_refused_before_any_request(monkeypatch, bad):
    src = wired(monkeypatch, BugsCatalog)
    with pytest.raises(kc.CatalogError) as e:
        src.info(bad)
    assert e.value.kind == "invalid-id"
    assert src.art(bad, 300) is None
    with pytest.raises(kc.CatalogError) as e:
        src.resolve(bad)
    assert e.value.kind == "invalid-id"
    assert src._session.calls == []


def test_search_rows_with_non_canonical_ids_are_dropped(monkeypatch):
    src = parsed(monkeypatch)
    src.parse_search = lambda page: [{"id": i, "title": "t"} for i in ("1\n", "\u0661\u0662", " 2", "2150694")]
    assert [t["id"] for t in src.search("iu", 10)] == ["bg:2150694"]
    assert src._tracks.get("1\n") is None


@pytest.mark.parametrize("url", ["https://evil.example/album/images/50/1/1.jpg", "javascript:alert(1)",
                                 "https://image.bugsm.co.kr.evil.example/x.jpg", "https://user@image.bugsm.co.kr/x.jpg",
                                 "https://image.bugsm.co.kr:8443/x.jpg", "data:image/png;base64,AAAA", "/album/x.jpg",
                                 "ftp://image.bugsm.co.kr/x.jpg"])
def test_art_must_be_on_the_provider_cdn(url):
    assert BugsCatalog().art_url(url) == ""


@pytest.mark.parametrize("url", ["https://image.bugsm.co.kr:bad/x.jpg", "https://image.bugsm.co.kr:99999/x.jpg",
                                 "https://[image.bugsm.co.kr/x.jpg", "https://[::1/x.jpg", "//[::1/x.jpg",
                                 "https://@image.bugsm.co.kr/x.jpg", "https://:@image.bugsm.co.kr/x.jpg",
                                 "https://image.bugsm.co.kr:443/x.jpg"])
def test_malformed_art_is_dropped_not_raised(url):
    assert BugsCatalog().art_url(url) == ""


@pytest.mark.parametrize("url", ["https://music.bugs.co.kr:bad/x", "https://music.bugs.co.kr:99999/x",
                                 "https://[music.bugs.co.kr/x", "https://[::1/x", "https://@music.bugs.co.kr/x",
                                 "https://:@music.bugs.co.kr/x"])
def test_malformed_urls_are_not_allowed(url):
    assert BugsCatalog()._allowed(url) is False


@pytest.mark.parametrize("location", ["https://music.bugs.co.kr:bad/x", "https://music.bugs.co.kr:99999/x",
                                      "https://[music.bugs.co.kr/x", "//[::1/x", "https://@music.bugs.co.kr/x"])
def test_malformed_redirect_is_refused_before_the_next_request(monkeypatch, location):
    redirect = FakeResponse(302, headers={"Location": location})
    src = wired(monkeypatch, BugsCatalog, redirect, FakeResponse(body=SEARCH))
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "refused" and len(src._session.calls) == 1 and redirect.closed


def test_art_is_upgraded_to_https_and_stripped_of_query():
    assert BugsCatalog().art_url("http://image.bugsm.co.kr/album/images/50/2499/249930.jpg?version=1&amp;x=2") \
        == "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg"
    assert BugsCatalog().art_url("//image.bugsm.co.kr/album/images/1200/2499/249930.jpg#f") \
        == "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg"


# --- playback goes through catalog matching ----------------------------------------------------------------------

def fake_matching(monkeypatch, calls, entry=None, usable=True):
    """A stand-in for sources.catalog_matching (the shared helper merges separately) recording every call."""
    fake = types.ModuleType("sources.catalog_matching")
    fake.resolve_catalog = lambda source, native_id, turn=None: calls.append(("resolve", source, native_id, turn)) \
        or entry
    fake.usable = lambda source, native_id, e: calls.append(("usable", source, native_id, e)) or usable
    fake.failed = lambda source, native_id, e, verdict: calls.append(("failed", source, native_id, e, verdict))
    fake.forget = lambda source, native_id: calls.append(("forget", source, native_id))
    monkeypatch.setitem(sys.modules, "sources.catalog_matching", fake)
    return fake


def test_resolve_delegates_to_catalog_matching(monkeypatch):
    calls = []
    entry = {"url": "https://rr.example/audio", "headers": {}, "mime": None, "ext": "m4a"}
    fake_matching(monkeypatch, calls, entry)
    src = wired(monkeypatch, BugsCatalog)
    turn = object()
    assert src.resolve("2150694", turn) is entry
    assert calls == [("resolve", src, "2150694", turn)]
    assert src.resolve("2150694") is entry and calls[-1][3] is None


def test_resolve_without_catalog_matching_says_so(monkeypatch):
    monkeypatch.setitem(sys.modules, "sources.catalog_matching", None)  # import fails: helper not merged yet
    with pytest.raises(kc.CatalogError) as e:
        wired(monkeypatch, BugsCatalog).resolve("2150694")
    assert e.value.kind == "matching-unavailable"


def test_stream_hooks_delegate_to_catalog_matching(monkeypatch):
    calls = []
    fake_matching(monkeypatch, calls, usable=False)
    src = wired(monkeypatch, BugsCatalog)
    entry = {"url": "https://rr.example/audio"}
    assert src.usable("2150694", entry) is False
    assert src.failed("2150694", entry, "expired") is None
    assert src.forget("2150694") is None
    assert calls == [("usable", src, "2150694", entry), ("failed", src, "2150694", entry, "expired"),
                     ("forget", src, "2150694")]
    fake_matching(monkeypatch, calls, usable=True)
    assert src.usable("2150694", entry) is True


@pytest.mark.parametrize("helper", ["absent", "no-hooks"])
def test_stream_hooks_fail_closed_without_catalog_matching(monkeypatch, helper):
    if helper == "absent":
        monkeypatch.setitem(sys.modules, "sources.catalog_matching", None)
    else:  # an older helper with resolve_catalog only
        fake = types.ModuleType("sources.catalog_matching")
        fake.resolve_catalog = lambda source, native_id, turn=None: {}
        monkeypatch.setitem(sys.modules, "sources.catalog_matching", fake)
    src = wired(monkeypatch, BugsCatalog)
    assert src.usable("2150694", {"url": "x"}) is False  # a cached stream is never reused blind
    assert src.failed("2150694", {"url": "x"}, "denied") is None
    assert src.forget("2150694") is None


@pytest.mark.parametrize("bad", ["", "2150694\n", " 2150694", "bg:2150694", "\u0661\u0662"])
def test_stream_hooks_refuse_corrupt_ids(monkeypatch, bad):
    calls = []
    fake_matching(monkeypatch, calls)
    src = wired(monkeypatch, BugsCatalog)
    assert src.usable(bad, {}) is False
    src.failed(bad, {}, "other")
    src.forget(bad)
    assert calls == []


def test_matching_errors_reach_the_caller(monkeypatch):
    fake = types.ModuleType("sources.catalog_matching")

    def no_match(source, native_id, turn=None):
        raise LookupError("no confident match")
    fake.resolve_catalog = no_match
    monkeypatch.setitem(sys.modules, "sources.catalog_matching", fake)
    with pytest.raises(LookupError):
        wired(monkeypatch, BugsCatalog).resolve("2150694")


# --- turned off: no cached metadata, resolve or hook bypass -------------------------------------------------------

def parsed(monkeypatch, title="T"):
    """An enabled Bugs source whose pages are fake: every fetch is recorded, parsers return canned summaries."""
    src = wired(monkeypatch, BugsCatalog)
    src.fetched = []
    src.fetch = lambda url: src.fetched.append(url) or title
    src.parse_detail = lambda page, native_id: {"id": native_id, "title": page, "artist": "IU",
                                                "art": "https://image.bugsm.co.kr/album/images/500/1/1.jpg"}
    src.parse_search = lambda page: [{"id": "2150694", "title": "row " + page, "artist": "IU"}]
    return src


def test_turning_off_hides_cached_metadata_and_playback(monkeypatch):
    calls = []
    fake_matching(monkeypatch, calls, entry={"url": "x"})
    src = parsed(monkeypatch)
    src.search("iu", 5)
    src.detail("2150694")
    assert src.art("2150694", 300) and src.usable("2150694", {}) is True
    calls.clear()
    enable(monkeypatch, src, on=False)
    for call in (lambda: src.detail("2150694"), lambda: src.info("2150694"), lambda: src.search("iu", 5),
                 lambda: src.resolve("2150694")):
        with pytest.raises(kc.CatalogError) as e:
            call()
        assert e.value.kind == "off"
    assert src.art("2150694", 300) is None
    assert src.usable("2150694", {}) is False
    src.failed("2150694", {}, "expired")
    src.forget("2150694")
    assert calls == [] and src.fetched == ["https://music.bugs.co.kr/search/track?q=iu",
                                           "https://music.bugs.co.kr/track/2150694"]


# --- clear() fences requests already in flight ----------------------------------------------------------------

def test_detail_fetched_before_clear_never_replaces_the_newer_song(monkeypatch):
    src = parsed(monkeypatch)
    pages = []

    def fetch(url):
        if not pages:
            pages.append("OLD")
            src.clear()
            assert src.detail("2150694")["title"] == "NEW"  # fetched and published after the clear
            return "OLD"
        return "NEW"
    src.fetch = fetch
    assert src.detail("2150694")["title"] == "OLD"  # the late caller gets what it fetched...
    assert src.detail("2150694")["title"] == "NEW"  # ...but the cache keeps the newer page
    assert src.info("2150694")["title"] == "NEW"


def test_search_fetched_before_clear_is_not_cached(monkeypatch):
    src = parsed(monkeypatch)
    state = []

    def fetch(url):
        state.append(url)
        if len(state) == 1:
            src.clear()
            src.detail("2150694")
            return "OLD"
        return "NEW"
    src.fetch = fetch
    assert src.search("iu", 5)[0]["title"] == "row OLD"
    assert src._tracks.get("2150694")["title"] == "NEW" and src._tracks.get("2150694")["detail"] is True
    assert src.search("iu", 5)[0]["title"] == "row NEW"  # the stale rows were not cached: fetched again
    assert len(state) == 3


def test_search_row_never_overwrites_a_song_page_published_meanwhile(monkeypatch):
    src = parsed(monkeypatch)
    real_get = src._tracks.get
    racing = []

    def get(key):
        known = real_get(key)
        if not racing and threading.current_thread() is threading.main_thread():
            # The search row is being merged: a song page lands for the same id right now.
            racing.append(threading.Thread(target=lambda: src.detail("2150694")))
            racing[0].start()
            racing[0].join(0.2)
        return known
    src._tracks.get = get
    src.search("iu", 5)
    racing[0].join(5)
    assert not racing[0].is_alive()
    known = real_get("2150694")
    assert known["detail"] is True and known["title"] == "T"


def test_clear_lifts_the_refusal_pause(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(403), FakeResponse(body=SEARCH))
    with pytest.raises(kc.CatalogError):
        src.search("iu", 5)
    src.clear()
    assert src.search("iu", 5) and len(src._session.calls) == 2


def test_refusal_from_before_clear_does_not_pause_afterwards(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=SEARCH))
    session = src._session

    class Refusing:
        headers = {}

        def get(self, url, **kw):
            src._session = session  # one stale request only
            src.clear()
            return FakeResponse(429)
    src._session = Refusing()
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 5)
    assert e.value.kind == "rate-limited"  # the late caller still hears why it failed
    assert src.search("iu", 5) and len(session.calls) == 1


def test_importing_the_sources_registers_nothing():
    import sources
    assert not {"bg", "ml", "gn"} & set(sources.SOURCES)
