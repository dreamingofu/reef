"""Bugs (music.bugs.co.kr) as a catalog: track search and song pages, metadata only; audio comes from matching.

Search: `GET /search/track?q=` — rows of `<table class="list trackList">`, an empty result shows `noResultGuide`.
Song: `GET /track/<id>` — JSON-LD MusicRecording plus the info table (아티스트 / 앨범 / 재생 시간 / ISRC).
Covers live on image.bugsm.co.kr in size folders (/album/images/<50..1200>/...). Parser contracts follow Mornye's
bugs-music 2.0.2 (Apache-2.0); see sources/korean_catalog.py.
"""
import re
from urllib.parse import quote

from . import korean_catalog as kc

BASE = "https://music.bugs.co.kr"

_ROW = re.compile(r"<tr\b[^>]*>[\s\S]*?</tr>", re.I)
_ROW_ID = [re.compile(r"<tr\b[^>]*\btrackId=[\"'](\d+)[\"']", re.I),
           re.compile(r"href=[\"'][^\"']*/track/(\d+)[^\"']*[\"']", re.I),
           re.compile(r"\bbugs\.music\.listen\('(\d+)'", re.I)]
_TITLE = [re.compile(r"<p\b[^>]*class=[\"'][^\"']*\btitle\b[^\"']*[\"'][^>]*>[\s\S]*?<a\b[^>]*>([\s\S]*?)</a>", re.I),
          re.compile(r"<a\b[^>]*class=[\"'][^\"']*\btitle\b[^\"']*[\"'][^>]*>([\s\S]*?)</a>", re.I)]
_ARTIST_CELL = re.compile(r"<p\b[^>]*class=[\"'][^\"']*\bartist\b[^\"']*[\"'][^>]*>([\s\S]*?)</p>", re.I)
_ARTIST_LINK = re.compile(r"<a\b[^>]*href=[\"'][^\"']*/artist/\d+[^\"']*[\"'][^>]*>([\s\S]*?)</a>", re.I)
_ALBUM = [re.compile(r"<a\b[^>]*class=[\"'][^\"']*\balbum\b[^\"']*[\"'][^>]*>([\s\S]*?)</a>", re.I)]
_THUMB = [re.compile(r"<a\b[^>]*class=[\"'][^\"']*\bthumbnail\b[^\"']*[\"'][^>]*>[\s\S]*?<img\b[^>]*\b(?:data-original|src)"
                     r"=[\"']([^\"']+)[\"']", re.I)]
_ADULT = re.compile(r"\badult_yn=[\"']Y[\"']", re.I)
_TRACK_URL = re.compile(r"^https?://(?:music|m)\.bugs\.co\.kr/track/(\d+)(?:[/?#]|$)", re.I)
_SIZE = re.compile(r"/album/images/\d+/", re.I)


def _cell(page, label):
    m = re.search(r"<th\b[^>]*>\s*%s\s*</th>\s*<td\b[^>]*>([\s\S]*?)</td>" % label, page, re.I)
    return m.group(1) if m else ""


def _artists(fragment):
    return kc.join_unique(kc.text(m.group(1)) for m in _ARTIST_LINK.finditer(fragment or ""))


class BugsCatalog(kc.KoreanCatalog):
    key = "bg"
    name = "Bugs"
    flag = "bugs_music"
    HOSTS = ("music.bugs.co.kr",)
    ART_HOSTS = ("image.bugsm.co.kr",)

    def search_url(self, q):
        return f"{BASE}/search/track?q={quote(q, safe='')}"

    def detail_url(self, native_id):
        return f"{BASE}/track/{native_id}"

    def normalize_art(self, url):
        return _SIZE.sub("/album/images/500/", url)

    def sized_art(self, url, size):
        return _SIZE.sub("/album/images/1000/", url) if size and size > 500 else url

    def parse_search(self, page):
        m = re.search(r"<table\b[^>]*class=[\"'][^\"']*\btrackList\b[^\"']*[\"'][^>]*>([\s\S]*?)</table>", page, re.I)
        if not m:
            return [] if re.search(r"class=[\"'][^\"']*\bnoResultGuide\b", page, re.I) else None
        out = []
        for row in _ROW.findall(m.group(1)):
            native = kc.first(row, _ROW_ID)
            title = kc.first(row, _TITLE)
            if not native or not title:
                continue
            cell = _ARTIST_CELL.search(row)
            out.append({
                "id": native,
                "title": title,
                "artist": (_artists(cell.group(1)) or kc.text(cell.group(1))) if cell else "",
                "album": kc.first(row, _ALBUM),
                "duration": None,  # the result list has no lengths; the song page does
                "art": self.art_url(kc.first(row, _THUMB)),
                "isrc": "",
                "explicit": bool(_ADULT.search(row)),
            })
        return out

    def parse_detail(self, page, native_id):
        ld = kc.structured(page, "MusicRecording")
        seen = [m.group(1) for u in kc.ld_urls(ld.get("url"), ld.get("@id"), ld.get("sameAs"), kc.meta(page, "og:url"))
                if (m := _TRACK_URL.match(u))]
        if any(s != native_id for s in seen):
            raise kc.CatalogError("mismatch", f"{self.name} answered another song for {native_id}")
        title = kc.ld_text(ld.get("name")) or kc.first(page, [re.compile(
            r"<header\b[^>]*class=[\"'][^\"']*\bpgTitle\b[^\"']*[\"'][^>]*>[\s\S]*?<h1\b[^>]*>([\s\S]*?)</h1>", re.I)])
        artist = _artists(_cell(page, "아티스트")) or kc.ld_names(ld.get("byArtist"))
        if not title or not artist:
            raise kc.CatalogError("unrecognized", f"{self.name} song page had no title/artist (blocked or changed page)")
        album = ld.get("inAlbum") if isinstance(ld.get("inAlbum"), dict) else {}
        duration = kc.seconds(ld.get("duration") if isinstance(ld.get("duration"), str) else "")
        return {
            "id": native_id,
            "title": title,
            "artist": artist,
            "album": kc.ld_text(album.get("name")) or kc.text(_cell(page, "앨범")),
            "duration": duration or kc.seconds(kc.text(_cell(page, r"재생\s*시간"))),
            "art": self.art_url(ld.get("image") if isinstance(ld.get("image"), str) else "")
            or self.art_url(kc.meta(page, "og:image")),
            "isrc": kc.isrc(kc.text(_cell(page, "ISRC"))),
            "explicit": None,
        }


SOURCE = BugsCatalog()
