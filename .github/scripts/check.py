"""Check the plugin files. Prints the version; writes its release notes if a path is given."""
import json
import re
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PLUGIN = ROOT / "workloads"


def keys(node, prefix=""):
    if not isinstance(node, dict):
        return {prefix}
    return {key for name, child in node.items() for key in keys(child, f"{prefix}.{name}")}


def notes_for(version):
    changelog = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
    for section in re.split(r"^## ", changelog, flags=re.M)[1:]:
        title, _, body = section.partition("\n")
        if title.strip() == version:
            return body.strip()
    return ""


manifest = tomllib.loads((PLUGIN / "plugin.toml").read_text(encoding="utf-8"))
version = manifest["version"]
if not re.fullmatch(r"(0|[1-9]\d*)(\.(0|[1-9]\d*)){2}", version):
    sys.exit(f"plugin.toml: version {version!r} is not MAJOR.MINOR.PATCH")

notes = notes_for(version)
if not notes:
    sys.exit(f"CHANGELOG.md: no notes under '## {version}'")

english, italian = (
    keys(json.loads((PLUGIN / "translations" / f"{lang}.json").read_text(encoding="utf-8")))
    for lang in ("en", "it")
)
if english != italian:
    sys.exit(f"translations differ: {sorted(english ^ italian)}")

if len(sys.argv) > 1:
    Path(sys.argv[1]).write_text(notes + "\n", encoding="utf-8")
print(version)
