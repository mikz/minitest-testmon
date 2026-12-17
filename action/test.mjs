import assert from 'node:assert/strict'
import test from 'node:test'
import { family, history, generation, readyHistory, mergedProducer, shouldCompact, sourcePrefix } from './history.mjs'

const repository = { id: 12 }
const current = { repository, workflow_id: 3, run_number: 8, head_sha: 'abc', head_branch: 'main' }
const run = { workflow_id: 3, head_repository: repository, head_branch: 'topic', event: 'pull_request',
  run_number: 5, run_attempt: 1, id: 7, conclusion: 'success', pull_requests: [{ number: 42 }], head_sha: 'xyz' }
const pick = runs => history(runs, current, 'topic', 'pull_request', 42)

test('repository, workflow, branch, PR and attempt isolation', () => {
  for (const change of [{ head_repository: { id: 9 } }, { workflow_id: 5 }, { head_branch: 'else' },
    { run_number: 8 }, { event: 'push' }, { pull_requests: [{ number: 87 }] }]) {
    assert.deepEqual(pick([{ ...run, ...change }]).generations, [])
  }
  assert.deepEqual(pick([run]).generations, [run])
})

test('interrupted or failed runs block older passes', () => {
  for (const conclusion of ['cancelled', 'failure', null]) {
    assert.deepEqual(pick([run, { ...run, run_number: 7, conclusion }]), { generations: [], blocked: true })
  }
})

test('merge candidate must match its actual head and base', () => {
  const pr = { number: 42, merged_at: 'today', merge_commit_sha: 'abc',
    head: { ref: 'topic', sha: 'xyz', repo: repository }, base: { ref: 'main', repo: repository } }
  assert.equal(mergedProducer([run], pr, current), run)
  for (const change of [{ head_sha: 'other' }, { run_attempt: 2 }, { conclusion: 'failure' }]) {
    assert.equal(mergedProducer([{ ...run, ...change }], pr, current), undefined)
  }
  assert.equal(mergedProducer([run], { ...pr, merge_commit_sha: 'else' }, current), undefined)
})

test('dependency and variant changes isolate immutable generations', () => {
  const prefix = family([['Gemfile.lock', 'locked']], '', 'linux')
  assert.notEqual(prefix, family([['Gemfile.lock', 'changed']], '', 'linux'))
  assert.notEqual(prefix, family([['Gemfile.lock', 'locked']], 'other', 'linux'))
  const file = { id: 1, name: sourcePrefix(prefix, 1, 42) + 'tree-base-x.gz', workflow_run: { id: 7 }, digest: 'sha256:' + 'b'.repeat(64), size_in_bytes: 32 }
  assert.deepEqual(generation([file], prefix, run, 'tree', 42), [file])
  assert.deepEqual(generation([file], prefix, run, 'other', 42), [])
  assert.deepEqual(generation([file], prefix, { ...run, run_attempt: 2 }), [])
  for (const change of [{ expired: true }, { digest: '' }, { workflow_run: { id: 3 } }])
    assert.throws(() => generation([{ ...file, ...change }], prefix, run, undefined, 42))
})

test('closed PRs retain an exact PR and tree boundary when the API drops the association', () => {
  const closed = { ...run, pull_requests: [] }
  const pull = { number: 42, merged_at: 'today', merge_commit_sha: 'abc',
    head: { ref: 'topic', sha: 'xyz', repo: repository }, base: { ref: 'main', repo: repository } }
  assert.equal(mergedProducer([closed], pull, current), closed)
  const later = { ...closed, run_number: 7, conclusion: 'skipped' }
  assert.equal(mergedProducer([later, closed], pull, current), closed)
  assert.equal(mergedProducer([{ ...later, conclusion: 'failure' }, closed], pull, current), undefined)
  assert.equal(mergedProducer([{ ...closed, head_sha: 'old' }], pull, current), undefined)
  const file = { id: 8, name: 'family-1-pr-42-tree-base-x.gz', workflow_run: { id: 7 },
    digest: 'sha256:' + 'b'.repeat(64), size_in_bytes: 32 }
  assert.deepEqual(generation([file], 'family-', closed, 'tree', 42), [file])
  for (const [tree, pr] of [['other', 42], ['tree', 4], ['tree', 420], ['tree', null]]) {
    assert.deepEqual(generation([file], 'family-', closed, tree, pr), [])
  }
  assert.deepEqual(generation([file], 'family-', { ...closed, event: 'push' }), [])
})

test('promoted layers survive the merge and subsequent PRs', () => {
  const base = [{ name: 'a-base-b' }]
  assert.equal(shouldCompact([base], [{ run }], false), false)
  assert.equal(shouldCompact([base], [{ run }], true), true)
  assert.equal(shouldCompact([base], [{ run, exactTree: 'abc' }], false), true)
  assert.equal(shouldCompact([[], base], [{ run, exactTree: 'abc' }, { run }], false), false)
  assert.equal(shouldCompact([[], [], [], base], [], false), true)
})

test('ready PR can reuse history only when every declared test matrix was skipped', async () => {
  const draft = { ...run, run_number: 7, id: 8, head_sha: current.head_sha, conclusion: 'cancelled' }
  const jobs = [{ name: 'lint', conclusion: 'cancelled' },
    { name: 'test (matrix)', conclusion: 'skipped' }, { name: 'browser (matrix)', conclusion: 'skipped' }]
  const check = (rows, previous = draft, total_count = rows.length, prefixes = ['test (', 'browser (']) =>
    readyHistory([run, previous], current, 'topic', 42, prefixes, async id => {
      assert.equal(id, draft.id)
      return { jobs: rows, total_count }
    })
  assert.deepEqual(await check(jobs), { generations: [run], blocked: false })
  assert.equal((await check(jobs, draft, jobs.length, [])).blocked, true)
  assert.equal((await check(jobs.slice(1), draft, 3)).blocked, true)
  assert.equal((await check(jobs.slice(0, 2))).blocked, true)
  for (const conclusion of ['cancelled', 'failure', 'success', null]) {
    assert.equal((await check([...jobs, { name: 'test (extra)', conclusion }])).blocked, true)
  }
  for (const change of [{ run_attempt: 2 }, { head_sha: 'other' }, { pull_requests: [] }, { conclusion: 'failure' }]) {
    assert.equal((await check(jobs, { ...draft, ...change })).blocked, true)
  }
})
