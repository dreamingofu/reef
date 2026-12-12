"""The Mornye extension registry the owner asked Reef to cover, and how each entry maps onto a Reef source.

`provenance/mornye-registry.json` is the registry exactly as supplied (checked against REGISTRY_SHA256 by the
tests). Nothing here loads or runs an extension: each entry gets a native Reef adapter (or none yet). This is the
import plan, not a list of working sources; what actually works is `sources.ALL` (registered adapters only).

Keys are Reef's two-letter source keys, so a stored track id is "<key>:<native id>" (`store.KEYS` accepts all of
them, also before their adapter exists, so ids written by a newer Reef survive). `audio`:
  existing  - covered by a Reef source that already exists
  direct    - the service's own full-length stream through public endpoints
  catalog   - metadata only; a song plays through Reef's existing matching (YouTube), shown as such
  session   - the extension needs a signed session with its operator (api.zarz.moe); not done without one
`status`: implemented | existing | planned.
"""
REGISTRY_FILE = "provenance/mornye-registry.json"
REGISTRY_SHA256 = "a2061681559c2e9346c78db79b6c1675402130cb3bccfb1832fddbc948a5207e"
REGISTRY_VERSION = 1
REGISTRY_UPDATED_AT = "2026-10-22T00:00:00Z"

# Registry id -> plan. `version` is the extension package the registry listed when imported (its sha256 is in the
# registry file).
PLAN = {
    "ytmusic-spotiflac": {"key": "yt", "name": "YouTube Music", "version": "2.4.3", "audio": "existing",
                          "status": "existing"},
    "jiosaavn": {"key": "js", "name": "JioSaavn", "version": "1.0.8", "audio": "direct", "status": "implemented"},
    "soundcloud": {"key": "sc", "name": "SoundCloud", "version": "1.0.11", "audio": "direct", "status": "implemented"},
    "spotify-web": {"key": "sp", "name": "Spotify", "version": "1.10.2", "audio": "catalog", "status": "implemented"},
    "apple-music": {"key": "ap", "name": "Apple Music", "version": "1.4.14", "audio": "catalog", "status": "implemented"},
    "bugs-music": {"key": "bg", "name": "Bugs", "version": "2.0.2", "audio": "catalog", "status": "implemented"},
    "melon-music": {"key": "ml", "name": "Melon", "version": "2.0.2", "audio": "catalog", "status": "implemented"},
    "genie-music": {"key": "gn", "name": "Genie", "version": "2.0.2", "audio": "catalog", "status": "implemented"},
    "amazon": {"key": "am", "name": "Amazon Music", "version": "2.3.14", "audio": "session", "status": "implemented"},
    "deezer": {"key": "dz", "name": "Deezer", "version": "1.3.7", "audio": "session", "status": "implemented"},
    "qobuz-web": {"key": "qb", "name": "Qobuz", "version": "1.2.23", "audio": "session", "status": "implemented"},
    "tidal-web": {"key": "td", "name": "Tidal", "version": "1.2.9", "audio": "session", "status": "implemented"},
}

# Reef's own sources, not from the registry (Monochrome, the Navidrome library).
NATIVE_KEYS = ("mc", "nd")
KEYS = ("yt", *NATIVE_KEYS, *(p["key"] for p in PLAN.values() if p["key"] != "yt"))
