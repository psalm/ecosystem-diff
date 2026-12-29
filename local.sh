#!/usr/bin/env bash
#
# The ecosystem diff on this machine: the same runner (run-app.sh) and comparator (report.php) as the
# workflow. Run it through tests/ecosystem/run of a plugin, which fetches the version that CI uses.
#
# Usage (in a checkout of the plugin):
#   tests/ecosystem/run <head-ref>                        # base = merge-base(<base_branch>, head)
#   tests/ecosystem/run <base-ref> vs <head-ref>          # explicit base + head
#   tests/ecosystem/run --apps "octane vito" <head-ref>   # what follows /ecosystem-diff in a comment
#   tests/ecosystem/run --self-check <ref>                # one commit as both sides, must show no difference
#
# Exit codes: 0 = report printed, 1 = no run possible, 2 = usage, 3 = --self-check found a difference or a
# project without a result.
#
# The refs are checked out into throwaway git worktrees, so the working tree stays as it is and only
# committed changes are measured. SUITE=<dir> uses another apps.yml and psalm.xml. Such a list can have private
# projects, so its report has file paths, messages and crash causes only with the option --details.
#
# The markdown report goes to stdout. Projects and results stay in ~/.cache/psalm-ecosystem-diff.

set -euo pipefail

TOOL=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
PLUGIN_DIR=$(git rev-parse --show-toplevel)
DETAILS=""
[[ -n "${SUITE:-}" ]] || DETAILS=--details
SUITE="${SUITE:-$PLUGIN_DIR/tests/ecosystem}"
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/psalm-ecosystem-diff"
cd "$PLUGIN_DIR"
for bin in git php composer yq; do
    command -v "$bin" >/dev/null || { echo "ERROR: $bin is required (yq is mikefarah v4)" >&2; exit 2; }
done

SELECTOR="" SELF_CHECK=0
while [[ "${1:-}" == --* ]]; do
    case "$1" in
        --apps)
            [[ $# -ge 2 ]] || { echo "ERROR: --apps needs a selector (try --apps help)" >&2; exit 2; }
            SELECTOR="$2"; shift 2 ;;
        --self-check) SELF_CHECK=1; shift ;;
        --details) DETAILS=--details; shift ;;
        *) echo "ERROR: unknown option '$1'" >&2; exit 2 ;;
    esac
done
BASE_BRANCH=$(yq -oy -r '.base_branch' "$SUITE/apps.yml")
# The tracking branch first: the local one is often behind, and everything merged since then would count as a change
# of the head.
UPSTREAM=$(git for-each-ref --format='%(upstream:short)' "refs/heads/$BASE_BRANCH")
for ref in "$UPSTREAM" "$BASE_BRANCH" "origin/$BASE_BRANCH"; do
    if git rev-parse --quiet --verify "$ref^{commit}" > /dev/null; then
        BASE_BRANCH=$ref
        break
    fi
done

SCRATCH=$(mktemp -d)
cleanup() {
    git worktree remove --force "$SCRATCH/base" 2>/dev/null || true
    git worktree remove --force "$SCRATCH/head" 2>/dev/null || true
    rm -rf "$SCRATCH"
}
trap cleanup EXIT

# --- Which projects ----------------------------------------------------------

export CHANGED_FILES="$SCRATCH/changed-files"
: > "$CHANGED_FILES"
case "$#/$SELF_CHECK" in
    1/0) git diff --name-only "$BASE_BRANCH...$1" > "$CHANGED_FILES" 2>/dev/null || true ;;
    3/0) git diff --name-only "$1...$3" > "$CHANGED_FILES" 2>/dev/null || true ;;
esac
SELECTION=$(yq -o=json "$SUITE/apps.yml" | php "$TOOL/select.php" "$SELECTOR") || exit 2
selected() { yq -p=json -oy -r ".$1" <<< "$SELECTION"; }
case "$(selected status)" in
    run) ;;
    help) selected reply; exit 0 ;;
    *) selected reply >&2; exit 2 ;;
esac

# --- Which commits -----------------------------------------------------------

REPORT_ARGS=()
if [[ $# -eq 1 && $SELF_CHECK == 1 ]]; then
    BASE_REF="$1" HEAD_REF="$1" REPORT_ARGS=(--explicit-base --fail-on-difference)
elif [[ $# -eq 1 ]]; then
    HEAD_REF="$1"
    BASE_REF=$(git merge-base "$BASE_BRANCH" "$HEAD_REF") \
        || { echo "ERROR: cannot compute merge-base($BASE_BRANCH, $HEAD_REF)" >&2; exit 1; }
elif [[ $# -eq 3 && "$2" == vs && $SELF_CHECK == 0 ]]; then
    BASE_REF="$1" HEAD_REF="$3" REPORT_ARGS=(--explicit-base)
else
    echo "Usage: tests/ecosystem/run [--apps '<selector>'] <head-ref> | <base-ref> vs <head-ref> | --self-check <ref>" >&2
    exit 2
fi
BASE_SHA=$(git rev-parse --short "$BASE_REF^{commit}") || exit 1
HEAD_SHA=$(git rev-parse --short "$HEAD_REF^{commit}") || exit 1
[[ ${#REPORT_ARGS[@]} -gt 0 || "$BASE_SHA" != "$HEAD_SHA" ]] || { echo "ERROR: $HEAD_REF has no commit of its own." >&2; exit 1; }
git worktree add --detach --force "$SCRATCH/base" "$BASE_REF" --quiet
git worktree add --detach --force "$SCRATCH/head" "$HEAD_REF" --quiet
# Once for all projects: a release of Psalm during a long run must not split it.
PSALM_VERSION=$(bash "$TOOL/psalm-version.sh" "$SUITE" "$SCRATCH/base" "$SCRATCH/head") || exit 1

FLAGS=$(selected flags)
FLAGS_SUFFIX=""
for flag in $FLAGS; do FLAGS_SUFFIX+="+${flag#--}"; done
NAME=$(yq -p=json -oy -r '.name | sub("/", "-")' composer.json)
# The list, the config, the scripts and PHP decide the results as much as the commits do.
INPUTS=$({ cat "$SUITE/apps.yml" "$SUITE/psalm.xml" "$TOOL"/*.sh "$TOOL"/*.php; php -r 'echo PHP_VERSION;'; } \
    | git hash-object --stdin | cut -c1-12)
OUT="$CACHE/$NAME/results/${BASE_SHA}--${HEAD_SHA}--psalm-${PSALM_VERSION}${FLAGS_SUFFIX}--${INPUTS}"
if [[ $SELF_CHECK == 1 ]]; then
    # A result of an earlier run would hide what differs from run to run.
    OUT="$CACHE/$NAME/results/self-check"
    rm -rf "$OUT"
fi
mkdir -p "$OUT"
echo "Base: $BASE_REF ($BASE_SHA)   Head: $HEAD_REF ($HEAD_SHA)   Psalm $PSALM_VERSION" >&2

# --- Run and report ----------------------------------------------------------

LOCAL_PHP=$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')
while IFS=$'\t' read -r app ref php_version; do
    [[ "$php_version" == "$LOCAL_PHP" ]] \
        || echo "WARN: $app runs on php $php_version in CI, here on $LOCAL_PHP; the install may differ." >&2
    echo "=== $app ===" >&2
    bash "$TOOL/run-app.sh" --suite "$SUITE" --app "$app" --psalm-version "$PSALM_VERSION" \
        --plugin-base "$SCRATCH/base" --plugin-head "$SCRATCH/head" \
        --out "$OUT" --base-label "base-$BASE_SHA" --head-label "pr-$HEAD_SHA" \
        --app-src "$CACHE/$NAME/apps/$app-$ref" --flags "$FLAGS" < /dev/null || echo "WARN: $app runner failed" >&2
done < <(selected 'matrix.include[] | [.name, .ref, .php] | @tsv')

echo "Raw data: $OUT (reused while nothing changes; delete it to run again)" >&2
php -d memory_limit=-1 "$TOOL/report.php" "$OUT" "base-$BASE_SHA" "pr-$HEAD_SHA" \
    --apps="$(selected apps_csv)" --base-ref="$BASE_REF" --head-ref="$HEAD_REF" \
    --base-sha="$BASE_SHA" --head-sha="$HEAD_SHA" \
    --selection="$(selected label)" --flags="$FLAGS" ${DETAILS:+"$DETAILS"} \
    ${REPORT_ARGS[@]+"${REPORT_ARGS[@]}"}
