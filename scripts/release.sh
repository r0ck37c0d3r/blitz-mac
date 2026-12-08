#!/bin/bash
# Publishes the next patch release. Run with `npm run release`
# (or `npm run release -- --allow-unpushed`).
#
# Options:
#   --allow-unpushed  Release even when HEAD is ahead of origin/master, that is,
#                     commits CI has not built yet go into the release.
#
# Stops, before changing anything, unless: the branch is master, the working
# tree and index are clean, HEAD is origin/master (so the release is the commit
# CI built; ahead is allowed with --allow-unpushed, behind never), the new tag
# exists neither locally nor on origin, and CHANGELOG.md has a
# "## <new version>" section (release notes and in-app update notes come from
# it). Then bumps the version in package.json and package-lock.json, commits
# "<version>", tags v<version> and pushes master and the tag in one atomic
# push. If the push fails it deletes that tag and undoes that commit, so a
# re-run starts from the same version. .github/workflows/release.yml builds
# and publishes the release.
set -euo pipefail

cd "$(dirname "$0")/.."

die() { echo "release: $*" >&2; exit 1; }

allow_unpushed=0
for arg in "$@"; do
    case "$arg" in
        --allow-unpushed) allow_unpushed=1 ;;
        -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option $arg (see --help)" ;;
    esac
done

branch=$(git symbolic-ref --quiet --short HEAD || true)
[ "$branch" = "master" ] || die "on '${branch:-detached HEAD}'; releases are made from master."

[ -z "$(git status --porcelain)" ] || die "the working tree or index has changes; commit or remove them first."

echo "Fetching origin..."
git fetch --quiet origin || die "git fetch origin failed."
git rev-parse -q --verify refs/remotes/origin/master > /dev/null || die "origin/master not found."
behind=$(git rev-list --count HEAD..origin/master)
[ "$behind" = "0" ] || die "master is $behind commit(s) behind origin/master; pull first."
ahead=$(git rev-list --count origin/master..HEAD)
if [ "$ahead" != "0" ] && [ "$allow_unpushed" = 0 ]; then
    die "master is $ahead commit(s) ahead of origin/master, which CI has not built; push them and wait for the build, or pass --allow-unpushed."
fi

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
before=$(git rev-parse HEAD)
git add package.json package-lock.json
git commit -q -m "$next"
bump=$(git rev-parse HEAD)
git tag "$tag"
if ! git push --atomic origin master "$tag"; then
    echo "release: the push failed; undoing the local release." >&2
    git tag -d "$tag" > /dev/null && echo "release: deleted the local tag $tag." >&2
    if [ "$(git rev-parse HEAD)" = "$bump" ] && [ "$(git rev-parse HEAD~1)" = "$before" ]; then
        git reset --quiet --keep "$before" && echo "release: removed the version commit $next; master is back at $(git rev-parse --short HEAD)." >&2
    else
        echo "release: HEAD is no longer the version commit $(git rev-parse --short "$bump"); undo it yourself." >&2
    fi
    die "nothing was published. Fix the push problem and run this again."
fi
echo "Pushed master and $tag; .github/workflows/release.yml publishes the release."
