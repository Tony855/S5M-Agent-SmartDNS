#!/usr/bin/env python3
"""Static contract tests for the S5M admin UI stylesheet baseline."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
CSS_PATH = ROOT / "server/web/app.css"
HTML_PATH = ROOT / "server/web/index.html"

css = CSS_PATH.read_text(encoding="utf-8")
html = HTML_PATH.read_text(encoding="utf-8")

# Theme tokens must have one authoritative declaration, not late overrides.
assert len(re.findall(r"(?m)^\s*:root\s*\{", css)) == 1, "expected exactly one :root theme block"
for token in (
    "--brand:", "--brand-strong:", "--brand-soft:", "--bg:", "--surface:",
    "--surface-muted:", "--text:", "--sub:", "--border:", "--success:",
    "--danger:", "--warning:", "--shadow:", "--radius:",
):
    assert token in css, f"missing design token: {token}"

# Keyboard focus and reduced-motion preferences are global contracts.
assert ":focus-visible" in css, "keyboard focus indicator is missing"
assert "@media (prefers-reduced-motion: reduce)" in css, "reduced-motion support is missing"

# Verify the served HTML still loads the stylesheet and application bundle.
assert re.search(r'<link\s+rel="stylesheet"\s+href="/app\.css"', html)
assert re.search(r'<script[^>]+src="/app\.js"', html), "admin app bundle reference is missing"

# Catch accidental unbalanced CSS blocks after stylesheet edits.
without_comments = re.sub(r"/\*[\s\S]*?\*/", "", css)
depth = 0
for offset, char in enumerate(without_comments):
    if char == "{":
        depth += 1
    elif char == "}":
        depth -= 1
        assert depth >= 0, f"unexpected closing brace near character {offset}"
assert depth == 0, "unclosed CSS block"

print("Admin UI stylesheet contract: PASS")
