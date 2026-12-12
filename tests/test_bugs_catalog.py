"""Bugs catalog source (sources/bugs_catalog.py) against real music.bugs.co.kr pages.

The fixtures are trimmed copies of pages fetched on 2026-10-22 (search "아이유 좋은 날", a search with no result,
and /track/2150694): whitespace-only lines dropped, otherwise verbatim.
"""
import pytest
import requests

from sources import korean_catalog as kc
from sources.bugs_catalog import BugsCatalog
from test_korean_catalog import FakeResponse, enable, wired

BUGS_SEARCH = r'''<html><body><table class="list trackList ">
<tbody>
<tr albumId="249930" artistId="80049126" mvId="80676" trackId="2150694" multiArtist="N" rowType="track" >
<input type="hidden" name="_isStream" value="2150694" />
<input type="hidden" name="_isDown" value="2150694" />
<td class="check"><input type="checkbox" value="2150694" name="check" disc_id="1" title="좋은 날" buyMinQuality="T"></td>
<td>
<a href="https://music.bugs.co.kr/album/249930?wl_ref=list_tr_07_search" class="thumbnail"
onclick="bugsSearchLog.setTrackListAction($(this),'info','album');
">
<span class="mask"></span>
<img src="https://image.bugsm.co.kr/album/images/50/2499/249930.jpg?version=20211216015917" onerror="bugs.utils.imgError(this);" alt="Real 대표이미지">
</a>
</td>
<td >
<a href="https://music.bugs.co.kr/track/2150694?wl_ref=list_tr_08_search" class="trackInfo"
onclick="bugsSearchLog.setTrackListAction($(this),'info','track');
">곡정보</a>
</td>
<th scope="row">
<p class="title" adult_yn="N">
<a href="javascript:;" adultCheckVal="1"
onclick="bugs.wiselog.area('list_tr_09_search');bugs.music.listen('2150694',true);
bugsSearchLog.setTrackListAction($(this),'play','track');
"
title="좋은 날" aria-label="새창">좋은 날</a>
</p>
</th>
<td class="left">
<p class="artist">
<a href="https://music.bugs.co.kr/artist/80049126?wl_ref=list_tr_10_search" title="아이유(IU)"
onclick="bugsSearchLog.setTrackListAction($(this),'info','artist');
">아이유(IU)</a>
</p>
</td>
<td class="left" >
<a href="https://music.bugs.co.kr/album/249930?wl_ref=list_tr_11_search" class="album" title="Real"
onclick=" bugsSearchLog.setTrackListAction($(this),'info','album');
">Real</a>
</td>
<td>
<a href="javascript:;" adultCheckVal="1"
onclick="bugs.wiselog.area('list_tr_12_search');bugs.music.listen('2150694',true);
bugsSearchLog.setTrackListAction($(this),'play','track');
"
class="btn play" aria-label="새창">듣기</a>
</td>
<td>
<a href="javascript:;" adultCheckVal="1"
onclick="bugs.wiselog.area('list_tr_13_search');bugs.music.listen('2150694');
bugsSearchLog.setTrackListAction($(this),'playlist','track');
"
class="btn addPlaylist" aria-label="새창">재생목록에 추가</a>
</td>
<td>
<a href="javascript:;" onclick="bugs.wiselog.area('list_tr_14_search');bugs.music.addTrackToMyAlbum(this,'2150694');
bugsSearchLog.setTrackListAction($(this),'my_album','track');
"
track_title="좋은 날" class="btn addAlbum">내 앨범에 담기</a>
</td>
<td>
<a href="javascript:;" adultCheckVal="1" onclick="bugs.wiselog.area('list_tr_15_search');bugs.layermenu.down(this,'2150694','true','true','44.1','false','', null );
bugsSearchLog.setTrackListAction($(this),'down','track');
"
class="btn download flac" aria-label="새창"><em class="flac">flac </em>다운로드</a>
</td>
<td>
<a href="javascript:;" onclick="bugs.wiselog.area('list_tr_16_search');
bugs.layermenu.mv(this,2150694, 80676, 'Y', 'N', 'N', 'Y', 102150694, 'N','', 'Y', '');
"
class="btn viewMV" aria-label="새창">영상 재생</a>
</td>
<td>
<a href="javascript:;"
onclick="bugs.wiselog.area('list_tr_17_search');
bugs.layermenu.trackMoreAction(this,'2150694','0','249930','bugs.music.listenRadioFromSeed(\'2150694\',\'track\');','N', 'Y', '_search');
"
track_title="좋은 날"
artist_id="80049126"
artist_disp_nm="아이유(IU)"
layerPositionTarget="td"
layer_type="DEFAULT"
class="btnActions">기타 기능</a>
</td>
</tr>
<tr albumId="249930" artistId="80049126" mvId="0" trackId="2150698" multiArtist="N" rowType="track" >
<input type="hidden" name="_isStream" value="2150698" />
<input type="hidden" name="_isDown" value="2150698" />
<td class="check"><input type="checkbox" value="2150698" name="check" disc_id="1" title="좋은 날 (inst.)" buyMinQuality="T"></td>
<td>
<a href="https://music.bugs.co.kr/album/249930?wl_ref=list_tr_07_search" class="thumbnail"
onclick="bugsSearchLog.setTrackListAction($(this),'info','album');
">
<span class="mask"></span>
<img src="https://image.bugsm.co.kr/album/images/50/2499/249930.jpg?version=20211216015917" onerror="bugs.utils.imgError(this);" alt="Real 대표이미지">
</a>
</td>
<td >
<a href="https://music.bugs.co.kr/track/2150698?wl_ref=list_tr_08_search" class="trackInfo"
onclick="bugsSearchLog.setTrackListAction($(this),'info','track');
">곡정보</a>
</td>
<th scope="row">
<p class="title" adult_yn="N">
<a href="javascript:;" adultCheckVal="1"
onclick="bugs.wiselog.area('list_tr_09_search');bugs.music.listen('2150698',true);
bugsSearchLog.setTrackListAction($(this),'play','track');
"
title="좋은 날 (inst.)" aria-label="새창">좋은 날 (inst.)</a>
</p>
</th>
<td class="left">
<p class="artist">
<a href="https://music.bugs.co.kr/artist/80049126?wl_ref=list_tr_10_search" title="아이유(IU)"
onclick="bugsSearchLog.setTrackListAction($(this),'info','artist');
">아이유(IU)</a>
</p>
</td>
<td class="left" >
<a href="https://music.bugs.co.kr/album/249930?wl_ref=list_tr_11_search" class="album" title="Real"
onclick=" bugsSearchLog.setTrackListAction($(this),'info','album');
">Real</a>
</td>
<td>
<a href="javascript:;" adultCheckVal="1"
onclick="bugs.wiselog.area('list_tr_12_search');bugs.music.listen('2150698',true);
bugsSearchLog.setTrackListAction($(this),'play','track');
"
class="btn play" aria-label="새창">듣기</a>
</td>
<td>
<a href="javascript:;" adultCheckVal="1"
onclick="bugs.wiselog.area('list_tr_13_search');bugs.music.listen('2150698');
bugsSearchLog.setTrackListAction($(this),'playlist','track');
"
class="btn addPlaylist" aria-label="새창">재생목록에 추가</a>
</td>
<td>
<a href="javascript:;" onclick="bugs.wiselog.area('list_tr_14_search');bugs.music.addTrackToMyAlbum(this,'2150698');
bugsSearchLog.setTrackListAction($(this),'my_album','track');
"
track_title="좋은 날 (inst.)" class="btn addAlbum">내 앨범에 담기</a>
</td>
<td>
<a href="javascript:;" adultCheckVal="1" onclick="bugs.wiselog.area('list_tr_15_search');bugs.layermenu.down(this,'2150698','true','true','44.1','false','', null );
bugsSearchLog.setTrackListAction($(this),'down','track');
"
class="btn download flac" aria-label="새창"><em class="flac">flac </em>다운로드</a>
</td>
<td>
<span class="btn viewMV">영상 재생 불가</span>
</td>
<td>
<a href="javascript:;"
onclick="bugs.wiselog.area('list_tr_17_search');
bugs.layermenu.trackMoreAction(this,'2150698','0','249930','bugs.music.listenRadioFromSeed(\'2150698\',\'track\');','N', 'Y', '_search');
"
track_title="좋은 날 (inst.)"
artist_id="80049126"
artist_disp_nm="아이유(IU)"
layerPositionTarget="td"
layer_type="DEFAULT"
class="btnActions">기타 기능</a>
</td>
</tr>
</tbody></table></body></html>'''

BUGS_EMPTY = r'''<html><body><section><ul class="noResultGuide">
                <li>검색 결과가 없습니다.</li>
				<li>모든 단어의 철자가 정확한지 확인해 보세요.</li>
				<li>두 단어 이상일 경우 띄어쓰기를 확인하거나 단어 수를 줄여보세요.</li>
				<li>아직 발매되지 않은 곡/앨범을 검색했을 수 있습니다.</li>
			</ul></section></body></html>'''

BUGS_TRACK = r'''<html><head><meta property="og:title" content="좋은 날 / 아이유(IU)"/>
<meta property="og:url" content="https://music.bugs.co.kr/track/2150694"/>
<meta property="og:image" content="https://image.bugsm.co.kr/album/images/1200/2499/249930.jpg" />
<script type="application/ld+json">
{
	"@context": "https://schema.org",
	"@type": "MusicRecording",
	"url": [
			"https://music.bugs.co.kr/track/2150694",
			"android-app://com.neowiz.android.bugs/bugs3/app/tracks/2150694?miniplay=Y"
	],
	"image": "https://image.bugsm.co.kr/album/images/1200/2499/249930.jpg",
	"byArtist": {
		"@type": "MusicGroup",
		"name": "아이유(IU)"
	},
	"inAlbum": {
		"@type": "MusicAlbum",
		"name": "Real",
		"url": "https://music.bugs.co.kr/album/249930"
	},
	"duration": "PT3M53S",
	"datePublished": "2010-12-09",
	"name": "좋은 날",
	"sameAs": "https://music.bugs.co.kr/track/2150694",
	"potentialAction": {
		"@type": "ListenAction",
		"target": [
					"https://music.bugs.co.kr/track/2150694",
					"android-app://com.neowiz.android.bugs/bugs3/app/tracks/2150694?miniplay=Y"
		],
		"expectsAcceptanceOf": {
			"@type": "Offer",
			"eligibleRegion": {
				"@type": "Country",
				"name": "KR"
			}
		}
	}
}
</script></head><body><table class="info"><tr>
							<th scope="row">아티스트</th>
							<td>
										<a	href="https://music.bugs.co.kr/artist/80049126?wl_ref=S_tr_01_02">
											아이유(IU)
										</a>
							</td>
						</tr><tr>
								<th scope="row">앨범</th>
								<td><a href="https://music.bugs.co.kr/album/249930?wl_ref=S_tr_01_04">Real</a></td>
							</tr><tr>
							<th scope="row">재생 시간</th>
							<td><time datetime="03:53">03:53</time></td>
						</tr><tr>
							<th scope="row">고음질</th>
							<td>FLAC 16bit</td>
						</tr></table></body></html>'''


def test_search_parses_real_rows(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=BUGS_SEARCH))
    rows = src.search("아이유 좋은 날", 10)
    assert rows == [
        {"id": "bg:2150694", "title": "좋은 날", "channel": "아이유(IU)", "duration": None,
         "thumb": "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg",
         "art": "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg", "source": "bg", "album": "Real",
         "explicit": False},
        {"id": "bg:2150698", "title": "좋은 날 (inst.)", "channel": "아이유(IU)", "duration": None,
         "thumb": "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg",
         "art": "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg", "source": "bg", "album": "Real",
         "explicit": False},
    ]
    assert src.search("아이유 좋은 날", 1) == rows[:1]


def test_search_with_no_result_is_empty_not_an_error(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=BUGS_EMPTY))
    assert src.search("qzxjvkwqpzzt9081lmnq", 10) == []


@pytest.mark.parametrize("page", [
    "<html><body><form action='https://secure.bugs.co.kr/login'>로그인이 필요합니다</form></body></html>",
    "<html><body><h1>Access Denied</h1></body></html>",
    "",
])
def test_search_on_a_blocked_or_unknown_page_is_an_error(monkeypatch, page):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=page))
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 10)
    assert e.value.kind == "unrecognized"


def test_search_skips_rows_without_id_or_title_and_dedupes(monkeypatch):
    row = BUGS_SEARCH.split("<tbody>")[1].split("</tr>")[0] + "</tr>"
    page = ('<table class="list trackList"><tr><th>곡</th></tr>' + row + row
            + '<tr trackId="9"><td><p class="title"><a></a></p></td></tr></table>')
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=page))
    assert [t["id"] for t in src.search("iu", 10)] == ["bg:2150694"]


def test_search_row_variants(monkeypatch):
    """Attribute order, an adult row, entity-encoded names, several artists and a cover off the CDN."""
    page = ('<table class="trackList list"><tr rowType="track" trackId="31"><td><a class="thumbnail" href="#">'
            '<img src="https://cdn.evil.example/album/images/50/1/31.jpg"></a></td>'
            '<th><p adult_yn="Y" class="title"><a href="javascript:;">Tom &amp; Jerry&#39;s 노래 &lt;Live&gt;</a></p></th>'
            '<td><p class="artist"><a href="https://music.bugs.co.kr/artist/1">A&amp;B</a>, '
            '<a href="https://music.bugs.co.kr/artist/2">씨</a><a href="https://music.bugs.co.kr/artist/1">A&amp;B</a>'
            '</p></td><td><a class="album" href="https://music.bugs.co.kr/album/5">앨범 &quot;X&quot;</a></td></tr></table>')
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=page))
    [t] = src.search("x", 10)
    assert t["id"] == "bg:31" and t["title"] == "Tom & Jerry's 노래 <Live>" and t["channel"] == "A&B, 씨"
    assert t["album"] == '앨범 "X"' and t["explicit"] is True and t["art"] == "" and t["thumb"] == ""


def test_cold_info_reads_the_song_page(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=BUGS_TRACK))
    assert src.info("2150694") == {"title": "좋은 날", "artist": "아이유(IU)", "album": "Real", "duration": 233,
                                   "art": "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg", "isrc": None}
    assert src._session.calls[0][0] == "https://music.bugs.co.kr/track/2150694"
    src.info("2150694")
    assert len(src._session.calls) == 1  # cached


def test_info_after_a_restart_fetches_again(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=BUGS_TRACK), FakeResponse(body=BUGS_TRACK))
    src.info("2150694")
    src.clear()
    assert src.info("2150694")["title"] == "좋은 날"
    assert len(src._session.calls) == 2


def test_search_then_info_keeps_the_explicit_flag_and_gains_the_length(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=BUGS_SEARCH), FakeResponse(body=BUGS_TRACK))
    src.search("아이유 좋은 날", 10)
    assert src.info("2150694")["duration"] == 233
    assert src._tracks.get("2150694")["explicit"] is False


def test_song_page_for_another_song_is_refused(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=BUGS_TRACK))
    with pytest.raises(kc.CatalogError) as e:
        src.info("2150695")
    assert e.value.kind == "mismatch"


def test_song_page_without_json_ld_uses_the_info_table(monkeypatch):
    page = BUGS_TRACK.split('<script type="application/ld+json">')[0] \
        + '<header class="pgTitle"><h1>좋은 날</h1></header>' + BUGS_TRACK.split("</script>")[1]
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=page))
    assert src.info("2150694") == {"title": "좋은 날", "artist": "아이유(IU)", "album": "Real", "duration": 233,
                                   "art": "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg", "isrc": None}


def test_song_page_isrc_cell(monkeypatch):
    page = BUGS_TRACK.replace("</table>", "<tr><th scope=\"row\">ISRC</th><td>krb201000412</td></tr></table>")
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=page))
    assert src.info("2150694")["isrc"] == "KRB201000412"


def test_song_page_without_title_or_artist_is_an_error(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body="<html><body><p>점검 중입니다</p></body></html>"))
    with pytest.raises(kc.CatalogError) as e:
        src.info("2150694")
    assert e.value.kind == "unrecognized"


def test_info_falls_back_to_the_search_row_when_the_song_page_fails(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=BUGS_SEARCH), requests.ConnectionError("x"),
                requests.ConnectionError("x"))
    src.search("아이유 좋은 날", 10)
    assert src.info("2150694") == {"title": "좋은 날", "artist": "아이유(IU)", "album": "Real", "duration": None,
                                   "art": "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg", "isrc": None}


def test_info_for_an_unseen_song_raises_when_the_page_fails(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(503), FakeResponse(503))
    with pytest.raises(kc.CatalogError) as e:
        src.info("2150694", {"title": "좋은 날", "artist": "아이유"})
    assert e.value.kind == "http"


def test_art_from_search_needs_no_request_and_scales_up(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=BUGS_SEARCH))
    src.search("아이유 좋은 날", 10)
    assert src.art("2150694", 300) == ("redirect", "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg")
    assert src.art("2150694", 1200) == ("redirect", "https://image.bugsm.co.kr/album/images/1000/2499/249930.jpg")
    assert len(src._session.calls) == 1


def test_cold_art_reads_the_song_page(monkeypatch):
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=BUGS_TRACK))
    assert src.art("2150694", 300) == ("redirect", "https://image.bugsm.co.kr/album/images/500/2499/249930.jpg")


def test_art_is_none_when_the_page_has_only_foreign_images(monkeypatch):
    page = BUGS_TRACK.replace("https://image.bugsm.co.kr", "https://images.example.com")
    src = wired(monkeypatch, BugsCatalog, FakeResponse(body=page))
    assert src.art("2150694", 300) is None


@pytest.mark.live
def test_live_public_search_and_song_page(monkeypatch):
    """One real search and one real song page (run with -m live). A refusal is reported, never passed."""
    src = BugsCatalog()
    enable(monkeypatch, src)
    rows = src.search("아이유 좋은 날", 5)
    assert rows and all(t["id"].startswith("bg:") and t["title"] for t in rows)
    info = src.info(rows[0]["id"].split(":", 1)[1])
    assert info["title"] and info["artist"]
