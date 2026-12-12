"""Melon (www.melon.com) as a catalog: song search and song pages, metadata only; audio comes from matching.

Search: `GET /search/song/index.htm?q=` — rows inside `<form id="frm_defaultList">`; an empty result shows
`<div class="section_no_data">`. Song: `GET /song/detail.htm?songId=<id>` — JSON-LD MusicRecording (its `@id`/`url`
point at an album URL carrying the song id, so identity comes from `sameAs` / og:url) plus `<div class="section_info">`.
Neither page lists a length. Covers live on cdnimg.melon.co.kr. Parser contracts follow Mornye's melon-music 2.0.2
(Apache-2.0); see sources/korean_catalog.py.
"""
import re
from urllib.parse import quote

from . import korean_catalog as kc

BASE = "https://www.melon.com"
_HIDDEN = ("none",)  # Melon's screen-reader labels: <strong class="none">곡명</strong>

_ROW = re.compile(r"<tr\b[^>]*>[\s\S]*?</tr>", re.I)
_ROW_ID = [re.compile(r"data-song-no=[\"'](\d+)[\"']", re.I),
           re.compile(r"goSongDetail\(\s*[\"']?(\d+)", re.I),
           re.compile(r"playSong\(\s*[\"']?\d+[\"']?\s*,\s*[\"']?(\d+)", re.I)]
# Melon's hrefs are javascript: calls with quoted arguments, so they're matched with [^>]*, not [^"']*.
_TITLE = [re.compile(r"<a\b[^>]*\bhref=[\"']javascript:[^>]*?playSong\([^>]*>([\s\S]*?)</a>", re.I)]
_ARTIST_LINK = re.compile(r"<a\b[^>]*\bhref=[\"'][^>]*?(?:goArtistDetail\(\s*[\"']?|/artist/(?:detail|timeline)\.htm\?"
                          r"artistId=)(\d+)[^>]*>([\s\S]*?)</a>", re.I)
_ALBUM = [re.compile(r"<a\b[^>]*\bhref=[\"'][^>]*?(?:goAlbumDetail\(|/album/detail\.htm\?albumId=)[^>]*>([\s\S]*?)</a>",
                     re.I)]
_IMG = [re.compile(r"<img\b[^>]*\bsrc=[\"']([^\"']*cdnimg\.melon\.co\.kr[^\"']*)[\"']", re.I)]
_SONG_ID = re.compile(r"[?&]songId=(\d+)(?:[&#]|$)", re.I)


def _artists(fragment):
    """Names of the artist links, one per artist id (Melon repeats each link in a hidden overflow span)."""
    names, ids = [], set()
    for m in _ARTIST_LINK.finditer(fragment or ""):
        name = kc.text(m.group(2), _HIDDEN)
        if name and m.group(1) not in ids:
            ids.add(m.group(1))
            names.append(name)
    return kc.join_unique(names)


def _detail_value(fragment, label):
    m = re.search(r"<dt\b[^>]*>\s*%s\s*</dt>\s*<dd\b[^>]*>([\s\S]*?)</dd>" % label, fragment, re.I)
    return kc.text(m.group(1), _HIDDEN) if m else ""


class MelonCatalog(kc.KoreanCatalog):
    key = "ml"
    name = "Melon"
    flag = "melon_music"
    HOSTS = ("www.melon.com",)
    ART_HOSTS = ("cdnimg.melon.co.kr",)

    def search_url(self, q):
        return f"{BASE}/search/song/index.htm?q={quote(q, safe='')}"

    def detail_url(self, native_id):
        return f"{BASE}/song/detail.htm?songId={native_id}"

    def normalize_art(self, url):
        return re.sub(r"/melon/resize/.*$", "", url, flags=re.I)  # the original (500 px) image, not a resize

    def parse_search(self, page):
        m = re.search(r"<form\b[^>]*id=[\"']frm_defaultList[\"'][^>]*>([\s\S]*?)</form>", page, re.I)
        if not m:
            return [] if re.search(r"<div\b[^>]*class=[\"'][^\"']*\bsection_no_data\b", page, re.I) else None
        out = []
        for row in _ROW.findall(m.group(1)):
            native = kc.first(row, _ROW_ID)
            title = kc.first(row, _TITLE, _HIDDEN)
            artist = _artists(row)
            if not native or not title or not artist:
                continue
            out.append({
                "id": native,
                "title": title,
                "artist": artist,
                "album": kc.first(row, _ALBUM, _HIDDEN),
                "duration": None,
                "art": self.art_url(kc.first(row, _IMG)),
                "isrc": "",
                "explicit": None,
            })
        return out

    def parse_detail(self, page, native_id):
        ld = kc.structured(page, "MusicRecording")
        seen = [m.group(1) for u in kc.ld_urls(ld.get("sameAs"), kc.meta(page, "og:url")) if (m := _SONG_ID.search(u))]
        if any(s != native_id for s in seen):
            raise kc.CatalogError("mismatch", f"{self.name} answered another song for {native_id}")
        info = kc.element(page, "div", "section_info")
        title = kc.ld_text(ld.get("name")) or kc.text(kc.element(info, "div", "song_name"), _HIDDEN)
        artist = _artists(kc.element(info, "div", "artist"))
        if not info or not title or not artist:
            raise kc.CatalogError("unrecognized", f"{self.name} song page had no title/artist (blocked or changed page)")
        album = ld.get("inAlbum") if isinstance(ld.get("inAlbum"), dict) else {}
        image = ld.get("image") if isinstance(ld.get("image"), str) else ""
        return {
            "id": native_id,
            "title": title,
            "artist": artist,
            "album": kc.ld_text(album.get("name")) or _detail_value(info, "앨범"),
            "duration": kc.seconds(ld.get("duration") if isinstance(ld.get("duration"), str) else ""),
            "art": self.art_url(image) or self.art_url(kc.meta(page, "og:image")),
            "isrc": kc.isrc(ld.get("isrcCode") if isinstance(ld.get("isrcCode"), str) else ""),
            "explicit": None,
        }


SOURCE = MelonCatalog()
