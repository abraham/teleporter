#!/usr/bin/env bash
set -euo pipefail

# Updates `Casks/teleporter-studio.rb` with a new release version and DMG SHA-256.
# Usage: ./scripts/update-cask.sh <version> <sha256> [github_owner_repo]

if [ $# -lt 2 ]; then
  echo "Usage: $0 <version> <sha256> [github_owner_repo]" >&2
  exit 1
fi

VERSION="${1#v}"
SHA256="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
REPO_SLUG="${3:-}"

if ! printf '%s' "$SHA256" | grep -Eq '^[0-9a-f]{64}$'; then
  echo "Invalid SHA-256 digest: $SHA256" >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASK_PATH="$ROOT_DIR/Casks/teleporter-studio.rb"

python3 - "$CASK_PATH" "$VERSION" "$SHA256" "$REPO_SLUG" <<'PY'
import re, sys

cask_path, version, sha256, repo_slug = sys.argv[1:5]
with open(cask_path, "r", encoding="utf-8") as f:
    text = f.read()

text, n_ver = re.subn(r'^\s*version\s+"[^"]*"', f'  version "{version}"', text, count=1, flags=re.M)
assert n_ver == 1, "Could not locate version stanza in cask"

text, n_sha = re.subn(r'^\s*sha256\s+.*$', f'  sha256 "{sha256}"', text, count=1, flags=re.M)
assert n_sha == 1, "Could not locate sha256 stanza in cask"

if repo_slug:
    text = re.sub(
        r'https://github\.com/[^/]+/[^/]+/releases/download/',
        f'https://github.com/{repo_slug}/releases/download/',
        text,
        count=1,
    )

with open(cask_path, "w", encoding="utf-8") as f:
    f.write(text)
PY

ruby -c "$CASK_PATH"
echo "Updated $CASK_PATH to v${VERSION} (${SHA256})"
