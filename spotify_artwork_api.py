"""GET /api/artwork/spotify: Spotify's art (track / album cover, artist portrait) for one thing the app names, by
title + artist (docs/sources/spotify_artwork.md). Answers metadata and URLs only; nothing is fetched or proxied.

    ?kind=track|album|artist&title=NAME&artist=ARTIST&album=OPTIONAL&duration=OPTIONAL_SECONDS&id=OPTIONAL_SPOTIFY_ID

200 {provider, kind, id, title, artist, image_url, spotify_url}; 400 invalid_request; 404 no_match (no confident
match: the app keeps its own art); 503 spotify_off / spotify_unavailable / busy. Every answer is no-store.
"""
import logging

from flask import Blueprint, jsonify, request

from sources import spotify_catalog
from sources.catalog_matching import SourceUnavailable

logger = logging.getLogger(__name__)

TEXT_MAX = 200
DURATION_MAX = 86400
BUSY_RETRY = 5  # seconds


def _answer(body, status=200, **headers):
    resp = jsonify(body)
    resp.status_code = status
    resp.headers["Cache-Control"] = "no-store"
    for k, v in headers.items():
        resp.headers[k.replace("_", "-")] = v
    return resp


def _error(status, code, message, **headers):
    return _answer({"error": code, "message": message}, status, **headers)


def _text(name, required):
    """The parameter with its whitespace collapsed; None when absent or blank. Raises ValueError when required and
    missing or over TEXT_MAX."""
    raw = request.args.get(name)
    value = " ".join(raw.split()) if isinstance(raw, str) else ""
    if not value:
        if required:
            raise ValueError(f"{name} is required")
        return None
    if len(value) > TEXT_MAX:
        raise ValueError(f"{name} is too long")
    return value


def _params():
    kind = request.args.get("kind", "")
    if kind not in spotify_catalog.ARTWORK_KINDS:
        raise ValueError("kind must be track, album or artist")
    title = _text("title", True)
    artist = _text("artist", kind != "artist") or ""
    album, duration = _text("album", False), None  # checked for every kind, used for tracks only
    raw = request.args.get("duration")
    if raw not in (None, ""):
        if not (raw.isascii() and raw.isdigit()) or not 1 <= int(raw) <= DURATION_MAX:
            raise ValueError("duration must be whole seconds")
        duration = int(raw)
    if kind != "track":
        album = duration = None
    sid = request.args.get("id") or None
    if sid is not None and not spotify_catalog.TRACK_ID.fullmatch(sid):
        raise ValueError("id must be a Spotify id")
    return kind, title, artist, album, duration, sid


def create_blueprint(source=None):
    """The artwork blueprint. `source` defaults to spotify_catalog.SOURCE (looked up per request)."""
    bp = Blueprint("spotify_artwork", __name__)

    @bp.get("/api/artwork/spotify")
    def spotify_artwork():
        try:
            kind, title, artist, album, duration, sid = _params()
        except ValueError as e:
            return _error(400, "invalid_request", str(e))
        src = source if source is not None else spotify_catalog.SOURCE
        if not src.enabled():
            return _error(503, "spotify_off", "Spotify is off")
        try:
            found = src.artwork(kind, title, artist, album=album, duration=duration, sid=sid)
        except spotify_catalog.ArtworkBusy:
            return _error(503, "busy", "Too many artwork lookups at once", Retry_After=str(BUSY_RETRY))
        except SourceUnavailable:
            if not src.enabled():
                return _error(503, "spotify_off", "Spotify is off")
            return _error(503, "spotify_unavailable", "Spotify can't be asked right now")
        except Exception as e:
            logger.warning(f"spotify artwork kind={kind}: {type(e).__name__}")
            return _error(503, "spotify_unavailable", "Spotify can't be asked right now")
        if found is None:
            return _error(404, "no_match", "Spotify has no confident match")
        return _answer(found)

    return bp
