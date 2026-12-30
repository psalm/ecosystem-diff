#!/usr/bin/env bash
#
# Run Psalm with two checkouts of one Psalm plugin (base + head) on ONE pinned
# project, and write per-side issue/perf JSON in the layout report.php reads. The
# same script runs on CI (one matrix job per project) and locally (local.sh).
#
# Usage:
#   run-app.sh --suite <dir with apps.yml and psalm.xml> --app <name> \
#       --plugin-base <checkout> --plugin-head <checkout> \
#       --out <dir> --base-label base-AAAA --head-label pr-BBBB \
#       --app-src <cacheable dir> [--flags '--find-dead-code'] [--psalm-version 7.58.0]
#
# Output (per side, <label> in {base-label, head-label}):
#   <out>/<app>/<app>-<label>--issues.json   (Psalm --report JSON)
#   <out>/<app>/<app>-<label>--perf.json     (wall_seconds, type_coverage_pct, total_issues,
#                                             exit_code, peak_rss_mb, see measure.php)
#   <out>/<app>/<app>-<label>--versions.json (installed packages without the plugin itself, name => version)
#   <out>/<app>/<app>-<label>--crash.log     (only when the side wrote no report)
#   <out>/<app>/<app>--setup.log             (`== <epoch> <stage>` markers plus clone/Composer output)
#
# Exit 0 even on a per-app Psalm failure: a crash log is written and the side's JSON is omitted, so
# report.php shows the app instead of losing the whole report. Hard setup errors exit non-zero.

set -euo pipefail

SUITE="" APP="" PLUGIN_BASE="" PLUGIN_HEAD="" OUT="" BASE_LABEL="" HEAD_LABEL="" APP_SRC="" FLAGS="" PSALM_PIN=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --suite) SUITE="$2"; shift 2 ;;
        --app) APP="$2"; shift 2 ;;
        --plugin-base) PLUGIN_BASE="$2"; shift 2 ;;
        --plugin-head) PLUGIN_HEAD="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --base-label) BASE_LABEL="$2"; shift 2 ;;
        --head-label) HEAD_LABEL="$2"; shift 2 ;;
        --app-src) APP_SRC="$2"; shift 2 ;;
        --flags) FLAGS="$2"; shift 2 ;;
        --psalm-version) PSALM_PIN="$2"; shift 2 ;;
        *) echo "ERROR: unknown argument '$1'" >&2; exit 2 ;;
    esac
done
for req in SUITE APP PLUGIN_BASE PLUGIN_HEAD OUT BASE_LABEL HEAD_LABEL APP_SRC; do
    [[ -n "${!req}" ]] || { echo "ERROR: --$(echo "$req" | tr '[:upper:]_' '[:lower:]-') is required" >&2; exit 2; }
done

SUITE=$(cd "$SUITE" && pwd -P)
TOOL=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

# --- Settings of this app ----------------------------------------------------
#
# A field at the top level of apps.yml is the default of every app; the app overrides it.
# `explode` resolves the aliases of YAML.
export APP
setting() {
    yq -oy -r "explode(.) | [(.apps[] | select(.name == strenv(APP)) | .$1), (.$1)] | map(select(. != null) | tostring) | .[0] // \"\"" "$SUITE/apps.yml"
}
REPO=$(setting repo) REF=$(setting ref) DIRS=$(setting 'dirs | select(. != null) | join(" ")')
BEFORE_INSTALL=$(setting before_install) PLUGIN_VERSION=$(setting plugin_version)
[[ -n "$REPO" && -n "$REF" ]] || { echo "ERROR: no app '$APP' with repo and ref in $SUITE/apps.yml" >&2; exit 2; }
# `composer: false`: nothing is installed for the project itself, see step 2.
COMPOSER=$(setting composer)
[[ "$COMPOSER" == false ]] || COMPOSER=true
# Split on whitespace. `=` is not in IFS, so --php-version=8.0 stays one token. The arrays are expanded
# with ${arr[@]+...}: bash 3.2 (macOS) treats an empty array as unbound under set -u.
read -ra PSALM <<< "$(setting command)"
[[ ${#PSALM[@]} -gt 0 ]] || PSALM=(vendor/bin/psalm)
read -ra PSALM_EXTRA <<< "$(setting psalm_args)"
read -ra FLAGS_EXTRA <<< "$FLAGS"

# Canonicalise plugin dirs so the composer path repo records an absolute target.
PLUGIN_BASE=$(cd "$PLUGIN_BASE" && pwd -P)
PLUGIN_HEAD=$(cd "$PLUGIN_HEAD" && pwd -P)
PLUGIN=$(yq -p=json -oy -r .name "$PLUGIN_BASE/composer.json")
mkdir -p "$OUT/$APP" "$(dirname "$APP_SRC")"
OUT=$(cd "$OUT" && pwd -P)
APP_SRC=$(cd "$(dirname "$APP_SRC")" && pwd -P)/$(basename "$APP_SRC")

# A job that times out or fails before Psalm writes anything leaves no other trace
# in the artifact, so the last stage and the output before it tell the report why.
SETUP_LOG="$OUT/$APP/$APP--setup.log"
: > "$SETUP_LOG"
stage() {
    echo "[$APP] $1" >&2
    printf '== %s %s\n' "$(date +%s)" "$1" >> "$SETUP_LOG"
}
# Run a command with its output in the setup log; on failure, also print the tail to the job log.
logged() {
    local rc=0
    "$@" >> "$SETUP_LOG" 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || tail -n 30 "$SETUP_LOG" >&2
    return $rc
}

COMPOSER_FLAGS=(--no-interaction --no-progress --ignore-platform-reqs)
export COMPOSER_MEMORY_LIMIT=-1
# One `composer update` attempt; a healthy cold install takes 1-2 min on CI.
COMPOSER_ATTEMPT_SECONDS=300

# Copy-on-write clone where the filesystem has it (APFS, btrfs, xfs), else a deep copy. Not `cp -al`:
# hardlinks would write composer.json edits through into APP_SRC.
fast_copy() {
    cp -c -a "$1" "$2" 2>/dev/null && return 0             # BSD/macOS clonefile
    cp --reflink=auto -a "$1" "$2" 2>/dev/null && return 0 # GNU coreutils reflink
    cp -a "$1" "$2"
}

# The Psalm of both sides, as one exact version. A range would drift between base and head runs (or across
# cached vendors), and an exact tag keeps dev-master out under `minimum-stability: dev`.
if [[ -z "$PSALM_PIN" ]]; then
    stage "choosing the version of Psalm"
    PSALM_PIN=$(bash "$TOOL/psalm-version.sh" "$SUITE" "$PLUGIN_BASE" "$PLUGIN_HEAD" 2>> "$SETUP_LOG") \
        || { tail -n 30 "$SETUP_LOG" >&2; exit 1; }
fi

# md5 of the sections of the plugin's composer.json that change what Composer installs or how it is loaded.
# If they match between base and head, head reuses the base install through a symlink swap.
plugin_dep_sig() {
    php -r '
        $d = json_decode(file_get_contents($argv[1] . "/composer.json"), true, 512, JSON_THROW_ON_ERROR);
        $sig = [];
        foreach (["require", "conflict", "replace", "provide", "autoload"] as $section) {
            $sig[$section] = $d[$section] ?? [];
            if (is_array($sig[$section])) { ksort($sig[$section]); }
        }
        echo md5(json_encode($sig));
    ' "$1"
}

# --- 1. Clone the project at the pinned commit -------------------------------
#
# Only that commit is fetched, by its full SHA, and of a project that is only downloaded just its `dirs`
# (wordpress.org is a monorepo of a whole site). A server that refuses a fetch by SHA gets a blobless
# clone of the history instead, with a fetch when the commit is not reachable from a branch.

only_dirs() {
    if [[ "$COMPOSER" == true || -z "$DIRS" ]]; then
        # A reused source can have the dirs of an older list.
        [[ "$(git config core.sparseCheckout)" != true ]] || logged git sparse-checkout disable
        return
    fi
    local dirs
    read -ra dirs <<< "$DIRS"
    git config remote.origin.promisor true && git config remote.origin.partialclonefilter blob:none \
        && logged git sparse-checkout set --no-cone /composer.json "${dirs[@]/#//}"
}

if [[ ! -d "$APP_SRC/.git" ]]; then
    stage "cloning $REPO @ $REF"
    rm -rf "$APP_SRC"
    mkdir -p "$APP_SRC"
    if ! (cd "$APP_SRC" && git init --quiet && git remote add origin "$REPO" && only_dirs \
        && logged git fetch --quiet --depth 1 origin "$REF" && git checkout --quiet FETCH_HEAD); then
        stage "cloning $REPO @ $REF without a fetch by SHA"
        rm -rf "$APP_SRC"
        mkdir -p "$APP_SRC"
        logged git clone --quiet --filter=blob:none --no-checkout "$REPO" "$APP_SRC"
        (
            cd "$APP_SRC"
            git checkout --quiet "$REF" 2>/dev/null || {
                logged git fetch --quiet origin "$REF"
                git checkout --quiet "$REF"
            }
        )
    fi
else
    echo "[$APP] reusing cached source at $APP_SRC" >&2
    (cd "$APP_SRC" && only_dirs)
fi

# --- 2. Install the plugin and Psalm -----------------------------------------
#
# INSTALL is the Composer root that holds the plugin (as a symlinked path repository) and Psalm. It is
# the project itself, or, with `composer: false`, one empty root that all projects of the plugin share:
# the project only gets a link to its vendor directory. Everything below is the same for both.

if [[ "$COMPOSER" == true ]]; then INSTALL="$APP_SRC"; else INSTALL="$(dirname "$APP_SRC")/.install"; fi

# Point the composer.json of $1 at the plugin checkout $2. $3=1 also applies the one-time root tweaks
# (stability, require, relaxed PHP constraint) of the first install.
configure_plugin_repo() {
    php -r '
        [, $dir, $checkout, $full, $psalm, $plugin, $version] = $argv;
        $file = $dir . "/composer.json";
        $d = json_decode(file_get_contents($file), true, 512, JSON_THROW_ON_ERROR);
        $repos = array_values($d["repositories"] ?? []);
        $repos = array_values(array_filter($repos, fn($r) => ($r["name"] ?? null) !== $plugin));
        // `versions` is for a plugin that Psalm itself requires, e.g. `psalm/plugin-laravel: ^4.22`: an untagged
        // checkout can be guessed as a version that fails it, which silently resolves an older Psalm.
        $options = ["symlink" => true] + ($version === "" ? [] : ["versions" => [$plugin => $version]]);
        array_unshift($repos, ["name" => $plugin, "type" => "path", "url" => $checkout, "options" => $options]);
        $d["repositories"] = $repos;
        if ($full === "1") {
            $d["minimum-stability"] = "dev";
            $d["prefer-stable"] = true;
            $d["require-dev"][$plugin] = "*";
            $d["require-dev"]["vimeo/psalm"] = $psalm;
            // Relax a pinned PHP constraint (e.g. "8.3.*" -> "^8.3") so install
            // does not fail on the runner PHP; analysis runs under the real binary.
            $php = $d["require"]["php"] ?? "";
            if ($php !== "" && !in_array($php[0], ["^", "~", ">"], true)) {
                $parts = trim(str_replace([".*", "*"], "", explode("|", $php)[0]));
                if ($parts !== "") { $d["require"]["php"] = "^" . $parts; }
            }
        }
        file_put_contents($file, json_encode($d, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES));
    ' "$1" "$2" "${3:-0}" "$PSALM_PIN" "$PLUGIN" "$PLUGIN_VERSION"
}

# The plugin's own psalm.xml, with `dirs` in place of its directories (a name that ends in .php is a file).
write_psalm_xml() {
    php -r '
        [, $from, $to, $dirs] = $argv;
        $xml = new DOMDocument();
        $xml->load($from) || exit(1);
        if ($dirs !== "") {
            $files = $xml->getElementsByTagName("projectFiles")[0];
            foreach (iterator_to_array($files->childNodes) as $node) {
                if (in_array($node->nodeName, ["directory", "file"], true)) { $node->remove(); }
            }
            $files->removeAttribute("allowMissingFiles");
            foreach (array_reverse(explode(" ", $dirs)) as $name) {
                $tag = str_ends_with($name, ".php") ? "file" : "directory";
                $files->prepend($node = $xml->createElementNS($files->namespaceURI, $tag));
                $node->setAttribute("name", $name);
            }
        }
        $xml->save($to) || exit(1);
    ' "$SUITE/psalm.xml" "$APP_SRC/psalm.xml" "$DIRS"
}

BASE_SIG=$(plugin_dep_sig "$PLUGIN_BASE")
HEAD_SIG=$(plugin_dep_sig "$PLUGIN_HEAD")
# What the installed vendor was solved against. A cached install is reused only when it provably matches:
# a vendor of another plugin line loads the wrong Psalm and fatals at class load.
SIG_FILE="$INSTALL/.plugin-dep-sig"
# Raise the number when an installation of an older runner must not be reused.
want_sig="2:$BASE_SIG:$PSALM_PIN:$PLUGIN_VERSION"
# In the shared root the plugin's own dependencies (e.g. stubs) are what a head with other constraints
# changes. Both sides get the newest versions they allow, so base is solved anew together with such a head,
# and again on another day: next to a fresh head an old base would show every release since then.
[[ "$COMPOSER" == true || "$BASE_SIG" == "$HEAD_SIG" ]] || want_sig+=":$HEAD_SIG:$(date +%F)"
[[ "$COMPOSER" == false ]] || want_sig+=":$BEFORE_INSTALL"
if [[ ! -f "$INSTALL/vendor/bin/psalm" || ! -f "$SIG_FILE" || "$(cat "$SIG_FILE")" != "$want_sig" ]]; then
    stage "installing dependencies"
    # A vendor of an older cache entry is the starting point; without its stamp a failed or timed-out
    # install is never taken for a current one.
    rm -f "$SIG_FILE"
    if [[ "$COMPOSER" == true ]]; then
        cd "$APP_SRC"
        # A reused source still has the composer edits of its last install. Start from the pinned files.
        # shellcheck disable=SC2046
        git checkout --quiet HEAD -- $(git ls-files composer.json composer.lock)
        if [[ -n "$BEFORE_INSTALL" ]]; then
            stage "running before_install: $BEFORE_INSTALL"
            (eval "$BEFORE_INSTALL")
        fi
    else
        mkdir -p "$INSTALL"
        cd "$INSTALL"
        rm -f composer.lock
        echo '{}' > composer.json
    fi
    configure_plugin_repo "$INSTALL" "$PLUGIN_BASE" 1
    # The code is analysed, never deployed, so a security advisory must not block the solve.
    composer config --no-interaction policy.advisories.block false 2>/dev/null || true
    # Nor may a cooldown: the pinned Psalm can be younger than it.
    composer config --no-interaction policy.cooldown.block false 2>/dev/null || true
    # The head reuses this autoloader, and an authoritative class map does not find a class that only the head has.
    # Without such a map Composer refuses the strict mode.
    composer config --no-interaction classmap-authoritative false 2>/dev/null || true
    composer config --no-interaction strict-psr-autoloader false 2>/dev/null || true
    # --minimal-changes keeps every package of the project's composer.lock unless the plugin or the pinned
    # Psalm forces a change. Composer waits up to 300 s for a stalled download and then retries it, so one
    # hung GitHub zipball can take a whole job: cap each attempt; the second reuses what the first cached.
    for attempt in 1 2; do
        stage "running composer update (attempt $attempt)"
        if logged perl -e 'alarm shift; exec @ARGV' "$COMPOSER_ATTEMPT_SECONDS" \
            composer update --minimal-changes "${COMPOSER_FLAGS[@]}"; then
            break
        fi
        [[ $attempt == 2 ]] && exit 1
    done
    printf '%s' "$want_sig" > "$SIG_FILE"
else
    echo "[$APP] reusing installed vendor" >&2
fi
write_psalm_xml

# --- 3. Run one side: link the plugin, run Psalm, emit JSON ------------------

# Prove that the autoloader Psalm is about to use loads the plugin of this side. A project can carry its own
# vendor/ directory, and then base and head would silently run the same plugin and differ in nothing.
check_plugin() { # <project> <plugin copy of this side>
    (cd "$1" && php -r '
        require "vendor/autoload.php";
        $class = (string) simplexml_load_file("psalm.xml")->plugins->pluginClass[0]["class"];
        $file = class_exists($class) ? (new ReflectionClass($class))->getFileName() : "nowhere";
        if (!str_starts_with($file, $argv[1] . "/")) {
            fwrite(STDERR, "Wrong plugin: {$class} is loaded from {$file}\n");
            exit(1);
        }
    ' "$2")
}

# Psalm prints a shorter output without the type coverage when it finds one of these (CliUtils::runningUnderAiAgent()).
NO_AGENT=()
for marker in CLAUDECODE CLAUDE_CODE CURSOR_AGENT CURSOR_TRACE_ID GEMINI_CLI CODEX_SANDBOX CODEX_THREAD_ID \
    AUGMENT_AGENT CLINE_ACTIVE OPENCODE_CLIENT OPENCODE AMP_CURRENT_THREAD_ID TRAE_AI_SHELL_ID COPILOT_CLI \
    ANTIGRAVITY_AGENT PI_CODING_AGENT REPL_ID AI_AGENT AGENT; do
    NO_AGENT+=(-u "$marker")
done

run_side() {
    local label="$1" plugin_dir="$2" relink="$3"
    local prefix="$OUT/$APP/$APP-$label"
    # Skip-if-cached: a complete side is reused verbatim on rerun.
    if [[ -f "$prefix--issues.json" && -f "$prefix--perf.json" ]]; then
        echo "[$APP/$label] cached, skipping" >&2
        return 0
    fi

    # Both sides use the SAME absolute paths for the project and the plugin, one after the other. Psalm
    # puts the analysis path into literal string TYPES and then TRUNCATES them, so a per-side path makes
    # false +N/-N churn that no later normalisation can undo.
    local work="$OUT/$APP/work" root
    rm -rf "$work"
    mkdir "$work"
    fast_copy "$APP_SRC" "$work/app"
    if [[ "$COMPOSER" == true ]]; then
        root="$work/app"
    else
        root="$work/install"
        fast_copy "$INSTALL" "$root"
        rm -rf "$work/app/vendor"
        ln -s ../install/vendor "$work/app/vendor"
    fi

    # The plugin is a symlink in vendor/ and the PSR-4 map resolves through it, so linking a side is a
    # symlink swap. Composer runs only when head changed the plugin's dependencies, and even then the
    # swap is explicit: `composer update` does NOT re-point the symlink of a path repository whose
    # version string is unchanged, and would silently analyse head with the base plugin.
    if [[ "$relink" == composer ]]; then
        stage "relinking $label with Composer"
        configure_plugin_repo "$root" "$plugin_dir"
        # A project keeps the versions of the base unless the head forces a change. Naming the plugin would be
        # stricter: Composer then refuses to move a package that the project itself requires.
        local keep=(--minimal-changes)
        [[ "$COMPOSER" == true ]] || keep=()
        (cd "$root" && logged composer update ${keep[@]+"${keep[@]}"} "${COMPOSER_FLAGS[@]}") \
            || { echo "[$APP/$label] composer relink failed" >&2; rm -rf "$work"; return 0; }
    fi
    fast_copy "$plugin_dir" "$work/plugin"
    rm -rf "${root:?}/vendor/$PLUGIN"
    ln -s "$work/plugin" "$root/vendor/$PLUGIN"
    php -r '
        $installed = json_decode(file_get_contents($argv[1]), true, 512, JSON_THROW_ON_ERROR)["packages"];
        $versions = array_column($installed, "version", "name");
        unset($versions[$argv[2]]);
        echo json_encode($versions, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
    ' "$root/vendor/composer/installed.json" "$PLUGIN" > "$prefix--versions.json"
    stage "analysing $label"

    local out_txt err_txt rss_txt side_tmp t0 exit_code=0 wall coverage count peak_rss
    out_txt=$(mktemp); err_txt=$(mktemp); rss_txt=$(mktemp); side_tmp=$(mktemp -d)
    t0=$(php -r 'echo microtime(true);') # macOS `date` lacks %N
    # Own TMPDIR per side: both sides share the cwd, so a plugin's temp cache keyed on it would carry
    # the state of base into head.
    # What the autoloader of the project prints goes to stderr: stdout is the report of a local run.
    check_plugin "$work/app" "$work/plugin" >&2 2>"$err_txt" && (
        cd "$work/app"
        env "${NO_AGENT[@]}" TMPDIR="$side_tmp" php "$TOOL/measure.php" "$rss_txt" php \
            "${PSALM[@]}" -c psalm.xml \
            --no-cache --no-diff --no-progress --no-suggestions --monochrome \
            ${FLAGS_EXTRA[@]+"${FLAGS_EXTRA[@]}"} \
            ${PSALM_EXTRA[@]+"${PSALM_EXTRA[@]}"} \
            --report="$work/issues.json" >"$out_txt" 2>"$err_txt"
    ) || exit_code=$?
    wall=$(php -r 'printf("%.3f", microtime(true) - (float) $argv[1]);' "$t0")
    peak_rss=$(cat "$rss_txt")

    # Psalm exits with 0 or 2 after a complete analysis; anything else, or no report, is a crash.
    if [[ ! -s "$work/issues.json" || ( $exit_code -ne 0 && $exit_code -ne 2 ) ]]; then
        echo "[$APP/$label] crashed (exit $exit_code)" >&2
        { echo "=== $APP/$label exit $exit_code after ${wall}s ==="; echo "--- stderr ---"; cat "$err_txt"; echo "--- stdout ---"; cat "$out_txt"; } > "$prefix--crash.log"
    else
        # LC_ALL=C: the output quotes source code, and macOS sed stops at bytes that are not UTF-8.
        coverage=$(LC_ALL=C sed -n 's/.*infer types for \([0-9.]*\)%.*/\1/p' "$out_txt" | tail -1)
        count=$(php -d memory_limit=-1 -r '$d=json_decode(file_get_contents($argv[1]),true); echo is_array($d)?count($d):0;' "$work/issues.json")
        php -r '
            $cov = $argv[5];
            file_put_contents($argv[1], json_encode([
                "app" => $argv[2], "version" => $argv[3],
                "wall_seconds" => (float) $argv[4],
                "type_coverage_pct" => $cov === "" ? null : (float) $cov,
                "total_issues" => (int) $argv[6], "exit_code" => (int) $argv[7],
                "peak_rss_mb" => $argv[8] === "" ? null : (float) $argv[8],
            ], JSON_PRETTY_PRINT));
        ' "$prefix--perf.json" "$APP" "$label" "$wall" "${coverage:-}" "${count:-0}" "$exit_code" "$peak_rss"
        # Last: a side has an issue list only when all of it was written.
        mv "$work/issues.json" "$prefix--issues.json"
        rm -f "$prefix--crash.log"
        echo "[$APP/$label] $count issues, ${coverage:-?}% coverage, ${wall}s, ${peak_rss:-?} MB peak RSS" >&2
    fi
    rm -rf "$work" "$side_tmp" "$out_txt" "$err_txt" "$rss_txt"
}

HEAD_RELINK=composer
[[ "$BASE_SIG" == "$HEAD_SIG" ]] && HEAD_RELINK=symlink
run_side "$BASE_LABEL" "$PLUGIN_BASE" symlink
run_side "$HEAD_LABEL" "$PLUGIN_HEAD" "$HEAD_RELINK"
echo "[$APP] done" >&2
