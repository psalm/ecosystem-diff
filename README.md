# Ecosystem diff

Compares what Psalm reports on real projects before and after a pull request to a Psalm plugin.

Each project is pinned to a commit and analysed twice, with the plugin of the base and of the head. One comment shows the difference: issues added, removed and changed, taint, type coverage, time, memory and crashes. It never fails a pull request, because a difference is not an error by itself. For code with known answers use [psalm/tester](https://github.com/psalm/psalm-tester).

## Add it to a plugin

Four files. [psalm-plugin-wordpress](https://github.com/psalm/psalm-plugin-wordpress) has all of them.

| File | Content |
|---|---|
| `tests/ecosystem/apps.yml` | The projects, see below |
| `tests/ecosystem/psalm.xml` | A normal Psalm config that loads the plugin. It is copied into the root of every project |
| `tests/ecosystem/run` | The local command. Copy it unchanged |
| `.github/workflows/ecosystem-diff.yml` | The triggers and the commit of this repository. Its `paths` must name the directories with the code of your plugin. Without `pull_request` it runs only on request |

The list and `psalm.xml` are read from the default branch. So the automatic run of the pull request that adds them fails, and every open pull request works afterwards without a rebase.

### `apps.yml`

```yaml
base_branch: main       # local runs compare with the merge base of this branch
php: "8.4"              # a field of an app can stand here as the default of all apps
composer: false

# These three are optional.
groups:
  default: Runs every time
  taint: Projects with many sources and sinks
flags:
  "--find-dead-code": Report unused code
paths:                  # `*` also matches `/`
  "stubs/taint/*": taint --find-dead-code

apps:
  - name: demo          # [a-z0-9_-], used in the comment
    repo: https://github.com/acme/demo
    ref: "2057831c670e25acfd093d3bf07ed4646f0f37fd" # a full commit SHA
    groups: [default, taint]
```

| Field | Default | Meaning |
|---|---|---|
| `php` | | PHP version of the CI job. Local runs use the installed one |
| `composer` | `true` | `false`: the project is only downloaded. Psalm and the plugin are installed once, beside it |
| `dirs` | | Directories and `.php` files to analyse instead of those in `psalm.xml`. `*` is allowed |
| `command` | `vendor/bin/psalm` | For a plugin that starts Psalm with its own command |
| `psalm_args` | | More arguments, for example `--threads=1` |
| `before_install` | | Shell command in the project before `composer update` |
| `timeout` | `12` | Minutes of the CI job |
| `plugin_version` | | For a plugin that Psalm itself requires: the version that Composer has to see, for example `5.x-dev` |

Apps that share a value can use an anchor and an alias of YAML:

```yaml
apps:
  - name: first         # repo and ref as above
    before_install: &dev-env printf 'APP_ENV=dev\n' > .env.local
  - name: second
    before_install: *dev-env
```

Only at the top level:

| Field | Meaning |
|---|---|
| `psalm_version` | `highest` (default) or `lowest`: which stable release of Psalm both sides run, of those that the constraints of base and head both allow. `lowest` changes only with the constraint |
| `groups` | Name and description of sets of projects. `default` always runs. An app lists its groups in `groups` |
| `flags` | Psalm arguments that a comment may pass, with a description. `*` stands for any value |
| `paths` | Pattern of changed files, and the groups, projects and flags that it adds |

Unknown fields are ignored, so an app can have a `why`.

## Use it

| Comment on a pull request | Runs |
|---|---|
| `/ecosystem-diff` | The group `default`, or every project of a list without groups, and what `paths` adds |
| `/ecosystem-diff hooks acf` | Also the group `hooks` and the project `acf` |
| `/ecosystem-diff all --find-dead-code` | Every project, both sides with a flag of the list |
| `/ecosystem-diff help` | Nothing, it lists groups, projects and flags |

| Local command | |
|---|---|
| `tests/ecosystem/run <branch>` | The branch against its merge base |
| `tests/ecosystem/run <base> vs <head>` | Any two commits |
| `tests/ecosystem/run --apps "hooks acf" <branch>` | The same selection as in a comment |
| `tests/ecosystem/run --self-check <ref>` | One commit as both sides. Exit code 0 without a difference, 3 with a difference or with a project that has no result |

It needs git, PHP, Composer and [yq](https://github.com/mikefarah/yq) 4, and measures committed changes only. Results are reused until the commits, the project list, Psalm, PHP or the tool change.

`SUITE=<directory>` uses another `apps.yml` and `psalm.xml`. Such a list can have private projects, so its report has file paths, messages and crash causes only with `--details`.

A pull request has one comment for all runs:

- A push cancels the automatic run of the older commit. A new `/ecosystem-diff` comment cancels the older requested run. An automatic and a requested run do not cancel each other.
- For the same commit, the report of an automatic run does not replace the report of a requested run. It is in the job summary then. A requested run always replaces the report of an automatic run.
- After a push, the first report for the new commit replaces the comment, whoever started the run.

## Read the result

- ❌ the head has no result and the base has one: the pull request breaks this project, or the head ran out of time. 💥 the two sides cannot be compared.
- The line above the table has the version of Psalm, and each dependency whose version differs between base and head. A pull request that widens a constraint can change issues only through that dependency.
- *Changed* is the same type of issue at the same place with another message.
- More issues are not worse by themselves. Read samples of each type that grew.

## Security

A run executes code of the pull request. The job that does so can write nothing.

| Job | Token | Code of the pull request |
|---|---|---|
| `prepare` | `contents: read`, `pull-requests: write`, `issues: write` | no |
| `delta`, one per project | `contents: read`, no secret, no git credentials, read-only cache | **runs it** |
| `report` | `contents: read`, `pull-requests: write` | no, it only reads the results, in a step without the token |

- **By comment**, only a member, owner or collaborator can start a run. Read the diff first. Workflow, tool, list and `psalm.xml` come from the default branch.
- **Automatically**, on `pull_request`, the list and `psalm.xml` come from the default branch too. GitHub takes the workflow file from the pull request, so somebody who can push a branch can change the pin for that run.
- **A pull request from a fork** has a read-only token in all jobs. Its report is the job summary, and so is that of Dependabot. `/ecosystem-diff` by a maintainer posts one as a comment.
- **A bad version of this repository** could write comments and approve pull requests, where a repository allows Actions to do that. It could not push or publish. It reaches a plugin only with a new pin: first in the automatic run of the pull request that changes the pin, and after the merge everywhere. So pin the full commit SHA, and protect `main` and the tags here.
- When the pull request got a new commit during a run, the report is not posted. The job summary has it.

## Versions

A plugin pins one commit of this repository in its workflow. `tests/ecosystem/run` reads the same line, so CI and local runs use the same code. Dependabot raises it. A major version means that a plugin has to change one of its four files.

To try a change of this repository: `ECOSYSTEM_DIFF_DIR=<checkout> tests/ecosystem/run <branch>`. In CI, push a branch of the plugin that pins the commit, then `gh workflow run ecosystem-diff.yml --ref <branch> -f pr=<number>`.

## Known limits

- Several threads can give different issues for the same code. Run `--self-check` before you use more than one, and after you add a project.
- In a project with `composer: true` the head keeps the dependency versions of the base, also those that the project itself requires, unless its constraints force a change. With `composer: false` both sides get the newest versions that they allow.
- Both sides are installed under the package name of the base. A head that renames the package cannot be compared when Composer has to solve it anew, that is when it also changes `require`, `conflict`, `replace`, `provide` or `autoload`.
- Local runs at the same time need different cache directories: set `XDG_CACHE_HOME`.
- `MissingPureAnnotation` depends on the order of parallel work and is not compared.
- A comment holds at most 10 entries per list, and fewer in a large report. The job summary has the same text, the artifacts of the run have all issues.
