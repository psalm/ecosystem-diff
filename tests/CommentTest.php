<?php

declare(strict_types=1);

namespace Psalm\EcosystemDiff\Tests;

use PHPUnit\Framework\Attributes\Test;
use PHPUnit\Framework\TestCase;

/** Pins that a report which fills the space that report.php gives it still fits into a comment. */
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
    public function a_report_that_was_cut_leaves_room_for_the_lines_of_post_sh(): void
    {
        $this->results();

        $report = $this->report();

        $this->assertStringContainsString('detail block(s) omitted for size.', $report);
        $this->assertStringContainsString('Informational only', $report);
        $this->assertGreaterThan(60_000, \strlen($report));
        $this->assertLessThanOrEqual(64_500, \strlen($report));
    }

    #[Test]
    public function without_results_the_report_is_a_link(): void
    {
        $this->assertSame("Ecosystem diff report unavailable for `bbbbbbbbbbbb`, see the [workflow run](https://example.com/run).\n", $this->report());
    }

    /** 20 projects whose head adds 60 issues, then 40 with one, whose short blocks fill the last bytes. */
    private function results(): void
    {
        $issues = \array_map(
            static fn(int $n): array => ['type' => "SomeLongIssueTypeName{$n}", 'file_name' => 'src/f.php', 'line_from' => $n, 'message' => 'x'],
            \range(1, 60),
        );
        foreach (\range(1, 60) as $n) {
            \mkdir("{$this->dir}/out/app{$n}", recursive: true);
            \file_put_contents("{$this->dir}/out/app{$n}/app{$n}-base--issues.json", '[]');
            \file_put_contents("{$this->dir}/out/app{$n}/app{$n}-head--issues.json", \json_encode(\array_slice($issues, 0, $n <= 20 ? 60 : 1), \JSON_THROW_ON_ERROR));
        }
    }

    private function report(): string
    {
        $process = \proc_open(
            ['bash', \dirname(__DIR__) . '/comment.sh'],
            [1 => ['file', "{$this->dir}/report.md", 'w'], 2 => ['file', "{$this->dir}/stderr", 'w']],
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

        return (string) \file_get_contents("{$this->dir}/report.md");
    }
}
