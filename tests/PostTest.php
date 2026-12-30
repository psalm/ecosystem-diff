<?php

declare(strict_types=1);

namespace Psalm\EcosystemDiff\Tests;

use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\Attributes\Test;
use PHPUnit\Framework\TestCase;

/** `post.sh` with the `gh` of tests/bin: what reaches a pull request, and what of an artifact never does. */
final class PostTest extends TestCase
{
    private const MARKER = '<!-- psalm-ecosystem-diff -->';
    private const HEAD = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    private const NEW_HEAD = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    private const FORK = 'somebody/plugin';
    private const CREATED = "POST repos/acme/plugin/issues/12/comments\n";
    private const UPDATED = "PATCH repos/acme/plugin/issues/comments/7\n";

    private string $dir;

    #[\Override]
    protected function setUp(): void
    {
        $this->dir = \sys_get_temp_dir() . '/ecosystem-diff-post-test-' . \bin2hex(\random_bytes(4));
        \mkdir("{$this->dir}/artifact", recursive: true);
        $this->pull(12, self::HEAD);
        $this->comments();
        $this->artifact();
    }

    #[\Override]
    protected function tearDown(): void
    {
        \exec('rm -rf ' . \escapeshellarg($this->dir));
    }

    #[Test]
    public function the_report_of_a_fork_is_posted(): void
    {
        $this->assertSame(self::CREATED, $this->post());
        $this->assertStringStartsWith(self::MARKER . "\n", $this->body());
        $this->assertStringEndsWith("\n## The report\n", $this->body());
        $this->assertSame("posted=true\n", \file_get_contents("{$this->dir}/output"));
    }

    /** @param array<string, ?string> $artifact */
    #[Test]
    #[DataProvider('unprovenArtifacts')]
    public function an_artifact_that_does_not_fit_the_run_is_not_posted(array $artifact): void
    {
        $this->pull(13, self::NEW_HEAD);
        // Both have a list of comments, so that the case ends at the pull request and not before.
        $this->json('repos_acme_plugin_issues_13_comments', []);
        $this->json('repos_acme_plugin_issues_14_comments', []);
        $this->artifact($artifact);

        $this->assertNotPosted();
    }

    /** @return iterable<string, array{array<string, ?string>}> */
    public static function unprovenArtifacts(): iterable
    {
        yield 'number of another pull request' => [['pr_number' => '13']];
        yield 'number of an issue' => [['pr_number' => '14']];
        yield 'number of nothing' => [['pr_number' => '404']];
        yield 'empty number' => [['pr_number' => '']];
        yield 'no number' => [['pr_number' => null]];
        yield 'head of another commit' => [['head_sha' => self::NEW_HEAD]];
        yield 'short head' => [['head_sha' => 'aaaaaaaa']];
        yield 'head with a tail' => [['head_sha' => self::HEAD . "\nx"]];
        yield 'empty head' => [['head_sha' => '']];
        yield 'no head' => [['head_sha' => null]];
        yield 'no report' => [['report.md' => null]];
        yield 'empty report' => [['report.md' => '']];
    }

    #[Test]
    #[DataProvider('malformedNumbers')]
    public function a_malformed_number_does_not_reach_the_api(string $number): void
    {
        $this->pull(0, self::HEAD);
        $this->artifact(['pr_number' => $number]);

        $this->assertNotPosted();
        $this->assertFileDoesNotExist("{$this->dir}/reads");
    }

    /** @return iterable<string, array{string}> */
    public static function malformedNumbers(): iterable
    {
        yield 'path' => ['12/../13'];
        yield 'query' => ['12?x=1'];
        yield 'second line' => ["12\n13"];
        yield 'workflow command' => ["1\n::error::x"];
        yield 'shell code' => ['$(id)'];
        yield 'zero' => ['0'];
        yield 'leading zero' => ['012'];
        yield 'very long' => [\str_repeat('1', 5000)];
        yield 'NUL byte' => ["12\0"];
    }

    #[Test]
    public function no_artifact_posts_nothing(): void
    {
        \exec('rm -r ' . \escapeshellarg("{$this->dir}/artifact"));

        $this->assertNotPosted();
    }

    #[Test]
    #[DataProvider('files')]
    public function a_link_out_of_the_artifact_is_not_followed(string $file): void
    {
        \rename("{$this->dir}/artifact/{$file}", "{$this->dir}/secret");
        \symlink("{$this->dir}/secret", "{$this->dir}/artifact/{$file}");

        $this->assertNotPosted();
    }

    #[Test]
    #[DataProvider('files')]
    public function a_directory_in_place_of_a_file_is_not_read(string $file): void
    {
        \unlink("{$this->dir}/artifact/{$file}");
        \mkdir("{$this->dir}/artifact/{$file}");

        $this->assertNotPosted();
    }

    /** @return iterable<string, array{string}> */
    public static function files(): iterable
    {
        yield 'pr_number' => ['pr_number'];
        yield 'head_sha' => ['head_sha'];
        yield 'report.md' => ['report.md'];
    }

    #[Test]
    #[DataProvider('foreignPulls')]
    public function a_pull_request_that_is_not_the_one_of_the_run_gets_no_comment(string $head, ?string $repo, string $state, string $runRepo): void
    {
        $this->pull(12, $head, $repo, $state);

        $this->assertNotPosted(['HEAD_REPO' => $runRepo]);
    }

    /** @return iterable<string, array{string, ?string, string, string}> */
    public static function foreignPulls(): iterable
    {
        yield 'a newer commit' => [self::NEW_HEAD, self::FORK, 'open', self::FORK];
        yield 'the same commit in another fork' => [self::HEAD, 'victim/plugin', 'open', self::FORK];
        yield 'the same commit in the plugin itself' => [self::HEAD, 'acme/plugin', 'open', self::FORK];
        yield 'closed' => [self::HEAD, self::FORK, 'closed', self::FORK];
        yield 'both repositories deleted' => [self::HEAD, null, 'open', ''];
    }

    #[Test]
    #[DataProvider('mentions')]
    public function a_mention_does_not_work(string $mention): void
    {
        $this->artifact(['report.md' => "<div>before {$mention} after</div>\n"]);

        $this->assertSame(self::CREATED, $this->post());
        $this->assertMatchesRegularExpression('~before .*octocat after~', $this->body());
        $this->assertDoesNotMatchRegularExpression('~@(?!\x{200B})|&#(?!91;)|&commat;~u', $this->body());
    }

    #[Test]
    public function the_references_that_the_report_itself_writes_stay(): void
    {
        $this->artifact(['report.md' => "&lt;a&#91;b&#96;c&#42;d\x01&#091;\n"]);

        $this->assertSame(self::CREATED, $this->post());
        $this->assertStringContainsString("&lt;a&#91;b&#96;c&#42;d&\u{200B}#\u{200B}091;", $this->body());
    }

    /** GitHub decodes an entity before it looks for a mention. @return iterable<string, array{string}> */
    public static function mentions(): iterable
    {
        yield 'plain' => ['@octocat'];
        yield 'decimal entity' => ['&#64;octocat'];
        yield 'decimal entity with zeros' => ['&#0000064;octocat'];
        yield 'hexadecimal entity' => ['&#x40;octocat'];
        yield 'hexadecimal entity with zeros' => ['&#X0040;octocat'];
        yield 'decimal entity without a semicolon' => ['&#64octocat'];
        yield 'hexadecimal entity without a semicolon' => ['&#x40octocat'];
        yield 'entity that overflows to an at sign' => ['&#4294967360;octocat'];
        yield 'entity behind one of the report' => ['&#91;&#64;octocat'];
        yield 'named entity' => ['&commat;octocat'];
        yield 'entity around an invalid byte' => ["&\xFF#64;octocat"];
        yield 'entity around a control character' => ["&\0#6\x014;octocat"];
    }

    #[Test]
    public function invalid_utf8_and_control_characters_are_dropped(): void
    {
        $this->artifact(['report.md' => "a\xFFb\xC3\x28c\xED\xA0\x80\xF4\x90\x80\x80\xFC\x84\x80\x80\x80\x80d\0e\x1Bf\tg — ❌\nlast line\xE2\x82"]);

        $this->assertSame(self::CREATED, $this->post());
        $this->assertTrue(\mb_check_encoding($this->body(), 'UTF-8'));
        // The iconv of macOS prints a question mark for some of them.
        $this->assertMatchesRegularExpression("~\nab\\(c\\?*def\tg — ❌\nlast line~u", $this->body());
    }

    #[Test]
    #[DataProvider('largeReports')]
    public function a_large_report_becomes_a_link(string $report): void
    {
        $this->artifact(['report.md' => $report]);

        $this->assertSame(self::CREATED, $this->post());
        $this->assertStringStartsWith(self::MARKER . "\n", $this->body());
        $this->assertStringContainsString('too large for a comment, see the [workflow run](https://example.com/run)', $this->body());
        $this->assertLessThan(500, \strlen($this->body()));
    }

    /** @return iterable<string, array{string}> */
    public static function largeReports(): iterable
    {
        yield '66 kB' => [\str_repeat("some text\n", 6_600)];
        yield '100 kB' => [\str_repeat("some text\n", 10_000)];
        yield '10 MB in one line' => [\str_repeat('0123456789', 1_000_000)];
        yield 'over the limit only after the mentions are changed' => [\str_repeat('@', 40_000)];
    }

    #[Test]
    public function only_a_comment_of_the_bot_that_starts_with_the_marker_is_changed(): void
    {
        $this->comments(
            ['somebody', self::MARKER . "\nmine"],
            ['github-actions[bot]', 'Look: ' . self::MARKER],
            ['github-actions', self::MARKER . "\nmine"],
        );
        $this->assertSame(self::CREATED, $this->post());

        $this->comments(['somebody', self::MARKER], ['github-actions[bot]', self::MARKER . "\nold"], ['github-actions[bot]', self::MARKER]);
        \file_put_contents("{$this->dir}/calls", '');
        $this->assertSame("PATCH repos/acme/plugin/issues/comments/8\n", $this->post());
    }

    #[Test]
    public function a_comment_on_the_second_page_is_found(): void
    {
        $this->comments(['github-actions[bot]', self::MARKER]);
        \rename("{$this->dir}/repos_acme_plugin_issues_12_comments.json", "{$this->dir}/repos_acme_plugin_issues_12_comments.page2.json");
        $this->comments(...\array_fill(0, 100, ['somebody', 'text']));

        $this->assertSame(self::UPDATED, $this->post());
    }

    #[Test]
    public function a_push_while_the_comments_are_read_stops_the_report(): void
    {
        $this->pull(12, self::NEW_HEAD);
        \rename("{$this->dir}/repos_acme_plugin_pulls_12.json", "{$this->dir}/moved.json");
        $this->pull(12, self::HEAD);

        $this->assertNotPosted();
    }

    #[Test]
    #[DataProvider('orders')]
    public function a_request_outranks_an_automatic_run_of_the_same_commit(string $first, string $second, string $head, string $calls): void
    {
        $this->post(['RUN_KIND' => $first]);
        $this->comments(['github-actions[bot]', $this->body()]);
        \file_put_contents("{$this->dir}/calls", '');
        $this->pull(12, $head);
        $this->artifact(['head_sha' => $head]);

        $this->assertSame($calls, $this->post(['RUN_KIND' => $second, 'HEAD_SHA' => $head]));
    }

    /** @return iterable<string, array{string, string, string, string}> */
    public static function orders(): iterable
    {
        yield 'automatic after requested' => ['requested', 'automatic', self::HEAD, ''];
        yield 'automatic after requested, new commit' => ['requested', 'automatic', self::NEW_HEAD, self::UPDATED];
        yield 'automatic after automatic' => ['automatic', 'automatic', self::HEAD, self::UPDATED];
        yield 'requested after automatic' => ['automatic', 'requested', self::HEAD, self::UPDATED];
        yield 'requested after requested' => ['requested', 'requested', self::HEAD, self::UPDATED];
    }

    #[Test]
    public function the_order_survives_an_edit_on_the_website(): void
    {
        $this->post(['RUN_KIND' => 'requested']);
        $this->comments(['github-actions[bot]', \str_replace("\n", "\r\n", $this->body())]);
        \file_put_contents("{$this->dir}/calls", '');

        $this->assertSame('', $this->post());
    }

    #[Test]
    public function a_report_cannot_pretend_to_be_requested(): void
    {
        $this->post(['RUN_KIND' => 'requested']);
        $requested = $this->body();
        $this->artifact(['report.md' => $requested]);
        $this->post();
        $this->comments(['github-actions[bot]', $this->body()]);
        \file_put_contents("{$this->dir}/calls", '');

        $this->assertSame(self::UPDATED, $this->post());
    }

    #[Test]
    public function a_run_of_our_own_needs_no_open_pull_request_but_the_current_commit(): void
    {
        $own = ['OWN_RUN' => 'true', 'HEAD_REPO' => null, 'RUN_KIND' => 'requested'];
        $this->pull(12, self::HEAD, null, 'closed');
        $this->assertSame(self::CREATED, $this->post($own));

        \file_put_contents("{$this->dir}/calls", '');
        $this->pull(12, self::NEW_HEAD);
        $this->assertNotPosted($own);
        $this->assertStringContainsString(self::NEW_HEAD, (string) \file_get_contents("{$this->dir}/summary"));
    }

    private function pull(int $number, string $head, ?string $repo = self::FORK, string $state = 'open'): void
    {
        $this->json("repos_acme_plugin_pulls_{$number}", [
            'state' => $state,
            'head' => ['sha' => $head, 'repo' => $repo === null ? null : ['full_name' => $repo]],
        ]);
    }

    /** @param array{string, string} ...$comments login and text, the ids start at 7 */
    private function comments(array ...$comments): void
    {
        $this->json('repos_acme_plugin_issues_12_comments', \array_map(
            static fn(array $comment, int $n): array => ['id' => 7 + $n, 'user' => ['login' => $comment[0]], 'body' => $comment[1]],
            $comments,
            \array_keys($comments),
        ));
    }

    private function json(string $name, mixed $content): void
    {
        \file_put_contents("{$this->dir}/{$name}.json", \json_encode($content, \JSON_THROW_ON_ERROR));
    }

    /** @param array<string, ?string> $files null: the file is missing */
    private function artifact(array $files = []): void
    {
        foreach ($files + ['pr_number' => '12', 'head_sha' => self::HEAD, 'report.md' => "## The report\n"] as $name => $content) {
            $content === null
                ? \unlink("{$this->dir}/artifact/{$name}")
                : \file_put_contents("{$this->dir}/artifact/{$name}", $content);
        }
    }

    /** @param array<string, ?string> $env */
    private function assertNotPosted(array $env = []): void
    {
        \file_put_contents("{$this->dir}/output", '');
        $this->assertSame('', $this->post($env));
        $this->assertSame('', \file_get_contents("{$this->dir}/output"));
        $this->assertStringContainsString('Not posted as a comment: ', (string) \file_get_contents("{$this->dir}/summary"));
    }

    private function body(): string
    {
        return (string) \file_get_contents("{$this->dir}/body");
    }

    /**
     * @param array<string, ?string> $env null: not set
     * @return string what was written to GitHub, one call per line
     */
    private function post(array $env = []): string
    {
        $env = \array_filter($env + [
            'PATH' => __DIR__ . '/bin:' . \getenv('PATH'), 'FAKE_GH' => $this->dir,
            'GITHUB_REPOSITORY' => 'acme/plugin', 'GITHUB_OUTPUT' => "{$this->dir}/output", 'GITHUB_STEP_SUMMARY' => "{$this->dir}/summary",
            'RUN_KIND' => 'automatic', 'RUN_URL' => 'https://example.com/run', 'HEAD_SHA' => self::HEAD, 'HEAD_REPO' => self::FORK,
        ], static fn(?string $value): bool => $value !== null);
        // With env(1), because proc_open() leaves out a variable without a value.
        $assignments = \array_map(static fn(string $name, string $value): string => "{$name}={$value}", \array_keys($env), $env);
        $process = \proc_open(
            ['env', ...$assignments, 'bash', \dirname(__DIR__) . '/post.sh', 'artifact'],
            [1 => ['file', "{$this->dir}/stdout", 'w'], 2 => ['file', "{$this->dir}/stderr", 'w']],
            $pipes,
            $this->dir,
        );
        $this->assertIsResource($process);
        $this->assertSame(0, \proc_close($process), (string) \file_get_contents("{$this->dir}/stderr"));

        return \is_file("{$this->dir}/calls") ? (string) \file_get_contents("{$this->dir}/calls") : '';
    }
}
