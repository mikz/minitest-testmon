import * as core from '@actions/core'
import artifact from '@actions/artifact'
import { execFileSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { existsSync, lstatSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, renameSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { family, generation, history, readyHistory, mergedProducer, shouldCompact, sourcePrefix } from './history.mjs'

const env = process.env
const repo = env.GITHUB_REPOSITORY
const git = ref => execFileSync('git', ['rev-parse', '--verify', ref], { encoding: 'utf8' }).trim()

async function request(path) {
  const response = await fetch(env.GITHUB_API_URL + '/repos/' + repo + '/' + path, {
    headers: { authorization: 'Bearer ' + core.getInput('token'), accept: 'application/vnd.github+json' },
    signal: AbortSignal.timeout(20000)
  })
  if (!response.ok) throw new Error('GitHub API status ' + response.status)
  return response
}

async function metadata(path) { return (await request(path)).json() }

async function sources(event, tree) {
  const current = await metadata('actions/runs/' + env.GITHUB_RUN_ID)
  const main = event.repository.default_branch
  const pr = env.GITHUB_EVENT_NAME === 'pull_request' ? event.number : null
  const branch = pr ? event.pull_request.head.ref : env.GITHUB_REF_NAME
  const list = async (name, trigger) => {
    const query = new URLSearchParams({ branch: name, event: trigger, per_page: '20' })
    return (await metadata('actions/workflows/' + current.workflow_id + '/runs?' + query)).workflow_runs
  }
  const runs = await list(branch, current.event)
  const own = pr && event.action === 'ready_for_review'
    ? await readyHistory(runs, current, branch, pr, core.getMultilineInput('test-job-prefixes'),
      id => metadata('actions/runs/' + id + '/attempts/1/jobs?per_page=100'))
    : history(runs, current, branch, current.event, pr)
  const result = own.generations.map(run => ({ run, pr }))
  if (branch !== main || pr) {
    if (own.blocked) return result
    const base = history(await list(main, 'push'), current, main, 'push')
    result.push(...base.generations.map(run => ({ run })))
  } else if (core.getBooleanInput('trust-merged-pr') && current.event === 'push') {
    const pulls = await metadata('commits/' + current.head_sha + '/pulls')
    const pull = pulls.find(p => p.merge_commit_sha === current.head_sha && p.head.repo?.id === current.repository.id)
    if (pull) {
      const run = mergedProducer(await list(pull.head.ref, 'pull_request'), pull, current)
      if (run) result.unshift({ run, exactTree: tree, pr: pull.number })
    }
  }
  return result
}

async function restore(directory, prefix, tree, event) {
  const candidates = await sources(event, tree)
  const groups = await Promise.all(candidates.map(async ({ run, exactTree, pr }) => {
    const data = await metadata('actions/runs/' + run.id + '/artifacts?per_page=100')
    if (data.total_count > data.artifacts.length) throw new Error('artifact list truncated')
    return generation(data.artifacts, prefix, run, exactTree, pr)
  }))
  const files = groups.flat()
  if (files.length > 64 || files.reduce((n, file) => n + file.size_in_bytes, 0) > 128 * 1024 * 1024)
    throw new Error('history over transfer limit')
  const staging = join(directory, 'pending')
  mkdirSync(staging)
  const queue = []
  for (const [rank, group] of groups.entries()) {
    if (!group.length) continue
    const target = join(staging, String(rank).padStart(3, '0'))
    mkdirSync(target)
    core.info('Testmon: reading ' + group.length + ' layers from run ' + candidates[rank].run.id)
    for (const file of group) queue.push({ file, target })
  }
  const download = async () => {
    while (queue.length) {
      const { file, target } = queue.shift()
      const response = await request('actions/artifacts/' + file.id + '/zip')
      const bytes = Buffer.from(await response.arrayBuffer())
      const digest = 'sha256:' + createHash('sha256').update(bytes).digest('hex')
      if (digest !== file.digest || bytes.length !== file.size_in_bytes || bytes.readUInt16BE() !== 0x1f8b)
        throw new Error('invalid layer payload')
      writeFileSync(join(target, file.id + '.gz'), bytes, { flag: 'wx' })
    }
  }
  await Promise.all(Array.from({ length: 4 }, download))
  renameSync(staging, join(directory, 'in'))
  const publishingPR = event.pull_request && core.getBooleanInput('trust-merged-pr')
  return { count: files.length, compact: shouldCompact(groups, candidates, publishingPR) }
}

async function start() {
  core.exportVariable('MINITEST_TESTMON', '1')
  const event = JSON.parse(readFileSync(env.GITHUB_EVENT_PATH))
  if (!['push', 'pull_request'].includes(env.GITHUB_EVENT_NAME) ||
      env.GITHUB_REF_TYPE === 'tag' ||
      (event.pull_request && event.pull_request.head.repo?.id !== event.repository.id) ||
      git('HEAD') !== env.GITHUB_SHA) {
    core.info('Testmon: local discovery only for this event or checkout')
    core.setOutput('layers', 0)
    return
  }
  const tree = git('HEAD^{tree}')
  const files = ['Gemfile.lock', 'bun.lock', 'bun.lockb', 'package-lock.json', 'yarn.lock',
    'pnpm-lock.yaml', '.ruby-version', 'Dockerfile', '.minitest-testmon.rb']
  const prefix = family(files.filter(existsSync).map(file => [file, readFileSync(file)]),
    core.getInput('variant'), process.platform)
  mkdirSync('tmp', { recursive: true })
  const directory = mkdtempSync('tmp/testmon-')
  let result = { count: 0, compact: true }
  if (core.getBooleanInput('restore')) {
    try {
      result = await restore(directory, prefix, tree, event)
    } catch (error) {
      core.warning('Testmon: cold discovery (' + error.message + ')')
    }
  }
  const { count, compact } = result
  if (compact) writeFileSync(join(directory, 'compact'), '')
  core.exportVariable('MINITEST_TESTMON_LAYERS', directory)
  core.setOutput('layers', count)
  core.info('Testmon: restored ' + count + ' layers')
  if (core.getBooleanInput('publish')) {
    core.saveState('directory', directory)
    core.saveState('prefix', sourcePrefix(prefix, env.GITHUB_RUN_ATTEMPT, event.pull_request ? event.number : null) + tree + (compact ? '-base-' : '-delta-'))
  }
}

async function finish() {
  const directory = core.getState('directory')
  if (!directory) return
  const output = join(directory, 'out')
  if (!existsSync(output)) {
    core.info('Testmon: no new evidence')
    return
  }
  for (const name of readdirSync(output).filter(file => file.endsWith('.json.gz'))) {
    const path = join(output, name)
    const stat = lstatSync(path)
    if (!stat.isFile() || stat.nlink !== 1 || stat.size > 32 * 1024 * 1024) throw new Error('invalid layer file')
    const filename = core.getState('prefix') + randomUUID() + '.gz'
    const target = join(output, filename)
    renameSync(path, target)
    await artifact.uploadArtifact(filename, [target], output, { retentionDays: 7, skipArchive: true })
  }
}

const post = core.getState('started')
if (!post) core.saveState('started', 'true')
;(post ? finish() : start()).catch(error => core.warning('Testmon cache unavailable: ' + error.message))
