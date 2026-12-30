#!/usr/bin/env bash
#
# Post the report in the directory $1 as the sticky comment of its pull request. The directory has the files
# pr_number, head_sha and report.md. Environment: GH_TOKEN, HEAD_SHA (the commit of the run), RUN_URL, RUN_KIND
# (`automatic` or `requested`), and HEAD_REPO (the repository of that commit) or OWN_RUN=true.
#
# Without OWN_RUN=true the directory is an artifact of a run whose workflow file a fork controls. So nothing in it is
# believed: the pull request it names must be open and have the commit and the repository of the run.
#
# Line 2 of a comment tells which kind of run wrote it, and for which commit. The report of an automatic run does not
# replace a requested one of the same commit. Comments of older versions have no such line and are replaced.

set -euo pipefail

MARKER='<!-- psalm-ecosystem-diff -->'
top="$MARKER
<!-- $RUN_KIND $HEAD_SHA -->"
# GitHub's limit is 65536 characters.
MAX_BYTES=65000
ZWSP=$(printf '\342\200\213')
SOH=$(printf '\001')

skip() {
    echo "::notice title=Ecosystem diff::Not posted as a comment: $1"
    printf '\nNot posted as a comment: %s\n' "$1" >> "$GITHUB_STEP_SUMMARY"
    exit 0
}

for file in pr_number head_sha report.md; do
    # A link to /proc/self/environ would publish the token.
    [[ -f $1/$file && -s $1/$file && ! -L $1/$file ]] || skip "the run left no $file."
done
# `$(...)` would silently drop a NUL byte.
number=$(head -c 20 "$1/pr_number" | tr '\0' x)
[[ $number =~ ^[1-9][0-9]{0,8}$ ]] || skip 'pr_number is not a number.'
[[ $(head -c 50 "$1/head_sha" | tr '\0' x) == "$HEAD_SHA" ]] || skip 'head_sha is not the commit of the run.'

# A skip, not a failure: a failed run would show up on the default branch, and a fork could cause it.
existing=$(gh api --paginate "repos/$GITHUB_REPOSITORY/issues/$number/comments?per_page=100" --jq '
    .[] | select(.user.login == "github-actions[bot]" and (.body | startswith("'"$MARKER"'")))
    | "\(.id) \(.body | split("\n")[1] // "" | rtrimstr("\r"))"' | sed -n 1p) \
    || skip "cannot read the comments of pull request $number."
[[ $RUN_KIND != automatic || ${existing#* } != "<!-- requested $HEAD_SHA -->" ]] \
    || skip 'the comment has the report of a requested run for the same commit.'

# GitHub decodes an entity before it looks for a mention, in HTML also `&#64` without a semicolon and 2^32 + 64. So no
# numeric one is left, except the three that report.php writes. The order matters: a dropped byte can complete an
# entity, and \x01 is free once the control characters are gone. UTF-16, because iconv accepts UTF-8 over U+10FFFF.
# iconv may fail although it printed the rest.
comment=$(mktemp)
{
    echo "$top"
    head -c 200000 "$1/report.md" | { iconv -f UTF-8 -t UTF-16LE -c | iconv -f UTF-16LE -t UTF-8 -c || true; } \
        | LC_ALL=C tr -d '\000-\010\013\014\016-\037\177' \
        | sed -E "s/@|&commat;/@${ZWSP}/g; s/&#(91|96|42);/${SOH}\1;/g; s/&#/\&${ZWSP}#${ZWSP}/g; s/${SOH}/\&#/g"
} > "$comment"
if (($(wc -c < "$comment") > MAX_BYTES)); then
    printf '%s\nThe ecosystem diff report for `%s` is too large for a comment, see the [workflow run](%s).\n' \
        "$top" "${HEAD_SHA:0:12}" "$RUN_URL" > "$comment"
fi

# Last, because a push can come while the comments are read.
pull=$(gh api "repos/$GITHUB_REPOSITORY/pulls/$number" \
    --jq '"\(.head.sha) \(.state) \(.head.repo.full_name // "deleted")"') || skip "cannot read pull request $number."
newest=${pull%% *}
[[ $newest == "$HEAD_SHA" ]] \
    || skip "this is the report of $HEAD_SHA, and the pull request is at $newest now."
[[ ${OWN_RUN:-} == true || ${pull#* } == "open $HEAD_REPO" ]] \
    || skip "pull request $number is closed or belongs to another repository than the run."

if [[ -n $existing ]]; then
    gh api -X PATCH "repos/$GITHUB_REPOSITORY/issues/comments/${existing%% *}" -F body=@"$comment" --silent
else
    gh api -X POST "repos/$GITHUB_REPOSITORY/issues/$number/comments" -F body=@"$comment" --silent
fi
echo posted=true >> "$GITHUB_OUTPUT"
