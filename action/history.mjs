import { createHash } from 'node:crypto'

export function family(files, variant, platform) {
  const digest = createHash('sha256')
  for (const [path, content] of files) {
    digest.update(JSON.stringify([path, createHash('sha256').update(content).digest('hex')]))
  }
  return 'testmon-v1-' + digest.update(JSON.stringify([variant, platform])).digest('hex') + '-'
}

// Only consider earlier attempts in this workflow's branch or the trusted
// default branch. A failed generation blocks fallback to older green results.
function candidatesFor(runs, current, branch, event, pr) {
  return runs.filter(r =>
    r.workflow_id === current.workflow_id &&
    r.head_repository?.id === current.repository.id &&
    r.head_branch === branch && r.event === event &&
    r.run_number < current.run_number &&
    // GitHub can clear the PR association after merge. The artifact still
    // has to match the PR number and, for promotion, the merged tree.
    (!pr || r.pull_requests?.length === 0 || r.pull_requests?.some(p => p.number === pr))
  ).sort((a, b) => b.run_number - a.run_number)
}

export function history(runs, current, branch, event, pr) {
  const candidates = candidatesFor(runs, current, branch, event, pr)
  const generations = []
  for (const run of candidates) {
    if (run.conclusion !== 'success') return { generations, blocked: true }
    generations.push(run)
    if (generations.length === 6) break
  }
  return { generations, blocked: false }
}

export async function readyHistory(runs, current, branch, pr, prefixes, loadJobs) {
  const ordinary = history(runs, current, branch, 'pull_request', pr)
  if (!prefixes.length || !ordinary.blocked) return ordinary

  // Only inspect the run immediately before this commit became ready.
  const [draft] = candidatesFor(runs, current, branch, 'pull_request', pr)
  if (draft?.conclusion !== 'cancelled' || draft.run_attempt !== 1 ||
      draft.head_sha !== current.head_sha || !draft.pull_requests?.some(p => p.number === pr)) return ordinary

  const { jobs, total_count } = await loadJobs(draft.id)
  if (jobs.length !== total_count) return ordinary
  for (const prefix of prefixes) {
    const matches = jobs.filter(job => job.name.startsWith(prefix))
    if (!matches.length || matches.some(job => job.conclusion !== 'skipped')) return ordinary
  }
  return history(runs.filter(r => r !== draft), current, branch, 'pull_request', pr)
}

export function mergedProducer(runs, pull, current) {
  if (!pull?.merged_at || pull.merge_commit_sha !== current.head_sha ||
      pull.head.repo?.id !== current.repository.id || pull.base.repo?.id !== current.repository.id ||
      pull.base.ref !== current.head_branch) return
  // A pull_request.closed workflow may skip every job after merge.
  const executed = runs.filter(r => r.conclusion !== 'skipped')
  const { generations } = history(executed, current, pull.head.ref, 'pull_request', pull.number)
  const candidate = generations[0]
  if (candidate?.head_sha === pull.head.sha && candidate.run_attempt === 1) return candidate
}

export function sourcePrefix(prefix, attempt, pr) {
  return prefix + attempt + '-' + (pr ? 'pr-' + pr + '-' : 'push-')
}

export function shouldCompact(groups, candidates, publishingPR) {
  // A PR can be merged after any successful run. Carry the complete result
  // onto the default branch so the next PR can use it without reading siblings.
  if (publishingPR || candidates.some((c, i) => c.exactTree && groups[i].length)) return true
  return !groups.slice(0, 3).flat().some(f => f.name.includes('-base-'))
}

export function generation(artifacts, prefix, run, exactTree, pr) {
  if (run.event === 'pull_request' && !pr) return []
  const start = sourcePrefix(prefix, run.run_attempt, pr)
  const matches = artifacts.filter(a => a.name.startsWith(start) &&
    (!exactTree || a.name.startsWith(start + exactTree + '-')))
  for (const item of matches) {
    if (item.expired || !/^sha256:[0-9a-f]{64}$/.test(item.digest) ||
        !Number.isSafeInteger(item.id) || item.size_in_bytes > 32 * 1024 * 1024 ||
        item.workflow_run?.id !== run.id) throw new Error('incomplete artifact generation')
  }
  return matches
}
