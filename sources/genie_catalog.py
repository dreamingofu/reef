"""Genie (www.genie.co.kr) as a catalog: song search and song pages, metadata only; audio comes from matching.

Search: `GET /search/searchMain?query=` — the first `<table class="list-wrap">` holds the songs (`<tr songid=...>`);
an empty result says so in `<div class="search_keyword">`. Song: `GET /detail/songInfo?xgnm=<id>` — `<div
class="song-main-infos">` with `<h2 class="name">` and `info-data` rows keyed by label images (txt_5 artist, txt_6
album, txt_8 length); `var iSnsSeq` names the song the page is about. Covers live on image.genie.co.kr. Parser contracts
follow Mornye's genie-music 2.0.2 (Apache-2.0); see sources/korean_catalog.py.
"""
import re
from urllib.parse import quote

from . import korean_catalog as kc

BASE = "https://www.genie.co.kr"
_HIDDEN = ("icon", "hide", "blind", "badge")  # TITLE / 19 badges and screen-reader text inside links

_ROW = re.compile(r"<tr\b[^>]*>[\s\S]*?</tr>", re.I)
_ROW_ID = [re.compile(r"<tr\b[^>]*\bsongid=[\"'](\d+)[\"']", re.I),
           re.compile(r"href=[\"'][^\"']*songInfo[^\"']*[?&]xgnm=(\d+)", re.I),
           re.compile(r"fnViewSongInfo\(\s*[\"']?(\d+)", re.I)]
_TITLE = [re.compile(r"<a\b[^>]*class=[\"'][^\"']*\btitle\b[^\"']*[\"'][^>]*>([\s\S]*?)</a>", re.I)]
_ARTIST = [re.compile(r"<a\b[^>]*class=[\"'][^\"']*\bartist\b[^\"']*[\"'][^>]*>([\s\S]*?)</a>", re.I)]
_ALBUM = [re.compile(r"<a\b[^>]*class=[\"'][^\"']*\balbumtitle\b[^\"']*[\"'][^>]*>([\s\S]*?)</a>", re.I)]
# Cover images, not the site's own buttons and placeholders under /imageg/.
_IMG = [re.compile(r"<img\b[^>]*\bsrc=[\"']((?![^\"']*/imageg/)[^\"']*image\.genie\.co\.kr/[^\"']*)[\"']", re.I)]
_ISRC = re.compile(r"\bISRC\b[^A-Z0-9]{0,30}([A-Z]{2}[A-Z0-9]{3}\d{7})", re.I)
_IDENTITY = re.compile(r"\bvar\s+iSnsSeq\s*=\s*[\"']?(\d+)", re.I)


def _info(fragment, number):
    """The value of the info-data row whose label image is txt_<number>.png."""
    m = re.search(r"txt_%d\.png[^>]*>[\s\S]{0,200}?<span\b[^>]*class=[\"']value[\"'][^>]*>([\s\S]*?)</span>\s*"
                  r"(?:</li>|<li\b)" % number, fragment, re.I)
    return kc.text(m.group(1), _HIDDEN) if m else ""


class GenieCatalog(kc.KoreanCatalog):
    key = "gn"
    name = "Genie"
    flag = "genie_music"
    HOSTS = ("www.genie.co.kr",)
    ART_HOSTS = ("image.genie.co.kr",)

    def search_url(self, q):
        return f"{BASE}/search/searchMain?query={quote(q, safe='')}"

    def detail_url(self, native_id):
        return f"{BASE}/detail/songInfo?xgnm={native_id}"

    def normalize_art(self, url):
        # Drop the resize transform (/dims/resize/...) and ask for the 600 px original.
        url = re.sub(r"/dims/.*$", "", url, flags=re.I)
        return re.sub(r"_\d+x\d+(\.\w+)$", r"_600x600\1", url)

    def parse_search(self, page):
        m = re.search(r"<table\b[^>]*class=[\"'][^\"']*\blist-wrap\b[^\"']*[\"'][^>]*>([\s\S]*?)</table>", page, re.I)
        if not m:
            empty = kc.element(page, "div", "search_keyword")
            return [] if "검색 결과가 없습니다" in kc.text(empty) else None
        out = []
        for row in _ROW.findall(m.group(1)):
            native = kc.first(row, _ROW_ID)
            title = kc.first(row, _TITLE, _HIDDEN)
            artist = kc.first(row, _ARTIST, _HIDDEN)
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
        m = _IDENTITY.search(page)
        if m and m.group(1) != native_id:
            raise kc.CatalogError("mismatch", f"{self.name} answered another song for {native_id}")
        start = re.search(r"<div\b[^>]*class=[\"'][^\"']*\bsong-main-infos\b", page, re.I)
        if not start:
            raise kc.CatalogError("unrecognized", f"{self.name} song page had no song details (blocked or changed page)")
        end = page.find("<!-- E. info-zone", start.start())
        main = page[start.start():end if end > 0 else start.start() + 20000]
        title = kc.first(main, [re.compile(r"<h2\b[^>]*class=[\"'][^\"']*\bname\b[^\"']*[\"'][^>]*>([\s\S]*?)</h2>",
                                           re.I)], _HIDDEN)
        artist = _info(main, 5)
        if not title or not artist:
            raise kc.CatalogError("unrecognized", f"{self.name} song page had no title/artist (blocked or changed page)")
        return {
            "id": native_id,
            "title": title,
            "artist": artist,
            "album": _info(main, 6),
            "duration": kc.seconds(_info(main, 8)),
            "art": self.art_url(kc.first(main, _IMG)) or self.art_url(kc.meta(page, "og:image")),
            "isrc": kc.isrc(kc.first(main, [_ISRC])),
            "explicit": None,
        }


SOURCE = GenieCatalog()
