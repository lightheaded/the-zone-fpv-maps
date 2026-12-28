#!/usr/bin/env bash
# Build every map from the open data and publish a GitHub release.
#
#   scripts/release.sh v0.6.0              # check, build and publish
#   scripts/release.sh v0.6.0 --dry-run    # check and build, publish nothing
#
# The CI has no access to GitHub, so this script runs on a workstation with the `gh`
# login of the maintainer. Push the signed tag first. The script builds from a fresh
# clone of that tag with an environment of its own, so no local change and no local
# package gets into a map. A dry run works before the tag exists, and then it builds
# the last commit.
#
# The first build downloads some gigabytes into data/raw. Later runs read that cache.
#
# A map with `private = true` is skipped everywhere below: it is built and flown
# locally and it is never published. See docs/licensing.md. The release notes come
# from git history, see scripts/release-notes.sh and AGENTS.md, Releases.
set -euo pipefail

cd "$(dirname "$0")/.."
root=$PWD
repo="lightheaded/the-zone-fpv-maps"

usage() {
  echo "usage: scripts/release.sh <tag> [--dry-run]" >&2
  exit 2
}
tag="${1:-}"
dry_run=0
case "$tag" in v[0-9]*) ;; *) usage ;; esac
case "${2:-}" in
  "") ;;
  --dry-run) dry_run=1 ;;
  *) usage ;;
esac

if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  ref="refs/tags/$tag"
elif [ "$dry_run" -eq 1 ]; then
  ref=HEAD
else
  echo "the tag $tag does not exist here. Make it: git tag -s $tag -m \"Release ${tag#v}\"" >&2
  exit 1
fi

# The build takes long, so find now what would stop the last step.
if [ "$dry_run" -eq 0 ]; then
  gh auth status --hostname github.com >/dev/null
  local_tag=$(git rev-parse "$ref")
  github_tag=$(git ls-remote "https://github.com/$repo.git" "refs/tags/$tag" | cut -f1)
  if [ "$local_tag" != "$github_tag" ]; then
    echo "GitHub does not have this tag $tag. Push the tag, and wait for the mirror." >&2
    exit 1
  fi
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
commit=$(git rev-parse "$ref^{commit}")
git clone --quiet --no-checkout "$root" "$work/src"
cd "$work/src"
git checkout --quiet --detach "$commit"
mkdir -p "$root/data"
ln -s "$root/data" data

echo "==> check that the tag matches the package version"
version=$(grep -m1 '^version = ' pyproject.toml | sed -E 's/version = "(.*)"/\1/')
if [ "v$version" != "$tag" ]; then
  echo "tag $tag does not match pyproject.toml version $version" >&2
  exit 1
fi

published=()
for cfg in maps/*.toml; do
  if grep -q '^private = true' "$cfg"; then continue; fi
  published+=("$cfg")
done
map_name() { grep -m1 '^name = ' "$1" | sed -E 's/name = "(.*)"/\1/'; }

echo "==> check that every map has a preview image and a tour picture"
for cfg in "${published[@]}"; do
  name=$(map_name "$cfg")
  if [ ! -s "docs/screenshots/$name-preview.jpg" ]; then
    echo "docs/screenshots/$name-preview.jpg is missing. Build the map and copy the preview." >&2
    exit 1
  fi
  if ! compgen -G "docs/screenshots/$name-tour-*.jpg" >/dev/null; then
    echo "docs/screenshots/$name-tour-*.jpg is missing. Run 'fpv-maps tour $cfg --publish'." >&2
    exit 1
  fi
done

echo "==> refuse tracked text that points at one machine or one person"
scripts/check-privacy.sh

echo "==> write the release notes"
scripts/release-notes.sh "$tag" >"$work/release-notes.md"
echo "release notes: $(wc -c <"$work/release-notes.md") bytes"
scripts/check-privacy.sh "$work/release-notes.md"

echo "==> install"
uv sync --frozen

echo "==> build every map"
assets="$work/release-assets"
mkdir -p "$assets"
for cfg in "${published[@]}"; do
  name=$(map_name "$cfg")
  uv run --frozen fpv-maps build "$cfg"
  uv run --frozen fpv-maps inspect "dist/$name/$name.glb"
  cp "dist/$name/$name.glb" "dist/$name/$name-preview.jpg" "dist/$name/$name-build-report.json" "$assets/"
done
# A build report from a workstation must not name a folder of it.
scripts/check-privacy.sh "$assets"/*.json
ls -la "$assets"

if [ "$dry_run" -eq 1 ]; then
  echo "==> dry run: nothing was published"
  exit 0
fi

echo "==> publish the release"
gh release create "$tag" \
  --repo "$repo" \
  --title "The Zone FPV maps $tag" \
  --notes-file "$work/release-notes.md" \
  --verify-tag \
  "$assets"/*

# The tour videos are too large for git, and they need a GPU.
echo "Now run scripts/publish-tours.sh $tag to add the tour videos and the wiki gallery."
