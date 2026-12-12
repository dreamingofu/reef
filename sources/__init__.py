"""Registry of the music providers Reef searches and streams, plus its own saved-music library.

Providers: YouTube (yt), SoundCloud (sc), Spotify (sp) and Apple Music (ap), nothing else. Track ids are
"<key>:<native id>"; bare ids are YouTube. The Navidrome library (nd) is internal: `get` finds it for a saved song's
audio, art and lyrics, but it is never listed, searched or a default source.

Other providers were retired (store.RETIRED). Their modules are left for their isolated tests only (tests/legacy.py): nothing
here imports one, whatever an old setting or reef.env says. Ids they issued stay valid in likes, playlists, history and
backups (store.KEYS), and a song kept from one plays from its saved copy (app._saved_stream).
"""
import re

import errors
import settings

from . import apple_catalog, invidious, navidrome_src, piped, soundcloud, spotify_catalog, youtube

_PREFIX = re.compile(r"^([a-z]{2}):(.+)$")

# Piped / Invidious back up yt-dlp inside the `yt` source; registered only when configured (reef.env or a
# Settings override), so off costs nothing. Turning one on later takes a restart.
for _key, _mod in (("piped_instances", piped), ("invidious_instances", invidious)):
    if settings.get(_key):
        youtube.search_fallbacks.append(_mod.search)
        youtube.resolve_fallbacks.append(_mod.resolve)

# Every provider, in chip order; SOURCES keeps the ones that are on (YouTube always; turning another on takes a
# restart). The catalog sources (catalog_only) play through a matched YouTube recording (catalog_matching).
ALL = [youtube.SOURCE, soundcloud.SOURCE, spotify_catalog.SOURCE, apple_catalog.SOURCE]
SOURCES = {s.key: s for s in ALL if s.enabled()}
LIBRARY = navidrome_src.SOURCE  # internal storage, never in SOURCES

# Signed-session sources, key -> (adapter, its error class), and their Settings keys: all retired, so both stay empty.
# The streamer's and the app's handling of them does nothing then; the legacy tests fill these in.
SIGNED = {}
SIGNED_FLAGS = {}


def provider(key):
    """The provider `key` when it is on: what may be searched, listed or kept from."""
    return SOURCES.get(key)


def get(key):
    """What a track id of `key` plays from: a provider that is on, or the library once Navidrome is configured."""
    return SOURCES.get(key) or (LIBRARY if key == LIBRARY.key and LIBRARY.enabled() else None)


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
