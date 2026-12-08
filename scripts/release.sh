#!/bin/bash
# Publishes the next patch release. Run with `npm run release`.
#
# Stops, before changing anything, unless: the branch is master, the working
# tree and index are clean, master is not behind origin/master, the new tag
# exists neither locally nor on origin, and CHANGELOG.md has a
# "## <new version>" section (release notes and in-app update notes come from
# it). Then bumps the version in package.json and package-lock.json, commits
# "<version>", tags v<version> and pushes master and the tag in one atomic
# push. .github/workflows/release.yml builds and publishes the release.
set -euo pipefail

cd "$(dirname "$0")/.."

die() { echo "release: $*" >&2; exit 1; }

branch=$(git symbolic-ref --quiet --short HEAD || true)
[ "$branch" = "master" ] || die "on '${branch:-detached HEAD}'; releases are made from master."

[ -z "$(git status --porcelain)" ] || die "the working tree or index has changes; commit or remove them first."

echo "Fetching origin..."
git fetch --quiet origin || die "git fetch origin failed."
git rev-parse -q --verify refs/remotes/origin/master > /dev/null || die "origin/master not found."
behind=$(git rev-list --count HEAD..origin/master)
[ "$behind" = "0" ] || die "master is $behind commit(s) behind origin/master; pull first."

current=$(node -p "require('./package.json').version")
if ! [[ "$current" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    die "package.json version '$current' is not major.minor.patch."
fi
next="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"
tag="v$next"

if git rev-parse -q --verify "refs/tags/$tag" > /dev/null; then
    die "tag $tag already exists locally."
fi
rc=0
git ls-remote --exit-code --tags origin "refs/tags/$tag" > /dev/null || rc=$?
case "$rc" in
    0) die "tag $tag already exists on origin." ;;
    2) ;;  # not found
    *) die "could not list the tags on origin (git ls-remote exit $rc)." ;;
esac

grep -qxF "## $next" CHANGELOG.md || die "CHANGELOG.md has no '## $next' section; add the release notes first."

echo "Releasing $current -> $next"
npm version "$next" --no-git-tag-version > /dev/null
[ "$(node -p "require('./package.json').version")" = "$next" ] || die "package.json was not bumped to $next."
git add package.json package-lock.json
git commit -m "$next"
git tag "$tag"
git push --atomic origin master "$tag"
echo "Pushed master and $tag; .github/workflows/release.yml publishes the release."
