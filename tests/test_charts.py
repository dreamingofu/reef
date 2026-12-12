"""YouTube Music's charts page parser (ytmusic.charts) picking the artists carousel. The app's charts are Spotify's:
tests/test_spotify_home.py."""
import pytest

import ytmusic

ART = "UC" + "a" * 22
ART2 = "UC" + "b" * 22
VIDEOS = "PL4fGSI1pDJnVIDEOSxx"


# ---------- the charts page parser ----------

def _run(text):
    return {"runs": [{"text": text}]}


def _playlist_item(list_id, title):
    return {"musicTwoRowItemRenderer": {
        "title": {"runs": [{"text": title, "navigationEndpoint": {"browseEndpoint": {"browseId": "VL" + list_id}}}]},
        "thumbnailRenderer": {"musicThumbnailRenderer": {"thumbnail": {"thumbnails": []}}}}}


def _list_item(browse_id, title, rank=None):
    item = {"flexColumns": [{"musicResponsiveListItemFlexColumnRenderer": {"text": _run(title)}}],
            "navigationEndpoint": {"browseEndpoint": {"browseId": browse_id}},
            "thumbnail": {"musicThumbnailRenderer": {"thumbnail": {"thumbnails": []}}}}
    if rank:
        item["customIndexColumn"] = {"musicCustomIndexColumnRenderer": {"text": _run(str(rank)),
                                                                        "icon": {"iconType": "ARROW_DROP_UP"}}}
    return {"musicResponsiveListItemRenderer": item}


def _carousel(title, items):
    return {"musicCarouselShelfRenderer": {
        "header": {"musicCarouselShelfBasicHeaderRenderer": {"title": _run(title)}}, "contents": items}}


def test_tolerant_parser_skips_the_albums_carousel(monkeypatch):
    if ytmusic.YTMusic is None:
        pytest.skip("ytmusicapi missing")
    response = {
        "contents": {"singleColumnBrowseResultsRenderer": {"tabs": [{"tabRenderer": {"content": {"sectionListRenderer": {
            "contents": [
                {"musicShelfRenderer": {"subheaders": [{"musicSideAlignedItemRenderer": {"startItems": [
                    {"musicSortFilterButtonRenderer": {"title": _run("United States")}}]}}]}},
                _carousel("Video charts", [_playlist_item(VIDEOS, "Top 100 Music Videos United States")]),
                _carousel("Top albums", [_list_item("MPREb_abcdefghijk", "An album", 1)]),
                _carousel("Top artists", [_list_item(ART, "Chart Artist", 1), _list_item(ART2, "Other", 2)]),
                _carousel("Weekly top podcast shows", [_list_item("MPSPPLxxxxxxxxxxxx", "A podcast", 1)]),
            ]}}}}]}},
        "frameworkUpdates": {"entityBatchUpdate": {"mutations": [
            {"payload": {"musicFormBooleanChoice": {"opaqueToken": "US"}}},
            {"payload": {"musicFormBooleanChoice": {"opaqueToken": "ZZ"}}}, {"payload": {}}]}}}

    class Client:
        def _send_request(self, endpoint, body):
            assert endpoint == "browse" and body == {"browseId": "FEmusic_charts", "formData": {"selectedValues": ["US"]}}
            return response

    monkeypatch.setattr(ytmusic, "enabled", lambda: True)
    monkeypatch.setattr(ytmusic, "_client", lambda: Client())
    page = ytmusic.charts("US")
    assert page["name"] == "United States" and page["countries"] == ["US", "ZZ"]
    assert page["playlists"] == [{"id": VIDEOS, "title": "Top 100 Music Videos United States", "group": "Video charts"}]
    assert [(a["id"], a["rank"], a["trend"]) for a in page["artists"]] == [(ART, 1, "up"), (ART2, 2, "up")]
