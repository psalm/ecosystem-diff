<?php

declare(strict_types=1);

namespace Psalm\EcosystemDiff\Tests;

use PHPUnit\Framework\Attributes\Test;
use PHPUnit\Framework\TestCase;

/** Pins what `comment.sh` posts when a report fills the space that report.php gives it. */
final class CommentTest extends TestCase
{
    private string $dir;

    #[\Override]
    protected function setUp(): void
    {
        $this->dir = \sys_get_temp_dir() . '/ecosystem-diff-comment-test-' . \bin2hex(\random_bytes(4));
        \mkdir($this->dir);
    }

    #[\Override]
    protected function tearDown(): void
    {
        \exec('rm -rf ' . \escapeshellarg($this->dir));
    }

    #[Test]
    public function a_report_that_was_cut_to_fit_is_posted(): void
    {
        $this->results('x');

        [$comment, $summary] = $this->comment();

        $this->assertStringContainsString('detail block(s) omitted for size.', $comment);
        $this->assertGreaterThan(60_000, \strlen($comment));
        $this->assertLessThanOrEqual(65_000, \strlen($comment));
        $this->assertSame($comment, $summary);
    }

    #[Test]
    public function a_report_over_the_limit_of_a_comment_is_in_the_summary(): void
    {
        // The zero width space makes four bytes of each `@`, after report.php counted them.
        $this->results(\str_repeat('@', 200));

        [$comment, $summary] = $this->comment();

        $this->assertStringContainsString('too large for a comment and is in the job summary, see the [workflow run]', $comment);
        $this->assertLessThan(500, \strlen($comment));
        $this->assertGreaterThan(65_000, \strlen($summary));
        $this->assertStringContainsString('| App | Wall (s) |', $summary);
    }

    /** 20 projects whose head adds 60 issues, then 40 with one, whose short blocks fill the last bytes. */
    private function results(string $message): void
    {
        $issues = \array_map(
            static fn(int $n): array => ['type' => "SomeLongIssueTypeName{$n}", 'file_name' => 'src/f.php', 'line_from' => $n, 'message' => $message],
            \range(1, 60),
        );
        foreach (\range(1, 60) as $n) {
            \mkdir("{$this->dir}/out/app{$n}", recursive: true);
            \file_put_contents("{$this->dir}/out/app{$n}/app{$n}-base--issues.json", '[]');
            \file_put_contents("{$this->dir}/out/app{$n}/app{$n}-head--issues.json", \json_encode(\array_slice($issues, 0, $n <= 20 ? 60 : 1), \JSON_THROW_ON_ERROR));
        }
    }

    /** @return array{string, string} the comment and the job summary */
    private function comment(): array
    {
        $process = \proc_open(
            ['bash', \dirname(__DIR__) . '/comment.sh', 'summary.md'],
            [1 => ['file', "{$this->dir}/comment.md", 'w'], 2 => ['file', "{$this->dir}/stderr", 'w']],
            $pipes,
            $this->dir,
            [
                'APPS' => \implode(',', \array_map(static fn(int $n): string => "app{$n}", \range(1, 60))),
                'BASE_LABEL' => 'base', 'HEAD_LABEL' => 'head', 'BASE_SHA' => \str_repeat('a', 40), 'HEAD_SHA' => \str_repeat('b', 40),
                'SELECTION' => 'default', 'FLAGS' => '--blade', 'RUN_URL' => 'https://example.com/run',
            ] + \getenv(),
        );
        $this->assertIsResource($process);
        $this->assertSame(0, \proc_close($process), (string) \file_get_contents("{$this->dir}/stderr"));

        return [(string) \file_get_contents("{$this->dir}/comment.md"), (string) \file_get_contents("{$this->dir}/summary.md")];
    }
}
