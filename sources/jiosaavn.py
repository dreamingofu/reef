"""JioSaavn (www.jiosaavn.com): search and full-length AAC streams from JioSaavn's own CDN. Off unless the
`jiosaavn` setting (REEF_JIOSAAVN) is on.

The contract is the public web API the jiosaavn.com site calls (`/api.php`), as the Mornye/SpotiFLAC JioSaavn
extension 1.0.8 uses it (HemanthJabalpuri; `sources/provenance/README.md`): `search.getResults` for songs,
`song.getDetails?pids=` for one song by id. A song's `more_info.encrypted_media_url` is a DES-ECB encrypted
(key "38346591", PKCS#7) https://aac.saavncdn.com/…_96.mp4 URL; the same file exists at _160 and, when the song
says `320kbps`, _320. Those are whole songs (checked: 10.7 MB at 320 kbps for a 268 s song), unlike the 30 s
`media_preview_url` (preview.saavncdn.com), which is never used. `song.generateAuthToken` (what yt-dlp asks)
signs a web.saavncdn.com URL that answered 403 outside India, so it isn't used either.

Native ids are JioSaavn's song ids ("rjkrTnma"); tracks are "js:<id>". Song details are remembered in memory
(bounded) and looked up again by id after a restart, so info/art work cold. Every URL taken from a response is
checked against the host it must be on before Reef fetches or redirects to it.
"""
import json
import logging
import re
import threading
from base64 import b64decode
from binascii import Error as Base64Error
from html import unescape
from urllib.parse import urlsplit

import requests

import config
import settings

from .base import BROWSER_UA, Source

try:  # pycryptodomex (requirements.txt); without it the source stays off instead of breaking Reef's start
    from Cryptodome.Cipher import DES
    from Cryptodome.Util.Padding import unpad
except ImportError:  # pragma: no cover - exercised only on an install that skipped the dependency
    DES = unpad = None

logger = logging.getLogger(__name__)

API = "https://www.jiosaavn.com/api.php"
_PARAMS = {"_format": "json", "_marker": "0", "api_version": "4", "ctx": "web6dot0"}
_HEADERS = {"User-Agent": BROWSER_UA, "Accept": "application/json, text/plain, */*",
            "Referer": "https://www.jiosaavn.com/"}
_KEY = b"38346591"
_TIMEOUT = (4, 10)
_PROBE_TIMEOUT = (4, 8)
_BODY_MAX = 2 * 1024 * 1024  # a 20-song search answer is ~70 KB
_ATTEMPTS = 2  # one retry for a dropped connection, a timeout or a 5xx; never for a 4xx
_MAX_REMEMBERED = 2000
_SONG_ID = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
# The full file, as decrypted: https://aac.saavncdn.com/<dir>/<hash>_<kbps>.mp4
_MEDIA_PATH = re.compile(r"^(/[A-Za-z0-9/_-]{1,200})_(\d{2,3})\.mp4$")
_MEDIA_HOST = "aac.saavncdn.com"
_ART_HOST = "c.saavncdn.com"
_ART_SIZE = re.compile(r"([-_])\d{2,3}x\d{2,3}(\.(?:jpg|jpeg|png|webp))$", re.I)
# Bitrates tried, best first; 320 only when the song says it has it. A full song is at least this many bytes per
# second (48 kbps), far above what a 30 s preview of it could be.
_BITRATES = ("320", "160", "96")
_MIN_BYTES_PER_S = 6000


class Unavailable(RuntimeError):
    """JioSaavn didn't answer usefully (network, HTTP status, not JSON, or no full stream for a song)."""


_session = requests.Session()


def _get(params):
    """The parsed JSON answer of one api.php call, retried once on a dropped connection / timeout / 5xx."""
    err = None
    for _ in range(_ATTEMPTS):
        try:
            with _session.get(API, params={**params, **_PARAMS}, headers=_HEADERS, timeout=_TIMEOUT,
                              stream=True, allow_redirects=False) as r:
                if r.status_code >= 500:
                    err = Unavailable(f"JioSaavn answered {r.status_code}")
                    continue
                if r.status_code != 200:
                    raise Unavailable(f"JioSaavn answered {r.status_code}")
                body = bytearray()
                for chunk in r.iter_content(64 * 1024):
                    body += chunk
                    if len(body) > _BODY_MAX:
                        raise Unavailable("JioSaavn's answer is too large")
        except (requests.ConnectionError, requests.Timeout, requests.exceptions.ChunkedEncodingError) as e:
            err = e
            continue
        try:
            return json.loads(bytes(body))
        except ValueError:
            raise Unavailable("JioSaavn's answer isn't JSON") from None
    raise err


def media_url(encrypted):
    """The full-song URL an `encrypted_media_url` decrypts to, or None (wrong host/shape, bad padding/base64)."""
    if DES is None or not isinstance(encrypted, str) or not encrypted or len(encrypted) > 1000:
        return None
    try:
        raw = b64decode(encrypted, validate=True)
    except (Base64Error, ValueError):
        return None
    if not raw or len(raw) % 8:
        return None
    try:
        plain = unpad(DES.new(_KEY, DES.MODE_ECB).decrypt(raw), 8).decode("ascii")
    except (ValueError, UnicodeDecodeError):
        return None
    return _checked_media(plain)


def _checked_media(url):
    """`url` when it is an https file on JioSaavn's AAC host (http is upgraded), else None."""
    if not isinstance(url, str):
        return None
    url = re.sub(r"^http://", "https://", url.strip())
    try:
        u = urlsplit(url)
        port = u.port
    except ValueError:
        return None
    if (u.scheme != "https" or u.hostname != _MEDIA_HOST or port is not None or u.username or u.password
            or u.query or u.fragment or not _MEDIA_PATH.match(u.path)):
        return None
    return f"https://{_MEDIA_HOST}{u.path}"


def _at_bitrate(url, kbps):
    return re.sub(r"_\d{2,3}\.mp4$", f"_{kbps}.mp4", url)


def _art(url, size=500):
    """JioSaavn's own artwork URL at 150 or 500 px (https on c.saavncdn.com only), else ""."""
    if not isinstance(url, str):
        return ""
    url = re.sub(r"^http://", "https://", url.strip())
    try:
        u = urlsplit(url)
        port = u.port
    except ValueError:
        return ""
    if u.scheme != "https" or u.hostname != _ART_HOST or port is not None or u.username or u.password:
        return ""
    px = "150x150" if size <= 150 else "500x500"
    return _ART_SIZE.sub(rf"\g<1>{px}\g<2>", f"https://{_ART_HOST}{u.path}")


def _text(value):
    return unescape(value).strip() if isinstance(value, str) else ""


def _artists(song, more):
    amap = more.get("artistMap") if isinstance(more.get("artistMap"), dict) else {}
    names = []
    for group in ("primary_artists", "featured_artists"):
        for a in amap.get(group) or []:
            name = _text(a.get("name")) if isinstance(a, dict) else ""
            if name and name not in names:
                names.append(name)
    if names:
        return ", ".join(names)
    return _text(song.get("primary_artists") or more.get("primary_artists")) or _text(
        (song.get("subtitle") or "").split(" - ")[0] if isinstance(song.get("subtitle"), str) else "")


def _duration(value):
    try:
        d = int(float(value))
    except (TypeError, ValueError, OverflowError):
        return None
    return d if 0 < d < 86400 else None


def parse_song(song):
    """{id, title, artists, album, duration, art, media, hq, isrc, explicit} of one API song, or None when it isn't
    a song with a full stream."""
    if not isinstance(song, dict) or song.get("type", "song") != "song":
        return None
    sid = song.get("id")
    if not isinstance(sid, str) or not _SONG_ID.match(sid):
        return None
    more = song.get("more_info") if isinstance(song.get("more_info"), dict) else {}
    media = media_url(more.get("encrypted_media_url") or song.get("encrypted_media_url"))
    if not media:
        return None
    isrc = re.sub(r"[\s-]", "", str(more.get("isrc") or song.get("isrc") or "")).upper()
    return {
        "id": sid,
        "title": _text(song.get("title") or song.get("song")),
        "artists": _artists(song, more),
        "album": _text(more.get("album") or song.get("album")),
        "duration": _duration(more.get("duration") or song.get("duration")),
        "art": _art(song.get("image")),
        "media": media,
        "hq": str(more.get("320kbps") or song.get("320kbps") or "").lower() == "true",
        "isrc": isrc if re.fullmatch(r"[A-Z]{2}[A-Z0-9]{3}\d{7}", isrc) else "",
        "explicit": str(song.get("explicit_content") or "") == "1",
    }


class JioSaavn(Source):
    key = "js"
    name = "JioSaavn"
    can_keep = True  # the generic keep downloads the same full file the player streams
    codec_label = "AAC"

    def __init__(self):
        self._songs = {}  # native id -> parse_song(...)
        self._bitrate = {}  # native id -> the bitrate whose file answered last
        # Bumped by forget(): an answer asked for before a forget() is still returned to its caller but never
        # remembered, so a slow pre-forget lookup can't put back the details (or bitrate) the forget dropped.
        self._epoch = 0
        self._lock = threading.Lock()

    def enabled(self):
        return DES is not None and "jiosaavn" in settings.SCHEMA and bool(settings.get("jiosaavn"))

    def _remember(self, meta, epoch):
        with self._lock:
            if epoch != self._epoch:
                return
            if len(self._songs) >= _MAX_REMEMBERED:
                self._songs.clear()
                self._bitrate.clear()
            self._songs[meta["id"]] = meta

    def _track(self, meta):
        t = {"id": self.track_id(meta["id"]), "title": meta["title"], "channel": meta["artists"],
             "duration": meta["duration"], "thumb": _art(meta["art"], 150) or meta["art"], "art": meta["art"],
             "source": self.key, "codec": "aac"}
        if meta["album"]:
            t["album"] = meta["album"]
        if meta["explicit"]:
            t["explicit"] = True
        if meta["isrc"]:
            t["isrc"] = meta["isrc"]
        return t

    def search(self, q, limit=config.SEARCH_LIMIT):
        limit = max(1, min(int(limit), 50))
        with self._lock:
            epoch = self._epoch
        body = _get({"__call": "search.getResults", "q": q, "p": "1", "n": str(limit)})
        results = body.get("results") if isinstance(body, dict) else None
        if not isinstance(results, list):
            raise Unavailable("JioSaavn's search answer has no results list")
        out = []
        for song in results:
            meta = parse_song(song)
            if meta:
                self._remember(meta, epoch)
                out.append(self._track(meta))
                if len(out) == limit:  # api.php may answer a whole page whatever `n` asked for
                    break
        return out

    def song(self, native_id):
        """The song's details: remembered, else looked up by id (after a restart). Raises Unavailable."""
        with self._lock:
            meta = self._songs.get(native_id)
            epoch = self._epoch
        if meta:
            return meta
        if not _SONG_ID.match(native_id or ""):
            raise Unavailable("Not a JioSaavn song id")
        body = _get({"__call": "song.getDetails", "pids": native_id})
        songs = body.get("songs") if isinstance(body, dict) else None
        for s in songs if isinstance(songs, list) else []:
            meta = parse_song(s)
            if meta and meta["id"] == native_id:
                self._remember(meta, epoch)
                return meta
        raise Unavailable("JioSaavn has no playable song with this id")

    def _probe(self, url):
        """The file's size when `url` answers a 1-byte range with audio, else None."""
        try:
            with _session.get(url, headers={"User-Agent": BROWSER_UA, "Range": "bytes=0-0"}, timeout=_PROBE_TIMEOUT,
                              stream=True, allow_redirects=False) as r:
                mime = (r.headers.get("Content-Type") or "").split(";")[0].strip().lower()
                m = re.match(r"^bytes 0-0/(\d+)$", (r.headers.get("Content-Range") or "").strip())
                if r.status_code != 206 or not m or not (mime.startswith("audio/") or mime == "video/mp4"):
                    return None
                return int(m.group(1))
        except (requests.ConnectionError, requests.Timeout):
            return None

    def resolve(self, native_id, turn=None):
        with self._lock:
            epoch = self._epoch
        meta = self.song(native_id)
        tried = [b for b in _BITRATES if b != "320" or meta["hq"]]
        with self._lock:
            known = self._bitrate.get(native_id)
        if known in tried:
            tried.remove(known)
            tried.insert(0, known)
        floor = (meta["duration"] or 0) * _MIN_BYTES_PER_S
        for kbps in tried:
            url = _at_bitrate(meta["media"], kbps)
            size = self._probe(url)
            if size and size >= max(floor, 1):
                with self._lock:
                    if epoch == self._epoch:
                        if len(self._bitrate) >= _MAX_REMEMBERED:
                            self._bitrate.clear()
                        self._bitrate[native_id] = kbps
                return {"url": url, "headers": {"User-Agent": BROWSER_UA}, "mime": "audio/mp4", "ext": "m4a",
                        "duration": meta["duration"], "codec": "aac", "bitrate": int(kbps)}
            if size:
                logger.warning(f"jiosaavn id={native_id} kbps={kbps} size={size} is shorter than the song: skipped")
        raise Unavailable("JioSaavn has no full stream for this song right now")

    def forget(self, native_id):
        # The stream failed or the player asked afresh: the file may have moved, so look the song up again too.
        with self._lock:
            self._epoch += 1
            self._songs.pop(native_id, None)
            self._bitrate.pop(native_id, None)

    def art(self, native_id, size):
        try:
            url = _art(self.song(native_id)["art"], size)
        except (Unavailable, requests.RequestException):
            return None
        return ("redirect", url) if url else None

    def info(self, native_id, hint=None):
        try:
            meta = self.song(native_id)
        except (Unavailable, requests.RequestException):
            return {}  # the keep falls back on the job's own title / artist (and fails at resolve if this persists)
        return {"title": meta["title"], "artist": meta["artists"], "album": meta["album"], "art": meta["art"],
                "duration": meta["duration"], "isrc": meta["isrc"]}


SOURCE = JioSaavn()
