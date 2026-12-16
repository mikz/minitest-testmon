import assert from 'node:assert/strict'
import test from 'node:test'
import { family, history, generation, mergedProducer } from './history.mjs'

const repository = { id: 12 }
const current = { repository, workflow_id: 3, run_number: 8, head_sha: 'abc', head_branch: 'main' }
const run = { workflow_id: 3, head_repository: repository, head_branch: 'topic', event: 'pull_request',
  run_number: 5, run_attempt: 1, id: 7, conclusion: 'success', pull_requests: [{ number: 42 }], head_sha: 'xyz' }
const pick = runs => history(runs, current, 'topic', 'pull_request', 42)

test('repository, workflow, branch, PR and attempt isolation', () => {
  for (const change of [{ head_repository: { id: 9 } }, { workflow_id: 5 }, { head_branch: 'else' },
    { run_number: 8 }, { event: 'push' }, { pull_requests: [] }]) {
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
  const file = { id: 1, name: prefix + '1-tree-base-x.gz', workflow_run: { id: 7 }, digest: 'sha256:' + 'b'.repeat(64), size_in_bytes: 32 }
  assert.deepEqual(generation([file], prefix, run, 'tree'), [file])
  assert.deepEqual(generation([file], prefix, run, 'other'), [])
  assert.deepEqual(generation([file], prefix, { ...run, run_attempt: 2 }), [])
  for (const change of [{ expired: true }, { digest: '' }, { workflow_run: { id: 3 } }])
    assert.throws(() => generation([{ ...file, ...change }], prefix, run))
})
