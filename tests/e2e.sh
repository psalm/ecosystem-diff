#!/usr/bin/env bash
# End to end without a real project: a project of two files in a local git repository and a plugin of one stub.
# In the base acme() returns int, in the head string, "broken" throws, "newer" allows another major version of a
# dependency, "conflict" forbids the version that the base installs. Needs git, php, composer, yq and Packagist.
set -euo pipefail

TOOL=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# Short, because Psalm cuts a long path in a message, and the part that a side could change is at its end.
T=$(cd "$(mktemp -d /tmp/ed.XXXXXX)" && pwd -P)
trap 'rm -rf "$T"' EXIT
COMPOSER_CACHE_DIR=$(composer config --global cache-dir 2>/dev/null)
export COMPOSER_CACHE_DIR XDG_CACHE_HOME="$T/cache"
# Psalm prints no type coverage for a coding agent, so every run here has to hide the marker.
export CLAUDECODE=1
cd "$T"

plugin() { # <dir> <return type of acme()> [extra statement] [psr/link] [vimeo/psalm]
    mkdir -p "$1/stubs"
    cat > "$1/composer.json" <<JSON
{"name": "acme/psalm-plugin", "require": {"psr/link": "${4:-^1.0}", "vimeo/psalm": "${5:-^7.58.0}"}, "autoload": {"psr-4": {"Acme\\\\": "."}}}
JSON
    echo "<?php function acme(): $2 {}" > "$1/stubs/1.phpstub"
    echo "<?php function acme(): float {}" > "$1/stubs/2.phpstub"
    cat > "$1/Plugin.php" <<PHP
<?php
namespace Acme;
final class Plugin implements \Psalm\Plugin\PluginEntryPointInterface {
    public function __invoke(\Psalm\Plugin\RegistrationInterface \$registration, ?\SimpleXMLElement \$config = null): void {
        \$stub = \Composer\InstalledVersions::getVersion('psr/link')[0];
        ${3:-}
        \$registration->addStubFile(__DIR__ . "/stubs/{\$stub}.phpstub");
    }
}
PHP
}
throw='throw new \RuntimeException("boom");'
plugin base int
# The head also adds a class, which the autoloader that Composer dumped for the base has to find.
plugin head string 'new Added();'
echo '<?php namespace Acme; final class Added {}' > head/Added.php
plugin broken int "$throw"
plugin newer int '' '^1.0 || ^2.0'
plugin conflict int
yq -i -p=json -o=json 'del(.require["psr/link"]) | .conflict["psr/link"] = ">=1.1.0"' conflict/composer.json
plugin old int '' '^1.0' '^6.24'
plugin range int '' '^1.0' '^7.57.0 || dev-master'

commit() { # <dir> <message>
    git -C "$1" add .
    git -C "$1" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm "$2"
}

# The project carries a vendor/ directory of its own, which must not decide which plugin runs.
mkdir -p project/src project/lib project/vendor suite
echo '<?php throw new Exception("the vendor/ of the project was used");' > project/vendor/autoload.php
echo '<?php function g(): int { return acme(); }' > project/lib/g.php
# As real projects do: a pinned PHP, a cooldown for fresh releases, an authoritative class map and an autoloader that
# prints.
echo '<?php echo "the autoloader speaks", PHP_EOL;' > project/noisy.php
cat > project/composer.json <<'JSON'
{"name": "acme/project", "require": {"php": "~8.4.0", "psr/link": "^1.0"}, "autoload": {"files": ["noisy.php"]},
 "config": {"classmap-authoritative": true, "strict-psr-autoloader": true, "policy": {"cooldown": {"period": "1000 weeks"}}}}
JSON
# The messages about path() have the path of the project, so they differ when the two sides do not share it.
echo '<?php function f(): int { return acme(); } function path(): int { return __DIR__; }' > project/src/f.php
# This one even defines the class of the plugin itself.
cp -R project impostor
cp base/Plugin.php impostor/src/Plugin.php
echo '{"name": "acme/impostor", "autoload": {"files": ["noisy.php", "src/Plugin.php"]}}' > impostor/composer.json
for repo in project impostor; do
    git -C "$repo" init -q
    commit "$repo" project
done
cat > suite/psalm.xml <<'XML'
<?xml version="1.0"?>
<psalm errorLevel="1" findUnusedCode="false" xmlns="https://getpsalm.org/schema/config">
    <projectFiles><directory name="src" /><ignoreFiles allowMissingFiles="true"><directory name="vendor" /></ignoreFiles></projectFiles>
    <plugins><pluginClass class="Acme\Plugin" /></plugins>
</psalm>
XML
app="repo: file://$T/project, ref: $(git -C project rev-parse HEAD)"
cat > suite/apps.yml <<YML
base_branch: main
php: "8.4"
groups: {default: One project, more: The rest}
apps:
  - {name: shared-vendor, $app, composer: false, before_install: &setup 'test -f composer.json', groups: [default]}
  - {name: own-vendor, $app, before_install: *setup, groups: [more]}
  - {name: other-dirs, $app, composer: false, dirs: [lib, src/f.php], groups: [more]}
  - {name: impostor, repo: file://$T/impostor, ref: $(git -C impostor rev-parse HEAD), groups: [more]}
YML
cp -R suite suite-lowest
echo 'psalm_version: lowest' >> suite-lowest/apps.yml

fail() { echo "FAIL $1"; cat report.md log; exit 1; }

# --- Runner and report -------------------------------------------------------

run_app() { # <app> <base> <head> [suite]
    rm -rf out
    local rc=0
    bash "$TOOL/run-app.sh" --suite "${4:-suite}" --app "$1" --plugin-base "$2" --plugin-head "$3" \
        --out out --base-label base --head-label pr --app-src "apps/$1" 2> log || rc=$?
    php "$TOOL/report.php" out base pr --apps="$1" --details > report.md
    return $rc
}
expect() { # <regular expression>
    grep -qE "$1" report.md || fail "$app $head: no '$1'"
    echo "ok $app $head: $1"
}

app=impostor head='head'
run_app impostor base head || fail "$app"
expect 'Wrong plugin: Acme.Plugin is loaded from '
app=other-dirs
run_app other-dirs base head || fail "$app"
expect '✅ other-dirs: issues \+4 −0</summary>'
for app in own-vendor shared-vendor; do
    head='head'
    run_app "$app" base head || fail "$app"
    yq -p=json -oy '.[].message' "out/$app/$app-base--issues.json" | grep -F "$T/out/$app/work/app/src" > /dev/null \
        || fail "$app: no message with the path"
    expect "✅ $app: issues \+2 −0</summary>"
    expect '^Psalm 7\.[0-9.]+$'
    yq -e '.type_coverage_pct > 0' "out/$app/$app-pr--perf.json" > /dev/null || fail "$app: no type coverage"
    head='broken'
    run_app "$app" base broken || fail "$app"
    expect "❌ $app: head crashed"
done

# The package that has to move is one that the project requires.
app=own-vendor head=conflict
run_app "$app" base conflict || fail "$app"
expect "^\| ✅ $app "
expect '^Psalm 7\.[0-9.]+ · psr/link 1\.1\.[0-9]+ → 1\.0\.0$'

app=shared-vendor head=newer
run_app "$app" base newer || fail "$app"
expect "✅ $app: issues \+[1-9]"
expect '^Psalm 7\.[0-9.]+ · psr/link 1\.[0-9.]+ → 2\.[0-9.]+$'

# --- Version of Psalm --------------------------------------------------------

head='range, lowest'
run_app "$app" range range suite-lowest || fail "$app"
expect '^Psalm 7\.57\.0$'
highest=$(bash "$TOOL/psalm-version.sh" suite range range)
[[ "$highest" =~ ^[0-9.]+$ && "$highest" != 7.57.0 ]] || fail "highest is $highest"
echo "ok highest: $highest"
head=old
! run_app "$app" base old || fail 'no error without a common release'
expect 'stopped while choosing the version of Psalm'
expect 'No stable release of Psalm satisfies both plugins: base requires "\^7\.58\.0", head requires "\^6\.24"'

# --- Local command -----------------------------------------------------------

git init -q -b main plugin
cp -R base/. plugin
mkdir -p plugin/tests
cp -R suite plugin/tests/ecosystem
commit plugin base
git -C plugin checkout -q -b string
cp -R head/. plugin
commit plugin string
git -C plugin checkout -q -b flaky
# Loads the other stub from the second run on.
plugin plugin int "if (file_exists('$T/ran')) { \$stub = '2'; } touch('$T/ran');"
commit plugin flaky
git -C plugin checkout -q -b broken
plugin plugin int "$throw"
commit plugin broken

run_local() { # <expected exit code> <expected text> <arguments>...
    local want=$1 text=$2 rc=0
    shift 2
    (cd plugin && bash "$TOOL/local.sh" "$@") > report.md 2> log || rc=$?
    [[ $rc == "$want" ]] || fail "$*: exit code $rc instead of $want"
    grep -qF "$text" report.md || fail "$*: no '$text'"
    echo "ok local.sh $*: exit $rc, $text"
}
run_local 0 '**Added** (2)' string
SUITE="$T/suite" run_local 0 '✅ shared-vendor: issues +2 −0' string
! grep -q 'src/f.php' report.md || fail 'the report of another list has file paths'
SUITE="$T/suite" run_local 0 '**Added** (2)' --details string
run_local 0 '✅ own-vendor: issues +2 −0' --apps own-vendor main vs string
! grep -q 'the autoloader speaks' report.md || fail 'the report has the output of the autoloader'
grep -q 'the autoloader speaks' log || fail 'the autoloader printed nothing'
run_local 0 '## ✅ Types: unchanged' --self-check main
run_local 0 '## ✅ Types: unchanged' --self-check main
! grep -q 'cached, skipping' log || fail 'the second self-check reused a result'
run_local 3 '✅ shared-vendor: issues +' --self-check flaky
run_local 3 '💥 shared-vendor: both crashed' --self-check broken
[[ $(git -C plugin worktree list | wc -l) -eq 1 ]] || fail 'a worktree was left behind'

# The branch main of this clone is older than origin/main, and its work starts from the newer one.
git -C plugin checkout -q main
git clone -q plugin clone
cp -R head/. plugin
commit plugin 'the head is merged'
mv plugin upstream && mv clone plugin
git -C plugin remote set-url origin "$T/upstream"
git -C plugin fetch -q
git -C plugin checkout -q --no-track -b docs origin/main
echo docs > plugin/README.md
commit plugin docs
run_local 0 '## ✅ Types: unchanged' docs
# Without a local main, and with one whose tracking branch is gone.
git -C plugin branch -q -D main
run_local 0 '## ✅ Types: unchanged' docs
git -C plugin branch -q --track main origin/main
git -C plugin config branch.main.merge refs/heads/gone
run_local 0 '## ✅ Types: unchanged' docs
