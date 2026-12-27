#!/usr/bin/env python3
"""Validate the French String Catalog before building.

Checks every source key has a French translation, placeholders survive, and no
non-brand key silently falls back to English.
"""
import json
import re
import sys
from pathlib import Path

CATALOG = Path(__file__).resolve().parents[1] / "Talos" / "Localizable.xcstrings"
LOCALE = "fr"
BRAND_ONLY = {
    "Git", "MCP", "GitHub", "Talos", "Ollama", "OpenAI", "Anthropic", "Gemini",
    "OpenCode Go", "Keychain", "Finder", "macOS", "API", "HTTP", "HTTPS", "URL",
    "SSE", "JSON-RPC", "Ed25519", "SHA-256", "base64", "PDF", "MCP",
}
# Words that are identical in English and French UI copy.
SAME_IN_FRENCH = {
    "Menu", "Date", "Audit", "Cloud", "Budget", "Total", "Maximum", "Minimum",
    "Version", "Document", "Documents", "Configuration", "Message", "Messages",
    "Session", "Sessions", "Profile", "Profiles", "Plugin", "Plugins",
    "Prompt", "Prompts", "Type", "Format", "Nom", "Simple", "Important",
    "Options", "Actions", "Suggestions", "Éditeur", "Client", "Service", "Services",
    "Cloud · %@", "Plan", "Hooks", "Vision", "Images", "Shell", "Web", "Index",
    "Local", "Microphone", "Marketplace", "Arguments", "Port", "Hook", "Worker",
    "Terminal", "Image", "Source", "Signature", "Diagnostics", "Worktrees", "Fork", "Base",
    "Version %@", "%lld document", "%lld documents", "%lld local", " · %lld cloud", "vision", "Assistant",
}
PLACEHOLDER = re.compile(r"%%|%(?:(\d+)\$)?[-+ #0]*(?:\d+)?(?:\.\d+)?(lld|llu|ld|lu|d|u|@|f|s)")

def placeholders(value):
    """Compare argument positions/types, allowing translations to reorder them."""
    result = []
    implicit = 0
    for match in PLACEHOLDER.finditer(value):
        if match.group(0) == "%%":
            continue
        implicit += 1
        result.append((int(match.group(1) or implicit), match.group(2)))
    return sorted(result)

def units(localization):
    if "stringUnit" in localization:
        yield localization["stringUnit"]
    for choices in localization.get("variations", {}).values():
        for choice in choices.values():
            yield from units(choice)

def validate(strings):
    errors = []
    translated = 0
    for key, entry in strings.items():
        if entry.get("shouldTranslate") is False:
            continue
        localization = entry.get("localizations", {}).get(LOCALE, {})
        leaves = list(units(localization))
        if not leaves or any(not unit.get("value") for unit in leaves):
            errors.append(f"missing {LOCALE} translation: {key!r}")
            continue
        translated += 1
        plural = localization.get("variations", {}).get("plural")
        if plural is not None and not {"one", "other"}.issubset(plural):
            errors.append(f"missing plural forms: {key!r}")
        for unit in leaves:
            value = unit["value"]
            if unit.get("state") != "translated":
                errors.append(f"unreviewed {LOCALE} translation: {key!r}")
            if value.strip() == key.strip() and key not in BRAND_ONLY and key not in SAME_IN_FRENCH:
                errors.append(f"untranslated English fallback: {key!r}")
            if placeholders(key) != placeholders(value):
                errors.append(f"placeholder mismatch: {key!r} -> {value!r}")
    return translated, errors

def main():
    strings = json.loads(CATALOG.read_text(encoding="utf-8"))["strings"]
    translated, errors = validate(strings)
    print(f"CATALOG_KEYS: {len(strings)}")
    print(f"FRENCH_TRANSLATIONS: {translated}")
    print(f"VERBATIM_KEYS: {sum(e.get('shouldTranslate') is False for e in strings.values())}")
    print(f"FAILURES: {len(errors)}")
    for error in errors:
        print("  " + error)
    return bool(errors)

if __name__ == "__main__":
    sys.exit(main())
