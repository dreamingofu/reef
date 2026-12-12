"""Genie catalog source (sources/genie_catalog.py) against real www.genie.co.kr pages.

The fixtures are trimmed copies of pages fetched on 2026-10-22 (search "아이유 좋은 날", a search with no result,
and /detail/songInfo?xgnm=80897957): whitespace-only lines dropped, otherwise verbatim.
"""
import pytest

from sources import korean_catalog as kc
from sources.genie_catalog import GenieCatalog
from test_korean_catalog import FakeResponse, enable, wired

GENIE_SEARCH = r'''<html><body><table class="list-wrap"><tbody>
<tr class="list"  songid="80897957">
											<td class="check"><input type="checkbox" class="select-check" title="좋은 날
" /></td>
											<td class="number">1</td>
											<td><a href="#" class="cover" onclick="fnViewAlbumLayer('80218361');return false;"><span class="mask"></span><img src="//image.genie.co.kr/Y/IMAGE/IMG_ALBUM/080/218/361/80218361_1378798829373_1_600x600.JPG/dims/resize/Q_80,0" onerror="this.src='//image.genie.co.kr/imageg/web/common/blank_68.gif';" alt="좋은 날" /></a></td>
											<td class="link"><a href="#" class="btn-basic btn-info" onclick="fnViewSongInfo('80897957');return false;" >곡 제목 정보 페이지</a></td>
											<td class="info">
												<a href="#" class="title ellipsis" title="좋은 날
" onclick="fnPlaySong('80897957;','1');return false;">
														<span class="icon icon-title">TITLE</span>
																좋은 날
													</a>
													<a href="#" class="artist ellipsis" onclick="fnViewArtist('67872918');return false;">
																아이유 (IU)
													</a>
													<i class="bar">|</i>
													<a href="#" class="albumtitle ellipsis" onclick="fnViewAlbumLayer('80218361');return false;">
																REAL
													</a>
											</td>
													<td class="btns"><a href="#" class="btn-basic btn-listen" title="재생" onclick="fnPlaySong('80897957;','1');return false;">듣기</a></td>
													<td class="btns"><a href="#" class="btn-basic btn-add" title="추가" onclick="fnPlaySong('80897957;','3');return false;">재생목록에 추가</a></td>
													<td class="btns"><button type="button" class="btn-basic btn-album" songid="80897957" id="add_my_album_80897957" title="담기" onclick="fnAddMyAlbumForm('#add_my_album_80897957', '80897957',10, 10);return false;">플레이리스트에 담기</button></td>
													<td class="btns"><a href="#" class="btn-basic btn-down" title="다운"  onclick="fnDownSong('80897957');return false;">다운로드</a></td>
											<td class="btns">
												<div class="toggle-button-box lyr-mv" id="list-mv_80897957">
															<a href="#" class="btn btn-basic btn-mv" onclick="fnPlayMv('80897957','3'); return false;">뮤직비디오 보기</a>
												</div>
											</td>
											<td class="more">
												<div class="toggle-button-box">
													<button type="button" class="btn btn-basic btn-more">더보기</button>
													<ul class="list">
																<li><a href="#" class="item" title="공유" onclick="shareDo('80897957');return false;">공유하기/음악나누기</a></li>
																<li><a href="#" class="item" title="선물" onclick="fnGiftSong('80897957');return false;">선물하기</a></li>
													</ul>
												</div>
											</td>
										</tr>
<tr class="list"  songid="80907057">
											<td class="check"><input type="checkbox" class="select-check" title="좋은 날 (아이유) (국악ver.)
" /></td>
											<td class="number">3</td>
											<td><a href="#" class="cover" onclick="fnViewAlbumLayer('80222944');return false;"><span class="mask"></span><img src="//image.genie.co.kr/Y/IMAGE/IMG_ALBUM/080/222/944/80222944_1_600x600.JPG/dims/resize/Q_80,0" onerror="this.src='//image.genie.co.kr/imageg/web/common/blank_68.gif';" alt="좋은 날 (아이유) (국악Ver.)" /></a></td>
											<td class="link"><a href="#" class="btn-basic btn-info" onclick="fnViewSongInfo('80907057');return false;" >곡 제목 정보 페이지</a></td>
											<td class="info">
												<a href="#" class="title ellipsis" title="좋은 날 (아이유) (국악ver.)
" onclick="fnPlaySong('80907057;','1');return false;">
																좋은 날 (아이유) (국악Ver.)
													</a>
													<a href="#" class="artist ellipsis" onclick="fnViewArtist('14958011');return false;">
																Various Artists
													</a>
													<i class="bar">|</i>
													<a href="#" class="albumtitle ellipsis" onclick="fnViewAlbumLayer('80222944');return false;">
																국악으로 듣는 최신 인기가요 Vol.19
													</a>
											</td>
													<td class="btns"><a href="#" class="btn-basic btn-listen" title="재생" onclick="fnPlaySong('80907057;','1');return false;">듣기</a></td>
													<td class="btns"><a href="#" class="btn-basic btn-add" title="추가" onclick="fnPlaySong('80907057;','3');return false;">재생목록에 추가</a></td>
													<td class="btns"><button type="button" class="btn-basic btn-album" songid="80907057" id="add_my_album_80907057" title="담기" onclick="fnAddMyAlbumForm('#add_my_album_80907057', '80907057',10, 10);return false;">플레이리스트에 담기</button></td>
													<td class="btns"><a href="#" class="btn-basic btn-down" title="다운"  onclick="fnDownSong('80907057');return false;">다운로드</a></td>
											<td class="btns">
												<div class="toggle-button-box lyr-mv" id="list-mv_80907057">
															<a href="#" class="btn btn-basic btn-mv disabled" title="재생 불가" onclick="return false;">뮤직비디오 보기</a>
												</div>
											</td>
											<td class="more">
												<div class="toggle-button-box">
													<button type="button" class="btn btn-basic btn-more">더보기</button>
													<ul class="list">
																<li><a href="#" class="item" title="공유" onclick="shareDo('80907057');return false;">공유하기/음악나누기</a></li>
																<li><a href="#" class="item" title="선물" onclick="fnGiftSong('80907057');return false;">선물하기</a></li>
													</ul>
												</div>
											</td>
										</tr>
</tbody></table></body></html>'''

GENIE_EMPTY = r'''<html><body><div class="search_keyword">
			<p><span class="t_point">‘qzxjvkwqpzzt9081lmnq’</span>에 대한 검색 결과가 없습니다.</p>
		</div></body></html>'''

GENIE_SONG = r'''<html><head><meta property="og:url" content=""/>
<meta property="og:image" content="http://image.genie.co.kr/Y/IMAGE/IMG_ALBUM/080/218/361/80218361_1378798829373_1_600x600.JPG"/>
<meta property="og:title" content="좋은 날 / 아이유 (IU) - genie"/></head><body><div class="song-main-infos">
			<div class="photo-zone">
						<a href="//image.genie.co.kr/Y/IMAGE/IMG_ALBUM/080/218/361/80218361_1378798829373_1_600x600.JPG/dims/resize/Q_80,0" image-view="true" class="album2-thumb" >
							<span class="cover"><img src="//image.genie.co.kr/Y/IMAGE/IMG_ALBUM/080/218/361/80218361_1378798829373_1_600x600.JPG/dims/resize/Q_80,0" onerror="this.src='//image.genie.co.kr/imageg/web/common/blank_600.gif';" alt="REAL" image-view="true" /></span><span class="frame"></span>
						</a>
						<p class="thum"><a href="//image.genie.co.kr/Y/IMAGE/IMG_ALBUM/080/218/361/80218361_1378798829373_1_600x600.JPG/dims/resize/Q_80,0" image-view="true"><img src="//image.genie.co.kr/imageg/web/btn/thum_view.gif" image-view="true" alt="크게보기" /></a></p>
			</div>
			<div class="info-zone">
				<h2 class="name">
					좋은 날
				</h2>
				<ul class="info-data">
					<li><span class="attr"><img src="//image.genie.co.kr/imageg/web/detail/txt_5.png" alt="아이유 (IU)" /></span> <span class="value"><a href = "#" onclick="fnGoMore('artistInfo','67872918');return false;">아이유 (IU)</a></span>
					<li><span class="attr"><img src="//image.genie.co.kr/imageg/web/detail/txt_6.png" alt="REAL" /></span> <span class="value"><a href = "#" onclick="fnGoMore('albumInfo','80218361');return false;">REAL</a></span></li>
					<li><span class="attr"><img src="//image.genie.co.kr/imageg/web/detail/txt_7.png" alt="장르" /></span> <span class="value">가요 / 전체</span></li>
					<li><span class="attr"><img src="//image.genie.co.kr/imageg/web/detail/txt_8.png" alt="재생시간" /></span> <span class="value">03:56</span></li>
					<li><span class="attr"><img src="//image.genie.co.kr/imageg/web/detail/txt_20.png" alt="작사가" /></span> <span class="value"><span data-ellipsis="wrap-info-data-more"><a href="#" onclick="fnViewArtist('80292036'); return false;">김이나</a></span></span></li>
					<li><span class="attr"><img src="//image.genie.co.kr/imageg/web/detail/txt_19.png" alt="작곡가" /></span> <span class="value"><span data-ellipsis="wrap-info-data-more"><a href="#" onclick="fnViewArtist('80291906'); return false;">이민수</a></span></span></li>
					<li><div class="wrap-info-data-more">
						<a href="#" class="artist_etc" onclick="composer_etc_layer._show(this); return false;">더보기</a>
						<span id="composerMore" class="artist_etc_layer radius">
								<ul>
									<li><strong>작사가</strong><br/>
										<a href="#" onclick="fnViewArtist('80292036'); return false;">김이나</a>
										</li>
									<li><strong>작곡가</strong><br />
											<a href="#" onclick="fnViewArtist('80291906'); return false;">이민수</a>
										</li>
								</ul>
								<a href="#" class="layer-close" onclick="composer_etc_layer._hide(this); return false;">닫기</a>
							</span>
					</div></li>
				</ul>
				</div>
<!-- E. info-zone -->
</div><script>var iSnsSeq = '80897957';</script></body></html>'''

ART = "https://image.genie.co.kr/Y/IMAGE/IMG_ALBUM/080/218/361/80218361_1378798829373_1_600x600.JPG"


def test_search_parses_real_rows(monkeypatch):
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=GENIE_SEARCH))
    rows = src.search("아이유 좋은 날", 10)
    assert rows == [
        {"id": "gn:80897957", "title": "좋은 날", "channel": "아이유 (IU)", "duration": None, "thumb": ART, "art": ART,
         "source": "gn", "album": "REAL"},
        {"id": "gn:80907057", "title": "좋은 날 (아이유) (국악Ver.)", "channel": "Various Artists", "duration": None,
         "thumb": "https://image.genie.co.kr/Y/IMAGE/IMG_ALBUM/080/222/944/80222944_1_600x600.JPG",
         "art": "https://image.genie.co.kr/Y/IMAGE/IMG_ALBUM/080/222/944/80222944_1_600x600.JPG",
         "source": "gn", "album": "국악으로 듣는 최신 인기가요 Vol.19"},
    ]


def test_search_with_no_result_is_empty_not_an_error(monkeypatch):
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=GENIE_EMPTY))
    assert src.search("qzxjvkwqpzzt9081lmnq", 10) == []


@pytest.mark.parametrize("page", [
    # The real results page says 검색결과 in its tabs; that word alone must not read as "no result".
    "<html><body><ul class='search-tab'><li>검색결과</li></ul></body></html>",
    "<html><body><div class='login'>로그인이 필요한 서비스입니다</div></body></html>",
    "",
])
def test_search_on_a_blocked_or_unknown_page_is_an_error(monkeypatch, page):
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=page))
    with pytest.raises(kc.CatalogError) as e:
        src.search("iu", 10)
    assert e.value.kind == "unrecognized"


def test_title_badge_is_not_part_of_the_title(monkeypatch):
    assert '<span class="icon icon-title">TITLE</span>' in GENIE_SEARCH
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=GENIE_SEARCH))
    assert src.search("아이유 좋은 날", 10)[0]["title"] == "좋은 날"


def test_search_row_variants(monkeypatch):
    """Attribute order, entities, a placeholder image, a foreign image and a row without an artist."""
    page = ('<table class="list-wrap"><tr songid="123" class="list"><td><img src="//image.genie.co.kr/imageg/web/common/'
            'blank_68.gif"><img src="https://evil.example/x_600x600.JPG"></td><td class="info">'
            '<a href="#" class="title ellipsis"><span class="icon icon-19">19금</span> Rock &amp; Roll&#33;</a>'
            '<a href="#" class="artist ellipsis">Guns N&#39; Roses</a></td></tr>'
            '<tr class="list" songid="124"><td><a class="title">No artist</a></td></tr></table>')
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=page))
    [t] = src.search("x", 10)
    assert t["id"] == "gn:123" and t["title"] == "Rock & Roll!" and t["channel"] == "Guns N' Roses"
    assert t["art"] == "" and "album" not in t


def test_cold_info_reads_the_song_page(monkeypatch):
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=GENIE_SONG))
    assert src.info("80897957") == {"title": "좋은 날", "artist": "아이유 (IU)", "album": "REAL", "duration": 236,
                                    "art": ART, "isrc": None}
    assert src._session.calls[0][0] == "https://www.genie.co.kr/detail/songInfo?xgnm=80897957"


def test_info_after_a_restart_fetches_again(monkeypatch):
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=GENIE_SONG), FakeResponse(body=GENIE_SONG))
    src.info("80897957")
    src.clear()
    assert src.info("80897957")["duration"] == 236
    assert len(src._session.calls) == 2


def test_song_page_for_another_song_is_refused(monkeypatch):
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=GENIE_SONG))
    with pytest.raises(kc.CatalogError) as e:
        src.info("80897958")
    assert e.value.kind == "mismatch"


def test_info_rows_in_another_order_with_hidden_labels(monkeypatch):
    page = ("<script>var iSnsSeq = '5';</script><div class=\"song-main-infos\"><div class=\"photo-zone\">"
            "<img src=\"http://image.genie.co.kr/Y/IMAGE/IMG_ALBUM/1/5_140x140.JPG/dims/resize/Q_80,0\"></div>"
            "<h2 class=\"name\"><span class=\"hide\">곡명</span> 밤&amp;낮</h2><ul class=\"info-data\">"
            "<li><span class=\"attr\"><img src=\"//image.genie.co.kr/imageg/web/detail/txt_8.png\" alt=\"재생시간\"></span>"
            " <span class=\"value\">1:02:03</span></li>"
            "<li><span class=\"attr\"><img src=\"//image.genie.co.kr/imageg/web/detail/txt_5.png\"></span> <span class="
            "\"value\"><a href=\"#\">가</a>, <a href=\"#\">나</a></span><li><span class=\"attr\"><img src=\"//image.genie."
            "co.kr/imageg/web/detail/txt_6.png\"></span> <span class=\"value\">앨범</span></li></ul></div>")
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=page))
    assert src.info("5") == {"title": "밤&낮", "artist": "가, 나", "album": "앨범", "duration": 3723,
                             "art": "https://image.genie.co.kr/Y/IMAGE/IMG_ALBUM/1/5_600x600.JPG", "isrc": None}


def test_song_page_without_details_is_an_error(monkeypatch):
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body="<html><body><script>alert('잘못된 접근입니다.')</script>"))
    with pytest.raises(kc.CatalogError) as e:
        src.info("80897957")
    assert e.value.kind == "unrecognized"


def test_song_page_without_an_artist_is_an_error(monkeypatch):
    page = GENIE_SONG.replace("txt_5.png", "txt_99.png")
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=page))
    with pytest.raises(kc.CatalogError) as e:
        src.info("80897957")
    assert e.value.kind == "unrecognized"


def test_art_from_search_needs_no_request(monkeypatch):
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=GENIE_SEARCH))
    src.search("아이유 좋은 날", 10)
    assert src.art("80897957", 600) == ("redirect", ART)
    assert len(src._session.calls) == 1


def test_cold_art_reads_the_song_page(monkeypatch):
    src = wired(monkeypatch, GenieCatalog, FakeResponse(body=GENIE_SONG))
    assert src.art("80897957", 300) == ("redirect", ART)


@pytest.mark.live
def test_live_public_search_and_song_page(monkeypatch):
    """One real search and one real song page (run with -m live). A refusal is reported, never passed."""
    src = GenieCatalog()
    enable(monkeypatch, src)
    rows = src.search("아이유 좋은 날", 5)
    assert rows and all(t["id"].startswith("gn:") and t["title"] for t in rows)
    info = src.info(rows[0]["id"].split(":", 1)[1])
    assert info["title"] and info["artist"]
