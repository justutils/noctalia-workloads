"""Check that every translation has the same keys and that catalog.toml matches the plugin."""
import json
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TRANSLATIONS = ROOT / "workloads" / "translations"


def keys(node, prefix=""):
    if not isinstance(node, dict):
        return {prefix}
    return {key for name, child in node.items() for key in keys(child, f"{prefix}.{name}")}


english, italian = (
    keys(json.loads((TRANSLATIONS / f"{lang}.json").read_text(encoding="utf-8")))
    for lang in ("en", "it")
)
if english != italian:
    sys.exit(f"translations differ: {sorted(english ^ italian)}")

manifest = tomllib.loads((ROOT / "workloads" / "plugin.toml").read_text(encoding="utf-8"))
expected = {key: value for key, value in manifest.items() if key not in ("setting", "widget", "panel", "service")}
rows = tomllib.loads((ROOT / "catalog.toml").read_text(encoding="utf-8"))["plugin"]
if rows != [expected]:
    differing = [key for key in expected if len(rows) != 1 or rows[0].get(key) != expected[key]]
    sys.exit(f"catalog.toml differs from workloads/plugin.toml: {differing or 'extra keys'}")
