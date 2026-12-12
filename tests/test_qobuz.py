"""sources/qobuz.py: Qobuz through the signed api.zarz.moe gateway, offline with a fake signed-session host and a fake
CDN: exact metadata / ticket / download requests, search + tags + art (cold, cached, cleared), the full-FLAC stream
entry from the file's own STREAMINFO, refusals (preview, truncated, HTML, off-CDN, wrong id, wrong quality), typed
connection errors, bounded ticket retries, the off gate, cache races and no secret in logs or errors."""
import hashlib
import logging
import sys
import threading

import pytest

import settings
import sources
from sources import qobuz as qb

TID = "64868955"
TRACK_URL = "https://open.qobuz.com/track/64868955"
# sha256("qbz:track:https://open.qobuz.com/track/64868955"), the hash /dl/qbz recomputes from body.url
RESOURCE_HASH = hashlib.sha256(b"qbz:track:https://open.qobuz.com/track/64868955").hexdigest()
NOW = 1_800_000_000
TICKET = "tkt_SECRET.ticket-0001"
HMAC = "SECRETHMAC0123"
CDN_URL = ("https://streaming-qobuz-std.akamaized.net/file?uid=7&eid=64868955&fmt=6&profile=raw&app_id=798273057"
           f"&etsp={NOW + 3600}&hmac={HMAC}")
COVER = "https://static.qobuz.com/images/covers/55/89/0886447508955_600.jpg"
TRACK = {
    "id": 64868955, "title": "Get Lucky", "version": "Radio Edit", "duration": 248, "isrc": "usqx91300108",
    "parental_warning": False, "streamable": True, "maximum_bit_depth": 24, "maximum_sampling_rate": 88.2,
    "performer": {"id": 1, "name": "Daft Punk"}, "track_number": 8, "media_number": 1,
    "performers": "Pharrell Williams, FeaturedArtist, Composer - Nile Rodgers, Guitar - Daft Punk, MainArtist",
    "album": {"id": "0886447508955", "title": "Random Access Memories", "artist": {"name": "Daft Punk"},
              "image": {"large": COVER, "small": COVER.replace("_600", "_230"),
                        "thumbnail": COVER.replace("_600", "_50")}},
}
TRACK_META_QUERY = {"track_id": TID, "app_id": "798273057"}


# ---------- fakes ----------

class HostError(Exception):
    code = "signed_session_error"

    def __init__(self, reason="", status=0, gateway_code="", retry_after=0, retry_mode=""):
        super().__init__(f"qb: {self.code}")
        self.provider, self.reason, self.status = "qb", reason, status
        self.gateway_code, self.retry_after, self.retry_mode = gateway_code, retry_after, retry_mode


class ConnectionRequired(HostError):
    code = "connection_required"


class VerificationRequired(ConnectionRequired):
    code = "verification_required"


class GatewayError(HostError):
    code = "gateway_error"


class ProviderUnavailable(GatewayError):
    code = "provider_unavailable"


class Superseded(HostError):
    code = "superseded"


class Cancelled(HostError):
    code = "cancelled"


class DeadlineExceeded(HostError):
    code = "deadline_exceeded"


class FakeHost:
    """The host's public signed_json contract. `routes` {(method, path): [answer | Exception | callable]}, the last
    answer repeats. connect() exists only to prove nothing calls it."""

    def __init__(self, routes=None):
        self.routes = {k: list(v) for k, v in (routes or {}).items()}
        self.calls = []
        self.connects = 0

    def signed_json(self, provider, method, path, *, body=None, query=None, headers=None, cancel=None,
                    deadline_s=30):
        self.calls.append({"provider": provider, "method": method, "path": path, "body": body, "query": query,
                           "headers": headers, "deadline_s": deadline_s})
        answers = self.routes.get((method, path))
        if not answers:
            raise AssertionError(f"unexpected {method} {path}")
        a = answers.pop(0) if len(answers) > 1 else answers[0]
        if callable(a) and not isinstance(a, type):
            a = a()
        if isinstance(a, Exception):
            raise a
        return a

    def connect(self, *a, **k):
        self.connects += 1

    def paths(self):
        return [(c["method"], c["path"]) for c in self.calls]


class Resp:
    def __init__(self, status=200, body=b"", headers=None):
        self.status_code, self._body, self.headers = status, body, headers or {}
        self.closed = False

    def iter_content(self, size):
        for i in range(0, len(self._body), size):
            yield self._body[i:i + size]

    def close(self):
        self.closed = True


class FakeCDN:
    """`answers` {url prefix: [Resp, ...]} (the last repeats)."""

    def __init__(self, answers):
        self.answers = {k: list(v) for k, v in answers.items()}
        self.calls = []

    def get(self, url, headers=None, **kw):
        self.calls.append((url, dict(headers or {}), kw))
        for prefix, answers in self.answers.items():
            if url.startswith(prefix):
                return answers.pop(0) if len(answers) > 1 else answers[0]
        raise AssertionError(f"unexpected CDN fetch {url}")


def flac(rate=44100, bits=16, channels=2, seconds=248, id3=0, total=None):
    """A FLAC file's head: fLaC + a real 34-byte STREAMINFO (optionally behind an ID3v2 tag of `id3` bytes)."""
    samples = rate * seconds if total is None else total
    x = (rate << 44) | ((channels - 1) << 41) | ((bits - 1) << 36) | samples
    info = (4096).to_bytes(2, "big") * 2 + b"\0" * 6 + x.to_bytes(8, "big") + b"\0" * 16
    head = b"fLaC" + bytes([0x80]) + (34).to_bytes(3, "big") + info
    prefix = b""
    if id3:
        size = bytes([(id3 >> 21) & 0x7F, (id3 >> 14) & 0x7F, (id3 >> 7) & 0x7F, id3 & 0x7F])
        prefix = b"ID3\x04\x00\x00" + size + b"\0" * id3
    return prefix + head + b"\xff\xf8" + b"\0" * 2000


def cdn_ok(body=None, total=30_000_000, kind="audio/flac"):
    body = flac() if body is None else body
    return Resp(206, body, {"Content-Type": kind, "Content-Range": f"bytes 0-{len(body) - 1}/{total}"})


def routes(dl=None, track=None, ticket=None):
    return {("GET", "/qbz/track/get"): [TRACK if track is None else track],
            ("POST", "/tickets"): [{"ticket_id": TICKET} if ticket is None else ticket],
            ("POST", "/dl/qbz"): [dl or {"url": CDN_URL, "bit_depth": 16, "sampling_rate": 44.1}]}


@pytest.fixture
def on(monkeypatch):
    monkeypatch.setitem(settings.SCHEMA, qb.FLAG, {"type": "bool", "default": lambda: True, "label": "", "help": ""})


def make(host=None, cdn=None, **kw):
    sleeps = []
    src = qb.Qobuz(host=host or FakeHost(routes()), cdn=cdn or FakeCDN({CDN_URL: [cdn_ok()]}),
                   sleep=sleeps.append, clock=lambda: NOW, **kw)
    src.sleeps = sleeps
    return src


# ---------- registration, import, off ----------

def test_not_registered_off_by_default_and_nothing_on_import():
    assert settings.SCHEMA[qb.FLAG]["type"] == "bool" and settings.get(qb.FLAG) is False  # off unless switched on
    assert "qb" not in sources.SOURCES and [s for s in sources.ALL if s.key == "qb"] == [qb.SOURCE]
    assert qb.SOURCE._host is None and qb.SOURCE._cdn is None  # no host, session or request on import
    assert not qb.SOURCE.enabled()
    d = qb.SOURCE.describe()
    assert d["key"] == "qb" and d["name"] == "Qobuz" and d["can_keep"] is False and d["codec_label"] == "FLAC"
    assert d["playback"] == "direct" and d["catalog_only"] is False and d["requires_connection"] is True


def test_off_means_no_request_and_no_cached_answer(monkeypatch, on):
    host = FakeHost({("GET", "/qbz/track/search"): [{"tracks": {"items": [TRACK]}}], **routes()})
    src = make(host)
    assert src.search("get lucky") and src.lookup(TID)
    n = len(host.calls)
    monkeypatch.setitem(settings.SCHEMA, qb.FLAG, {"type": "bool", "default": lambda: False, "label": "", "help": ""})
    for call in (lambda: src.search("get lucky"), lambda: src.lookup(TID), lambda: src.info(TID),
                 lambda: src.resolve(TID)):
        with pytest.raises(qb.QobuzError) as e:
            call()
        assert e.value.reason == "off"
    assert src.art(TID, 600) is None
    assert not src.usable(TID, {"url": CDN_URL, "mime": "audio/flac"})
    src.forget(TID)
    src.failed(TID, {}, "expired")
    monkeypatch.delitem(settings.SCHEMA, qb.FLAG)
    with pytest.raises(qb.QobuzError):
        src.search("x")
    assert len(host.calls) == n and host.connects == 0


# ---------- metadata ----------

def test_search_exact_request_and_track_dicts(on):
    other = {**TRACK, "id": "77", "title": "Other", "version": None, "streamable": True,
             "album": {"title": "A", "image": {"large": "https://evil.example/x_600.jpg"}}, "performers": None}
    items = [TRACK, {**TRACK, "id": "0123"}, {**TRACK, "id": True}, {"title": "no id"}, TRACK,
             {**TRACK, "id": 99, "streamable": False}, other, "junk"]
    host = FakeHost({("GET", "/qbz/track/search"): [{"tracks": {"items": items}}]})
    src = make(host)
    out = src.search("  get   lucky ", 30)
    assert host.calls == [{"provider": "qb", "method": "GET", "path": "/qbz/track/search", "body": None,
                           "headers": None, "query": {"query": "get lucky", "limit": 25, "offset": 0,
                                                      "app_id": "798273057"},
                           "deadline_s": host.calls[0]["deadline_s"]}]
    assert 0 < host.calls[0]["deadline_s"] <= qb.DEADLINE
    assert [t["id"] for t in out] == ["qb:64868955", "qb:77"]
    t = out[0]
    assert t["title"] == "Get Lucky (Radio Edit)" and t["channel"] == "Daft Punk, Pharrell Williams"
    assert t["album"] == "Random Access Memories" and t["duration"] == 248 and t["source"] == "qb"
    assert t["art"] == COVER.replace("_600", "_max") and t["thumb"] == COVER.replace("_600", "_230")
    assert t["isrc"] == "USQX91300108" and t["explicit"] is False and t["codec"] == "flac"
    assert t["max_quality"] == "24bit/88.2kHz"  # catalog maximum: metadata only
    assert out[1]["art"] == "" and out[1]["thumb"] == "" and out[1]["channel"] == "Daft Punk"
    assert src.search("GET LUCKY", 25) == out and len(host.calls) == 1  # cached
    assert src.lookup(TID)["title"] == "Get Lucky (Radio Edit)" and len(host.calls) == 1  # search fed tags
    src.clear()
    src.search("get lucky", 25)
    assert len(host.calls) == 2
    assert src.search("   ", 5) == [] and len(host.calls) == 2


def test_search_list_shape_and_changed_shape(on):
    src = make(FakeHost({("GET", "/qbz/track/search"): [{"tracks": [TRACK]}, {"albums": {}}, ["x"]]}))
    assert [t["id"] for t in src.search("a", 5)] == ["qb:64868955"]
    for q in ("b", "c"):
        with pytest.raises(qb.QobuzError) as e:
            src.search(q, 5)
        assert e.value.reason == "shape"


def test_lookup_info_art_cold_and_cached(on):
    host = FakeHost(routes())
    src = make(host)
    assert src.lookup("0123") is None and src.lookup("12a") is None and src.lookup(64868955) is None
    assert src.lookup(TID + "\n") is None and host.calls == []
    info = src.info(TID, {"title": "made up", "artist": "nobody"})
    assert host.calls[0]["query"] == TRACK_META_QUERY and host.calls[0]["path"] == "/qbz/track/get"
    assert info == {"title": "Get Lucky (Radio Edit)", "artist": "Daft Punk, Pharrell Williams",
                    "album": "Random Access Memories", "duration": 248, "art": COVER.replace("_600", "_max"),
                    "isrc": "USQX91300108"}
    assert src.art(TID, 1000) == ("redirect", COVER.replace("_600", "_max"))
    assert src.art(TID, 200) == ("redirect", COVER.replace("_600", "_230"))
    assert len(host.calls) == 1


def test_lookup_wrong_id_shape_and_not_found(on):
    host = FakeHost({("GET", "/qbz/track/get"): [{**TRACK, "id": 1}, {"title": "no id"}, {**TRACK, "id": True},
                                                 GatewayError(status=404)]})
    src = make(host)
    for reason in ("wrong_id", "shape", "wrong_id"):
        with pytest.raises(qb.QobuzError) as e:
            src.lookup(TID)
        assert e.value.reason == reason
    assert src.lookup(TID) is None
    assert src.lookup(TID) is None and len(host.calls) == 4  # the miss is cached
    assert src.info(TID) == {}
    with pytest.raises(qb.StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == "not_found"


def test_art_off_host_or_failure_is_none(on):
    bad = {**TRACK, "album": {**TRACK["album"], "image": {"large": "http://static.qobuz.com/a_600.jpg",
                                                         "small": "https://static.qobuz.com:8443/a.jpg"}}}
    src = make(FakeHost({("GET", "/qbz/track/get"): [bad]}))
    assert src.art(TID, 600) is None
    src = make(FakeHost({("GET", "/qbz/track/get"): [ConnectionRequired(reason="not_connected")]}))
    assert src.art(TID, 600) is None


@pytest.mark.parametrize("end", ["clear", "forget"])
def test_clear_or_forget_during_a_request_supersedes_it(on, end):
    src = None

    def ends(answer):
        def run():
            src.clear() if end == "clear" else src.forget(TID)
            return answer
        return run

    host = FakeHost({("GET", "/qbz/track/get"): [ends(TRACK), ends(GatewayError(status=404)), TRACK],
                     ("GET", "/qbz/track/search"): [ends({"tracks": [TRACK]}), {"tracks": [TRACK]}]})
    src = make(host)
    for call in (lambda: src.lookup(TID), lambda: src.lookup(TID), lambda: src.search("x", 5)):
        with pytest.raises(qb.QobuzError) as e:
            call()  # neither returned nor kept: the answer was asked before the clear / forget
        assert e.value.reason == "superseded" and type(e.value) is qb.QobuzError
        assert src._tracks.get(TID) is None and src._misses.get(TID) is None and src._searches.get(("x", 5)) is None
    assert src.lookup(TID)["id"] == TID and src.search("x", 5)[0]["title"] == "Get Lucky (Radio Edit)"
    assert src._tracks.get(TID) is not None and src._searches.get(("x", 5)) is not None
    assert host.paths().count(("GET", "/qbz/track/get")) == 3 and host.connects == 0


def test_cached_answers_still_end_on_cancel(on):
    host = FakeHost({**routes(), ("GET", "/qbz/track/search"): [{"tracks": [TRACK]}]})
    src = make(host)
    src.lookup(TID)
    src.search("x", 5)
    cancel = threading.Event()
    cancel.set()
    for call in (lambda: src.lookup(TID, cancel=cancel), lambda: src.search("x", 5, cancel=cancel)):
        with pytest.raises(qb.QobuzError) as e:
            call()
        assert e.value.reason == "cancelled"
    assert len(host.calls) == 2


def test_turned_off_while_the_answer_was_on_its_way(monkeypatch, on):
    def answer():
        monkeypatch.setitem(settings.SCHEMA, qb.FLAG, {"type": "bool", "default": lambda: False, "label": "",
                                                       "help": ""})
        return TRACK

    src = make(FakeHost({("GET", "/qbz/track/get"): [answer]}))
    with pytest.raises(qb.QobuzError) as e:
        src.lookup(TID)
    assert e.value.reason == "off" and src._tracks.get(TID) is None


def test_forget_drops_only_this_songs_tags(on):
    host = FakeHost(routes())
    src = make(host)
    src.lookup(TID)
    src.forget(TID)
    src.forget("not an id")
    src.lookup(TID)
    assert host.paths().count(("GET", "/qbz/track/get")) == 2 and host.connects == 0


# ---------- connection and gateway errors ----------

@pytest.mark.parametrize("error, kind, reason", [
    (ConnectionRequired(reason="not_connected"), qb.ConnectionNeeded, "not_connected"),
    (ConnectionRequired(reason="expired"), qb.ConnectionNeeded, "expired"),
    (VerificationRequired(reason="verify"), qb.VerificationNeeded, "verify"),
    (ProviderUnavailable(status=503, gateway_code="PROVIDER_UNAVAILABLE", retry_after=12,
                         retry_mode="same_operation"), qb.QobuzError, "provider_unavailable"),
    (GatewayError(status=429, gateway_code="RATE_LIMITED", retry_after=30), qb.QobuzError, "rate_limited"),
    (Superseded(), qb.QobuzError, "superseded"),
    (Cancelled(), qb.QobuzError, "cancelled"),
    (DeadlineExceeded(), qb.QobuzError, "deadline"),
])
def test_host_errors_are_typed_never_empty(on, error, kind, reason):
    host = FakeHost({("GET", "/qbz/track/search"): [error], ("GET", "/qbz/track/get"): [error]})
    src = make(host)
    for call in (lambda: src.search("x", 5), lambda: src.info(TID), lambda: src.resolve(TID)):
        with pytest.raises(kind) as e:
            call()
        assert e.value.reason == reason
        assert e.value.code == kind.code
    if isinstance(error, GatewayError):
        assert e.value.status == error.status and e.value.retry_after == error.retry_after
        assert str(error.status) in str(e.value)
    assert isinstance(qb.ConnectionNeeded("x"), sources.catalog_matching.CatalogError)
    assert host.connects == 0 and src._misses.get(TID) is None


def test_missing_helper_needs_connect(monkeypatch, on):
    monkeypatch.setitem(sys.modules, "sources.signed_session", None)  # import fails like an absent module
    monkeypatch.delattr(sources, "signed_session", raising=False)     # even after another test imported it
    src = qb.Qobuz()
    with pytest.raises(qb.ConnectionNeeded) as e:
        src.search("x", 5)
    assert e.value.reason == "helper_missing" and e.value.code == "connection_required"
    with pytest.raises(qb.ConnectionNeeded):
        src.resolve(TID)


def test_unknown_exceptions_are_not_swallowed(on):
    src = make(FakeHost({("GET", "/qbz/track/get"): [RuntimeError("bug")]}))
    with pytest.raises(RuntimeError):
        src.lookup(TID)


def test_cancel_and_deadline_before_any_request(on):
    host = FakeHost(routes())
    src = make(host)
    cancel = threading.Event()
    cancel.set()
    with pytest.raises(qb.QobuzError) as e:
        src.search("x", 5, cancel=cancel)
    assert e.value.reason == "cancelled"
    with pytest.raises(qb.QobuzError) as e:
        src.resolve(TID, cancel=cancel)
    assert e.value.reason == "cancelled" and host.calls == []


# ---------- stream ----------

def test_resolve_exact_ticket_and_download_requests_then_full_flac(on):
    host = FakeHost(routes())
    cdn = FakeCDN({CDN_URL: [cdn_ok()]})
    src = make(host, cdn)
    entry = src.resolve(TID)
    assert host.paths() == [("GET", "/qbz/track/get"), ("POST", "/tickets"), ("POST", "/dl/qbz")]
    ticket, dl = host.calls[1], host.calls[2]
    assert ticket["provider"] == "qb" and ticket["headers"] is None and ticket["query"] is None
    assert ticket["body"] == {"capability": "download_ticket", "provider": "qbz", "resource_hash": RESOURCE_HASH}
    assert qb.ticket_hash(TID) == RESOURCE_HASH != hashlib.sha256(f"qbz:track:{TID}".encode()).hexdigest()
    assert dl["body"] == {"quality": "cd", "upload_to_r2": False, "id": TID, "type": "track", "url": TRACK_URL}
    assert dl["headers"] == {"X-Zarz-Ticket": TICKET} and dl["query"] is None
    assert len(cdn.calls) == 1
    url, headers, kw = cdn.calls[0]
    assert url == CDN_URL and headers["Range"] == f"bytes=0-{qb.PROBE_BYTES - 1}"
    assert not any(k.lower().startswith("x-zarz") or k.lower() in ("authorization", "cookie") for k in headers)
    assert kw["allow_redirects"] is False and kw["stream"] is True
    assert entry == {"url": CDN_URL, "headers": {"User-Agent": qb.BROWSER_UA}, "mime": "audio/flac", "ext": "flac",
                     "duration": 248.0, "codec": "flac", "sample_rate": 44100, "bit_depth": 16, "channels": 2,
                     "bitrate": round(30_000_000 * 8 / 248 / 1000), "quality": "FLAC 16-bit/44.1 kHz",
                     "protocol": "progressive",
                     "requested_format": "6"}
    assert TICKET not in repr(entry)
    assert src.usable(TID, entry) and host.connects == 0


def test_resolve_nested_descriptor_and_id3_before_flac(on):
    dl = {"success": True, "data": {"download_url": CDN_URL, "url": CDN_URL, "bit_depth": 16,
                                    "sampling_rate": 44100, "id": TID}}
    src = make(FakeHost(routes(dl=dl)), FakeCDN({CDN_URL: [cdn_ok(flac(id3=300))]}))
    assert src.resolve(TID)["sample_rate"] == 44100


@pytest.mark.parametrize("dl, reason", [
    ({"url": CDN_URL, "sample": True}, "preview"),
    ({"data": {"url": CDN_URL, "preview": True}}, "preview"),
    ({"url": CDN_URL, "duration": 30}, "preview"),
    ({"url": CDN_URL.replace("fmt=6", "fmt=6&sample=true")}, "preview"),
    ({"url": CDN_URL.replace("fmt=6", "fmt=5")}, "quality"),
    ({"url": "https://api.zarz.moe/v2/r2/qbz/64868955.flac"}, "url"),
    ({"url": "https://example.r2.dev/64868955.flac"}, "url"),
    ({"url": CDN_URL.replace("https:", "http:")}, "url"),
    ({"url": CDN_URL.replace("https://", "https://user@")}, "url"),
    ({"url": CDN_URL.replace(".net/", ".net:8443/")}, "url"),
    ({"url": CDN_URL + "#frag"}, "url"),
    ({"url": "https://open.qobuz.com/track/64868955"}, "url"),
    ({"url": CDN_URL, "link": CDN_URL.replace("uid=7", "uid=8")}, "descriptor"),
    ({"url": 5}, "descriptor"),
    ({"url": CDN_URL, "id": "1"}, "descriptor"),
    ({"url": CDN_URL, "error": "Ticket resource mismatch"}, "descriptor"),
    ({"url": CDN_URL, "detail": "nope"}, "descriptor"),
    ({"url": CDN_URL, "success": False}, "descriptor"),
    ({"success": True}, "descriptor"),
    ({"url": CDN_URL, "bit_depth": "16"}, "descriptor"),
    ({"url": CDN_URL, "sampling_rate": float("nan")}, "descriptor"),
    ({"url": CDN_URL.replace(f"etsp={NOW + 3600}", f"etsp={NOW + 30}")}, "expired"),
    ({"url": CDN_URL.replace(f"etsp={NOW + 3600}", "etsp=soon")}, "expired"),
    ({"url": CDN_URL, "bit_depth": 24}, "quality"),
    ({"url": CDN_URL, "sampling_rate": 96}, "quality"),
])
def test_resolve_refuses_bad_descriptors(on, dl, reason):
    host = FakeHost(routes(dl=dl))
    cdn = FakeCDN({"https://": [cdn_ok()]})
    src = make(host, cdn)
    with pytest.raises(qb.StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == reason and e.value.code == "stream_refused"
    assert TICKET not in str(e.value) and HMAC not in str(e.value)
    if reason in ("url", "preview", "descriptor", "expired"):
        assert cdn.calls == []  # refused before any fetch


def test_resolve_refuses_non_list_payload(on):
    src = make(FakeHost(routes(dl=["x"])))
    with pytest.raises(qb.StreamRefused):
        src.resolve(TID)


@pytest.mark.parametrize("resp, reason", [
    (Resp(200, b"<!DOCTYPE html><html>Just a moment</html>", {"Content-Type": "text/html"}), "not_flac"),
    (Resp(200, b"<html></html>" + b"\0" * 100, {}), "not_flac"),
    (Resp(206, b"ID3\x04\x00\x00\x00\x00\x00\x10" + b"\0" * 16 + b"\xff\xfb\x90\x00" * 50,
          {"Content-Type": "audio/mpeg"}), "not_flac"),
    (cdn_ok(b"OggS" + b"\0" * 200), "not_flac"),
    (cdn_ok(flac()[:30]), "not_flac"),
    (cdn_ok(flac(total=0)), "not_flac"),
    (cdn_ok(flac(seconds=30)), "truncated"),
    (cdn_ok(flac(seconds=200)), "truncated"),
    (cdn_ok(flac(bits=24)), "quality"),
    (cdn_ok(flac(rate=96000)), "quality"),
    (cdn_ok(flac(rate=22050)), "quality"),
    (cdn_ok(flac(channels=6)), "quality"),
    (cdn_ok(flac(), total=40), "truncated"),
    (Resp(403, b"", {}), "expired"),
    (Resp(404, b"", {}), "expired"),
])
def test_resolve_refuses_what_the_cdn_serves(on, resp, reason):
    src = make(FakeHost(routes(dl={"url": CDN_URL})), FakeCDN({CDN_URL: [resp]}))
    with pytest.raises(qb.StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == reason


def test_cdn_redirects_are_checked_before_they_are_asked(on):
    hop = CDN_URL.replace("uid=7", "uid=9")
    cdn = FakeCDN({CDN_URL: [Resp(302, b"", {"Location": hop})], hop: [cdn_ok()]})
    src = make(FakeHost(routes()), cdn)
    assert src.resolve(TID)["url"] == hop
    for location in ("https://evil.example/a.flac", "http://streaming-qobuz-std.akamaized.net/f",
                     "https://u:p@streaming-qobuz-std.akamaized.net/f", "https://api.zarz.moe/v2/x"):
        cdn = FakeCDN({CDN_URL: [Resp(302, b"", {"Location": location})]})
        src = make(FakeHost(routes()), cdn)
        with pytest.raises(qb.StreamRefused) as e:
            src.resolve(TID)
        assert e.value.reason == "url" and [c[0] for c in cdn.calls] == [CDN_URL]
    cdn = FakeCDN({CDN_URL: [Resp(302, b"", {"Location": CDN_URL})]})
    with pytest.raises(qb.StreamRefused):
        make(FakeHost(routes()), cdn).resolve(TID)
    assert len(cdn.calls) == qb.MAX_REDIRECTS + 1


def test_redirect_hops_are_checked_for_expiry_before_they_are_asked(on):
    hop = CDN_URL.replace("uid=7", "uid=9")  # fresh, then a last hop whose etsp is past, too close or unreadable
    for etsp in (str(NOW - 10), str(NOW + 30), "soon"):
        last = CDN_URL.replace(f"etsp={NOW + 3600}", f"etsp={etsp}")
        cdn = FakeCDN({CDN_URL: [Resp(302, b"", {"Location": hop})], hop: [Resp(302, b"", {"Location": last})],
                       last: [cdn_ok()]})
        with pytest.raises(qb.StreamRefused) as e:
            make(FakeHost(routes()), cdn).resolve(TID)
        assert e.value.reason == "expired" and [c[0] for c in cdn.calls] == [CDN_URL, hop]
    plain = CDN_URL.split("&etsp=")[0]  # no etsp at all: the same rule as the descriptor and usable()
    cdn = FakeCDN({CDN_URL: [Resp(302, b"", {"Location": plain})], plain: [cdn_ok()]})
    src = make(FakeHost(routes()), cdn)
    entry = src.resolve(TID)
    assert entry["url"] == plain and src.usable(TID, entry)


@pytest.mark.parametrize("location", ["https://[", "https://[::1", "//[bad/x.flac", "https://[::1]/x.flac"])
def test_malformed_redirect_is_refused_before_it_is_asked(on, location):
    cdn = FakeCDN({CDN_URL: [Resp(302, b"", {"Location": location})]})
    with pytest.raises(qb.StreamRefused) as e:
        make(FakeHost(routes()), cdn).resolve(TID)
    assert e.value.reason == "url" and [c[0] for c in cdn.calls] == [CDN_URL]
    text = str(e.value) + repr(e.value)
    assert "[" not in text and HMAC not in text and "akamaized" not in text


def ended_after_last_chunk(action, resp=None):
    """A CDN answer that runs `action` once its last chunk is read (as the probe asks for more)."""
    resp = resp or cdn_ok()
    chunks = resp.iter_content

    def iter_content(size):
        yield from chunks(size)
        action()

    resp.iter_content = iter_content
    return resp


@pytest.mark.parametrize("end, reason", [("clear", "superseded"), ("forget", "superseded"),
                                         ("cancel", "cancelled"), ("deadline", "deadline"), ("off", "off")])
def test_call_ended_while_the_last_cdn_bytes_came_in(on, monkeypatch, end, reason):
    cancel, src = threading.Event(), None
    clock = qb.time.monotonic

    def action():
        if end == "clear":
            src.clear()
        elif end == "forget":
            src.forget(TID)
        elif end == "cancel":
            cancel.set()
        elif end == "deadline":
            monkeypatch.setattr(qb.time, "monotonic", lambda: clock() + qb.DEADLINE + 1)
        else:
            monkeypatch.setitem(settings.SCHEMA, qb.FLAG, {"type": "bool", "default": lambda: False, "label": "",
                                                           "help": ""})

    host = FakeHost(routes(dl={"url": CDN_URL.replace("fmt=6", "fmt=27")}))
    cdn = FakeCDN({"https://": [ended_after_last_chunk(action)]})
    src = make(host, cdn, quality="27")
    with pytest.raises(qb.QobuzError) as e:
        src.resolve(TID, cancel=cancel)
    assert e.value.reason == reason and type(e.value) is qb.QobuzError
    # no lower quality tried after the call ended, and nothing asked before the end was kept
    assert host.paths().count(("POST", "/dl/qbz")) == 1 and len(cdn.calls) == 1
    if end in ("clear", "forget"):
        assert src._tracks.get(TID) is None


def test_huge_or_non_finite_numbers_fail_closed(on):
    huge = 10 ** 400  # what json.loads makes of a 401-digit number: float(huge) raises OverflowError
    assert qb._number(huge) is None and qb._number(float("inf")) is None and qb._number(-huge) is None
    assert qb._number(2 ** 53) == 2 ** 53 and qb._id(huge) == "" and qb._id(int(TID)) == TID
    host = FakeHost({**routes(track={**TRACK, "duration": huge, "maximum_bit_depth": huge,
                                     "maximum_sampling_rate": huge}),
                     ("GET", "/qbz/track/search"): [{"tracks": {"items": [{**TRACK, "duration": huge}]}}]})
    src = make(host)
    meta = src.lookup(TID)
    assert meta["duration"] is None and meta["max_quality"] == ""
    assert src.search("x", 5)[0]["duration"] is None
    with pytest.raises(qb.StreamRefused) as e:
        src.resolve(TID)  # no song length to check the stream against
    assert e.value.reason == "descriptor"
    with pytest.raises(qb.QobuzError) as e:
        make(FakeHost(routes(track={**TRACK, "id": huge}))).lookup(TID)
    assert e.value.reason == "wrong_id"
    for key in ("bit_depth", "sampling_rate"):
        with pytest.raises(qb.StreamRefused) as e:
            make(FakeHost(routes(dl={"url": CDN_URL, key: huge}))).resolve(TID)
        assert e.value.reason == "descriptor"
    for retry_after in (huge, float("nan"), "soon"):
        error = GatewayError(status=409, gateway_code="TICKET_RETRY", retry_after=retry_after,
                             retry_mode="poll_existing")
        assert qb._from_host(error).retry_after == 0
    for headers in ({"Content-Length": "9" * 5000}, {"Content-Length": "\u00b2"},
                    {"Content-Range": "bytes 0-1/" + "9" * 5000}):
        resp = Resp(206 if "Content-Range" in headers else 200, flac(), {"Content-Type": "audio/flac", **headers})
        entry = make(FakeHost(routes()), FakeCDN({CDN_URL: [resp]})).resolve(TID)
        assert entry["bitrate"] is None and entry["duration"] == 248.0


def test_cdn_ignoring_range_reads_only_the_probe_window(on):
    body = flac() + b"\0" * (qb.PROBE_BYTES * 3)
    resp = Resp(200, body, {"Content-Type": "audio/flac", "Content-Length": str(len(body))})
    src = make(FakeHost(routes()), FakeCDN({CDN_URL: [resp]}))
    entry = src.resolve(TID)
    assert resp.closed and entry["duration"] == 248.0 and entry["bitrate"] == round(len(body) * 8 / 248 / 1000)


def test_quality_chain_and_truthful_labels(on):
    host = FakeHost({**routes(), ("POST", "/dl/qbz"): [{"url": CDN_URL.replace("fmt=6", "fmt=27")}]})
    cdn = FakeCDN({"https://": [cdn_ok(flac())]})
    entry = make(host, cdn, quality="27").resolve(TID)
    assert host.calls[2]["body"]["quality"] == "hi-res-max"
    assert entry["quality"] == "FLAC 16-bit/44.1 kHz" and entry["bit_depth"] == 16  # CD file, labelled as CD

    host = FakeHost({**routes(), ("POST", "/dl/qbz"): [{"url": CDN_URL, "error": "x"},
                                                      {"url": CDN_URL.replace("fmt=6", "fmt=7"), "bit_depth": 24,
                                                       "sampling_rate": 96}]})
    cdn = FakeCDN({"https://": [cdn_ok(flac(bits=24, rate=96000))]})
    entry = make(host, cdn, quality="27").resolve(TID)
    assert [c["body"]["quality"] for c in host.calls if c["path"] == "/dl/qbz"] == ["hi-res-max", "hi-res"]
    assert entry["quality"] == "FLAC 24-bit/96 kHz" and entry["requested_format"] == "7"
    assert host.paths().count(("POST", "/tickets")) == 2  # a fresh ticket per quality

    with pytest.raises(ValueError):
        qb.Qobuz(quality="5")


def test_default_quality_has_no_fallback(on):
    host = FakeHost(routes(dl={"url": CDN_URL, "error": "x"}))
    with pytest.raises(qb.StreamRefused):
        make(host).resolve(TID)
    assert host.paths().count(("POST", "/dl/qbz")) == 1


@pytest.mark.parametrize("mode, tickets", [("new_ticket", 2), ("poll_existing", 1)])
def test_bounded_download_retry(on, mode, tickets):
    error = GatewayError(status=409, gateway_code="TICKET_RETRY", retry_after=1, retry_mode=mode)
    host = FakeHost({**routes(), ("POST", "/tickets"): [{"ticket_id": "t1"}, {"ticket": "t2"}],
                     ("POST", "/dl/qbz"): [error, {"url": CDN_URL}]})
    src = make(host)
    assert src.resolve(TID)["url"] == CDN_URL
    assert host.paths().count(("POST", "/tickets")) == tickets
    assert [c["headers"] for c in host.calls if c["path"] == "/dl/qbz"] == \
        [{"X-Zarz-Ticket": "t1"}, {"X-Zarz-Ticket": "t2" if tickets == 2 else "t1"}]
    assert src.sleeps == [1]

    host = FakeHost({**routes(), ("POST", "/dl/qbz"): [error]})
    with pytest.raises(qb.QobuzError) as e:
        make(host).resolve(TID)
    assert e.value.reason == "ticket_retry" and host.paths().count(("POST", "/dl/qbz")) == qb.DL_ATTEMPTS


@pytest.mark.parametrize("error, kind", [
    (ProviderUnavailable(status=503, gateway_code="PROVIDER_UNAVAILABLE", retry_mode="same_operation"),
     qb.QobuzError),
    (GatewayError(status=403, gateway_code="TICKET_MISMATCH", retry_mode="none"), qb.QobuzError),
    (VerificationRequired(reason="verify"), qb.VerificationNeeded),
    (ConnectionRequired(reason="invalid"), qb.ConnectionNeeded),
])
def test_download_errors_are_not_retried(on, error, kind):
    host = FakeHost({**routes(), ("POST", "/dl/qbz"): [error]})
    with pytest.raises(kind):
        make(host).resolve(TID)
    assert host.paths().count(("POST", "/dl/qbz")) == 1 and host.connects == 0


@pytest.mark.parametrize("ticket", [{}, {"ticket_id": ""}, {"ticket_id": "bad ticket\n"}, {"ticket_id": 7},
                                    {"ticket": "x" * 600}])
def test_unusable_ticket(on, ticket):
    host = FakeHost(routes(ticket=ticket))
    with pytest.raises(qb.QobuzError) as e:
        make(host).resolve(TID)
    assert e.value.reason == "ticket" and ("POST", "/dl/qbz") not in host.paths()


@pytest.mark.parametrize("track, reason", [
    ({**TRACK, "streamable": False}, "not_streamable"),
    ({**TRACK, "duration": 0}, "descriptor"),
    ({**TRACK, "duration": "248"}, "descriptor"),
])
def test_resolve_needs_a_streamable_song_with_a_length(on, track, reason):
    host = FakeHost(routes(track=track))
    with pytest.raises(qb.StreamRefused) as e:
        make(host).resolve(TID)
    assert e.value.reason == reason and ("POST", "/tickets") not in host.paths()


def test_resolve_refuses_bad_ids_without_requests(on):
    host = FakeHost(routes())
    src = make(host)
    for bad in ("", "0", "012", "12a", "1" * 20, "１２", "12\n", None, 12):
        with pytest.raises(qb.StreamRefused) as e:
            src.resolve(bad)
        assert e.value.reason == "id"
    assert host.calls == []


def test_usable_policy(on, monkeypatch):
    src = make()
    good = {"url": CDN_URL, "mime": "audio/flac"}
    assert src.usable(TID, good)
    assert not src.usable("0" + TID, good) and not src.usable(TID, None) and not src.usable(TID, {"url": CDN_URL})
    assert not src.usable(TID, {**good, "url": "https://api.zarz.moe/v2/x"})
    assert not src.usable(TID, {**good, "url": CDN_URL.replace(str(NOW + 3600), str(NOW + 30))})
    assert not src.usable(TID, {**good, "url": CDN_URL.replace(str(NOW + 3600), "x")})
    monkeypatch.setitem(settings.SCHEMA, qb.FLAG, {"type": "bool", "default": lambda: False, "label": "", "help": ""})
    assert not src.usable(TID, good)


def test_no_ticket_url_or_body_in_logs(on, caplog):
    caplog.set_level(logging.DEBUG)
    src = make(FakeHost(routes()))
    src.resolve(TID)
    bad = make(FakeHost(routes(dl={"url": CDN_URL, "bit_depth": 24})))
    with pytest.raises(qb.StreamRefused) as e:
        bad.resolve(TID)
    text = caplog.text + str(e.value) + repr(e.value)
    assert "result=ok" in caplog.text and "result=stream_refused:quality" in caplog.text
    for secret in (TICKET, HMAC, "akamaized", "etsp", RESOURCE_HASH, "open.qobuz.com"):
        assert secret not in text
