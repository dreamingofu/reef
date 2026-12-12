import json
import logging
import os
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
ENV_FILE = BASE_DIR / "reef.env"


def _load_env_file(path):
    if not path.exists():
        return
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        os.environ.setdefault(key.strip(), value.strip().strip("\"'"))


def _default_music_dir():
    termux = Path.home() / "storage" / "shared" / "Music"
    return termux if termux.exists() else Path.home() / "Music"


_load_env_file(ENV_FILE)

HOST = os.environ.get("REEF_HOST", "0.0.0.0")
PORT = int(os.environ.get("REEF_PORT", "5274"))
MUSIC_DIR = Path(os.environ.get("REEF_MUSIC_DIR") or _default_music_dir())
DOWNLOAD_DIR = MUSIC_DIR / os.environ.get("REEF_SUBFOLDER", "Reef")
TMP_DIR = Path(os.environ.get("REEF_TMP_DIR") or BASE_DIR / "tmp")
HISTORY_FILE = Path(os.environ.get("REEF_HISTORY_FILE") or BASE_DIR / "history.json")
# YouTube Music moods & genres and their artwork, so a restart doesn't refetch them (git-ignored).
BROWSE_FILE = Path(os.environ.get("REEF_BROWSE_FILE") or BASE_DIR / "browse.json")
AUDIO_FORMAT = os.environ.get("REEF_AUDIO_FORMAT", "opus")
SEARCH_LIMIT = int(os.environ.get("REEF_SEARCH_LIMIT", "10"))
NAVIDROME_URL = os.environ.get("REEF_NAVIDROME_URL", "http://127.0.0.1:4533").rstrip("/")
NAVIDROME_USER = os.environ.get("REEF_NAVIDROME_USER", "")
NAVIDROME_PASS = os.environ.get("REEF_NAVIDROME_PASS", "")
# HTTP Basic password for clients outside loopback and the tailnet (100.64.0.0/10, fd7a:115c:a1e0::/48).
# Empty = those clients get a 403; loopback and Tailscale never need it.
PASSWORD = os.environ.get("REEF_PASSWORD", "")
# 1 = the pre-2026-10-22 behaviour: every network is treated alike (REEF_PASSWORD, if set, applies to all).
OPEN = os.environ.get("REEF_OPEN", "0").strip() == "1"
# 1 = Flask's development server instead of waitress (local debugging only).
DEV = os.environ.get("REEF_DEV", "0").strip() == "1"
# Rotated reef.log (1 MB x 5) lives here (default logs/). REEF_LOG_STDERR=0 (set by termux/reef-run.sh) drops the console copy.
LOG_DIR = Path(os.environ["REEF_LOG_DIR"]) if os.environ.get("REEF_LOG_DIR") else BASE_DIR / "logs"
LOG_STDERR = os.environ.get("REEF_LOG_STDERR", "1").strip() != "0"
# Search source used when /api/search has no `src` (yt, sc, sp or ap; anything else means yt).
DEFAULT_SOURCE = os.environ.get("REEF_DEFAULT_SOURCE", "yt").strip() or "yt"
# SoundCloud (sources/soundcloud.py): search and play its own full-length streams (HLS or MP3 files). Off unless 1
# (also in Settings).
SOUNDCLOUD = os.environ.get("REEF_SOUNDCLOUD", "0").strip() == "1"
# Catalog sources (sources/*_catalog.py): search Spotify or Apple Music and play each song through a matched YouTube
# recording (never the service's own audio). Each is off unless 1 (also in Settings).
SPOTIFY_WEB = os.environ.get("REEF_SPOTIFY_WEB", "0").strip() == "1"
APPLE_MUSIC = os.environ.get("REEF_APPLE_MUSIC", "0").strip() == "1"
# Piped / Invidious API instances, comma-separated: fallbacks for YouTube search/stream, tried only
# when yt-dlp fails. Empty (the default) disables them.
PIPED_INSTANCES = [u.strip().rstrip("/") for u in os.environ.get("REEF_PIPED_INSTANCES", "").split(",") if u.strip()]
INVIDIOUS_INSTANCES = [u.strip().rstrip("/") for u in os.environ.get("REEF_INVIDIOUS_INSTANCES", "").split(",") if u.strip()]
# yt-dlp innertube client(s) used to resolve stream URLs, e.g. "ios" or "android_vr,web_safari".
# Empty = yt-dlp's own default. Pick with scripts/bench_resolve.py on the phone.
YT_CLIENT = [c.strip() for c in os.environ.get("REEF_YT_CLIENT", "").split(",") if c.strip()]
# LRCLIB lyrics cache. Defaults next to history.json, so a scratch REEF_HISTORY_FILE keeps it out of the repo too.
LYRICS_FILE = Path(os.environ.get("REEF_LYRICS_FILE") or HISTORY_FILE.with_name("lyrics.json"))
# Also write synced lyrics as a `<file>.lrc` sidecar next to each kept track (the tag alone is enough for Navidrome).
LRC_SIDECAR = os.environ.get("REEF_LRC_SIDECAR", "0").strip() == "1"
# Blocked artists, hidden from search, radio, playlists and album pages. Defaults next to history.json.
BLOCKLIST_FILE = Path(os.environ.get("REEF_BLOCKLIST_FILE") or HISTORY_FILE.with_name("blocklist.json"))
# Listen log (every play reported by the player: counted listens and skips), liked tracks, local playlists
# and runtime settings (overrides of the env defaults, changed from the UI). All default next to history.json.
LISTENS_FILE = Path(os.environ.get("REEF_LISTENS_FILE") or HISTORY_FILE.with_name("listens.json"))
LIKES_FILE = Path(os.environ.get("REEF_LIKES_FILE") or HISTORY_FILE.with_name("likes.json"))
PLAYLISTS_FILE = Path(os.environ.get("REEF_PLAYLISTS_FILE") or HISTORY_FILE.with_name("playlists.json"))
SETTINGS_FILE = Path(os.environ.get("REEF_SETTINGS_FILE") or HISTORY_FILE.with_name("settings.json"))
# "Not interested" marks (14-day cooldowns; a second one for an artist hides it) and the cached Home shelves
# (/api/home, refreshed in the background). Both default next to history.json.
DISLIKES_FILE = Path(os.environ.get("REEF_DISLIKES_FILE") or HISTORY_FILE.with_name("dislikes.json"))
HOME_FILE = Path(os.environ.get("REEF_HOME_FILE") or HISTORY_FILE.with_name("home.json"))
# ListenBrainz scrobble queue (pending listens, last result, the token's user name), the cached update check
# (+ the state of an in-app update, which outlives the restart it causes) and the backups folder (daily
# snapshots, pre-restore copies). All default next to history.json.
SCROBBLES_FILE = Path(os.environ.get("REEF_SCROBBLES_FILE") or HISTORY_FILE.with_name("scrobbles.json"))
UPDATE_FILE = Path(os.environ.get("REEF_UPDATE_FILE") or HISTORY_FILE.with_name("update.json"))
BACKUP_DIR = Path(os.environ.get("REEF_BACKUP_DIR") or HISTORY_FILE.with_name("backups"))
# What each matched song resolved to (/api/match: placeholder queue entries, imports), incl. manual "Wrong song?"
# fixes, which the matcher never overwrites. Defaults next to history.json.
MATCHES_FILE = Path(os.environ.get("REEF_MATCHES_FILE") or HISTORY_FILE.with_name("matches.json"))
# 1 = allow "Update" in the status sheet on a host that isn't Termux (the in-app update git-pulls this checkout
# and restarts through termux/reef-boot.sh; a dev worktree must never be pulled by surprise).
ALLOW_SELF_UPDATE = os.environ.get("REEF_ALLOW_SELF_UPDATE", "0").strip() == "1"
# GitHub repo checked for new Reef commits (owner/name).
UPDATE_REPO = os.environ.get("REEF_UPDATE_REPO", "dreamingofu/reef").strip() or "dreamingofu/reef"
# Search, suggestions, radio and link metadata via YouTube Music (ytmusicapi, anonymous).
# 0 = yt-dlp search only (no suggestions or radio).
YTMUSIC = os.environ.get("REEF_YTMUSIC", "1").strip() != "0"
# Anonymous YouTube Music personalisation (Settings can change it): 1 = report what's played under one persisted
# visitor id so YouTube Music's own home learns the taste (no Google account). Off by default.
YT_PERSONALIZE = os.environ.get("REEF_YT_PERSONALIZE", "0").strip() == "1"
# Home's charts, moods and genres from Spotify's public playlists, played as YouTube audio (spotify_home.py; no account).
# 1 / 0 = on / off. Unset: on, unless Spotify was turned off outright (REEF_SPOTIFY_WEB=0, or off in Settings); see
# settings.spotify_home_default. Settings can change it.
SPOTIFY_HOME = {"1": True, "0": False}.get(os.environ.get("REEF_SPOTIFY_HOME", "").strip())
SPOTIFY_WEB_OFF = os.environ.get("REEF_SPOTIFY_WEB", "").strip() == "0"
# The playlists as last read, and which YouTube song each of their songs plays as (yt_links.py). Caches, next to
# history.json.
SPOTIFY_HOME_FILE = Path(os.environ.get("REEF_SPOTIFY_HOME_FILE") or HISTORY_FILE.with_name("spotify_home.json"))
YT_LINKS_FILE = Path(os.environ.get("REEF_YT_LINKS_FILE") or HISTORY_FILE.with_name("yt_links.json"))
# Country of the Spotify Top 50 (ISO 3166-1 alpha-2) on Home and in /api/charts; ZZ = global.
CHARTS_COUNTRY = (os.environ.get("REEF_CHARTS_COUNTRY", "ZZ").strip().upper() or "ZZ")[:2]
# Artist display names (channel id or artist name -> the name to show and tag). Defaults next to history.json.
ALIASES_FILE = Path(os.environ.get("REEF_ALIASES_FILE") or HISTORY_FILE.with_name("aliases.json"))
# Measure loudness (ffmpeg ebur128) of each kept track and write ReplayGain / R128 gain tags.
REPLAYGAIN = os.environ.get("REEF_REPLAYGAIN", "1").strip() == "1"


def _ydl_extra(raw):
    try:
        extra = json.loads(raw or "{}")
    except ValueError:
        extra = None
    if not isinstance(extra, dict):
        logging.getLogger(__name__).warning("reef: ignoring REEF_YDL_EXTRA, it isn't a JSON object")
        return {}
    return extra


# Extra yt-dlp options (a JSON object) merged into the keep options, e.g. {"cookiefile": "/path"}.
YDL_EXTRA = _ydl_extra(os.environ.get("REEF_YDL_EXTRA"))


# Test hook: the stream proxy answers 403 for Range starts past ~60 s of audio on a track's first URL,
# like YouTube walling a client mid-song, so the player's recovery can be tried without YouTube.
FAKE_WALL = os.environ.get("REEF_FAKE_WALL", "0").strip() == "1"


def yt_extractor_args(clients=None, exclude=()):
    """yt-dlp `extractor_args` for YouTube. `clients=None` means YT_CLIENT; [] means yt-dlp's default.

    `exclude` drops clients (yt-dlp's `-name` syntax), e.g. ones YouTube is currently denying.
    """
    clients = YT_CLIENT if clients is None else clients
    args = {"skip": ["hls", "dash", "translated_subs"]}
    if clients or exclude:
        args["player_client"] = list(clients or ["default"]) + [f"-{c}" for c in exclude]
    return {"youtube": args}
