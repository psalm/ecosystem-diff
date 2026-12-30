#!/usr/bin/env bash
#
# Print the report for the results in ./out. All input comes from the environment of the report job
# (APPS, BASE_LABEL, HEAD_LABEL, BASE_SHA, HEAD_SHA, SELECTION, FLAGS, RUN_URL).
#
# App-derived text only ever goes through files and pipes, never through a shell expansion. post.sh makes the text
# safe for a comment.

set -euo pipefail

TOOL=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

if [[ -z "$(find out -type f -print -quit 2>/dev/null)" ]]; then
    printf 'Ecosystem diff report unavailable for `%s`, see the [workflow run](%s).\n' "${HEAD_SHA:0:12}" "$RUN_URL"
    exit
fi

php "$TOOL/report.php" out "$BASE_LABEL" "$HEAD_LABEL" \
    --apps="$APPS" --base-sha="$BASE_SHA" --head-sha="$HEAD_SHA" \
    --details --selection="$SELECTION" --flags="$FLAGS" --run-url="$RUN_URL" \
    || echo "The report failed. Check the workflow logs."
cat <<'FOOTER'

<sub>Informational only — never fails the PR. Pick apps and flags with `/ecosystem-diff <group|app|--flag> ...` (`/ecosystem-diff help` lists them). Reproduce locally: `tests/ecosystem/run --apps "<group|app|--flag> ..." <pr-branch>`.</sub>
FOOTER
