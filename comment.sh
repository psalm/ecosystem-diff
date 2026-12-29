#!/usr/bin/env bash
#
# Print the PR comment for the results in ./out. All input comes from the environment of the report job
# (APPS, BASE_LABEL, HEAD_LABEL, BASE_SHA, HEAD_SHA, SELECTION, FLAGS, RUN_URL). The same text is appended to
# the file in $1, the job summary, also when it is too large for a comment.
#
# App-derived text only ever goes through files and pipes, never through a shell expansion. It gets a zero
# width space after every `@` (no pings from `@param` or package names), invalid UTF-8 is dropped (iconv may then
# fail although it printed the rest), and a comment over MAX_BYTES or without any result becomes a constant text.

set -euo pipefail

TOOL=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
MARKER='<!-- psalm-ecosystem-diff -->'
# GitHub's limit is 65536 characters. report.php cuts a report to 60000 bytes, and the marker, the footer and the
# zero width spaces come on top.
MAX_BYTES=65000
ZWSP=$(printf '\342\200\213')
constant() { printf '%s\n%s, see the [workflow run](%s).\n' "$MARKER" "$1" "$RUN_URL"; }

if [[ -z "$(find out -type f -print -quit 2>/dev/null)" ]]; then
    constant "Ecosystem diff report unavailable for \`${HEAD_SHA:0:12}\`" | tee -a "$1"
    exit
fi

comment=$(mktemp)
{
    printf '%s\n' "$MARKER"
    {
        php "$TOOL/report.php" out "$BASE_LABEL" "$HEAD_LABEL" \
            --apps="$APPS" --base-sha="$BASE_SHA" --head-sha="$HEAD_SHA" \
            --details --selection="$SELECTION" --flags="$FLAGS" --run-url="$RUN_URL" \
            || echo "The report failed. Check the workflow logs."
    } | { iconv -f UTF-8 -t UTF-8 -c || true; } | sed "s/@/@${ZWSP}/g"
    cat <<'FOOTER'

<sub>Informational only — never fails the PR. Pick apps with `/ecosystem-diff <group|app> ...`, add `--find-dead-code`-style flags (`/ecosystem-diff help` lists both). Reproduce locally: `tests/ecosystem/run --apps "<group|app|--flag> ..." <pr-branch>`.</sub>
FOOTER
} > "$comment"
cat "$comment" >> "$1"
if [[ $(wc -c < "$comment") -gt $MAX_BYTES ]]; then
    constant "The ecosystem diff report for \`${HEAD_SHA:0:12}\` is too large for a comment and is in the job summary"
else
    cat "$comment"
fi
