"""Home's "moods & genres" tiles and their pages: Spotify's editorial playlists (spotify_home.CATEGORIES), played as
YouTube audio. Read from what is stored, never from the network. A category shows once one of its playlists has a song
to play; with none (Spotify off, or never reached) there are no tiles, not searches standing in for them."""
import spotify_home


def load():
    """[{label, color, query, ids, params, art}]: `params` opens the page, `art` is its first playlist's cover."""
    return [{"label": c["title"], "color": c["color"], "query": c["title"], "ids": [], "params": c["params"],
             "art": c["art"]} for c in spotify_home.categories()]


def sections():
    """[{title, items: [{title, params, color, art}]}], moods first (`GET /api/moods`)."""
    found = spotify_home.categories()
    out = []
    for title in (spotify_home.MOODS, spotify_home.GENRES):
        items = [{k: c[k] for k in ("title", "params", "color", "art")} for c in found if c["section"] == title]
        if items:
            out.append({"title": title, "items": items})
    return out


def page(params):
    """{title, playlists, source} of one mood or genre (`GET /api/mood`), None for `params` Reef doesn't know."""
    title = next((c[1] for c in spotify_home.CATEGORIES if c[0] == params), None)
    if title is None:
        return None
    lists = next((c["playlists"] for c in spotify_home.categories() if c["params"] == params), [])
    return {"title": title, "playlists": lists, "source": "spotify"}
