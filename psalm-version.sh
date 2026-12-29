#!/usr/bin/env bash
#
# Print the one Psalm version that both sides run: the newest stable release that the constraints of both
# checkouts allow, or the oldest with `psalm_version: lowest` in apps.yml.
#
# Usage: psalm-version.sh <dir with apps.yml> <base checkout> <head checkout>
#
# Composer resolves it, against the list of the releases without their requirements: Psalm requires some plugins,
# and their released versions must not decide which Psalm a checkout of such a plugin gets. The constraint of a pull
# request is untrusted text. It reaches Composer only as JSON, never through a shell expansion.

set -euo pipefail

SUITE=$1 BASE=$(cd "$2" && pwd -P) HEAD=$(cd "$3" && pwd -P)
WANT=$(yq -oy -r '.psalm_version // "highest"' "$SUITE/apps.yml")
case "$WANT" in
    highest) PREFER=--prefer-stable ;;
    lowest) PREFER=--prefer-lowest ;;
    *) echo "psalm_version in apps.yml must be \`highest\` or \`lowest\`" >&2; exit 2 ;;
esac

SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT
cd "$SCRATCH"
echo '{}' > composer.json
composer show --available --no-plugins --no-interaction --format=json vimeo/psalm > releases.json

php -r '
    $sides = $packages = [];
    foreach (["base" => $argv[1], "head" => $argv[2]] as $side => $dir) {
        $plugin = json_decode(file_get_contents($dir . "/composer.json"), true, 512, JSON_THROW_ON_ERROR);
        $constraint = $plugin["require"]["vimeo/psalm"] ?? null;
        if (!is_string($constraint)) {
            fwrite(STDERR, "composer.json of the {$side} does not require vimeo/psalm\n");
            exit(1);
        }
        $sides[] = "{$side} requires " . json_encode($constraint, JSON_UNESCAPED_SLASHES);
        $packages[] = ["name" => "plugin/{$side}", "version" => "1.0.0", "type" => "metapackage", "require" => ["vimeo/psalm" => $constraint]];
    }
    foreach (json_decode(file_get_contents("releases.json"), true, 512, JSON_THROW_ON_ERROR)["versions"] as $version) {
        $packages[] = ["name" => "vimeo/psalm", "version" => $version, "type" => "metapackage"];
    }
    file_put_contents("composer.json", json_encode([
        "repositories" => [["type" => "package", "package" => $packages], ["packagist.org" => false]],
        "require" => ["plugin/base" => "*", "plugin/head" => "*"],
    ], JSON_THROW_ON_ERROR));
    file_put_contents("conflict", "No stable release of Psalm satisfies both plugins: " . implode(", ", $sides) . "\n");
' "$BASE" "$HEAD"

# The message goes last: a report shows the last line of the setup log.
composer update --no-install --no-plugins --no-scripts --no-audit --no-interaction --no-progress "$PREFER" > log 2>&1 \
    || { cat log conflict >&2; exit 1; }
yq -p=json -oy -r '.packages[] | select(.name == "vimeo/psalm") | .version' composer.lock
