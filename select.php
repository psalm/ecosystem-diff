<?php

declare(strict_types=1);

/**
 * Resolve a `/ecosystem-diff` selector to the apps to benchmark.
 *
 * Usage:
 *   yq -o=json apps.yml | COMMENT_BODY='/ecosystem-diff octane' php select.php
 *   yq -o=json apps.yml | php select.php 'octane,vito'   # no /ecosystem-diff prefix
 *   ... CHANGED_FILES=files.txt ...   # optional: the files the PR changes, one per line
 *
 * Grammar (first line only, tokens split on whitespace/commas, case-insensitive except flags):
 *   /ecosystem-diff            the `default` group plus the tokens `paths:` in the registry
 *                           declares for the CHANGED_FILES (also with flags only)
 *   /ecosystem-diff <tok>...   `default` plus each token: a group tag or an app name
 *                           (a group wins over an app of the same name)
 *   /ecosystem-diff all        every app
 *   /ecosystem-diff help       reply with groups and syntax, start no run (`help`
 *                           with other tokens is an error)
 *   /ecosystem-diff ... --flag a token starting with `-` is a flag for Psalm on both sides.
 *                           It must be declared under `flags:` in the registry, where
 *                           a `*` stands for 1-80 characters of [A-Za-z0-9._-]
 *
 * Prints one JSON object: {status: run|help|error|ignore, apps_csv, label,
 * flags, matrix: {include: [...]}, reply}. The comment body is untrusted input
 * from a privileged workflow, so every output except `reply` is built only from
 * registry values or a flag matching a declared shell-safe pattern, and `reply` echoes a user token only when it is plain
 * [a-z0-9_-] (a flag: the same behind a leading `-`/`--`, plus uppercase, `.` and `=`).
 * Exit 2 = malformed registry.
 */

$fail = static function (string $message): never {
    fwrite(STDERR, "select: {$message}\n");
    exit(2);
};

$registry = json_decode((string) stream_get_contents(STDIN), true);
if (!is_array($registry) || !is_array($registry['apps'] ?? null)) {
    $fail('stdin must be the registry as JSON with an `apps` list');
}
// Without `groups:` every app is a default app.
if (!isset($registry['groups'])) {
    $registry['groups'] = ['default' => 'All apps'];
    $registry['apps'] = array_map(static fn($app) => is_array($app) ? ['groups' => ['default']] + $app : $app, $registry['apps']);
}

$reserved = ['all', 'help'];
$safe = '/^[a-z0-9][a-z0-9_-]{0,39}$/';

/** @var array<string, string> $groups */
$groups = [];
foreach ($registry['groups'] as $tag => $description) {
    if (!is_string($tag) || preg_match($safe, $tag) !== 1 || in_array($tag, $reserved, true)) {
        $fail('invalid group tag: ' . var_export($tag, true));
    }
    $groups[$tag] = (string) $description;
}
if (!isset($groups['default'])) {
    $fail('the `default` group must be declared');
}

// Flags pass to Psalm on both sides of every selected app. The workflow runs PR code with them, so only
// declared flags get through; a `*` in one stands for characters that cannot split, glob or inject in a shell.
/** @var array<string, string> $flags flag => description */
$flags = [];
foreach ((array) ($registry['flags'] ?? []) as $flag => $description) {
    if (!is_string($flag) || preg_match('/^--[a-z0-9][a-z0-9-]{0,39}(=[A-Za-z0-9._=*-]{1,40})?$/', $flag) !== 1) {
        $fail('invalid flag: ' . var_export($flag, true));
    }
    $flags[$flag] = (string) $description;
}

$allowed = static function (string $flag) use (&$flags): bool {
    foreach (array_keys($flags) as $declared) {
        $pattern = str_replace('\*', '[A-Za-z0-9._-]{1,80}', preg_quote($declared, '/'));
        if (preg_match("/^{$pattern}$/D", $flag) === 1) {
            return true;
        }
    }

    return false;
};

/** @var array<string, array<string, mixed>> $apps name => registry entry */
$apps = [];
$members = array_fill_keys(array_keys($groups), []);
$ungrouped = [];
foreach ($registry['apps'] as $app) {
    $name = is_array($app) ? ($app['name'] ?? null) : null;
    if (!is_string($name) || preg_match($safe, $name) !== 1 || in_array($name, $reserved, true) || isset($apps[$name])) {
        $fail('invalid or duplicate app name: ' . var_export($name, true));
    }
    // run-app.sh fetches only the pinned commit, by SHA, which a server accepts only in full.
    $ref = $app['ref'] ?? null;
    if (!is_string($ref) || preg_match('/^[0-9a-f]{40}$/', $ref) !== 1) {
        $fail("app {$name} ref must be a full 40-character commit SHA: " . var_export($ref, true));
    }
    $tags = (array) ($app['groups'] ?? []);
    foreach ($tags as $tag) {
        if (!is_string($tag) || !isset($groups[$tag])) {
            $fail("app {$name} has undeclared group: " . var_export($tag, true));
        }
        $members[$tag][] = $name;
    }
    if ($tags === []) {
        $ungrouped[] = $name;
    }
    unset($app['groups']);
    // The workflow needs these two; run-app.sh reads the other top-level defaults itself.
    $apps[$name] = $app + array_intersect_key($registry, ['php' => true, 'timeout' => true]);
}

/** @var array<string, list<string>> $paths fnmatch() glob over changed files => tokens */
$paths = [];
foreach ((array) ($registry['paths'] ?? []) as $glob => $declared) {
    $paths[$glob] = preg_split('/\s+/', (string) $declared, -1, PREG_SPLIT_NO_EMPTY) ?: [];
    $undeclared = array_diff($paths[$glob], array_keys($groups), array_keys($apps), array_keys($flags));
    if ($paths[$glob] === [] || $undeclared !== []) {
        $fail("path {$glob} must list declared groups, apps or flags: " . var_export($declared, true));
    }
}

/** @param list<string> $runFlags */
$emit = static function (string $status, array $names = [], string $label = '', string $reply = '', array $runFlags = []) use ($apps, $members): never {
    // `large` apps start first: matrix jobs queue behind the org's concurrent-job limit, and a slow app that
    // gets a runner last sets the run's wall time. The report keeps the selection order (apps_csv).
    $large = array_flip($members['large'] ?? []);
    $matrixNames = $names;
    usort($matrixNames, static fn(string $a, string $b): int => isset($large[$b]) <=> isset($large[$a]));

    echo json_encode([
        'status' => $status,
        'apps_csv' => implode(',', $names),
        'label' => $label,
        'flags' => implode(' ', $runFlags),
        'matrix' => ['include' => array_map(static fn(string $n): array => $apps[$n], $matrixNames)],
        'reply' => $reply,
    ], JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE), "\n";
    exit(0);
};

$code = static fn(array $tokens): string => implode(', ', array_map(static fn(string $t): string => "`{$t}`", $tokens));

$comment = $argc > 1 ? '/ecosystem-diff ' . $argv[1] : (string) getenv('COMMENT_BODY');
$firstLine = rtrim(explode("\n", $comment, 2)[0], "\r");
$isFlag = static fn(string $token): bool => str_starts_with($token, '-');
// Flags keep their case: plugin option keys are camelCase.
$tokens = array_map(
    static fn(string $token): string => $isFlag($token) ? $token : strtolower($token),
    preg_split('/[\s,]+/', $firstLine, -1, PREG_SPLIT_NO_EMPTY) ?: [],
);
if (array_shift($tokens) !== '/ecosystem-diff') {
    $emit('ignore');
}

// Only a lone `help` counts: the workflow keeps only `/ecosystem-diff help` off the
// run concurrency key, so `help` mixed into a run comment is an error instead.
if ($tokens === ['help']) {
    $lines = [
        '**`/ecosystem-diff` usage**',
        '',
        '`/ecosystem-diff [token ...]` benchmarks the `default` group plus each token: a group tag or an app name, separated by spaces or commas. Without a group or app it picks groups and flags from the files the PR changes; `/ecosystem-diff default` turns that off. `/ecosystem-diff all` runs every app; `/ecosystem-diff help` shows this message.',
        '',
        'A token starting with `--` is a flag passed to Psalm on both sides of every selected app. It must be in the table below, where `*` stands for any value. A flag the base plugin does not know crashes the base side.',
        '',
        '| Group | Description | Apps |',
        '|---|---|---|',
    ];
    foreach ($groups as $tag => $description) {
        $lines[] = "| `{$tag}` | {$description} | " . implode(', ', $members[$tag]) . ' |';
    }
    if ($ungrouped !== []) {
        $lines[] = '';
        $lines[] = 'Apps in no group (select by name or `all`): ' . implode(', ', $ungrouped) . '.';
    }
    if ($flags !== []) {
        $lines[] = '';
        $lines[] = '| Flag | Description |';
        $lines[] = '|---|---|';
        foreach ($flags as $flag => $description) {
            $lines[] = "| `{$flag}` | {$description} |";
        }
    }
    $emit('help', reply: implode("\n", $lines) . "\n");
}

$runFlags = array_values(array_filter($tokens, $isFlag));
$tokens = array_values(array_filter($tokens, static fn(string $token): bool => !$isFlag($token)));

$valid = [...array_keys($groups), ...array_keys($apps), 'all'];
$undeclared = array_filter($runFlags, static fn(string $flag): bool => !$allowed($flag));
$unknown = array_values(array_unique([...array_diff($tokens, $valid), ...$undeclared]));
if ($unknown !== []) {
    $lines = [];
    // Capped so a huge comment can't push the reply past GitHub's 65,536-char limit.
    foreach (array_slice($unknown, 0, 10) as $token) {
        if ($token === 'help') {
            $lines[] = '- `help` works only on its own: `/ecosystem-diff help`';
            continue;
        }
        if ($isFlag($token)) {
            if (preg_match('/^--?[a-z0-9][A-Za-z0-9_.=-]{0,79}$/', $token) !== 1) {
                $lines[] = '- a flag with characters outside `[A-Za-z0-9_.=-]` (not echoed)';
                continue;
            }
            $candidates = array_keys($flags);
        } elseif (preg_match($safe, $token) !== 1) {
            $lines[] = '- a token with characters outside `[a-z0-9_-]` (not echoed)';
            continue;
        } else {
            $candidates = $valid;
        }
        $hint = '';
        if ($candidates !== []) {
            $distances = array_map(static fn(string $v): int => levenshtein($token, $v), $candidates);
            $best = (int) array_search(min($distances), $distances, true);
            $hint = $distances[$best] <= max(2, intdiv(strlen($token), 3)) ? " Did you mean `{$candidates[$best]}`?" : '';
        }
        $lines[] = "- `{$token}`{$hint}";
    }
    if (count($unknown) > 10) {
        $lines[] = sprintf('- and %d more', count($unknown) - 10);
    }
    $emit('error', reply: implode("\n", [
        '**`/ecosystem-diff`: unknown token, nothing was run.**',
        '',
        ...$lines,
        '',
        'Groups: ' . $code(array_keys($groups)) . '.',
        'Apps: ' . $code(array_keys($apps)) . '.',
        'Flags: ' . ($flags === [] ? 'none declared' : $code(array_keys($flags))) . '.',
        'Also: `all`, `help`.',
    ]) . "\n");
}

// Every flag here matched a declared one.
if (in_array('all', $tokens, true)) {
    $emit('run', array_keys($apps), 'all', runFlags: $runFlags);
}

// The file names are untrusted, so they are only matched: every token added here is a registry value.
$changedFiles = (string) getenv('CHANGED_FILES');
if ($tokens === [] && $changedFiles !== '') {
    $files = file($changedFiles, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES);
    if ($files === false) {
        $fail("cannot read CHANGED_FILES: {$changedFiles}");
    }
    $added = [];
    foreach ($paths as $glob => $declared) {
        if (array_filter($files, static fn(string $file): bool => fnmatch($glob, $file)) !== []) {
            array_push($added, ...$declared);
        }
    }
    $tokens = array_values(array_filter($added, static fn(string $token): bool => !$isFlag($token)));
    // The comment's own flags come last: the later override wins.
    $runFlags = array_values(array_unique([...array_diff(array_filter($added, $isFlag), $runFlags), ...$runFlags]));
}

$picked = ['default' => true];
$selected = array_fill_keys($members['default'], true);
foreach ($tokens as $token) {
    $picked[$token] = true;
    foreach ($members[$token] ?? [$token] as $name) {
        $selected[$name] = true;
    }
}
$emit('run', array_keys(array_intersect_key($apps, $selected)), implode(' + ', array_keys($picked)), runFlags: $runFlags);
