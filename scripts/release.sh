#!/bin/sh
# Publishes a new soin version: sets it in Info.plist, commits, tags and
# pushes. GitHub Actions (.github/workflows/release.yml) then builds the app
# and creates the release.
#   scripts/release.sh 0.3.0
set -eu
cd "$(dirname "$0")/.."
version="${1:?usage: scripts/release.sh <version, e.g. 0.3.0>}"
plist=app/Resources/Info.plist

if [ -n "$(git status --porcelain)" ]; then echo "Commit your changes first." >&2; exit 1; fi
if [ "$(git branch --show-current)" != main ]; then echo "Release from main." >&2; exit 1; fi
if git rev-parse -q --verify "refs/tags/v$version" >/dev/null; then echo "v$version already exists." >&2; exit 1; fi

build="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist")"
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $version" -c "Set CFBundleVersion $((build + 1))" "$plist"
git commit -qm "soin $version" "$plist"
git tag "v$version"
git push -q origin main "v$version"
echo "Pushed v$version. The release appears once the build finishes:"
echo "  gh run watch -R howlcs/soin \$(gh run list -R howlcs/soin -L1 --json databaseId -q '.[0].databaseId')"
