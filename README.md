# Reef

A tiny companion for [Navidrome](https://www.navidrome.org/) that runs inside Termux on an Android phone.
Search YouTube from your phone's browser, play a result instantly, and tap **+** to keep it:
Reef downloads the track as `.opus` into your Navidrome music folder and triggers a rescan, so it
shows up in any Subsonic client (Amperfy, Symfonium, play:Sub, ...).

Single Python process, no database, no Docker. Pure-Python dependencies only, so `pip` works in Termux.

## Install (Termux)

Prerequisites: Navidrome already running in Termux, `termux-setup-storage` done, Termux:Boot installed.

```bash
curl -fsSL https://raw.githubusercontent.com/dreamingofu/reef/main/termux/install.sh | bash
```

The script installs `python ffmpeg git`, clones this repo to `~/reef`, installs the Python deps,
asks for your Navidrome admin login (used only to trigger rescans), installs a Termux:Boot script,
and starts Reef on port **5274**.

Open `http://<phone-tailscale-ip>:5274` on your other devices. On iPhone, Share → *Add to Home Screen* makes it behave like an app.

To update later: re-run the same command (it does `git pull` and restarts).

## Config

`~/reef/reef.env` (see `reef.env.example`):

| Key | Default | Meaning |
|---|---|---|
| `REEF_PORT` | `5274` | Port to listen on |
| `REEF_MUSIC_DIR` | `~/storage/shared/Music` | Navidrome's music folder; downloads go to `<dir>/Reef/` |
| `REEF_NAVIDROME_URL` | `http://127.0.0.1:4533` | Navidrome base URL |
| `REEF_NAVIDROME_USER` / `_PASS` | | Navidrome admin login for `startScan` |
| `REEF_PASSWORD` | empty | If set, Reef asks for this password (HTTP Basic) |
| `REEF_AUDIO_FORMAT` | `opus` | Any ffmpeg audio codec yt-dlp accepts (`opus`, `mp3`, `flac`, `m4a`) |
| `REEF_DEFAULT_SOURCE` | `yt` | Search source when the client sends no `src`: `yt`, `sc`, `sp` or `ap`; anything else means `yt` (see [Sources](#sources)) |
| `REEF_SOUNDCLOUD` / `REEF_SPOTIFY_WEB` / `REEF_APPLE_MUSIC` | `0` | `1` turns that provider on (also in Settings; takes a restart) |
| `REEF_SPOTIFY_HOME` | on | Home's charts, moods and genres from Spotify's public playlists (also in Settings). Unset, `REEF_SPOTIFY_WEB=0` turns them off: add `REEF_SPOTIFY_HOME=1` to a `reef.env` copied from an older example |
| `REEF_PIPED_INSTANCES` | empty | Piped API instance(s), comma-separated: fallback for YouTube search/stream when yt-dlp fails (see [Sources](#sources)) |
| `REEF_INVIDIOUS_INSTANCES` | empty | Invidious API instance(s), comma-separated: same fallback role, tried after Piped; streams are proxied by the instance (`local=true`) |
| `REEF_HISTORY_FILE` | `~/reef/history.json` | Where kept tracks are recorded |
| `REEF_YT_CLIENT` | empty | yt-dlp YouTube player client list for streaming (e.g. `ios,web_safari`); empty = yt-dlp default. `python scripts/bench_resolve.py <video id>` times each candidate; a candidate must pick an audio-only format (m4a `140`) to be usable |

## Sources

Reef has four music providers, and the search screen a chip per one that is on (hidden when only YouTube is). Track ids are
`<key>:<id>` for non-YouTube sources; YouTube ids stay bare, so old history and bookmarks keep working.

| Key | Chip | Enabled when | Plays | Keep (+) |
|---|---|---|---|---|
| `yt` | YouTube | always | m4a/AAC via yt-dlp | yt-dlp → `REEF_AUDIO_FORMAT` |
| `sc` | SoundCloud | `REEF_SOUNDCLOUD=1` | SoundCloud's own full-length stream | no |
| `sp` | Spotify | `REEF_SPOTIFY_WEB=1` | the same song, matched on YouTube | no |
| `ap` | Apple Music | `REEF_APPLE_MUSIC=1` | the same song, matched on YouTube | no |

Navidrome is Reef's storage, not a source: it is never listed or searched as one. With its login set, kept songs stream
their library copy (`nd:<id>`, the original file); `GET /api/settings` says so in `library: {enabled}`.

Other providers (Monochrome, JioSaavn, Bugs, Melon, Genie, Amazon Music, Deezer, Qobuz, TIDAL) were removed. Old
settings for them are ignored and left in place. Their songs stay in likes, playlists and the library: a kept one plays
from its saved file or its Navidrome copy. One that was never kept can't play any more: the web player looks for the
same song on YouTube instead, the iPhone app says so.

YouTube can fall back to Piped and then Invidious (`REEF_PIPED_INSTANCES`, `REEF_INVIDIOUS_INSTANCES`): they are
used only when yt-dlp fails, are off by default, and need instances that allow API access (many public ones don't).

Sources live in `sources/` (one module each, registered in `sources/__init__.py`).

## How it works

- **Search** — `yt-dlp` `ytsearch` with flat extraction (no page fetch per result).
- **Play** — Reef resolves the best audio URL (m4a preferred, which iOS Safari plays natively) and
  proxies it with `Range` passthrough so seeking works. Proxying is required: Google's media URLs are
  bound to the IP that resolved them, so a phone on Tailscale can't fetch them directly.
- **Keep** — a background worker runs `yt-dlp` with `FFmpegExtractAudio` (YouTube's best audio is
  usually already Opus, so this is a remux, not a re-encode), writes tags and embeds the thumbnail,
  then calls Navidrome's Subsonic `startScan`. Temp files stay in `~/reef/tmp`; only the finished
  file is moved to shared storage.
- **Artwork** — `/api/art/<id>` serves a kept track's Navidrome cover once Navidrome has scanned it
  (looked up by title + file name, then remembered in `history.json`), and otherwise redirects to
  YouTube's thumbnail.
- **Charts, moods & genres** — Spotify's Top 50 and editorial playlists, read from their public embed pages (no
  account) and played as YouTube audio. `spotify_home.py`'s background thread reads them and links every song to its
  YouTube Music song ahead of time, one request at a time; Home and its pages only read what is stored
  (`spotify_home.json`, `yt_links.json`). A song without a sure match is left out. Which playlists make up a mood or
  genre is the list `CATEGORIES` there.

## API

| Route | |
|---|---|
| `GET /api/search?q=&src=` | top results from provider `src` (`yt`, `sc`, `sp`, `ap`; default `REEF_DEFAULT_SOURCE`); 400 for any other or one that is off |
| `GET /api/search/lyrics?q=&source=` | songs whose lyrics hold the phrase `q` (3+ words), as `/api/search`'s array for enabled source `source` (default `REEF_DEFAULT_SOURCE`, as `/api/search`); typed `{error,code,reason,retryable}` on failure ([docs/lyrics_search.md](docs/lyrics_search.md)) |
| `GET /api/sources` | providers that are on `[{key,name,can_keep,codec_label,default}]` (never the library) |
| `GET /api/stream/<id>` | proxied audio (`<id>` is a bare YouTube id, `sc:…` / `sp:…` / `ap:…`, or `nd:…` for the library). A removed provider's id plays only its saved copy, else 404 `{error,block:"GONE"}` |
| `POST /api/prefetch` `{ids}` | warm stream URLs for up to 5 ids (202) |
| `POST /api/download` `{id,title,channel?}` | enqueue (400 for anything but YouTube) |
| `GET /api/jobs` · `DELETE /api/jobs/<id>` | job list / dismiss |
| `GET /api/art/<id>?size=` | track artwork (64-1000 px): Navidrome cover if kept and scanned, else the source's art (302 to its image host, Navidrome cover bytes); 404 when there is none |
| `GET /api/tiles` | home tiles `[{label,color,query,ids,params,art}]`; `params` opens `/api/mood`; `[]` until Spotify's playlists were read |
| `GET /api/health` | Reef + Navidrome status, `yt_client`, `yt_backend` (which of yt-dlp / piped / invidious last answered search and resolve), `yt_fallbacks`, last `stream_timing`, enabled `sources` |

## Android gotchas

- **Nothing downloads / "Permission denied"** — Termux lost shared-storage access. Run `termux-setup-storage` again, or Android Settings → Apps → Termux → Permissions → Files and media → Allow.
- **Reef or Navidrome die in the background** — on Android 12+, disable the phantom process killer: `adb shell settings put global settings_enable_monitor_phantom_procs false`. Also exempt Termux and Termux:Boot from battery optimization. The boot script holds `termux-wake-lock`.
- **Search/play suddenly fails** — YouTube changed something; update yt-dlp: `pip install -U yt-dlp` then re-run `~/.termux/boot/reef.sh`.
- **`pip install` is slow** — Termux builds some wheels from source. It only happens once.

## Run elsewhere

Works on any Linux/macOS/Windows box with Python 3.10+ and ffmpeg:

```bash
pip install -r requirements.txt
cp reef.env.example reef.env   # edit
python app.py
```

MIT licensed.
