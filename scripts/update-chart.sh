#!/usr/bin/env bash
# Point the chart at the newest released image tag and bump the chart's patch version.
#   update-chart.sh [--check]
# Prints key=value lines: changed=true|false, app (new appVersion), version (new chart version), previous_app.
# Environment: CHART (default mprime/Chart.yaml); IMAGE_REPO (default https://github.com/primesearch/mprime-kubernetes-image);
#              IMAGE_TAGS: newline-separated release tags to use instead of asking the repository (tests).
# The chart version is independent of the mprime version (see README); every new image tag is a patch bump.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
CHART=${CHART:-$HERE/../mprime/Chart.yaml}
IMAGE_REPO=${IMAGE_REPO:-https://github.com/primesearch/mprime-kubernetes-image}

tag_re='^[0-9]+\.[0-9]+(b[0-9]+)?-[1-9][0-9]*$'
# Same ordering as the image repo's check-tag.sh: a final release outranks its betas, revisions are numeric.
sortkey() { local t=${1#v} ver rev; ver=${t%-*}; rev=${t##*-}; [[ $ver == *b* ]] || ver="${ver}b99999"; printf '%s-%06d %s\n' "$ver" "$rev" "$t"; }

if [ -n "${IMAGE_TAGS:-}" ]; then tags=$IMAGE_TAGS
else tags=$(git ls-remote --tags --refs "$IMAGE_REPO" 'v*' | sed 's|.*refs/tags/||'); fi

newest=""
while IFS= read -r t; do
    t=${t#v}; [[ $t =~ $tag_re ]] || continue
    sortkey "$t"
done <<< "$tags" | sort -V | tail -1 | cut -d' ' -f2 > "${TMPDIR:-/tmp}/.newest.$$"
newest=$(cat "${TMPDIR:-/tmp}/.newest.$$"); rm -f "${TMPDIR:-/tmp}/.newest.$$"
[ -n "$newest" ] || { echo "no release tags found in $IMAGE_REPO" >&2; exit 1; }

cur_app=$(sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$CHART")
cur_version=$(sed -n 's/^version: *//p' "$CHART")
[[ $cur_version =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || { echo "chart version '$cur_version' is not plain X.Y.Z" >&2; exit 1; }
new_version="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"

top=$(printf '%s\n%s\n' "$(sortkey "$cur_app" | cut -d' ' -f1)" "$(sortkey "$newest" | cut -d' ' -f1)" | sort -V | tail -1)
if [ "$cur_app" = "$newest" ] || [ "$top" != "$(sortkey "$newest" | cut -d' ' -f1)" ]; then
    printf 'changed=false\napp=%s\n' "$cur_app"; exit 0
fi
if [ "${1:-}" != "--check" ]; then
    sed -i -E "s/^version:.*/version: $new_version/; s/^appVersion:.*/appVersion: \"$newest\"/" "$CHART"
fi
printf 'changed=true\napp=%s\nversion=%s\nprevious_app=%s\n' "$newest" "$new_version" "$cur_app"
