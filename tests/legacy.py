"""Retired providers for their own isolated tests. Reef's runtime imports none of this.

Amazon Music, Deezer, Qobuz, TIDAL, JioSaavn, Bugs, Melon and Genie are no longer Reef sources (sources/__init__.py), but
their modules and tests stay. `install` puts their settings (off) and the signed-session registry back for one test, and
`app` is a second instance of Reef's app with the connections Blueprint (connection_api.py) registered, as it was."""
import importlib.util
from pathlib import Path

import connection_api
import settings
import sources
from sources import amazon, bugs_catalog, deezer, genie_catalog, jiosaavn, melon_catalog, qobuz, tidal

SIGNED = {"am": (amazon.SOURCE, amazon.AmazonError), "dz": (deezer.SOURCE, deezer.DeezerError),
          "qb": (qobuz.SOURCE, qobuz.QobuzError), "td": (tidal.SOURCE, tidal.TidalError)}
SIGNED_FLAGS = {amazon.FLAG: "am", deezer.FLAG: "dz", qobuz.FLAG: "qb", tidal.FLAG: "td"}
CATALOGS = {"bugs_music": bugs_catalog.SOURCE, "melon_music": melon_catalog.SOURCE, "genie_music": genie_catalog.SOURCE}
FLAGS = ("jiosaavn", *CATALOGS, *SIGNED_FLAGS)
ALL = [jiosaavn.SOURCE, *CATALOGS.values(), *(src for src, _ in SIGNED.values())]


def install(monkeypatch):
    for flag in FLAGS:
        monkeypatch.setitem(settings.SCHEMA, flag, {"type": "bool", "default": lambda: False, "label": flag, "help": ""})
    for key, value in SIGNED.items():
        monkeypatch.setitem(sources.SIGNED, key, value)
    for flag, key in SIGNED_FLAGS.items():
        monkeypatch.setitem(sources.SIGNED_FLAGS, flag, key)


def _load_app():
    spec = importlib.util.spec_from_file_location("legacy_app", Path(__file__).resolve().parent.parent / "app.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.app.register_blueprint(connection_api.create_blueprint(invalidate=module._invalidate_provider))
    return module


app = _load_app()
