#!/bin/bash
# Publish a HarnessStudio update with one command:
#   ./scripts/release.sh           # bump the patch version (1.0.0 -> 1.0.1)
#   ./scripts/release.sh 1.0.1     # set that marketing version
#
# This only bumps CFBundleShortVersionString / CFBundleVersion, commits, and
# pushes a v* tag. GitHub Actions builds the universal app and DMG, signs with
# the SPARKLE_PRIVATE_KEY repository secret, and creates the GitHub Release
# (HarnessStudio.dmg + appcast.xml). The public feed is:
#   https://github.com/zhangjiongai-debug/HarnessStudio/releases/latest/download/appcast.xml
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
PLIST="$ROOT/Resources/Info.plist"

if [ ! -d "$ROOT/.git" ]; then
    echo "Not a git repository." >&2
    exit 1
fi
if ! git diff --quiet || ! git diff --cached --quiet; then
    echo "Working tree is not clean. Commit or stash first." >&2
    exit 1
fi

current="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
if [ -n "${1:-}" ]; then
    version="$1"
else
    IFS=. read -r major minor patch <<<"$current"
    patch="${patch:-0}"
    version="${major}.${minor}.$((patch + 1))"
fi

tag="v$version"
if git rev-parse "$tag" >/dev/null 2>&1 || git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null 2>&1; then
    echo "Tag $tag already exists. Choose a new version." >&2
    exit 1
fi

if [ "$version" = "$current" ]; then
    echo "Tagging existing $version ($build) as $tag"
else
    new_build=$((build + 1))
    echo "Version $current ($build) → $version ($new_build)"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$PLIST"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $new_build" "$PLIST"
    git add "$PLIST"
    git commit -m "Release $version"
fi

git tag "$tag"

# The version commit is useful on master, but the tag is what triggers CI.
# master may require a pull request; a failed branch push does not block the release.
if ! git push origin HEAD; then
    echo "Could not push the current branch (it may require a pull request). The tag will still be pushed and GitHub Actions will build from it." >&2
fi
git push origin "$tag"

echo ""
echo "Pushed $tag. GitHub Actions will build, sign, and publish the release."
echo "Actions: https://github.com/zhangjiongai-debug/HarnessStudio/actions"
echo "Release: https://github.com/zhangjiongai-debug/HarnessStudio/releases/tag/$tag"
echo "Appcast: https://github.com/zhangjiongai-debug/HarnessStudio/releases/latest/download/appcast.xml"
