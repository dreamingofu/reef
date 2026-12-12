#!/usr/bin/env python3
"""Set up TIDAL on this Reef server: save the owner's TIDAL app client ID (a public PKCE client: no secret).

Run it on the server, from the Reef checkout, as the user Reef runs as:

    python3 tools/configure_tidal.py

It asks for the client ID on the terminal (never from the command line, the environment or a file name, and it is
never printed), then saves it through the accepted direct client (sources/tidal_direct.write_config) in TIDAL's
private directory next to Reef's history file: direct_provider_connections/tidal (both 0700, Git-ignored). Only
those two directories are ever created; the history file's own directory is never created, changed or chmod-ed, and
an existing direct_provider_connections that isn't a private directory of this user is refused, never repaired.
The parent is checked and then used through its open descriptor, so a path swapped in meanwhile isn't followed.

Afterwards: register exactly reef://provider-oauth/td as the TIDAL app's redirect URI, restart Reef (it reads the
setup once per process), and link TIDAL from the iPhone app's Settings. See docs/sources/tidal_direct.md.
"""
import getpass
import os
import stat
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

import config  # noqa: E402  (reads reef.env, as the server does, for REEF_HISTORY_FILE)
from sources import provider_connections, tidal_direct  # noqa: E402

DONE = """TIDAL is set up on this Reef server.
Next:
  1. In your TIDAL app (developer.tidal.com), the redirect URI must be exactly: {callback}
     and the app must allow the scopes: {scopes}
  2. Restart Reef: it reads this setup only when it starts.
  3. In the iPhone app, open Settings > Services and link TIDAL.
"""


class Refused(Exception):
    """A fixed message for the owner; nothing from the client ID or the environment."""


def _private_dir(parent_fd, name):
    """An fd for `name` inside `parent_fd`: created 0700 when missing, else it must already be a real directory
    (not a symlink) of this user with no group/other access. Only a directory made here is chmod-ed."""
    created = False
    try:
        os.mkdir(name, 0o700, dir_fd=parent_fd)
        created = True
    except FileExistsError:
        pass
    except OSError:
        raise Refused(f"Couldn't create {name}/ next to Reef's history file.") from None
    try:
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent_fd)
    except OSError:
        raise Refused(f"{name}/ next to Reef's history file isn't a directory (or is a symlink).") from None
    try:
        st = os.fstat(fd)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid():
            raise Refused(f"{name}/ next to Reef's history file isn't this user's directory.")
        if created:
            os.fchmod(fd, 0o700)  # the umask may have taken bits; 0700 exactly, on the directory made here only
        elif st.st_mode & 0o077:
            raise Refused(f"{name}/ next to Reef's history file is open to other users. Fix or remove it first.")
    except BaseException:
        os.close(fd)
        raise
    return fd


def configure(history_file, read_client_id):
    """Save the client ID `read_client_id()` returns for the server whose history file is `history_file`.
    Raises Refused (fixed text) or tidal_direct.TidalDirectError."""
    client_id = read_client_id()
    if not isinstance(client_id, str) or not tidal_direct.CLIENT_ID.match(client_id.strip()):
        raise Refused("That isn't a TIDAL client ID (8-128 letters, digits, . _ ~ -).")  # nothing created
    base = os.path.dirname(os.path.abspath(os.fspath(history_file)))
    try:
        base_fd = os.open(base, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    except OSError:
        raise Refused("Reef's history file directory doesn't exist. Start Reef once, or check REEF_HISTORY_FILE.") \
            from None
    try:
        direct_fd = _private_dir(base_fd, provider_connections.DIRECT_DIR)
    finally:
        os.close(base_fd)
    cwd = os.open(".", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        # write_config takes a path: hand it one relative to the checked directory's descriptor, so a symlink or
        # another directory swapped in at the same name meanwhile is never followed.
        os.fchdir(direct_fd)
        tidal_direct.write_config(provider_connections.TIDAL_DIR, client_id)
    finally:
        os.fchdir(cwd)
        os.close(cwd)
        os.close(direct_fd)


def _prompt():
    if sys.stdin.isatty():
        return getpass.getpass("TIDAL app client ID (not shown): ")
    return sys.stdin.readline(256)


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv:
        print(__doc__.strip(), file=sys.stderr)
        print("\nThis tool takes no arguments: it asks for the client ID itself.", file=sys.stderr)
        return 2
    try:
        configure(config.HISTORY_FILE, _prompt)
    except Refused as e:
        print(f"Not saved: {e}", file=sys.stderr)
        return 1
    except tidal_direct.TidalDirectError as e:
        hint = "That isn't a TIDAL client ID (8-128 letters, digits, . _ ~ -)." if e.reason == "config_invalid" \
            else "TIDAL's private directory or file isn't safe or writable."
        print(f"Not saved: {hint}", file=sys.stderr)
        return 1
    except (KeyboardInterrupt, EOFError):
        print("\nNot saved.", file=sys.stderr)
        return 1
    print(DONE.format(callback=tidal_direct.CALLBACK, scopes=" ".join(tidal_direct.SCOPES)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
