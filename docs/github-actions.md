# GitHub Actions

Use the action once in each test job, after checkout and before running the
ordinary test command. Keep the gem and action at compatible revisions.
Replace `<revision>` with the commit that provides both.

```yaml
permissions:
  contents: read
  actions: read
steps:
  - uses: actions/checkout@v7
    with:
      persist-credentials: false
  - uses: ruby/setup-ruby@v1
    with:
      bundler-cache: true
  - uses: mikz/minitest-testmon@<revision>
  - run: bin/rails test
```

All jobs in the workflow share one history. No shard names or snapshot
digests are required. The action enables Testmon, restores immutable layers
under `tmp/`, and uploads each job's new evidence at the end of the job.
For Docker, mount the checkout at the test working directory and pass through
`MINITEST_TESTMON=1` and the relative `MINITEST_TESTMON_LAYERS` path.
Use a fresh workspace for each job and leave the directory available to
the post step. Keep SQLite private to the job.

Testmon looks up only the tests discovered by the current invocation. Each
trace retains its own suite inputs. Normal dependency checks still run.
A passing run keeps previously observed test inputs that are still present
under the same test definition and context. This includes conditional work
such as browser prefetches. Newer evidence takes precedence. Retries and incompatible concurrent
results force execution. Missing history costs a rerun. Jobs periodically
publish compacted records for the tests they discovered. Artifacts expire
after seven days. The reader bounds the number and size of downloads.

The action considers earlier runs of the same workflow on this branch or
PR, then default-branch pushes. A failed or interrupted run stops lookup
of older results in that history. Forks, tags, alternate checkouts and
other events keep local discovery only. A matching lockfile, Testmon
configuration, OS and Ruby/provider context are required. Use the optional
`variant` input for behavior outside those tracked inputs, such as a
different database engine or a feature flag that changes the same test.
Set `restore: false` for a cold control or `publish: false` for a read-only
comparison. The `layers` output counts downloaded layers.

The default branch does not consume PR evidence by default. Only enable
`trust-merged-pr: true` in a private trust domain where internal PR code,
workflows, runners and their earlier inputs are trusted to select tests on
the default branch. The action checks the associated merge, successful
first attempt, same repository, workflow, head and recorded Git tree.
Grant `pull-requests: read` for the merge lookup. Set this input on the PR
and push jobs. Each eligible PR writes a complete snapshot of its discovered
tests. A successful promotion writes those results to the default branch
even when all its tests were reused. Later PRs can read that baseline.
The artifact checksum protects transfer integrity. It cannot certify the
producer. Artifacts contain test names, relative paths and fingerprints.
Keep full execution for jobs that require complete coverage.

### Cancelled draft checks

If marking a draft ready cancels its lint run, list every test job by its
GitHub display name prefix. Include each test matrix. For example, jobs named
`test (units)` and `browser (mobile)` can use these inputs under `with`:

```yaml
test-job-prefixes: |
  test (
  browser (
```

On `ready_for_review`, the action can look past a cancelled first attempt
for the same PR and commit when every listed group exists and all matching
jobs were skipped. Keep the list complete as jobs change. A missing group,
incomplete job list or interrupted test job keeps the usual cold run.
