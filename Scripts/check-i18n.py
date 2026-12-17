#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Automated localization audit for Localizable.xcstrings and MidiPlayerApp sources.

Checks:
1. Key completeness: every key has zh-Hant, en, and ja with state == translated and non-empty text.
2. Placeholder parity: format specifiers (%@, %lld, %1$@, %2$#@count@, etc.) match across all 3 languages.
3. Code reference check: every L10n.tr("...") literal key exists in Localizable.xcstrings.
4. Optional --pseudo-report: expands zh-Hant strings by +40% (pseudo-localization) to flag narrow-slot risks.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

LANGS = ("zh-Hant", "en", "ja")
DIRECT_SPEC_RE = re.compile(r"%(?:(\d+)\$)?([0-9.*+-]*(?:ll|l|hh|h|z)?[@dDuUxXoOfeEgGcCsSp])")
SUBST_SPEC_RE = re.compile(r"%(?:(\d+)\$)?#@([^@]+)@")
L10N_CALL_RE = re.compile(r'\bL10n\.tr\(\s*"([^"]+)"')


def extract_specifiers(loc: dict) -> tuple[list[tuple[int, str]], list[str]]:
    """Return sorted (arg_index, specifier) tuples and any structural errors."""
    errors: list[str] = []
    specs: list[tuple[int, str]] = []
    substitutions = loc.get("substitutions") or {}

    def scan_text(text: str) -> None:
        positional = 1
        # Collect substitutions first so we can map argNum + formatSpecifier.
        used_spans: list[tuple[int, int]] = []
        for m in SUBST_SPEC_RE.finditer(text):
            used_spans.append(m.span())
            arg_idx = int(m.group(1)) if m.group(1) else positional
            if not m.group(1):
                positional += 1
            name = m.group(2)
            sub = substitutions.get(name)
            if not sub:
                errors.append(f"missing substitution '{name}'")
                continue
            fmt = sub.get("formatSpecifier", "")
            sub_arg = sub.get("argNum", arg_idx)
            specs.append((int(sub_arg), fmt))
            plural = (sub.get("variations") or {}).get("plural") or {}
            if not plural:
                errors.append(f"substitution '{name}' has no plural variations")
            for form, form_obj in plural.items():
                su = (form_obj or {}).get("stringUnit") or {}
                if su.get("state") != "translated" or not su.get("value"):
                    errors.append(f"substitution '{name}' plural '{form}' untranslated/empty")

        # Mask out substitution spans and escaped '%%' before scanning direct specs.
        masked = list(text)
        for s, e in used_spans:
            for i in range(s, e):
                masked[i] = " "
        cleaned = "".join(masked).replace("%%", "  ")
        for m in DIRECT_SPEC_RE.finditer(cleaned):
            arg_idx = int(m.group(1)) if m.group(1) else positional
            if not m.group(1):
                positional += 1
            specs.append((arg_idx, m.group(2)))

    if "stringUnit" in loc:
        su = loc["stringUnit"]
        if su.get("state") != "translated" or not su.get("value"):
            errors.append(f"stringUnit state={su.get('state')!r} empty={not su.get('value')}")
        else:
            scan_text(su["value"])
    elif "variations" in loc and "plural" in loc["variations"]:
        plural = loc["variations"]["plural"]
        for form, form_obj in plural.items():
            su = (form_obj or {}).get("stringUnit") or {}
            if su.get("state") != "translated" or not su.get("value"):
                errors.append(f"plural '{form}' untranslated/empty")
        sample = plural.get("other") or next(iter(plural.values()), {})
        val = (sample.get("stringUnit") or {}).get("value", "")
        if val:
            scan_text(val)
    else:
        errors.append("missing stringUnit/variations")

    specs.sort()
    return specs, errors


def pseudo_expand(text: str) -> str:
    extra = max(2, int(round(len(text) * 0.4)))
    return f"[{text}{'~' * extra}]"


def main() -> int:
    parser = argparse.ArgumentParser(description="Audit Localizable.xcstrings")
    parser.add_argument("--pseudo-report", action="store_true", help="Print pseudo-localization expansion summary")
    args = parser.parse_args()

    repo = Path(__file__).resolve().parent.parent
    catalog_path = repo / "Sources/MidiPlayerApp/Resources/Localizable.xcstrings"
    data = json.loads(catalog_path.read_text(encoding="utf-8"))
    strings: dict = data.get("strings", {})

    failures: list[str] = []
    for key, entry in strings.items():
        locs = entry.get("localizations") or {}
        per_lang_specs: dict[str, list[tuple[int, str]]] = {}
        for lang in LANGS:
            loc = locs.get(lang)
            if not loc:
                failures.append(f"[{key}] missing localization for {lang}")
                continue
            specs, errs = extract_specifiers(loc)
            for err in errs:
                failures.append(f"[{key}][{lang}] {err}")
            per_lang_specs[lang] = specs
        if len(per_lang_specs) == len(LANGS):
            base = per_lang_specs["zh-Hant"]
            for lang in ("en", "ja"):
                if per_lang_specs[lang] != base:
                    failures.append(
                        f"[{key}] placeholder mismatch zh-Hant={base} vs {lang}={per_lang_specs[lang]}"
                    )

    # Check L10n.tr("...") calls in Swift sources
    src_root = repo / "Sources/MidiPlayerApp"
    referenced: set[str] = set()
    for swift_file in sorted(src_root.rglob("*.swift")):
        content = swift_file.read_text(encoding="utf-8")
        for m in L10N_CALL_RE.finditer(content):
            k = m.group(1)
            referenced.add(k)
            if k not in strings:
                failures.append(f"Missing catalog key '{k}' referenced in {swift_file.relative_to(repo)}")

    if args.pseudo_report:
        lcd_keys = [
            "ui.1a0db8dc43", "ui.5f7e5d5768", "ui.0478e8abbe",
            "ui.2825622986", "ui.c75836dd98", "ui.1e57a486db",
            "ui.08d206cdea", "ui.87eb3a54d8",
        ]
        print("Pseudo-localization (+40%) sample for LCD keys:")
        for k in lcd_keys:
            en_val = strings[k]["localizations"]["en"]["stringUnit"]["value"]
            print(f"  {k}: en={en_val!r} ({len(en_val)} chars) -> pseudo={pseudo_expand(en_val)!r}")

    if failures:
        print(f"i18n audit FAILED ({len(failures)} issue(s)):", file=sys.stderr)
        for item in failures[:50]:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print(
        f"i18n audit OK: {len(strings)} keys across {len(LANGS)} locales, "
        f"{len(referenced)} L10n.tr() references verified, 0 placeholder mismatches."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
