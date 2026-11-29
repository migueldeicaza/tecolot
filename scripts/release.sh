#!/bin/bash
#
# Cut a Stable or Preview release of Tecolot.
#
# Usage:
#   scripts/release.sh [options] preview [VERSION]
#   scripts/release.sh [options] stable VERSION
#
# Options:
#   --dispatch      Trigger .github/workflows/release.yml via `gh workflow run`
#                   instead of creating and pushing a local git tag.
#   --ref REF       Git branch to dispatch from (only with --dispatch).
#   --dry-run       Print the computed tag and command without side effects.
#   --allow-dirty   Skip the clean working-tree check.
#   -y, --yes       Skip interactive confirmation prompt.

set -euo pipefail

usage() {
    sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-64}"
}

dispatch=false
dry_run=false
allow_dirty=false
assume_yes=false
dispatch_ref=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dispatch)
            dispatch=true
            shift
            ;;
        --ref)
            [[ $# -ge 2 ]] || usage 64
            dispatch_ref="$2"
            shift 2
            ;;
        --dry-run)
            dry_run=true
            shift
            ;;
        --allow-dirty)
            allow_dirty=true
            shift
            ;;
        -y|--yes)
            assume_yes=true
            shift
            ;;
        -h|--help)
            usage 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "error: unknown option: $1" >&2
            usage 64
            ;;
        *)
            break
            ;;
    esac
done

if [[ $# -lt 1 || $# -gt 2 ]]; then
    usage 64
fi

channel="$1"
version="${2:-}"

if [[ "$channel" != "preview" && "$channel" != "stable" ]]; then
    echo "error: channel must be 'preview' or 'stable' (got '$channel')." >&2
    exit 64
fi

if [[ "$channel" == "stable" && -z "$version" ]]; then
    echo "error: stable releases require an explicit version (for example: scripts/release.sh stable 1.0.0)." >&2
    exit 64
fi

if [[ -n "$dispatch_ref" && "$dispatch" != true ]]; then
    echo "error: --ref can only be used with --dispatch." >&2
    exit 64
fi

if [[ "$allow_dirty" != true && "$dry_run" != true ]]; then
    if [[ -n "$(git status --porcelain)" ]]; then
        echo "error: working tree has uncommitted changes. Commit or pass --allow-dirty." >&2
        exit 1
    fi
fi

# Query origin tags (read-only) so version auto-increment and collision checks
# see tags created remotely (for example by earlier --dispatch runs).
if ! remote_tag_lines="$(git ls-remote --tags --refs origin 'refs/tags/v*')"; then
    echo "error: could not query tags from origin. Check network/remote access." >&2
    exit 1
fi
remote_tags="$(printf '%s\n' "$remote_tag_lines" | awk 'NF >= 2 { sub(/^refs\/tags\//, "", $2); print $2 }')"

# Auto-compute next preview version when omitted using both local and origin tags.
if [[ "$channel" == "preview" && -z "$version" ]]; then
    version="$(REMOTE_TAGS="$remote_tags" python3 - <<'PY'
import os
import re
import subprocess

local_tags = subprocess.check_output(["git", "tag", "-l", "v*"], text=True).splitlines()
remote_tags = [line for line in os.environ.get("REMOTE_TAGS", "").splitlines() if line]
all_tags = set(local_tags) | set(remote_tags)

stable_versions = []
preview_versions = []

stable_re = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")
preview_re = re.compile(r"^v(\d+)\.(\d+)\.(\d+)-preview\.(\d+)$")

for tag in all_tags:
    m = stable_re.match(tag)
    if m:
        stable_versions.append(tuple(int(x) for x in m.groups()))
        continue
    m = preview_re.match(tag)
    if m:
        preview_versions.append(tuple(int(x) for x in m.groups()))

latest_stable = max(stable_versions) if stable_versions else None
latest_preview = max(preview_versions) if preview_versions else None

if latest_preview and (latest_stable is None or latest_preview[:3] > latest_stable):
    major, minor, patch, num = latest_preview
    print(f"{major}.{minor}.{patch}-preview.{num + 1}")
elif latest_stable:
    major, minor, patch = latest_stable
    print(f"{major}.{minor}.{patch + 1}-preview.1")
else:
    print("0.1.0-preview.1")
PY
)"
fi

version="${version#v}"
tag_name="v$version"

semver_pattern='^[0-9]+\.[0-9]+(\.[0-9]+)?(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$'
if [[ ! "$version" =~ $semver_pattern ]]; then
    echo "error: invalid version '$version'. Use semver such as 1.0.0 or 1.0.0-preview.1." >&2
    exit 1
fi

if [[ "$channel" == "preview" && "$version" != *-* ]]; then
    echo "error: preview version must contain a prerelease suffix (for example: ${version}-preview.1)." >&2
    exit 1
fi

if [[ "$channel" == "stable" && "$version" == *-* ]]; then
    echo "error: stable version must not contain a prerelease suffix (got '$version')." >&2
    exit 1
fi

if git rev-parse -q --verify "refs/tags/$tag_name" >/dev/null 2>&1; then
    echo "error: tag $tag_name already exists locally." >&2
    exit 1
fi

if printf '%s\n' "$remote_tags" | grep -Fxq "$tag_name"; then
    echo "error: tag $tag_name already exists on origin." >&2
    exit 1
fi

local_head="$(git rev-parse HEAD)"
commit_summary="$(git log -1 --format='%h %s' HEAD)"

if [[ "$dispatch" == true ]]; then
    if [[ -n "$dispatch_ref" ]]; then
        target_ref="$dispatch_ref"
    else
        if ! target_ref="$(git symbolic-ref --quiet --short HEAD)"; then
            echo "error: HEAD is detached. Check out a branch or pass --ref <branch>." >&2
            exit 1
        fi
    fi

    remote_head="$(git ls-remote --heads origin "refs/heads/$target_ref" | awk 'NR == 1 { print $1 }')"
    if [[ -z "$remote_head" ]]; then
        echo "error: branch '$target_ref' does not exist on origin. Push it before dispatching." >&2
        exit 1
    fi
    if [[ "$local_head" != "$remote_head" ]]; then
        echo "error: local HEAD ($local_head) does not match origin/$target_ref ($remote_head)." >&2
        echo "Push your commits (or check out origin/$target_ref) before dispatching." >&2
        exit 1
    fi
fi

echo "Channel: $channel"
echo "Version: $version"
echo "Tag:     $tag_name"
if [[ "$dispatch" == true ]]; then
    echo "Mode:    workflow_dispatch (ref: $target_ref @ $commit_summary)"
else
    echo "Mode:    git tag push (HEAD: $commit_summary)"
fi

if [[ "$dry_run" == true ]]; then
    if [[ "$dispatch" == true ]]; then
        echo "[dry-run] gh workflow run release.yml --ref $target_ref -f channel=$channel -f version=$version"
    else
        echo "[dry-run] git tag -a $tag_name -m \"Release $tag_name\" && git push origin refs/tags/$tag_name"
    fi
    exit 0
fi

if [[ "$assume_yes" != true ]]; then
    printf "Proceed with %s release %s? [y/N] " "$channel" "$tag_name"
    read -r reply
    if [[ ! "$reply" =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        exit 1
    fi
fi

if [[ "$dispatch" == true ]]; then
    gh workflow run release.yml \
        --ref "$target_ref" \
        -f "channel=$channel" \
        -f "version=$version"
    echo "Dispatched release.yml for $channel $tag_name on $target_ref."
else
    git tag -a "$tag_name" -m "Release $tag_name"
    git push origin "refs/tags/$tag_name"
    echo "Pushed tag $tag_name. Watch progress in GitHub Actions."
fi
