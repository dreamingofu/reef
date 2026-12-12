"""Melon catalog source (sources/melon_catalog.py) against real www.melon.com pages.

The fixtures are trimmed copies of pages fetched on 2026-10-22 (search "아이유 좋은 날", a search with no result,
and /song/detail.htm?songId=3051244): whitespace-only lines dropped, otherwise verbatim.
"""
import pytest
import requests

from sources import korean_catalog as kc
from sources.melon_catalog import MelonCatalog
from test_korean_catalog import FakeResponse, enable, wired

MELON_SEARCH = r'''<html><body><form id="frm_defaultList" name="frm_defaultList"><table><tbody>
<tr >
					<td><div class="wrap pd_none left">
						<input type="checkbox" title="좋은 날 곡 선택" class="input_check" name="input_check" value="3051244" />
					</div></td>
					<td class="no"><div class="wrap">1</div></td>
					<td class="t_left"><div class="wrap pd_none">
						<div class="ellipsis" style="max-width:100%">
							<button type="button" class="btn_icon play" title="재생" onClick="searchLog('web_song','SONG','SO','아이유 좋은 날','3051244');melon.play.playSong('26020103',3051244);"><span class="odd_span">재생</span></button>
							<button type="button" class="btn_icon add" title="담기" onClick="searchLog('web_song','SONG','SO','아이유 좋은 날','3051244');melon.play.addPlayList('3051244');"><span class="odd_span">담기</span></button>
							<a href="javascript:searchLog('web_song','SONG','SO','아이유 좋은 날','3051244');melon.link.goSongDetail('3051244');" title="곡정보 보기" class="btn btn_icon_detail"><span class="odd_span">좋은 날 상세정보 페이지 이동</span></a>
							<span class="icon_song title">Title</span>
							<a href="javascript:searchLog('web_song','SONG','SO','아이유 좋은 날','3051244');melon.play.playSong('26020103',3051244);" class="fc_gray" title="좋은 날">좋은 날</a>
						</div>
					</div></td>
					<td class="t_left"><div class="wrap wrapArtistName">
						<div id="artistName" class="ellipsis" style="max-width:122px">
							<a href="javascript:melon.link.goArtistDetail('261143');melon.link.goSearchLog('web_song','SONG', 'AR', '아이유 좋은 날','3051244');" title="아이유 - 페이지 이동" class="fc_mgray">아이유</a>
							<span class="checkEllipsisSongdefaultList" style="display:none"><a href="javascript:melon.link.goArtistDetail('261143');melon.link.goSearchLog('web_song','SONG', 'AR', '아이유 좋은 날','3051244');" title="아이유 - 페이지 이동" class="fc_mgray">아이유</a></span>
						</div>
					</div></td>
					<td class="t_left"><div class="wrap">
						<div class="ellipsis" style="max-width:90%">
							<a href="javascript:searchLog('web_song','SONG','AL','아이유 좋은 날','3051244');melon.link.goAlbumDetail('1093562');" title="Real - 페이지 이동" class="fc_mgray">Real</a>
						</div>
					</div></td>
					<td class="t_left"><div class="wrap right_none">
						<button type="button" class="btn_icon like" title="좋은 날 좋아요 " data-song-no="3051244" data-song-menuId="26020103" onclick="searchLog('web_song','SONG','SO','아이유 좋은 날','3051244');">
							<span class="odd_span">좋아요</span>
							<span class="cnt"><span class="none">총건수</span>0</span>
						</button>
					</div></td>
					<td><div class="wrap pd_none left">
						<button type="button"  class="btn_icon mv" title="뮤직비디오" onClick="searchLog('web_song','SONG','MV','아이유 좋은 날','3051244');melon.link.goMvDetail('26020103', '3051244','song');"><span class="odd_span">뮤직비디오</span></button>
					</div></td>
					<td><div class="wrap pd_none right">
						<button type="button"  class="btn_icon dl" title="다운로드" onClick="searchLog('web_song','SONG','SO','아이유 좋은 날','3051244');melon.buy.goBuyProduct('frm_defaultList', '3051244', '3C0001', '','0', '26020103');"><span class="odd_span">다운</span></button>
					</div></td>
				</tr>
<tr >
					<td><div class="wrap pd_none left">
						<input type="checkbox" title="좋은 날-아이유 (BGM) 곡 선택" class="input_check" name="input_check" value="4419452" />
					</div></td>
					<td class="no"><div class="wrap">3</div></td>
					<td class="t_left"><div class="wrap pd_none">
						<div class="ellipsis" style="max-width:100%">
							<button type="button" class="btn_icon play" title="재생" onClick="searchLog('web_song','SONG','SO','아이유 좋은 날','4419452');melon.play.playSong('26020103',4419452);"><span class="odd_span">재생</span></button>
							<button type="button" class="btn_icon add" title="담기" onClick="searchLog('web_song','SONG','SO','아이유 좋은 날','4419452');melon.play.addPlayList('4419452');"><span class="odd_span">담기</span></button>
							<a href="javascript:searchLog('web_song','SONG','SO','아이유 좋은 날','4419452');melon.link.goSongDetail('4419452');" title="곡정보 보기" class="btn btn_icon_detail"><span class="odd_span">좋은 날-아이유 (BGM) 상세정보 페이지 이동</span></a>
							<a href="javascript:searchLog('web_song','SONG','SO','아이유 좋은 날','4419452');melon.play.playSong('26020103',4419452);" class="fc_gray" title="좋은 날-아이유 (BGM)">좋은 날-아이유 (BGM)</a>
						</div>
					</div></td>
					<td class="t_left"><div class="wrap wrapArtistName">
						<div id="artistName" class="ellipsis" style="max-width:122px">
							<a href="javascript:melon.link.goArtistDetail('727750');melon.link.goSearchLog('web_song','SONG', 'AR', '아이유 좋은 날','4419452');" title="태교 사랑 - 페이지 이동" class="fc_mgray">태교 사랑</a>
							<span class="checkEllipsisSongdefaultList" style="display:none"><a href="javascript:melon.link.goArtistDetail('727750');melon.link.goSearchLog('web_song','SONG', 'AR', '아이유 좋은 날','4419452');" title="태교 사랑 - 페이지 이동" class="fc_mgray">태교 사랑</a></span>
						</div>
					</div></td>
					<td class="t_left"><div class="wrap">
						<div class="ellipsis" style="max-width:90%">
							<a href="javascript:searchLog('web_song','SONG','AL','아이유 좋은 날','4419452');melon.link.goAlbumDetail('2228934');" title="오후가 즐거워지는 태교 음악 (BGM) - 페이지 이동" class="fc_mgray">오후가 즐거워지는 태교 음악 (BGM)</a>
						</div>
					</div></td>
					<td class="t_left"><div class="wrap right_none">
						<button type="button" class="btn_icon like" title="좋은 날-아이유 (BGM) 좋아요 " data-song-no="4419452" data-song-menuId="26020103" onclick="searchLog('web_song','SONG','SO','아이유 좋은 날','4419452');">
							<span class="odd_span">좋아요</span>
							<span class="cnt"><span class="none">총건수</span>0</span>
						</button>
					</div></td>
					<td><div class="wrap pd_none left">
						<button type="button" disabled="disabled" class="btn_icon mv disabled" title="뮤직비디오" onClick="searchLog('web_song','SONG','MV','아이유 좋은 날','4419452');melon.link.goMvDetail('26020103', '4419452','song');"><span class="odd_span">뮤직비디오</span></button>
					</div></td>
					<td><div class="wrap pd_none right">
						<button type="button"  class="btn_icon dl" title="다운로드" onClick="searchLog('web_song','SONG','SO','아이유 좋은 날','4419452');melon.buy.goBuyProduct('frm_defaultList', '4419452', '3C0001', '','0', '26020103');"><span class="odd_span">다운</span></button>
					</div></td>
				</tr>
</tbody></table></form></body></html>'''

MELON_EMPTY = r'''<html><body><div class="section_no_data line">
							<div class="t_center">
								<p class="text_emphs">검색 결과가 없습니다.</p>
							</div>
						</div>
						</body></html>'''

MELON_SONG = r'''<html><head><meta property="og:title" content="좋은 날 - 아이유"/>
<meta property="og:image" content="https://cdnimg.melon.co.kr/cm/album/images/010/93/562/1093562_500.jpg"/>
<meta property="og:url" content="http://www.melon.com/song/detail.htm?songId=3051244"/>
<script type="application/ld+json">
	{
		"@context": "http://schema.org",
		"@type": "MusicRecording",
		"@id" : "http://www.melon.com/album/detail.htm?albumId=3051244&ref=google",
		"url": [
			"http://www.melon.com/album/detail.htm?albumId=3051244&ref=google",
			"android-app://com.iloen.melon/melonapp/details/song/3051244?autoplay=Y&ref=google&pvmenuid=1000000455&contstype=N10001&contsid=3051244"
		],
		"image": "https://cdnimg.melon.co.kr/cm/album/images/010/93/562/1093562.jpg",
		"name": "좋은 날",
		"sameAs": "http://www.melon.com/song/detail.htm?songId=3051244",
		"description": "좋은 날",
		"inAlbum" :{
			"@type" : "MusicAlbum" ,
			"@id" : "http://www.melon.com/album/detail.htm?albumId=1093562",
			"name" : "Real"
		},
		"potentialAction": {
			"@type": "ListenAction",
			"target": [
				"http://www.melon.com/album/detail.htm?albumId=3051244&ref=google",
				"android-app://com.iloen.melon/melonapp/details/song/3051244?autoplay=Y&ref=google&pvmenuid=1000000455&contstype=N10001&contsid=3051244"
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
</script></head><body><div class="section_info">
			<div class="wrap_info">
				<div class="thumb" id="d_song_org">
					<a href="#" class="image_typeAll" >
						<img onerror="WEBPOCIMG.defaultAlbumImg(this);" width="282" height="282" src="https://cdnimg.melon.co.kr/cm/album/images/010/93/562/1093562_500.jpg/melon/resize/282/quality/80/optimize" alt=""/>
						<span class="bg_album_frame"></span>
								<button type="button" title="듣기" class="button_icons type04 play" onClick="javascript:melon.play.playSong('29010101','3051244');"><span class="none">듣기</span></button>
					</a>
				</div>
				<div class="entry">
					<div class="info">
						<div class="song_name">
							<strong class="none">곡명</strong>
							좋은 날
						</div>
								<div class="artist">
										<a href="javascript:melon.link.goArtistDetail('261143')" title="아이유" class="artist_name"><span>아이유</span><span class="thumb_atist"><img onerror="WEBPOCIMG.defaultArtistImg(this);" src="https://cdnimg.melon.co.kr/cm2/artistcrop/images/002/61/143/261143_20260909162514.jpg" width="52" height="52" /></span></a>
								</div>
					</div>
					<div class="meta">
						<dl class="list">
							<dt>앨범</dt>
							<dd><a href="javascript:melon.link.goAlbumDetail('1093562');">Real</a></dd>
							<dt>발매일</dt>
							<dd>2010.12.09</dd>
							<dt>장르</dt>
							<dd>댄스</dd>
								<dt>FLAC</dt>
								<dd>Flac 16bit</dd>
						</dl>
</div></div></div></div></body></html>'''

ART = "https://cdnimg.melon.co.kr/cm/album/images/010/93/562/1093562.jpg"


def test_search_parses_real_rows(monkeypatch):
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=MELON_SEARCH))
    rows = src.search("아이유 좋은 날", 10)
    assert rows == [
        {"id": "ml:3051244", "title": "좋은 날", "channel": "아이유", "duration": None, "thumb": "", "art": "",
         "source": "ml", "album": "Real"},
        {"id": "ml:4419452", "title": "좋은 날-아이유 (BGM)", "channel": "태교 사랑", "duration": None, "thumb": "",
         "art": "", "source": "ml", "album": "오후가 즐거워지는 태교 음악 (BGM)"},
    ]


def test_search_with_no_result_is_empty_not_an_error(monkeypatch):
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=MELON_EMPTY))
    assert src.search("qzxjvkwqpzzt9081lmnq", 10) == []


@pytest.mark.parametrize("page", [
    # The results page mentions section_no_data in its script even with results: only the element counts.
    "<html><script>if($('#conts .section_no_data').length > 0){}</script></html>",
    "<html><body><div class='login_wrap'>로그인 후 이용해 주세요</div></body></html>",
    "",
])
def test_search_on_a_blocked_or_unknown_page_is_an_error(monkeypatch, page):
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=page))
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 10)
    assert e.value.kind == "unrecognized"


def test_hidden_duplicate_artist_links_count_once(monkeypatch):
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=MELON_SEARCH))
    assert "checkEllipsisSongdefaultList" in MELON_SEARCH  # the real row repeats each artist link, hidden
    assert src.search("아이유 좋은 날", 10)[0]["channel"] == "아이유"


def test_search_row_variants(monkeypatch):
    """Two artists, entity-encoded names, a CDN thumbnail, and a row missing its artist."""
    page = ('<form id="frm_defaultList"><table><tr><td><img src="https://cdnimg.melon.co.kr/cm/album/images/1/2_500.jpg'
            '/melon/resize/120/quality/80"></td><td><a href="javascript:melon.play.playSong(\'1\',77);" class="fc_gray">'
            'Love &amp; &quot;War&quot;</a></td><td><a href="javascript:melon.link.goArtistDetail(\'1\');">A&#39;s</a>, '
            '<a href="javascript:melon.link.goArtistDetail(\'2\');">비</a></td>'
            '<td><a href="javascript:melon.link.goAlbumDetail(\'9\');">앨범</a></td></tr>'
            '<tr><td><a href="javascript:melon.play.playSong(\'1\',78);">No artist</a></td></tr></table></form>')
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=page))
    [t] = src.search("x", 10)
    assert t["id"] == "ml:77" and t["title"] == 'Love & "War"' and t["channel"] == "A's, 비" and t["album"] == "앨범"
    assert t["art"] == "https://cdnimg.melon.co.kr/cm/album/images/1/2_500.jpg"


def test_cold_info_reads_the_song_page(monkeypatch):
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=MELON_SONG))
    assert src.info("3051244") == {"title": "좋은 날", "artist": "아이유", "album": "Real", "duration": None,
                                   "art": ART, "isrc": None}
    assert src._session.calls[0][0] == "https://www.melon.com/song/detail.htm?songId=3051244"
    src.info("3051244")
    assert len(src._session.calls) == 1


def test_info_after_a_restart_fetches_again(monkeypatch):
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=MELON_SONG), FakeResponse(body=MELON_SONG))
    src.info("3051244")
    src.clear()
    assert src.info("3051244")["artist"] == "아이유"
    assert len(src._session.calls) == 2


def test_song_page_for_another_song_is_refused(monkeypatch):
    # The real JSON-LD @id is an album URL that carries the song id; only sameAs / og:url name the song.
    assert "albumId=3051244" in MELON_SONG
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=MELON_SONG))
    with pytest.raises(kc.CatalogError) as e:
        src.info("3051245")
    assert e.value.kind == "mismatch"


def test_song_page_without_json_ld_uses_the_section(monkeypatch):
    page = MELON_SONG.split('<script type="application/ld+json">')[0] + MELON_SONG.split("</script>")[1]
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=page))
    info = src.info("3051244")
    assert info["title"] == "좋은 날"  # without the hidden "곡명" label
    assert info["album"] == "Real" and info["artist"] == "아이유"
    assert info["art"] == "https://cdnimg.melon.co.kr/cm/album/images/010/93/562/1093562_500.jpg"


def test_song_page_duration_and_isrc_when_present(monkeypatch):
    page = MELON_SONG.replace('"name": "좋은 날",', '"name": "좋은 날", "duration": "PT3M54S", "isrcCode": "KRA381000149",')
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=page))
    info = src.info("3051244")
    assert info["duration"] == 234 and info["isrc"] == "KRA381000149"


def test_song_page_without_details_is_an_error(monkeypatch):
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body="<html><body>서비스 점검</body></html>"))
    with pytest.raises(kc.CatalogError) as e:
        src.info("3051244")
    assert e.value.kind == "unrecognized"


def test_info_falls_back_to_the_search_row_when_the_song_page_fails(monkeypatch):
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=MELON_SEARCH), FakeResponse(403))
    src.search("아이유 좋은 날", 10)
    assert src.info("3051244")["title"] == "좋은 날"


def test_art_needs_the_song_page_when_search_had_none(monkeypatch):
    src = wired(monkeypatch, MelonCatalog, FakeResponse(body=MELON_SEARCH), FakeResponse(body=MELON_SONG))
    src.search("아이유 좋은 날", 10)
    assert src.art("3051244", 300) == ("redirect", ART)
    assert src.art("3051244", 300) == ("redirect", ART)
    assert len(src._session.calls) == 2


def test_art_is_none_when_the_song_page_fails(monkeypatch):
    src = wired(monkeypatch, MelonCatalog, requests.Timeout("t"), requests.Timeout("t"))
    assert src.art("3051244", 300) is None


@pytest.mark.live
def test_live_public_search_and_song_page(monkeypatch):
    """One real search and one real song page (run with -m live). A refusal is reported, never passed."""
    src = MelonCatalog()
    enable(monkeypatch, src)
    rows = src.search("아이유 좋은 날", 5)
    assert rows and all(t["id"].startswith("ml:") and t["title"] for t in rows)
    info = src.info(rows[0]["id"].split(":", 1)[1])
    assert info["title"] and info["artist"]
