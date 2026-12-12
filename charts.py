"""Charts: Spotify's Top 50 of the chosen country (`charts_country`, ZZ = global), played as YouTube audio. Home's
"Spotify charts" shelf and `GET /api/charts`; everything is read from what spotify_home.py's worker stored, so nothing
here asks the network."""
import re

import settings
import spotify_home

COUNTRY = re.compile(r"^[A-Z]{2}$")
HOME_ITEMS = 10
SECTION = "Top 50"


def country():
    """The chosen charts country (setting, else REEF_CHARTS_COUNTRY), ZZ = global."""
    return settings.get("charts_country")


def valid(code):
    return isinstance(code, str) and bool(COUNTRY.match(code))


def countries():
    """The countries Spotify has a Top 50 for."""
    return sorted(spotify_home.CHARTS)


def get(code):
    """{country, name, countries, generated_at, source, sections}: the Top 50 as stored, `stale` and without a section
    while the worker still has to read it or link its first songs. A country without a chart gets the global one."""
    code = spotify_home.chart_country(code)
    name, pid = spotify_home.CHARTS[code]
    if code != spotify_home.chart_country(country()):
        spotify_home.want(code)
    items = spotify_home.tracks(pid)
    doc = {"country": code, "name": name, "countries": countries(), "source": "spotify", "sections": []}
    if items:
        doc["sections"].append({"title": SECTION, "kind": "tracks", "playlist_id": pid, "items": items})
    else:
        doc["stale"] = True
    return doc


def home_shelf():
    """Home's shelf: {country, name, section, playlist_id, items} with the top HOME_ITEMS songs, else None."""
    code = spotify_home.chart_country(country())
    name, pid = spotify_home.CHARTS[code]
    items = spotify_home.tracks(pid, HOME_ITEMS)
    if not items:
        return None
    return {"country": code, "name": name, "section": SECTION, "playlist_id": pid, "items": items}
