# Spotify catalog source (`sp`): provenance

`sources/spotify_catalog.py` is a native Python port of the parts of the **spotify-web** metadata extension that
Reef's `Source` interface needs. No upstream JavaScript is run or shipped.

- Upstream: spotify-web **1.10.2** (manifest version; the `index.js` banner says 1.10.0), homepage
  <https://github.com/zarzet/spotify-web>, distributed through the Mornye extension registry
  (<https://github.com/mornyeapp/Mornye-Extension>, Apache-2.0). Package `spotify-web.sflx`, SHA-256
  `26f4f8de8efae21d4668cac07e57e82965d796c36c9534ee6828c6efba67f81e` (verified by the Reef root before porting).
  The package itself carries no LICENSE or NOTICE file; attribution is kept here and in the module docstring.
- Taken from upstream (facts, re-implemented in Python): the anonymous web-player session steps (open.spotify.com
  page for the `sp_t` cookie and client version, `/api/token` with a TOTP, `clienttoken.spotify.com`), the TOTP
  secret version 61 and its byte transform, the `searchDesktop` / `getTrack` persisted-query hashes, the
  response paths for tracks, artists, album and cover art, and the i.scdn.co cover size codes.
- Added for Reef: the spclient track-metadata JSON request for the ISRC (one song's tags only), host allowlist
  incl. redirects, (connect, read) timeouts, body caps, bounded retries, bounded TTL caches, and log lines without
  queries or tokens.
- Not ported: albums, artists, playlists, home feed, browse categories, Deezer enrichment, URL handling, storage.
- Catalog only: no Spotify audio. Playback is the same song matched on YouTube / Monochrome
  (`sources/catalog_matching.py`); the track keeps its `sp:<id>` id.
- Fragility: Spotify rotates the TOTP secret and the persisted-query hashes. When they change, search / tags fail
  with an honest error (`SourceUnavailable` / HTTP error) instead of returning anything made up.
