# Source registry provenance

`mornye-registry.json` is the Mornye extension registry (version 1, updated 2026-10-22) exactly as the owner
supplied it, sha256 `a2061681559c2e9346c78db79b6c1675402130cb3bccfb1832fddbc948a5207e` (checked by
`tests/test_source_catalog.py`). Reef never downloads, loads or runs the extensions it lists: each entry is
mapped in `sources/catalog.py` and gets a native Reef adapter written for Reef, or none yet.

The same file is `registry.json` of github.com/mornyeapp/Mornye-Extension at commit
95b42eede6839f406602e54106b28371b6f9133b (byte-identical, checked 2026-10-22). That repository is licensed under
the Apache License 2.0; its `LICENSE` and `NOTICE` are copied here unchanged (`LICENSE`, `NOTICE`: "Mornye
Extension, Copyright 2026 zarzet"). The registry's extension packages are hosted at
github.com/zarzet/SpotiFLAC-Extension and github.com/spotiflacapp/SpotiFLAC-Extension. The Mornye host app is
github.com/mornyeapp/Mornye, documented at https://mornye.com/docs.

## JioSaavn (`sources/jiosaavn.py`)

The JioSaavn adapter follows the web API contract used by the JioSaavn extension 1.0.8 for Mornye/SpotiFLAC
(author HemanthJabalpuri, with Mornye compatibility fixes; https://github.com/HemanthJabalpuri/spotiflac-jiosaavn-extension):
the `search.getResults` and `song.getDetails` calls of `https://www.jiosaavn.com/api.php`, the DES-ECB key that
decrypts `encrypted_media_url`, and the `_<kbps>.mp4` file naming on `aac.saavncdn.com`. No code was copied:
decryption uses pycryptodomex's DES, and the request, validation and caching code is Reef's own. yt-dlp's
JioSaavn extractor (public domain, Unlicense) documents the same API.

## Catalog sources (`sources/spotify_catalog.py`, `apple_catalog.py`, `bugs_catalog.py`, `melon_catalog.py`, `genie_catalog.py`)

Spotify (`sp`, registry `spotify-web` 1.10.2), Apple Music (`ap`, `apple-music` 1.4.14), Bugs (`bg`), Melon (`ml`)
and Genie (`gn`, each `*-music` 2.0.2) are registered in `sources.ALL` (2026-10-22) as catalog sources: song
metadata from each service's public web endpoints, read by Reef's own adapters (`docs/sources/` has the Spotify and
Apple contracts; `sources/korean_catalog.py` the shared Korean page parsing). None of them streams the service's own
audio: a song plays as the same recording matched on YouTube or Monochrome (`sources/catalog_matching.py`), and the
streamer only plays an entry that names that match (`streamer._matched`). Each is off by default (settings
`spotify_web`, `apple_music`, `bugs_music`, `melon_music`, `genie_music`; REEF_SPOTIFY_WEB, ...), registers at start
(turning one on takes a restart) and can't be kept (`can_keep` False) until keeping a matched song is proven. No
extension code was loaded, run or copied.
