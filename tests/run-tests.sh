#!/usr/bin/env bash
# Regression checks for the andersdosen.imdbsearch Omarchy plugin.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
pass=0
fail=0

ok()   { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf 'FAIL: %s\n' "$1" >&2; }

# 1. Shell syntax & curl hardening checks
for script in fetch-suggest fetch-poster; do
  if bash -n "$root/$script"; then
    ok "$script bash syntax"
  else
    bad "$script bash syntax"
  fi
  if grep -Eq 'curl[[:space:]]+-q\b' "$root/$script" \
    && grep -Fq -- '--no-location' "$root/$script" \
    && grep -Fq -- '--max-redirs 0' "$root/$script" \
    && grep -Fq -- "--proto '=https'" "$root/$script"; then
    ok "$script disables curlrc and redirects with HTTPS-only curl flags"
  else
    bad "$script missing required curl hardening flags (-q, --no-location, --max-redirs 0, --proto '=https')"
  fi
done

# 2. QML lint (if qmllint is installed)
if command -v qmllint >/dev/null 2>&1; then
  if qmllint "$root/Panel.qml"; then
    ok "Panel.qml qmllint"
  else
    bad "Panel.qml qmllint"
  fi
fi

# 3. UI safety & Qt 6.12 compatibility
if grep -En '^\s*Text\s*\{' "$root/Panel.qml" >/dev/null; then
  bad "Panel.qml contains bare Text {} instead of PlainText {}"
else
  ok "Panel.qml uses PlainText for all display text"
fi

if grep -En '(^|[^A-Za-z0-9_.])Color\.' "$root/Panel.qml" >/dev/null; then
  bad "Panel.qml contains unqualified Color.* references"
else
  ok "Panel.qml qualifies all Commons.Color.* references"
fi

# 4. i18n catalog validation (all JSON valid, matching en.json keys, non-empty)
if python3 - "$root" <<'PY'
import json, pathlib, sys

root = pathlib.Path(sys.argv[1])
en = json.loads((root / "i18n" / "en.json").read_text(encoding="utf-8"))
en_keys = set(en.keys())
assert en_keys, "en.json is empty"

manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
for lang in manifest["languages"]:
    path = root / "i18n" / f"{lang}.json"
    assert path.is_file(), f"missing catalog {path}"
    data = json.loads(path.read_text(encoding="utf-8"))
    assert set(data.keys()) == en_keys, f"{lang}.json keys mismatch: {set(data.keys()) ^ en_keys}"
    for k, v in data.items():
        assert isinstance(v, str) and v.strip(), f"{lang}.json[{k}] is empty"
PY
then
  ok "i18n catalogs match manifest.json and en.json"
else
  bad "i18n catalogs validation"
fi

# 5. Helper host-rejection tests (no network needed)
if ! "$root/fetch-suggest" "https://evil.example/suggests/_/a.json" 2>/dev/null; then
  ok "fetch-suggest rejects untrusted host"
else
  bad "fetch-suggest accepted untrusted host"
fi

if ! "$root/fetch-suggest" "http://sg.media-imdb.com/suggests/_/a.json" 2>/dev/null; then
  ok "fetch-suggest rejects non-https URL"
else
  bad "fetch-suggest accepted non-https URL"
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

if ! "$root/fetch-poster" "https://evil.example/poster._V1_.jpg" "$tmp_dir/tt1.jpg" 2>/dev/null; then
  ok "fetch-poster rejects untrusted host"
else
  bad "fetch-poster accepted untrusted host"
fi

if ! "$root/fetch-poster" "file:///etc/passwd" "$tmp_dir/tt2.jpg" 2>/dev/null; then
  ok "fetch-poster rejects file:// URL"
else
  bad "fetch-poster accepted file:// URL"
fi

# 6. Cache hit fast-path (valid PNG header) & mtime refresh (no network needed)
python3 - "$tmp_dir/cached.jpg" <<'PY'
import struct, sys
# Minimal valid PNG header (16x24)
header = b"\x89PNG\r\n\x1a\n" + struct.pack(">I", 13) + b"IHDR" + struct.pack(">IIBBBBB", 16, 24, 8, 2, 0, 0, 0)
with open(sys.argv[1], "wb") as f:
    f.write(header)
PY
touch -d '2020-01-01 00:00:00' "$tmp_dir/cached.jpg"
old_mtime=$(stat -c%Y "$tmp_dir/cached.jpg")
if "$root/fetch-poster" "https://m.media-amazon.com/images/M/test._V1_.jpg" "$tmp_dir/cached.jpg"; then
  new_mtime=$(stat -c%Y "$tmp_dir/cached.jpg")
  if (( new_mtime > old_mtime )); then
    ok "fetch-poster cache hit validates image and refreshes mtime"
  else
    bad "fetch-poster cache hit did not refresh mtime"
  fi
else
  bad "fetch-poster cache hit failed"
fi

# 7. Spoofed SVG / pixel-bomb cached files are evicted instead of trusted
printf '<svg xmlns="http://www.w3.org/2000/svg"/>' > "$tmp_dir/svg.jpg"
if ! "$root/fetch-poster" "https://evil.example/poster._V1_.jpg" "$tmp_dir/svg.jpg" 2>/dev/null && [[ ! -e "$tmp_dir/svg.jpg" ]]; then
  ok "fetch-poster evicts spoofed SVG cache file"
else
  bad "fetch-poster failed to evict spoofed SVG cache file"
fi

python3 - "$tmp_dir/bomb.jpg" <<'PY'
import struct, sys
# Tiny PNG claiming 5000x5000 pixels (exceeds max_dim and max_pixels)
header = b"\x89PNG\r\n\x1a\n" + struct.pack(">I", 13) + b"IHDR" + struct.pack(">IIBBBBB", 5000, 5000, 8, 2, 0, 0, 0)
with open(sys.argv[1], "wb") as f:
    f.write(header)
PY
if ! "$root/fetch-poster" "https://evil.example/poster._V1_.jpg" "$tmp_dir/bomb.jpg" 2>/dev/null && [[ ! -e "$tmp_dir/bomb.jpg" ]]; then
  ok "fetch-poster evicts oversized pixel-bomb cache file"
else
  bad "fetch-poster failed to evict oversized pixel-bomb cache file"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
