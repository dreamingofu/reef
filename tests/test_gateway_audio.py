"""sources/gateway_audio.py, offline: host rules, URL checks, bounded fetches, the local tool runner's cancel / fence /
deadline handling (terminated and reaped), the private store's files and fences, and FLAC STREAMINFO parsing."""
import os
import shutil
import stat
import subprocess
import sys
import threading
import time

import pytest
from requests.structures import CaseInsensitiveDict

from sources import gateway_audio as audio

CDN_OK = audio.host_rule("audio.tidal.com", "manifest.tidal.com")


@pytest.mark.parametrize("host, ok", [
    ("sp-ad-fa.audio.tidal.com", True), ("a.b.manifest.tidal.com", True), ("audio.tidal.com", False),
    ("xaudio.tidal.com", False), ("a.audio.tidal.com.evil.example", False), ("evil.example", False),
    ("A.AUDIO.TIDAL.COM", False), ("-a.audio.tidal.com", False), ("", False), (None, False),
])
def test_host_rule_is_a_label_boundary_suffix(host, ok):
    assert CDN_OK(host) is ok


@pytest.mark.parametrize("url, out", [
    ("https://a.audio.tidal.com/x/1.mp4?token=a~b&c=d", "https://a.audio.tidal.com/x/1.mp4?token=a~b&c=d"),
    ("https://A.Audio.Tidal.com/x", "https://a.audio.tidal.com/x"),
    ("https://a.audio.tidal.com:443/x", "https://a.audio.tidal.com/x"),
    ("https://a.audio.tidal.com:8443/x", None), ("http://a.audio.tidal.com/x", None),
    ("https://u:p@a.audio.tidal.com/x", None), ("https://u@a.audio.tidal.com/x", None),
    ("https://a.audio.tidal.com/x#frag", None), ("https://a.audio.tidal.com/x y", None),
    ("https://a.audio.tidal.com/x\r\nHost: evil", None), ('https://a.audio.tidal.com/"x', None),
    ("https://[::1/x", None), ("https://a.audio.tidal.com:99999999/x", None), ("//a.audio.tidal.com/x", None),
    ("https://evil.example/x", None), ("", None), (None, None), (b"https://a.audio.tidal.com/x", None),
    ("https://a.audio.tidal.com/" + "a" * 5000, None),
])
def test_checked_url(url, out):
    assert audio.checked_url(url, CDN_OK) == out


def test_checked_url_relative_and_malformed_bases_never_raise():
    base = "https://a.audio.tidal.com/dir/seg.mp4?t=1"
    assert audio.checked_url("other.mp4", CDN_OK, base=base) == "https://a.audio.tidal.com/dir/other.mp4"
    assert audio.checked_url("https://evil.example/x", CDN_OK, base=base) is None
    assert audio.checked_url("//evil.example/x", CDN_OK, base=base) is None
    assert audio.checked_url("http://[bad", CDN_OK, base=base) is None
    assert audio.checked_url("x", CDN_OK, base="https://[::1") is None


# ---------- fetch ----------

class Resp:
    def __init__(self, status=200, body=b"", headers=None):
        self.status_code, self._body = status, body
        self.headers = CaseInsensitiveDict(headers or {})

    def iter_content(self, size):
        for i in range(0, len(self._body), size):
            yield self._body[i:i + size]

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


class Session:
    def __init__(self, answers):
        self.answers, self.calls = list(answers), []

    def get(self, url, headers=None, timeout=None, stream=False, allow_redirects=True):
        assert allow_redirects is False and stream and timeout[0] <= 5 and timeout[1] <= 15
        self.calls.append((url, dict(headers or {})))
        a = self.answers.pop(0)
        if isinstance(a, BaseException):
            raise a
        return a


def budget(s=10, **k):
    return audio.Budget(s, **k)


def test_fetch_follows_only_checked_redirects_and_bounds_bodies():
    s = Session([Resp(302, headers={"Location": "/y.mp4?t=2"}), Resp(200, b"abc", {"Content-Length": "3"})])
    assert audio.fetch(s, "https://a.audio.tidal.com/x.mp4", CDN_OK, budget=budget(), max_bytes=10)[2] == b"abc"
    assert [u for u, _ in s.calls] == ["https://a.audio.tidal.com/x.mp4", "https://a.audio.tidal.com/y.mp4?t=2"]
    s = Session([Resp(302, headers={"Location": "https://evil.example/y"})])
    with pytest.raises(audio.Refused) as e:
        audio.fetch(s, "https://a.audio.tidal.com/x", CDN_OK, budget=budget(), max_bytes=10)
    assert e.value.reason == "redirect" and len(s.calls) == 1
    s = Session([Resp(302, headers={"Location": "https://a.audio.tidal.com/x"})] * 5)
    with pytest.raises(audio.Refused):
        audio.fetch(s, "https://a.audio.tidal.com/x", CDN_OK, budget=budget(), max_bytes=10)
    with pytest.raises(audio.Refused) as e:
        audio.fetch(Session([Resp(200, b"x" * 11)]), "https://a.audio.tidal.com/x", CDN_OK, budget=budget(),
                    max_bytes=10)
    assert e.value.reason == "size"
    with pytest.raises(audio.Refused):  # a Content-Length over the cap is refused before reading
        audio.fetch(Session([Resp(200, b"", {"Content-Length": "999"})]), "https://a.audio.tidal.com/x", CDN_OK,
                    budget=budget(), max_bytes=10)
    with pytest.raises(audio.FetchFailed) as e:  # a body shorter than its Content-Length is not a file
        audio.fetch(Session([Resp(200, b"ab", {"Content-Length": "5"})] * 2), "https://a.audio.tidal.com/x", CDN_OK,
                    budget=budget(), max_bytes=10)
    assert e.value.reason == "network"
    head = audio.fetch(Session([Resp(200, b"x" * 100, {"Content-Length": "100"})]), "https://a.audio.tidal.com/x",
                       CDN_OK, budget=budget(), max_bytes=10, head=True)
    assert head[2] == b"x" * 10
    with pytest.raises(audio.Refused):
        audio.fetch(Session([]), "https://evil.example/x", CDN_OK, budget=budget(), max_bytes=10)


def test_fetch_errors_never_carry_the_url():
    import requests
    s = Session([requests.ConnectionError("https://a.audio.tidal.com/x?token=SECRET"),
                 requests.ConnectionError("https://a.audio.tidal.com/x?token=SECRET")])
    with pytest.raises(audio.FetchFailed) as e:
        audio.fetch(s, "https://a.audio.tidal.com/x?token=SECRET", CDN_OK, budget=budget(), max_bytes=10)
    assert "SECRET" not in str(e.value) and e.value.__cause__ is None and e.value.__context__ is None
    assert len(s.calls) == 2


# ---------- download_file ----------

def _files(tmp_path):
    return [p for p in tmp_path.rglob("*") if p.is_file()]


@pytest.mark.parametrize("headers", [{"Content-Length": "200000"}, {}])  # with a length, or read to its end
def test_download_file_writes_one_private_whole_file(tmp_path, headers):
    body = os.urandom(200_000)
    store = audio.Store(base_dir=str(tmp_path))
    s = Session([Resp(302, headers={"Location": "/b/x.bin?sig=2"}), Resp(200, body, headers)])
    path, size = audio.download_file(s, "https://a.audio.tidal.com/x.bin?sig=1", CDN_OK, store=store,
                                     budget=budget(), limits=audio.Limits(), suffix=".enc", headers={"User-Agent": "UA"})
    assert size == len(body) and open(path, "rb").read() == body
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600 and os.path.basename(path).endswith(".enc")
    assert "x.bin" not in path and "sig" not in path
    assert [h for _, h in s.calls] == [{"User-Agent": "UA"}] * 2  # only the caller's plain headers, every hop


def test_download_file_retries_cleanly_and_deletes_on_failure(tmp_path):
    import requests
    store = audio.Store(base_dir=str(tmp_path))
    limits = audio.Limits()
    url = "https://a.audio.tidal.com/x"
    # A dropped connection is retried once from an empty file, never appended to the first try's bytes.
    s = Session([Resp(503), Resp(200, b"abcdef", {"Content-Length": "6"})])
    path, _ = audio.download_file(s, url, CDN_OK, store=store, budget=budget(), limits=limits, suffix=".enc")
    assert open(path, "rb").read() == b"abcdef"
    store.discard(path)
    for answers, err, reason in (
            ([Resp(200, b"ab", {"Content-Length": "5"})] * 2, audio.FetchFailed, "network"),  # ends short
            ([Resp(200, b"x" * 11)], audio.Refused, "size"),
            ([Resp(200, b"")], audio.Refused, "size"),
            ([Resp(302, headers={"Location": "https://evil.example/x"})], audio.Refused, "redirect"),
            ([Resp(403)], audio.FetchFailed, "expired"),
            ([requests.ConnectionError("x")] * 2, audio.FetchFailed, "network")):
        with pytest.raises(err) as e:
            audio.download_file(Session(answers), url, CDN_OK, store=store, budget=budget(), limits=limits,
                                suffix=".enc", max_bytes=10)
        assert e.value.reason == reason and _files(tmp_path) == []
    with pytest.raises(audio.Refused):  # never asked off the allowed hosts
        audio.download_file(Session([]), "https://evil.example/x", CDN_OK, store=store, budget=budget(),
                            limits=limits, suffix=".enc")
    assert _files(tmp_path) == []


def test_download_file_fence_closing_on_the_final_chunk_keeps_nothing(tmp_path):
    store = audio.Store(base_dir=str(tmp_path))
    open_ = [True]

    class Last(Resp):
        def iter_content(self, size):
            yield self._body[:5]
            open_[0] = False  # clear()/forget() lands while the last chunk is in flight
            yield self._body[5:]
    s = Session([Last(200, b"0123456789", {"Content-Length": "10"})])
    with pytest.raises(audio.Superseded):
        audio.download_file(s, "https://a.audio.tidal.com/x", CDN_OK, store=store,
                            budget=budget(fence=lambda: open_[0]), limits=audio.Limits(), suffix=".enc")
    assert _files(tmp_path) == []


def test_budget_cancel_fence_deadline():
    ev = threading.Event()
    b = audio.Budget(10, cancel=ev)
    b.check()
    ev.set()
    with pytest.raises(audio.Cancelled):
        b.check()
    with pytest.raises(audio.Superseded):
        audio.Budget(10, fence=lambda: False).check()
    with pytest.raises(audio.DeadlineExceeded):
        audio.Budget(0).check()


# ---------- the tool runner ----------

SLEEP = shutil.which("sleep") or "/bin/sleep"


def test_run_tool_terminates_and_reaps_on_cancel():
    ev = threading.Event()
    threading.Timer(0.3, ev.set).start()
    seen = {}
    real_popen = subprocess.Popen

    def popen(*a, **k):
        seen["proc"] = real_popen(*a, **k)
        return seen["proc"]
    t0 = time.monotonic()
    with pytest.MonkeyPatch.context() as mp:
        mp.setattr(audio.subprocess, "Popen", popen)
        with pytest.raises(audio.Cancelled):
            audio.run_tool([SLEEP, "30"], budget=audio.Budget(60, cancel=ev), timeout_s=60)
    assert time.monotonic() - t0 < 5
    assert seen["proc"].returncode is not None  # reaped, not left as a zombie


def test_run_tool_fence_and_deadline_and_timeout_stop_the_process():
    gen = {"ok": True}
    threading.Timer(0.3, lambda: gen.update(ok=False)).start()
    t0 = time.monotonic()
    with pytest.raises(audio.Superseded):
        audio.run_tool([SLEEP, "30"], budget=audio.Budget(60, fence=lambda: gen["ok"]), timeout_s=60)
    with pytest.raises(audio.DeadlineExceeded):
        audio.run_tool([SLEEP, "30"], budget=audio.Budget(0.5), timeout_s=60)
    with pytest.raises(audio.DeadlineExceeded):
        audio.run_tool([SLEEP, "30"], budget=audio.Budget(60), timeout_s=0.5)
    assert time.monotonic() - t0 < 8


def test_run_tool_has_no_shell_and_bounds_output(tmp_path):
    marker = tmp_path / "pwned"
    with pytest.raises(audio.ToolFailed):  # the argument is one literal argv entry, never shell text
        audio.run_tool(["/bin/sh", "-c", "exit 3", f"; touch {marker}"], budget=budget(), timeout_s=5)
    assert not marker.exists()
    head = [sys.executable, "-c", "import sys; sys.stdout.write('x' * 200000)"]
    with pytest.raises(audio.Refused):
        audio.run_tool(head, budget=budget(), timeout_s=10, capture_max=1000)
    with pytest.raises(audio.ToolMissing):
        audio.run_tool(["sleep", "1"], budget=budget(), timeout_s=5)  # not an absolute, vetted path


def test_run_tool_refuses_a_growing_output_over_its_cap(tmp_path):
    out = tmp_path / "grow"
    code = f"import time\nf=open({str(out)!r},'wb')\nwhile True:\n    f.write(b'x'*65536); f.flush(); time.sleep(0.01)"
    with pytest.raises(audio.Refused) as e:
        audio.run_tool([sys.executable, "-c", code], budget=budget(), timeout_s=20, watch=str(out), watch_max=200_000)
    assert e.value.reason == "size"


def test_find_tool_vets_paths(tmp_path, monkeypatch):
    fake = tmp_path / "ffmpeg"
    fake.write_text("#!/bin/sh\n")
    fake.chmod(0o644)  # not executable
    monkeypatch.setattr(audio.shutil, "which", lambda n: str(fake))
    with pytest.raises(audio.ToolMissing) as e:
        audio.find_tool("ffmpeg", dirs=())
    assert "install" in str(e.value)
    fake.chmod(0o755)
    assert audio.find_tool("ffmpeg", dirs=()) == os.path.realpath(fake)
    monkeypatch.setattr(audio.shutil, "which", lambda n: "relative/ffmpeg")
    with pytest.raises(audio.ToolMissing):
        audio.find_tool("ffmpeg", dirs=())
    with pytest.raises(audio.ToolMissing):
        audio.find_tool("rm")


# ---------- the store ----------

def test_store_files_are_private_random_and_fenced(tmp_path):
    store = audio.Store(base_dir=str(tmp_path), max_files=2)
    assert list(tmp_path.iterdir()) == []  # nothing on disk before the first file
    path, fd = store.new_file(".flac")
    os.write(fd, b"fLaC")
    os.close(fd)
    d = os.path.dirname(path)
    assert stat.S_IMODE(os.stat(d).st_mode) == 0o700 and stat.S_IMODE(os.stat(path).st_mode) == 0o600
    assert os.path.basename(d).startswith(f"reef-audio-{os.getpid()}-")
    with pytest.raises(audio.Superseded):
        store.publish("1", path, lambda: False)
    assert not os.path.exists(path) and store.keys() == []
    paths = []
    for key in ("1", "2", "3"):
        p, fd = store.new_file(".flac")
        os.close(fd)
        store.publish(key, p, lambda: True)
        paths.append(p)
    assert store.keys() == ["2", "3"] and not os.path.exists(paths[0])  # the oldest went over max_files
    assert store.alive("3", paths[2]) and not store.alive("3", paths[1])
    os.unlink(paths[2])
    os.symlink(paths[1], paths[2])
    assert not store.alive("3", paths[2])  # a swapped-in symlink is not the file Reef made
    store.forget("2")
    assert not os.path.exists(paths[1])
    with pytest.raises(ValueError):
        store.new_file("../x")


def test_store_ttl_and_entry_contract(tmp_path):
    now = [100.0]
    store = audio.Store(base_dir=str(tmp_path), ttl_s=60, monotonic=lambda: now[0])
    p, fd = store.new_file(".flac")
    os.close(fd)
    tag = store.publish("1", p, lambda: True)
    entry = {"file": p, "mime": "audio/flac", "ext": "flac", "protocol": "file", "materialized": {"id": tag}}
    assert audio.file_entry_ok(store, "1", entry)
    assert not audio.file_entry_ok(store, "1", {**entry, "materialized": {"id": "0" * 16}})  # another publish
    for bad in ({**entry, "file": "/etc/passwd"}, {**entry, "mime": "audio/mp4"}, {**entry, "protocol": "progressive"},
                {**entry, "materialized": {"id": "x"}}, {**entry, "file": "rel.flac"}, {**entry, "ext": "mp3"},
                "x", None):
        assert not audio.file_entry_ok(store, "1", bad)
    assert not audio.file_entry_ok(store, "2", entry)
    now[0] += 61
    assert not audio.file_entry_ok(store, "1", entry)  # stale
    p2, fd = store.new_file(".flac")
    os.close(fd)
    store.publish("2", p2, lambda: True)
    assert not os.path.exists(p) and store.keys() == ["2"]  # the stale one went at the next publish
    store.clear()
    assert not os.path.exists(p2) and store.keys() == []


def test_dead_process_directories_are_swept(tmp_path):
    dead = subprocess.Popen([sys.executable, "-c", "pass"])
    dead.wait()
    stale = tmp_path / f"reef-audio-{dead.pid}-abc123"
    stale.mkdir(mode=0o700)
    (stale / "old.flac").write_bytes(b"x")
    alive = tmp_path / f"reef-audio-{os.getppid()}-keep"
    alive.mkdir(mode=0o700)
    other = tmp_path / "reef-audio-notes"
    other.mkdir()
    store = audio.Store(base_dir=str(tmp_path))
    store.directory()
    assert not stale.exists() and alive.exists() and other.exists()


# ---------- FLAC / MP4 parsing ----------

def test_flac_streaminfo():
    x = (44100 << 44) | (1 << 41) | (15 << 36) | 529200
    head = b"fLaC" + bytes([0x80]) + (34).to_bytes(3, "big") + (4096).to_bytes(2, "big") * 2 + b"\0" * 6 + \
        x.to_bytes(8, "big") + b"\0" * 16
    si = audio.flac_streaminfo(head)
    assert si == {"sample_rate": 44100, "channels": 2, "bits": 16, "total_samples": 529200, "duration": 12.0}
    assert audio.flac_streaminfo(b"ID3" + head[3:]) is None and audio.flac_streaminfo(head[:30]) is None
    assert audio.flac_streaminfo(head[:4] + bytes([0x81]) + head[5:]) is None  # first block not STREAMINFO
    zero = audio.flac_streaminfo(head[:18] + ((44100 << 44) | (1 << 41) | (15 << 36)).to_bytes(8, "big") + head[26:])
    assert zero["duration"] is None  # an unknown length is not claimed


def test_mp4_box_walk_refuses_malformed_boxes():
    with pytest.raises(audio.Refused):
        list(audio.mp4_boxes(b"\x00\x00\x00\x07ftyp"))
    with pytest.raises(audio.Refused):
        list(audio.mp4_boxes(b"\x00\x00\x01\x00moov" + b"\0" * 8))  # claims more than there is
    with pytest.raises(audio.Refused):
        list(audio.mp4_boxes(b"\x00\x00\x00\x08\x00\x01\x02\x03"))  # not a box type
    nested = b""
    for _ in range(12):
        nested = (8 + len(nested)).to_bytes(4, "big") + b"moov" + nested
    with pytest.raises(audio.Refused):
        list(audio.mp4_boxes(nested))
    with pytest.raises(audio.Refused) as e:
        audio.check_fmp4_segment(b"\x00\x00\x00\x08moof\x00\x00\x00\x08mdat\x00\x00\x00\x08senc")
    assert e.value.reason in ("encrypted", "format")


# ---------- fMP4 init: exactly one FLAC audio track, from real FFmpeg muxes ----------

FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
needs_ffmpeg = pytest.mark.skipif(not os.path.exists(FFMPEG), reason="needs ffmpeg")
SINE = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate={rate}:duration=1"]
FRAGMENTED = ["-strict", "-2", "-movflags", "empty_moov+frag_keyframe+default_base_moof", "-f", "mp4", "out.mp4"]


def _ffmpeg(tmp_path, *args):
    subprocess.run([FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", *args], cwd=tmp_path, check=True)
    return (tmp_path / "out.mp4").read_bytes()


def _kinds(data):
    return [k for k, *_ in audio.mp4_boxes(data)]


@needs_ffmpeg
@pytest.mark.parametrize("rate, fmt, extra", [(44100, "s16", []), (96000, "s32", ["-bits_per_raw_sample", "24"])])
def test_single_flac_dash_init_passes(tmp_path, rate, fmt, extra):
    sine = [a.format(rate=rate) for a in SINE]
    subprocess.run([FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", *sine, "-ac", "2", "-c:a", "flac",
                    "-sample_fmt", fmt, *extra, "-f", "dash", "-seg_duration", "4", "-init_seg_name", "init.mp4",
                    "-media_seg_name", "seg-$Number$.m4s", "out.mpd"], cwd=tmp_path, check=True)
    audio.check_fmp4_init((tmp_path / "init.mp4").read_bytes())
    for seg in tmp_path.glob("seg-*.m4s"):
        audio.check_fmp4_segment(seg.read_bytes())


@needs_ffmpeg
@pytest.mark.parametrize("case, inputs, codecs", [
    ("aac+flac", ["a", "a"], ["-c:a:0", "aac", "-c:a:1", "flac"]),
    ("flac+aac", ["a", "a"], ["-c:a:0", "flac", "-c:a:1", "aac"]),
    ("flac+flac", ["a", "a"], ["-c:a", "flac"]),
    ("flac+video", ["a", "v"], ["-c:a", "flac", "-c:v", "mpeg4"]),
    ("video+flac", ["v", "a"], ["-c:a", "flac", "-c:v", "mpeg4"]),
])
def test_init_with_competing_tracks_is_refused(tmp_path, case, inputs, codecs):
    """FFmpeg muxes a FLAC track beside an AAC, second FLAC or video track: the fLaC/dfLa boxes are all there, but
    the converter could pick the wrong track, so the init is refused before any tool runs."""
    args = []
    for kind in inputs:
        args += [a.format(rate=44100) for a in SINE] if kind == "a" else \
            ["-f", "lavfi", "-i", "testsrc=size=64x64:rate=10:duration=1"]
    data = _ffmpeg(tmp_path, *args, "-map", "0", "-map", "1", *codecs, *FRAGMENTED)
    kinds = _kinds(data)
    assert b"fLaC" in kinds and b"dfLa" in kinds and kinds.count(b"trak") == 2, case
    with pytest.raises(audio.Refused) as e:
        audio.check_fmp4_init(data)
    assert e.value.reason == "format", case


@needs_ffmpeg
def test_init_whose_only_track_is_not_flac_is_refused(tmp_path):
    single = _ffmpeg(tmp_path, *[a.format(rate=44100) for a in SINE], "-c:a", "flac", *FRAGMENTED)
    audio.check_fmp4_init(single)
    # The hdlr of the one track says video, not sound.
    with pytest.raises(audio.Refused) as e:
        audio.check_fmp4_init(single.replace(b"soun", b"vide", 1))
    assert e.value.reason == "format"


@needs_ffmpeg
@pytest.mark.parametrize("extra_entry", [b"mp4a", b"fLaC"])
def test_init_whose_track_has_a_second_sample_entry_is_refused(tmp_path, extra_entry):
    """One track, but its stsd lists the fLaC entry plus a second one (AAC or another FLAC)."""
    single = _ffmpeg(tmp_path, *[a.format(rate=44100) for a in SINE], "-c:a", "flac", *FRAGMENTED)
    boxes = list(audio.mp4_boxes(single))
    (fs, fe), = [(s, e) for k, s, e, _ in boxes if k == b"fLaC"]
    (ss, se), = [(s, e) for k, s, e, _ in boxes if k == b"stsd"]
    entry = single[fs - 8:fe]
    entry = entry[:4] + extra_entry + entry[8:]
    out = bytearray(single[:fe] + entry + single[fe:])
    out[ss + 4:ss + 8] = (2).to_bytes(4, "big")
    for k, s, e, _ in boxes:  # every box around the stsd grows by the copied entry
        if s <= ss and se <= e:
            out[s - 8:s - 4] = (e - s + 8 + len(entry)).to_bytes(4, "big")
    assert [k for k, *_ in audio.mp4_boxes(bytes(out))].count(b"stsd") == 1
    with pytest.raises(audio.Refused) as e:
        audio.check_fmp4_init(bytes(out))
    assert e.value.reason == "format"
