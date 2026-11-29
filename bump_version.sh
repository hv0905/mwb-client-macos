#!/bin/bash

set -euo pipefail

usage() {
    printf 'Usage: ./bump_version.sh [-f] [--no-gpg-sign] <major.minor.patch>\n' >&2
    exit 1
}

force=0
git_command=(git)
version=""

for argument in "$@"; do
    case "$argument" in
        -f) force=1 ;;
        --no-gpg-sign) git_command+=(-c commit.gpgSign=false -c tag.gpgSign=false) ;;
        -*) usage ;;
        *)
            [[ -z "$version" ]] || usage
            version="$argument"
            ;;
    esac
done

[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || usage
tag="v$version"
cd "$(dirname "$0")"

if git show-ref --verify --quiet "refs/tags/$tag"; then
    printf 'Tag %s already exists.\n' "$tag" >&2
    exit 1
fi

status=$(git status --porcelain)
if [[ -n "$status" && "$force" -eq 0 ]]; then
    printf 'Commit or stash local changes first. Use -f to allow changes outside the build inputs.\n' >&2
    exit 1
fi

version_files=(project.yml MWBClient.xcodeproj MWBClient/App/Info.plist MWBClient/App/MWBClient.entitlements)
build_status=$(git status --porcelain -- "${version_files[@]}" Makefile MWBClient MWBClientTests)
if [[ -n "$build_status" ]]; then
    printf 'Commit or stash changes to the project, app, tests, and Makefile before bumping the version.\n' >&2
    exit 1
fi

build=$(awk -F '"' '/^[[:space:]]+CURRENT_PROJECT_VERSION:/ { print $2 }' project.yml)
current=$(awk -F '"' '/^[[:space:]]+MARKETING_VERSION:/ { print $2 }' project.yml)
if [[ ! "$build" =~ ^[0-9]+$ || -z "$current" ]]; then
    printf 'Unable to read the current version and numeric build number from project.yml.\n' >&2
    exit 1
fi
if [[ "$version" == "$current" ]]; then
    printf 'The app is already at version %s.\n' "$version" >&2
    exit 1
fi

sed -i '' -E \
    -e "s/^([[:space:]]+MARKETING_VERSION: )\"[^\"]+\"/\1\"$version\"/" \
    -e "s/^([[:space:]]+CURRENT_PROJECT_VERSION: )\"[0-9]+\"/\1\"$((10#$build + 1))\"/" \
    project.yml

make generate
if ! make test; then
    printf 'Tests failed. Review the version changes in git diff before retrying.\n' >&2
    exit 1
fi

"${git_command[@]}" commit --only -m "Bump version to $version" -- "${version_files[@]}"
"${git_command[@]}" tag -a "$tag" -m "Release $tag"
printf 'Created the version commit and %s. Push the tag after CI passes on main.\n' "$tag"
