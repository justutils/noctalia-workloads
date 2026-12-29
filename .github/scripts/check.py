"""Check that every translation has the same keys."""
import json
import sys
from pathlib import Path

TRANSLATIONS = Path(__file__).resolve().parents[2] / "workloads" / "translations"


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
