"""tools/configure_tidal.py: the local setup step that saves the owner's TIDAL app client ID (public PKCE client, no
secret) next to Reef's history file. Private directories only, created only where they're missing, never a chmod
of anything that was already there, never followed through a symlink, and the ID is never taken from argv/env or
printed. Offline: no network, no TIDAL."""
import json
import os
import stat
import subprocess
import sys
from pathlib import Path

import pytest

from sources import provider_connections as pc
from sources import tidal_direct as td
from tools import configure_tidal as cli

ROOT = Path(__file__).resolve().parent.parent
CLIENT = "reefClient_123"


@pytest.fixture
def home(tmp_path):
    base = tmp_path / "reef-data"
    base.mkdir()
    os.chmod(base, 0o755)
    return base


def mode(path):
    return stat.S_IMODE(os.lstat(path).st_mode)


def tree(path):
    return sorted(str(p.relative_to(path)) for p in Path(path).rglob("*"))


@pytest.mark.parametrize("umask", [0o022, 0o077, 0o000, 0o277])
def test_saves_the_client_id_in_private_directories_whatever_the_umask(home, umask):
    old = os.umask(umask)
    try:
        cli.configure(home / "history.json", lambda: f" {CLIENT}\n")
    finally:
        os.umask(old)
    direct, tidal = home / pc.DIRECT_DIR, home / pc.DIRECT_DIR / pc.TIDAL_DIR
    assert (mode(direct), mode(tidal), mode(tidal / "config.json")) == (0o700, 0o700, 0o600)
    assert json.loads((tidal / "config.json").read_text()) == {"version": 1, "client_id": CLIENT}
    assert tree(home) == [pc.DIRECT_DIR, f"{pc.DIRECT_DIR}/tidal", f"{pc.DIRECT_DIR}/tidal/config.json"]
    assert mode(home) == 0o755  # the history file's own directory is never changed
    assert str(tidal) == pc.tidal_dir(home / "history.json")
    status = td.TidalDirect(tidal).status()
    assert status["state"] == "not_connected" and status["authorization"] == "none"


def test_running_it_again_replaces_the_id_and_keeps_the_directories(home):
    cli.configure(home / "history.json", lambda: CLIENT)
    cli.configure(home / "history.json", lambda: "anotherClient_99")
    config = home / pc.DIRECT_DIR / "tidal" / "config.json"
    assert json.loads(config.read_text())["client_id"] == "anotherClient_99" and mode(config) == 0o600


@pytest.mark.parametrize("bad", ["", "short", "has space in it", "x" * 129, "évilclient", "a/b/c/d/e/f", None])
def test_a_bad_client_id_creates_nothing(home, bad):
    with pytest.raises(cli.Refused):
        cli.configure(home / "history.json", lambda: bad)
    assert tree(home) == []


def test_a_missing_history_directory_is_refused_not_created(tmp_path):
    with pytest.raises(cli.Refused):
        cli.configure(tmp_path / "nope" / "history.json", lambda: CLIENT)
    assert not (tmp_path / "nope").exists()


@pytest.mark.parametrize("bits", [0o750, 0o705, 0o777, 0o711])
def test_an_existing_open_direct_directory_is_refused_never_repaired(home, bits):
    direct = home / pc.DIRECT_DIR
    direct.mkdir()
    os.chmod(direct, bits)
    with pytest.raises(cli.Refused):
        cli.configure(home / "history.json", lambda: CLIENT)
    assert mode(direct) == bits and tree(direct) == []


def test_a_symlinked_direct_directory_is_refused_and_its_target_untouched(home, tmp_path):
    target = tmp_path / "elsewhere"
    target.mkdir(mode=0o700)
    os.symlink(target, home / pc.DIRECT_DIR)
    with pytest.raises(cli.Refused):
        cli.configure(home / "history.json", lambda: CLIENT)
    assert tree(target) == [] and os.path.islink(home / pc.DIRECT_DIR)


def test_a_file_in_place_of_the_directory_is_refused(home):
    (home / pc.DIRECT_DIR).write_text("x")
    with pytest.raises(cli.Refused):
        cli.configure(home / "history.json", lambda: CLIENT)
    assert (home / pc.DIRECT_DIR).read_text() == "x"


def test_an_unsafe_existing_tidal_directory_is_refused_by_the_accepted_writer(home):
    direct = home / pc.DIRECT_DIR
    direct.mkdir(mode=0o700)
    (direct / "tidal").mkdir()
    os.chmod(direct / "tidal", 0o755)
    with pytest.raises(td.StoreError):
        cli.configure(home / "history.json", lambda: CLIENT)
    assert mode(direct / "tidal") == 0o755 and tree(direct / "tidal") == []


def test_a_swap_after_the_check_is_never_followed(home, tmp_path, monkeypatch):
    """The checked directory is moved away and a symlink to elsewhere put in its place between the check and the
    write: the write still lands in the checked directory (through its descriptor), never in the symlink's target."""
    target = tmp_path / "attacker"
    target.mkdir(mode=0o700)
    real = td.write_config
    moved = tmp_path / "moved-direct"

    def swap_then_write(path, client_id):
        os.rename(home / pc.DIRECT_DIR, moved)
        os.symlink(target, home / pc.DIRECT_DIR)
        return real(path, client_id)

    monkeypatch.setattr(td, "write_config", swap_then_write)
    before = os.getcwd()
    cli.configure(home / "history.json", lambda: CLIENT)
    assert tree(target) == []
    assert json.loads((moved / "tidal" / "config.json").read_text())["client_id"] == CLIENT
    assert os.getcwd() == before  # the working directory is restored


def run(tmp_path, args=(), stdin=""):
    env = {**os.environ, "REEF_HISTORY_FILE": str(tmp_path / "history.json"), "REEF_SETTINGS_FILE":
           str(tmp_path / "settings.json"), "REEF_TMP_DIR": str(tmp_path / "tmp"), "TMPDIR": str(tmp_path)}
    env.pop("REEF_TIDAL_CLIENT_ID", None)
    return subprocess.run([sys.executable, "tools/configure_tidal.py", *args], cwd=ROOT, env=env, input=stdin,
                          capture_output=True, text=True, timeout=60)


def test_the_cli_reads_the_id_from_stdin_and_never_prints_it(tmp_path):
    r = run(tmp_path, stdin=CLIENT + "\nignored\n")
    assert r.returncode == 0, r.stderr
    assert CLIENT not in r.stdout + r.stderr
    assert "reef://provider-oauth/td" in r.stdout and "user.read playback" in r.stdout and "Restart Reef" in r.stdout
    config = tmp_path / pc.DIRECT_DIR / "tidal" / "config.json"
    assert json.loads(config.read_text())["client_id"] == CLIENT and mode(config) == 0o600


def test_the_cli_takes_no_arguments_so_no_id_on_the_command_line(tmp_path):
    r = run(tmp_path, args=[CLIENT], stdin=CLIENT + "\n")
    assert r.returncode == 2 and CLIENT not in r.stdout + r.stderr
    assert not (tmp_path / pc.DIRECT_DIR).exists()


def test_the_cli_refuses_a_bad_id_with_fixed_text(tmp_path):
    r = run(tmp_path, stdin="not a client id\n")
    assert r.returncode == 1 and "not a client id" not in r.stdout + r.stderr and "Not saved" in r.stderr
    assert not (tmp_path / pc.DIRECT_DIR).exists()
