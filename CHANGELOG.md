# Changelog

## Unreleased

- Let Ruby read the source encoding when checking whether a file can be traced.
  Editing a UTF-8 regexp such as `/\p{L}/` now reruns the tests that use it.

- Recover a cache lease left by a run on another host, even when a process
  with the same PID is alive here. A cache saved from a cancelled CI container
  no longer fails the next container with `cache_lease_unavailable`. The
  lease records its owner's host name (cache schema 10, migrated in place).

- Filter native and repeated Ruby trace events before entering Ruby callbacks,
  and reuse source locations, inventory work, and dependency lookup indexes.
  Installing the gem now builds a small MRI C extension.
- Preserve subsequent targeted tracing when MRI rejects an unsupported target.
  Recertify older cache evidence after this observation correction without
  deleting stored snapshots.

- Finalize focused Rails cache receipts when minitest-reporters is loaded from test_helper after option parsing.

- Support environment-enabled focused Rails suites, names, paths, and line
  ranges, including `db:test:prepare test:system`. Preserve omitted snapshots
  and previously learned shared inputs during focused runs.

- Attribute Playwright page and browser-context route handlers and event
  listeners during isolated system tests. Keep callback removal semantics and
  reject callbacks still running when their test boundary closes.

- Save validated passing tests in durable checkpoints during serial and Rails
  process-worker runs. Preserve accepted progress after failures or interruption;
  pause further learning when source files change.
- Report checkpoint progress separately from suite success. Report schema 3 adds
  checkpoint counts, accepted test IDs, and the reason learning stopped. Migrate
  cache schemas 6 and 7 without discarding their snapshots or retry state.

- Hash complete observation identities with a binary-safe canonical encoding,
  including Unicode test names and source paths.
- Let real Capybara/Puma and Playwright system suites publish: only threads
  defined in the sealed Ruby inventory inherit test-lifetime attribution.
  Application thread leaks and unfinished Rack requests still block publication.
- Classify unattributed input through provider claims instead of reporting a
  false late observer activation for ignored external framework loads.
- Verify real-browser `test:all` cold publication, warm selection, and view edits.
- Attribute synchronous Puma configuration loading and mode hooks during
  Capybara startup without attaching the persistent server thread to a test.
- Preserve suite-scoped evidence for shared server configuration and its
  children. Reject startup dependencies that cannot be safely shared instead
  of under-selecting later system tests.
- Persist explicit shared-helper scope in test snapshots and retain it across
  safe partial runs; full runs recertify ownership, and incompatible cache
  schemas start cold.

- Exclude repository-local dependency Ruby under paths such as `vendor/bundle`
  from both inventory and runtime evidence, including opaque file reads, so
  serial and process-parallel Rails runs can publish complete evidence.
- Prevent Testmon problems from failing an otherwise successful test run. Tests
  still run once; Testmon warns and keeps the last known-good cache.
- Select from literal per-test dependency snapshots: every test stores the
  exact checksum of each learned input, so an accepted run never refreshes a
  test it did not execute. `bin/rails test` and `bin/rails test:all` can share
  one database safely.
- Persist Ruby inputs as SHA-256 of exact source bytes. MRI instruction
  sequences are used only to probe targeted TracePoint capability.
- Give every inventory exactly one suite-scoped path-membership input and copy
  current suite inputs into every passing test snapshot. Additions, deletions,
  and renames therefore select every discovered test conservatively.
- Use one ordered selected-test list with reasons. There are no `all`, `subset`,
  or `none` modes; `run --full` simply selects every runnable with reason
  `forced`.
- Reject publication atomically when any selected test fails, preserving every
  previously accepted snapshot.
- Collapse the old `discover` command into `run`; use `run --full` for provider
  validation.
- Support `bin/rails test:all`: system tests run as ordinary tests, the
  accepted complete-suite file globs are configurable
  (`complete_suite_globs`, with the Rails profile default), and the wrapper
  accepts `run -- bin/rails test:all`.
- Attribute Capybara/Puma request threads to the sole active system test through
  request-scoped middleware; reject other unattributed background execution.
- Add the `rails.assets@1` provider: Propshaft asset resolutions claim asset
  content per test; importmap/package manifests, lockfiles, and
  `app/javascript` are claimed by every asset-resolving test.
- Store current per-test snapshots and retained run receipts in SQLite.
- Rebuild schema-v6 state on first use. An incompatible older database is
  preserved as `.minitest-testmon.sqlite3.incompatible-<timestamp>-<pid>` and
  the first run starts with a cold cache.
- Keep the latest 10 run reports by default, with a configurable retention limit.
- Replace the persistent JSON report with `minitest-testmon report`.
- Remove report-path configuration, environment variables, and CLI flags.
- Accept `1`, `true`, `yes`, and `on` in `MINITEST_TESTMON` as an alternative
  to `--testmon`.

## 0.1.0

- Initial public release.
- Conservative Minitest selection for MRI Ruby 4.
- Rails 8.1 providers and native process-parallel test support.
- Custom provider and discovery APIs for non-Ruby inputs.
