#!/usr/bin/env bash
# End to end without a real project: a two-file project in a local git repository and a plugin of one stub.
# Base says acme() returns int, head says string, "broken" throws. Needs git, php, composer, yq and Packagist.
set -euo pipefail

TOOL=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
cd "$T"

plugin() { # <dir> <return type of acme()> [extra statement]
    mkdir -p "$1/stubs"
    cat > "$1/composer.json" <<'JSON'
{"name": "acme/psalm-plugin", "require": {"vimeo/psalm": "^7.58.0"}, "autoload": {"psr-4": {"Acme\\": "."}}}
JSON
    echo "<?php function acme(): $2 {}" > "$1/stubs/acme.phpstub"
    cat > "$1/Plugin.php" <<PHP
<?php
namespace Acme;
final class Plugin implements \Psalm\Plugin\PluginEntryPointInterface {
    public function __invoke(\Psalm\Plugin\RegistrationInterface \$registration, ?\SimpleXMLElement \$config = null): void {
        ${3:-}
        \$registration->addStubFile(__DIR__ . '/stubs/acme.phpstub');
    }
}
PHP
}
plugin base int
plugin head string
plugin broken int 'throw new \RuntimeException("boom");'

# The project carries a vendor/ directory of its own, which must not decide which plugin runs.
mkdir -p project/src project/lib project/vendor suite
echo '<?php throw new Exception("the vendor/ of the project was used");' > project/vendor/autoload.php
echo '<?php function g(): int { return acme(); }' > project/lib/g.php
echo '{"name": "acme/project"}' > project/composer.json
echo '<?php function f(): int { return acme(); }' > project/src/f.php
# This one even defines the class of the plugin itself.
cp -R project impostor
cp base/Plugin.php impostor/src/Plugin.php
echo '{"name": "acme/impostor", "autoload": {"files": ["src/Plugin.php"]}}' > impostor/composer.json
for repo in project impostor; do
    git -C "$repo" init -q
    git -C "$repo" add .
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qm t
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
apps:
  - {name: own-vendor, $app}
  - {name: shared-vendor, $app, composer: false}
  - {name: other-dirs, $app, composer: false, dirs: [lib, src/f.php]}
  - {name: impostor, repo: file://$T/impostor, ref: $(git -C impostor rev-parse HEAD)}
YML

check() { # <app> <head> <expected text of the report>
    bash "$TOOL/run-app.sh" --suite suite --app "$1" --plugin-base base --plugin-head "$2" \
        --out "out-$2" --base-label base --head-label pr --app-src "apps/$1" 2> log || { cat log; exit 1; }
    php "$TOOL/report.php" "out-$2" base pr --apps="$1" --details > report.md
    grep -qF "$3" report.md || { echo "FAIL $1 $2: no '$3' in:"; cat report.md log; exit 1; }
    echo "ok $1 $2: $3"
}
check impostor head 'Wrong plugin: Acme\Plugin is loaded from '
check other-dirs head '✅ other-dirs: issues +4 −0'
for app in own-vendor shared-vendor; do
    check "$app" head "✅ $app: issues +2 −0"
    check "$app" broken "❌ $app: head crashed"
done
