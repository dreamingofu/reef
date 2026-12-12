# Apple Music catalog source (`ap`): provenance

`sources/apple_catalog.py` is a native Python port of the parts of the **apple-music** metadata extension that
Reef's `Source` interface needs. No upstream JavaScript is run or shipped.

- Upstream: apple-music **1.4.14**, homepage <https://github.com/zarzet/SpotiFLAC-Mobile>, distributed through the
  Mornye extension registry (<https://github.com/mornyeapp/Mornye-Extension>, Apache-2.0). Package
  `apple-music.sflx`, SHA-256 `32e8df588c5399dca84f00ab3dcadd06f3207d5751b5c549f02e17f6d7d98459` (verified by the
  Reef root before porting). The package itself carries no LICENSE or NOTICE file; attribution is kept here and
  in the module docstring.
- Taken from upstream (facts, re-implemented in Python): where music.apple.com exposes its public web-player
  developer token (a `devToken=` JWT in the page, else in the main `/assets/index*.js` bundle, header kid
  `WebPlayKid`), the `amp-api.music.apple.com/v1/catalog/<storefront>/search` and `/songs/<id>` routes and headers,
  the song attribute names, and the artwork `{w}x{h}` template.
- Added for Reef: host allowlist incl. redirects (art only from `*.mzstatic.com`), (connect, read) timeouts, body
  caps (a larger one for the JS bundle), bounded retries, one token refresh on 401, bounded TTL caches, and log
  lines without queries or tokens.
- Deliberately not ported: lyrics and anything else needing a Media User Token / Apple Music subscription,
  albums, artists, playlists, concerts, home feed, URL handling, storage. Previews are never used as audio.
- Catalog only: no Apple audio. Playback is the same song matched on YouTube / Monochrome
  (`sources/catalog_matching.py`); the track keeps its `ap:<id>` id. Storefront is fixed to `us` until a setting
  exists.
