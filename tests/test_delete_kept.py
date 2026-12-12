"""DELETE /api/history/<id>: a kept song's own file on the Android server goes, with its record and owned .lrc; anything
Reef doesn't own, or can't delete wholly, is refused and left exactly as it was. Temp files only."""
import json
import os
import queue
import threading
import time
from pathlib import Path

import pytest

import app
import config
import downloader
import history
import likes
import navidrome
import playlists

VID = "dQw4w9WgXcQ"
OTHER = "aaaaaaaaaaa"
MC = "mc:42"


@pytest.fixture
def root(monkeypatch, tmp_path):
    music = tmp_path / "music" / "Reef"
    music.mkdir(parents=True)
    monkeypatch.setattr(downloader, "DOWNLOAD_DIR", music)
    monkeypatch.setattr(history, "HISTORY_FILE", tmp_path / "history.json")
    monkeypatch.setattr(config, "LIKES_FILE", tmp_path / "likes.json")
    monkeypatch.setattr(config, "PLAYLISTS_FILE", tmp_path / "playlists.json")
    monkeypatch.setattr(downloader, "_queue", queue.Queue())  # no worker: queued jobs just sit there
    monkeypatch.setattr(downloader, "_jobs", {})
    return music


@pytest.fixture
def rescans(monkeypatch):
    calls = []
    monkeypatch.setattr(navidrome, "rescan", lambda: calls.append(1) or True)
    return calls


@pytest.fixture
def client(root, rescans):
    return app.app.test_client()


def kept(root, tid=VID, name="Song.opus", **extra):
    f = root / name
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_bytes(b"audio")
    history.add({"id": tid, "title": name, "channel": "Artist", "file": str(f), **extra})
    return f


def leftovers(root):
    return sorted(p.name for p in root.rglob("*") if p.is_file())


def assert_refused(resp, status, reason, tmp_path):
    assert resp.status_code == status
    body = resp.get_json()
    assert body["reason"] == reason and body["error"]
    assert str(tmp_path) not in resp.get_data(as_text=True)  # never a path


# ---------- what goes ----------

def test_delete_removes_the_file_the_record_and_rescans(client, root, rescans):
    f = kept(root, nd_id="nd1", nd_cover="c1")
    resp = client.delete(f"/api/history/{VID}")
    assert resp.status_code == 200
    body = resp.get_json()
    assert body == {"deleted": True, "id": VID, "upgraded_from": None, "media_missing": False, "rescanned": True,
                    "still_kept": False, "warning": None}
    assert not f.exists() and leftovers(root) == []
    assert history.get(VID) is None
    assert rescans == [1]
    assert str(root) not in resp.get_data(as_text=True)


def test_delete_clears_kept_marks_so_it_can_be_kept_again(client, root):
    kept(root, nd_id="nd1", nd_cover="c1")
    tracks = [{"id": VID, "title": "x"}]
    assert app._mark_kept(tracks)[0]["kept"] is True and tracks[0]["nd_id"] == "nd1"
    assert client.delete(f"/api/history/{VID}").status_code == 200
    tracks = [{"id": VID, "title": "x"}]
    assert app._mark_kept(tracks)[0]["kept"] is False and "nd_id" not in tracks[0]
    again = client.post("/api/download", data=json.dumps({"id": VID}), content_type="application/json")
    assert again.status_code == 202


def test_delete_forgets_the_finished_keep_job_only(client, root):
    kept(root)
    done = downloader._new_job(VID, "Song", "A")
    done["status"] = "done"
    failed = downloader._new_job(OTHER, "Other", "A")
    failed["status"] = "done"
    downloader._jobs.update({done["id"]: done, failed["id"]: failed})
    assert client.delete(f"/api/history/{VID}").status_code == 200
    assert [j["video_id"] for j in downloader.list_jobs()] == [OTHER]


def test_delete_removes_the_owned_sidecar(client, root):
    f = kept(root)
    f.with_suffix(".lrc").write_text("[00:00]words", encoding="utf-8")
    assert client.delete(f"/api/history/{VID}").status_code == 200
    assert leftovers(root) == []


def test_delete_leaves_a_sidecar_another_kept_song_shares(client, root):
    f = kept(root)
    kept(root, OTHER, "Song.flac")
    f.with_suffix(".lrc").write_text("[00:00]words", encoding="utf-8")
    assert client.delete(f"/api/history/{VID}").status_code == 200
    assert leftovers(root) == ["Song.flac", "Song.lrc"]


def test_delete_leaves_a_linked_sidecar_alone(client, root, tmp_path):
    f = kept(root)
    outside = tmp_path / "theirs.lrc"
    outside.write_text("theirs", encoding="utf-8")
    f.with_suffix(".lrc").symlink_to(outside)
    assert client.delete(f"/api/history/{VID}").status_code == 200
    assert outside.read_text(encoding="utf-8") == "theirs"
    assert f.with_suffix(".lrc").is_symlink()


def test_delete_works_while_the_source_is_off(client, root, monkeypatch):
    f = kept(root, MC, "Lossless.flac", source="mc")
    monkeypatch.setattr(app.sources, "get", lambda key: None)  # every source off
    resp = client.delete("/api/history/mc%3A42")
    assert resp.status_code == 200 and resp.get_json()["id"] == MC
    assert not f.exists() and history.get(MC) is None


def test_delete_by_the_youtube_id_of_a_lossless_upgrade(client, root):
    f = kept(root, MC, "Lossless.flac", source="mc", upgraded_from=VID)
    resp = client.delete(f"/api/history/{VID}")
    assert resp.status_code == 200
    assert resp.get_json()["id"] == MC and resp.get_json()["upgraded_from"] == VID
    assert not f.exists() and history.get(MC) is None
    assert VID not in app._kept_ids()


def test_still_kept_when_an_upgrade_of_the_same_song_stays(client, root):
    kept(root)
    upgrade = kept(root, MC, "Lossless.flac", source="mc", upgraded_from=VID)
    resp = client.delete(f"/api/history/{VID}")
    assert resp.status_code == 200 and resp.get_json()["still_kept"] is True
    assert upgrade.exists() and history.get(MC)


def test_delete_keeps_likes_playlists_and_other_stores(client, root, tmp_path, monkeypatch):
    other_stores = {}
    for name in ("LISTENS_FILE", "SETTINGS_FILE"):
        path = tmp_path / f"{name}.json"
        path.write_text('{"keep": "me"}', encoding="utf-8")
        monkeypatch.setattr(config, name, path)
        other_stores[path] = path.read_bytes()
    f = kept(root)
    other = kept(root, OTHER, "Other.opus")
    track = {"id": VID, "title": "Song", "channel": "Artist"}
    assert client.put(f"/api/likes/{VID}", json=track).status_code in (200, 201)
    pid = client.post("/api/playlists", json={"name": "Mix"}).get_json()["id"]
    assert client.post(f"/api/playlists/{pid}/tracks", json={"tracks": [track]}).status_code == 200

    assert client.delete(f"/api/history/{VID}").status_code == 200
    assert not f.exists() and other.exists() and history.get(OTHER)
    assert VID in likes.ids()
    assert [t["id"] for t in playlists.get(pid)["tracks"]] == [VID]
    for path, before in other_stores.items():
        assert path.read_bytes() == before


# ---------- missing ----------

def test_a_missing_file_removes_the_record_and_says_so(client, root, rescans):
    f = kept(root)
    f.unlink()
    resp = client.delete(f"/api/history/{VID}")
    assert resp.status_code == 200 and resp.get_json()["media_missing"] is True
    assert history.get(VID) is None and rescans == [1]


def test_a_record_without_a_file_removes_the_record(client, root):
    history.add({"id": VID, "title": "Loose"})
    resp = client.delete(f"/api/history/{VID}")
    assert resp.status_code == 200 and resp.get_json()["media_missing"] is True
    assert history.get(VID) is None


def test_no_record_is_a_404_and_touches_nothing(client, root, rescans, tmp_path):
    bystander = root / "Bystander.opus"
    bystander.write_bytes(b"audio")
    assert_refused(client.delete(f"/api/history/{VID}"), 404, "not_kept", tmp_path)
    assert bystander.exists() and rescans == []


def test_a_library_id_is_never_a_kept_record(client, root, tmp_path):
    kept(root, nd_id="nd1")
    assert_refused(client.delete("/api/history/nd%3And1"), 404, "not_kept", tmp_path)
    assert history.get(VID)


@pytest.mark.parametrize("raw", ["pq%3A0123abcd", "zz%3Aabc", "short", "..%2F..%2Fetc"])
def test_an_invalid_id_is_refused(client, root, raw):
    resp = client.delete(f"/api/history/{raw}")
    assert resp.status_code in (400, 404)


def test_a_folder_that_is_gone_refuses_instead_of_forgetting(client, root, tmp_path):
    f = kept(root)
    f.unlink()
    root.rmdir()
    assert_refused(client.delete(f"/api/history/{VID}"), 503, "unavailable", tmp_path)
    assert history.get(VID)


# ---------- not Reef's to delete ----------

def test_a_file_outside_the_download_folder_is_refused(client, root, tmp_path, rescans):
    outside = tmp_path / "music" / "NotReef.opus"  # the wider music library: Navidrome's, not Reef's
    outside.write_bytes(b"audio")
    history.add({"id": VID, "title": "x", "file": str(outside)})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "not_owned", tmp_path)
    assert outside.exists() and history.get(VID) and rescans == []


def test_traversal_is_refused(client, root, tmp_path):
    outside = tmp_path / "music" / "Escape.opus"
    outside.write_bytes(b"audio")
    history.add({"id": VID, "title": "x", "file": str(root / ".." / "Escape.opus")})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "not_owned", tmp_path)
    assert outside.exists() and history.get(VID)


def test_traversal_that_lands_back_inside_is_refused_too(client, root, tmp_path):
    f = kept(root)
    history.update(VID, file=str(root / "sub" / ".." / f.name))
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "not_owned", tmp_path)
    assert f.exists()


def test_a_relative_path_is_refused(client, root, tmp_path):
    history.add({"id": VID, "title": "x", "file": "Song.opus"})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "not_owned", tmp_path)
    assert history.get(VID)


@pytest.mark.parametrize("value", [42, ["a"], {"a": 1}])
def test_a_file_that_is_not_text_is_refused(client, root, tmp_path, value):
    history.add({"id": VID, "title": "x", "file": value})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "not_owned", tmp_path)


def test_a_symlink_is_refused_and_its_target_stays(client, root, tmp_path):
    outside = tmp_path / "theirs.opus"
    outside.write_bytes(b"audio")
    link = root / "Link.opus"
    link.symlink_to(outside)
    history.add({"id": VID, "title": "x", "file": str(link)})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "not_regular", tmp_path)
    assert outside.exists() and link.is_symlink() and history.get(VID)


def test_a_symlinked_folder_escaping_the_root_is_refused(client, root, tmp_path):
    outside_dir = tmp_path / "elsewhere"
    outside_dir.mkdir()
    (outside_dir / "Song.opus").write_bytes(b"audio")
    (root / "linked").symlink_to(outside_dir)
    history.add({"id": VID, "title": "x", "file": str(root / "linked" / "Song.opus")})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "not_owned", tmp_path)
    assert (outside_dir / "Song.opus").exists() and history.get(VID)


def test_a_symlinked_download_folder_still_owns_its_files(client, root, tmp_path, monkeypatch):
    # Termux: ~/storage/shared/... is a link to the shared storage; the stored path goes through it.
    link = tmp_path / "shared"
    link.symlink_to(root)
    monkeypatch.setattr(downloader, "DOWNLOAD_DIR", link)
    f = root / "Song.opus"
    f.write_bytes(b"audio")
    history.add({"id": VID, "title": "x", "file": str(link / "Song.opus")})
    assert client.delete(f"/api/history/{VID}").status_code == 200
    assert not f.exists()


def test_a_folder_is_refused(client, root, tmp_path):
    folder = root / "Folder.opus"
    folder.mkdir()
    history.add({"id": VID, "title": "x", "file": str(folder)})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "not_regular", tmp_path)
    assert folder.is_dir() and history.get(VID)


def test_the_download_folder_itself_is_refused(client, root, tmp_path):
    history.add({"id": VID, "title": "x", "file": str(root)})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "not_owned", tmp_path)
    assert root.is_dir()


def test_media_another_record_owns_is_refused(client, root, tmp_path):
    f = kept(root)
    history.add({"id": OTHER, "title": "x", "file": str(f)})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "shared_media", tmp_path)
    assert f.exists() and history.get(VID) and history.get(OTHER)


def test_media_another_record_links_to_is_refused(client, root, tmp_path):
    f = kept(root)
    alias = root / "Alias.opus"
    alias.symlink_to(f)
    history.add({"id": OTHER, "title": "x", "file": str(alias)})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "shared_media", tmp_path)
    assert f.exists() and history.get(VID)


# ---------- a keep of the same song is running ----------

@pytest.mark.parametrize("status", downloader.ACTIVE)
def test_a_running_keep_of_the_song_refuses(client, root, tmp_path, status):
    f = kept(root)
    job = downloader._new_job(VID, "Song", "A")
    job["status"] = status
    downloader._jobs[job["id"]] = job
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "keep_active", tmp_path)
    assert f.exists() and history.get(VID)


def test_a_running_lossless_keep_under_another_id_refuses(client, root, tmp_path):
    f = kept(root, MC, "Lossless.flac", source="mc", upgraded_from=VID)
    job = downloader._new_job(VID, "Song", "A")
    job.update(status="downloading", upgraded_to=MC)
    downloader._jobs[job["id"]] = job
    assert_refused(client.delete("/api/history/mc%3A42"), 409, "keep_active", tmp_path)
    assert f.exists()


def test_a_keep_cannot_start_while_a_delete_runs(client, root, monkeypatch):
    kept(root)
    # The keep's guard takes the same lock as the delete: nothing queues between the check and the delete's end.
    seen = {}
    real_remove = history.remove

    def remove(track_id):
        seen["free"] = downloader._lock.acquire(blocking=False)
        if seen["free"]:
            downloader._lock.release()
        return real_remove(track_id)

    monkeypatch.setattr(history, "remove", remove)
    assert client.delete(f"/api/history/{VID}").status_code == 200
    # An RLock would say True here: the lock has to stay plain, and held by this request.
    assert seen["free"] is False


def test_a_late_post_step_cannot_bring_the_record_back(client, root):
    kept(root)
    assert client.delete(f"/api/history/{VID}").status_code == 200
    assert history.update(VID, nd_id="late", nd_cover="late") is False
    assert history.get(VID) is None


# ---------- failures leave nothing half done ----------

def test_a_history_write_failure_restores_everything(client, root, rescans, monkeypatch, tmp_path):
    f = kept(root)
    lrc = f.with_suffix(".lrc")
    lrc.write_text("[00:00]words", encoding="utf-8")

    def broken(data):
        raise OSError(30, "Read-only file system", str(tmp_path / "history.json"))

    monkeypatch.setattr(history._file, "save", broken)
    assert_refused(client.delete(f"/api/history/{VID}"), 500, "io_error", tmp_path)
    monkeypatch.delattr(history._file, "save")
    assert f.read_bytes() == b"audio" and lrc.exists() and history.get(VID)
    assert sorted(p.name for p in root.iterdir()) == ["Song.lrc", "Song.opus"]
    assert rescans == []


def test_a_file_that_cannot_be_moved_changes_nothing(client, root, rescans, monkeypatch, tmp_path):
    f = kept(root)
    real = os.rename

    def refuse(src, dst, **k):
        raise PermissionError(13, "Permission denied", str(src))

    monkeypatch.setattr(os, "rename", refuse)
    assert_refused(client.delete(f"/api/history/{VID}"), 500, "io_error", tmp_path)
    monkeypatch.setattr(os, "rename", real)
    assert f.exists() and history.get(VID) and rescans == []


def test_a_sidecar_that_cannot_be_moved_puts_the_audio_back(client, root, monkeypatch, tmp_path):
    f = kept(root)
    lrc = f.with_suffix(".lrc")
    lrc.write_text("words", encoding="utf-8")
    real = os.rename

    def refuse(src, dst, **k):
        if str(src).endswith(".lrc"):
            raise PermissionError(13, "Permission denied", str(src))
        return real(src, dst, **k)

    monkeypatch.setattr(os, "rename", refuse)
    assert_refused(client.delete(f"/api/history/{VID}"), 500, "io_error", tmp_path)
    assert f.exists() and lrc.exists() and history.get(VID)
    assert sorted(p.name for p in root.iterdir()) == ["Song.lrc", "Song.opus"]


def quarantined(path):
    return Path(str(path)).name.startswith(downloader.QUARANTINE_PREFIX)


def test_an_unlink_failure_restores_the_file_and_the_record_in_place(client, root, rescans, monkeypatch, tmp_path):
    kept(root, OTHER, "Older.opus")
    f = kept(root)
    kept(root, MC, "Newest.flac", source="mc")
    order = [e["id"] for e in history.list_recent(None)]
    real = os.unlink

    def refuse(path, *a, **k):
        if quarantined(path):
            raise PermissionError(13, "Permission denied", str(path))
        return real(path, *a, **k)

    monkeypatch.setattr(os, "unlink", refuse)
    assert_refused(client.delete(f"/api/history/{VID}"), 500, "io_error", tmp_path)
    assert f.read_bytes() == b"audio"
    assert [e["id"] for e in history.list_recent(None)] == order
    assert sorted(p.name for p in root.iterdir()) == ["Newest.flac", "Older.opus", "Song.opus"]
    assert rescans == [] and journal() == {}


def test_a_rollback_that_also_fails_says_it_is_partial(client, root, monkeypatch, tmp_path):
    kept(root)
    real_unlink, real_rename = os.unlink, os.rename
    moved = []

    def no_unlink(path, *a, **k):
        raise PermissionError(13, "Permission denied", str(path))

    def one_rename(src, dst, *a, **k):
        if moved:
            raise PermissionError(13, "Permission denied", str(src))
        moved.append(src)
        return real_rename(src, dst, *a, **k)

    monkeypatch.setattr(os, "unlink", no_unlink)
    monkeypatch.setattr(os, "rename", one_rename)
    resp = client.delete(f"/api/history/{VID}")
    monkeypatch.setattr(os, "unlink", real_unlink)
    monkeypatch.setattr(os, "rename", real_rename)
    assert_refused(resp, 500, "partial", tmp_path)
    assert "partly" in resp.get_json()["error"]
    # The journal still names the moved file: the next start puts it back (its record was restored).
    assert len(journal()) == 1
    downloader.recover_deletes()
    assert sorted(p.name for p in root.iterdir()) == ["Song.opus"] and journal() == {}


def test_a_sidecar_left_behind_is_reported_and_keeps_its_name(client, root, monkeypatch):
    f = kept(root)
    lrc = f.with_suffix(".lrc")
    lrc.write_text("words", encoding="utf-8")
    real = os.unlink
    calls = []

    def refuse_second(path, *a, **k):
        if quarantined(path):
            calls.append(path)
            if len(calls) == 2:  # the audio goes first, then the sidecar
                raise PermissionError(13, "Permission denied", str(path))
        return real(path, *a, **k)

    monkeypatch.setattr(os, "unlink", refuse_second)
    resp = client.delete(f"/api/history/{VID}")
    assert resp.status_code == 200
    assert "lyrics" in resp.get_json()["warning"]
    assert not f.exists() and lrc.exists() and history.get(VID) is None
    assert journal() == {}


def test_a_rescan_that_fails_is_reported_not_fatal(client, root, monkeypatch):
    f = kept(root)
    monkeypatch.setattr(navidrome, "rescan", lambda: False)
    monkeypatch.setattr(navidrome, "configured", lambda: True)
    resp = client.delete(f"/api/history/{VID}")
    assert resp.status_code == 200
    body = resp.get_json()
    assert body["rescanned"] is False and "scan" in body["warning"]
    assert not f.exists()


# ---------- a crash between the steps ----------

def journal():
    path = history.HISTORY_FILE.with_name("kept-deletes.json")
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}


class Crash(BaseException):
    """Stands in for the process dying: nothing catches it, so nothing is undone."""


def crash_at(monkeypatch, target, name):
    def boom(*a, **k):
        raise Crash()
    monkeypatch.setattr(target, name, boom)


def test_recovery_restores_a_file_whose_record_stayed(root, monkeypatch):
    f = kept(root)
    f.with_suffix(".lrc").write_text("words", encoding="utf-8")
    real_remove = history.remove
    crash_at(monkeypatch, history, "remove")
    with pytest.raises(Crash):
        downloader.delete_kept(VID)
    monkeypatch.setattr(history, "remove", real_remove)
    assert not f.exists() and len(journal()) == 2
    downloader.recover_deletes()
    assert f.read_bytes() == b"audio"
    assert sorted(p.name for p in root.iterdir()) == ["Song.lrc", "Song.opus"] and journal() == {}


def test_recovery_finishes_a_delete_whose_record_went(root, monkeypatch):
    f = kept(root)
    bystander = root / "Bystander.opus"
    bystander.write_bytes(b"audio")
    real = os.unlink

    def die(path, *a, **k):
        if quarantined(path):
            raise Crash()
        return real(path, *a, **k)

    monkeypatch.setattr(os, "unlink", die)
    with pytest.raises(Crash):
        downloader.delete_kept(VID)
    monkeypatch.setattr(os, "unlink", real)
    assert history.get(VID) is None and not f.exists()
    downloader.recover_deletes()
    assert sorted(p.name for p in root.iterdir()) == ["Bystander.opus"] and journal() == {}


def test_recovery_touches_only_what_its_journal_names(root, tmp_path):
    (root / "Song.opus").write_bytes(b"audio")
    stray = root / (downloader.QUARANTINE_PREFIX + "0123456789abcdef")
    stray.write_bytes(b"not journaled")
    outside = tmp_path / "theirs"
    outside.write_bytes(b"x")
    linked = root / (downloader.QUARANTINE_PREFIX + "fedcba9876543210")
    linked.symlink_to(outside)
    downloader._journal_set("fedcba9876543210", {"parts": [], "name": "Gone.opus",
                                                 "quarantine": linked.name, "id": VID, "dev": 0, "ino": 0})
    downloader._journal_set("aaaaaaaaaaaaaaaa", {"parts": ["..", "x"], "name": "Escape.opus",
                                                 "quarantine": downloader.QUARANTINE_PREFIX + "aaaaaaaaaaaaaaaa",
                                                 "id": VID, "dev": 0, "ino": 0})
    downloader.recover_deletes()
    assert stray.read_bytes() == b"not journaled"
    assert linked.is_symlink() and outside.read_bytes() == b"x"
    assert (root / "Song.opus").exists()


def test_recovery_leaves_a_file_that_is_not_the_moved_one(root, monkeypatch):
    f = kept(root)
    real_remove = history.remove
    crash_at(monkeypatch, history, "remove")
    with pytest.raises(Crash):
        downloader.delete_kept(VID)
    monkeypatch.setattr(history, "remove", real_remove)
    history.remove(VID)
    (token, item), = journal().items()
    moved = root / item["quarantine"]
    moved.unlink()
    moved.write_bytes(b"someone else's file now")  # same name, another inode
    downloader.recover_deletes()
    assert moved.read_bytes() == b"someone else's file now"
    assert not f.exists()


# Linux may give a replacement the freed inode of the file it replaced. Writing over the file does the same on every
# filesystem: device and inode stay, so only the size or the modification time tells the two apart.
REUSED = pytest.mark.parametrize("content, mtime_change", [(b"other", 1_000_000), (b"longer audio", 0)],
                                 ids=["same size, another mtime", "another size, same mtime"])


def replace_reusing_inode(path, content, mtime_change):
    before = path.stat()
    path.write_bytes(content)
    os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns + mtime_change))
    after = path.stat()
    assert (after.st_dev, after.st_ino) == (before.st_dev, before.st_ino)
    assert (after.st_size == before.st_size) == (len(content) == len(b"audio"))
    assert (after.st_mtime_ns == before.st_mtime_ns) == (mtime_change == 0)


def crash_before_the_record_goes(root, monkeypatch):
    """A delete that died with its file moved: (the file's name, its hidden name, its journal token)."""
    f = kept(root)
    with monkeypatch.context() as m:
        crash_at(m, history, "remove")
        with pytest.raises(Crash):
            downloader.delete_kept(VID)
    (token, item), = journal().items()
    return f, root / item["quarantine"], token


@REUSED
def test_recovery_leaves_a_replacement_that_reused_the_inode(root, monkeypatch, content, mtime_change):
    f, moved, _ = crash_before_the_record_goes(root, monkeypatch)
    history.remove(VID)
    replace_reusing_inode(moved, content, mtime_change)
    downloader.recover_deletes()
    assert moved.read_bytes() == content and not f.exists()


@pytest.mark.parametrize("record_stayed", [True, False])
@pytest.mark.parametrize("absent", [("size", "mtime_ns"), ("size",), ("mtime_ns",)])
def test_recovery_leaves_a_journal_entry_that_cannot_prove_the_file(root, monkeypatch, record_stayed, absent):
    """An entry from before size and mtime were noted: the file and the entry stay as they are, for a person."""
    f, moved, token = crash_before_the_record_goes(root, monkeypatch)
    if not record_stayed:
        history.remove(VID)
    entry = {k: v for k, v in journal()[token].items() if k not in absent}
    downloader._journal_set(token, entry)
    downloader.recover_deletes()
    assert moved.read_bytes() == b"audio" and not f.exists()
    assert journal() == {token: entry}


# ---------- races: the folder or the owners change while it runs ----------

def test_a_folder_swapped_for_a_link_mid_delete_never_reaches_outside(client, root, tmp_path, monkeypatch):
    folder = root / "album"
    f = kept(root, name="album/Song.opus")
    outside = tmp_path / "outside"
    outside.mkdir()
    victim = outside / "Song.opus"
    victim.write_bytes(b"NOT REEF OWNED")
    real = os.rename
    swapped = []

    def swap_then_rename(src, dst, *a, **k):
        if not swapped and Path(str(src)).name == f.name:
            swapped.append(1)
            real(str(folder), str(root / "original-album"))
            folder.symlink_to(outside, target_is_directory=True)
        return real(src, dst, *a, **k)

    monkeypatch.setattr(os, "rename", swap_then_rename)
    resp = client.delete(f"/api/history/{VID}")
    monkeypatch.setattr(os, "rename", real)
    assert_refused(resp, 409, "changed", tmp_path)
    assert victim.read_bytes() == b"NOT REEF OWNED"
    assert (root / "original-album" / "Song.opus").read_bytes() == b"audio", "the moved file went back"
    assert history.get(VID) and journal() == {}


def test_a_file_swapped_after_the_check_is_put_back_not_deleted(client, root, tmp_path, monkeypatch):
    f = kept(root)
    real = os.rename
    swapped = []

    def swap_then_rename(src, dst, *a, **k):
        if not swapped and Path(str(src)).name == f.name:
            swapped.append(1)
            f.unlink()
            f.write_bytes(b"a different file under the same name")
        return real(src, dst, *a, **k)

    monkeypatch.setattr(os, "rename", swap_then_rename)
    resp = client.delete(f"/api/history/{VID}")
    monkeypatch.setattr(os, "rename", real)
    assert_refused(resp, 409, "changed", tmp_path)
    assert f.read_bytes() == b"a different file under the same name" and history.get(VID)


@REUSED
def test_a_swap_that_reused_the_inode_is_put_back_not_deleted(client, root, tmp_path, monkeypatch, content,
                                                              mtime_change):
    f = kept(root)
    real = os.rename
    swapped = []

    def swap_then_rename(src, dst, *a, **k):
        if not swapped and Path(str(src)).name == f.name:
            swapped.append(1)
            replace_reusing_inode(f, content, mtime_change)
        return real(src, dst, *a, **k)

    monkeypatch.setattr(os, "rename", swap_then_rename)
    resp = client.delete(f"/api/history/{VID}")
    monkeypatch.setattr(os, "rename", real)
    assert_refused(resp, 409, "changed", tmp_path)
    assert f.read_bytes() == content and history.get(VID) and journal() == {}


def test_a_concurrent_history_writer_waits_for_the_delete(client, root, monkeypatch):
    f = kept(root)
    real = os.rename
    state = {}

    def add_owner():
        history.add({"id": OTHER, "title": "Other", "file": str(f)})
        state["added_at"] = time.monotonic()

    def share_then_rename(src, dst, *a, **k):
        if "thread" not in state and Path(str(src)).name == f.name:
            state["thread"] = threading.Thread(target=add_owner)
            state["thread"].start()
            state["published_before_move"] = state["thread"].join(0.3) or not state["thread"].is_alive()
        return real(src, dst, *a, **k)

    monkeypatch.setattr(os, "rename", share_then_rename)
    resp = client.delete(f"/api/history/{VID}")
    done_at = time.monotonic()
    state["thread"].join(5)
    assert resp.status_code == 200
    assert state["published_before_move"] is False, "the other writer must not publish while the delete holds the file"
    assert state["added_at"] >= done_at - 0.05 or state["added_at"] > 0
    # The writer ran after the delete: its entry names a file that was already gone when it wrote it.
    assert history.get(OTHER) and not f.exists()


def test_an_owner_published_before_the_delete_keeps_its_file(client, root, tmp_path):
    f = kept(root)
    history.add({"id": OTHER, "title": "Other", "file": str(f)})
    assert_refused(client.delete(f"/api/history/{VID}"), 409, "shared_media", tmp_path)
    assert f.exists()


# ---------- long names ----------

@pytest.mark.parametrize("name", ["x" * 230 + ".opus", "é" * 115 + ".opus", "音" * 76 + ".flac"])
def test_a_long_valid_name_can_be_deleted(client, root, name):
    assert len(name.encode()) <= 235
    f = kept(root, name=name)
    f.with_suffix(".lrc").write_text("words", encoding="utf-8")
    resp = client.delete(f"/api/history/{VID}")
    assert resp.status_code == 200
    assert list(root.iterdir()) == [] and journal() == {}


def test_quarantine_names_stay_short():
    assert len(downloader.QUARANTINE_PREFIX) + 16 < 40
