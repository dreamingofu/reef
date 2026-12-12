"""Registry of search/stream sources. Track ids are "<key>:<native id>"; bare ids are YouTube."""
import re

import errors
import settings

from . import (amazon, apple_catalog, bugs_catalog, deezer, genie_catalog, invidious, jiosaavn, melon_catalog,
               monochrome, navidrome_src, piped, qobuz, soundcloud, spotify_catalog, tidal, youtube)

_PREFIX = re.compile(r"^([a-z]{2}):(.+)$")

# Piped / Invidious back up yt-dlp inside the `yt` source; registered only when configured (reef.env or a
# Settings override), so off costs nothing. Turning one on later takes a restart.
for _key, _mod in (("piped_instances", piped), ("invidious_instances", invidious)):
    if settings.get(_key):
        youtube.search_fallbacks.append(_mod.search)
        youtube.resolve_fallbacks.append(_mod.resolve)

# Every implemented source, in chip order; SOURCES keeps the enabled ones (each new one is off by default; turning it
# on takes a restart). `catalog` lists the registry entries that have no adapter yet: they are never registered here.
# The catalog sources (catalog_only) play through a matched YouTube / Monochrome recording (catalog_matching); the
# signed ones (SIGNED) play their service's own FLAC once the owner connected it (connection_api).
ALL = [youtube.SOURCE, monochrome.SOURCE, navidrome_src.SOURCE, jiosaavn.SOURCE, soundcloud.SOURCE,
       spotify_catalog.SOURCE, apple_catalog.SOURCE, bugs_catalog.SOURCE, melon_catalog.SOURCE, genie_catalog.SOURCE,
       amazon.SOURCE, deezer.SOURCE, qobuz.SOURCE, tidal.SOURCE]
SOURCES = {s.key: s for s in ALL if s.enabled()}

# The signed-session sources: key -> (the adapter, whether registered or not; its own error class). Fixed: a failure
# is bound to one of them only here, never from a request's or an exception's text.
SIGNED = {"am": (amazon.SOURCE, amazon.AmazonError), "dz": (deezer.SOURCE, deezer.DeezerError),
          "qb": (qobuz.SOURCE, qobuz.QobuzError), "td": (tidal.SOURCE, tidal.TidalError)}
SIGNED_FLAGS = {amazon.FLAG: "am", deezer.FLAG: "dz", qobuz.FLAG: "qb", tidal.FLAG: "td"}  # Settings key -> source


def get(key):
    return SOURCES.get(key)


def parse(track_id):
    """(source key, native id). No prefix (e.g. a bare 11-char YouTube id) means ("yt", id)."""
    m = _PREFIX.match(track_id or "")
    return (m.group(1), m.group(2)) if m else ("yt", track_id)


def track_id(key, native_id):
    """The canonical id: bare for YouTube, prefixed otherwise."""
    return native_id if key == "yt" else f"{key}:{native_id}"


def default_key():
    key = settings.get("default_source")  # REEF_DEFAULT_SOURCE unless changed in Settings
    return key if key in SOURCES else "yt"


def enabled():
    d = default_key()
    return [{**s.describe(), "default": s.key == d} for s in SOURCES.values()]


def failure(key, e):
    """`e` as an errors.ProviderFailure when `key` is a signed source whose call (made by the caller, on that very
    source) raised it, else None. The adapter's own error class keeps its typed fields; anything else it raised
    (or a streamer refusal of its answer) becomes a typed failure without the exception's text."""
    if key not in SIGNED:
        return None
    if isinstance(e, errors.ProviderFailure):
        return e if e.provider == key else errors.ProviderFailure(key, "source_unavailable", reason="internal")
    if isinstance(e, SIGNED[key][1]):
        return errors.ProviderFailure(key, getattr(e, "code", ""), reason=getattr(e, "reason", ""),
                                      status=getattr(e, "status", 0), retry_after=getattr(e, "retry_after", 0),
                                      retry_mode=getattr(e, "retry_mode", ""), text=str(e))
    return errors.ProviderFailure(key, "source_unavailable", reason="internal")
