// Runs in AWS, independent of the GitHub Actions runner queue. No GitHub token.
'use strict';
const repo = 'bubblebabyboi/slopcore';
const repoId = 1416198669;
const owner = 29047827;
const dual = ['scalar', 'unit', 'reference', 'sdk', 'crypto'];
const core = ['vector', ...dual, ...dual.map(lane => lane + '-v1')];
const all = ['rtl', ...core];
const workflows = new Map([
  [382655838, ['regression', ['rtl']]],
  [385010449, ['core-regression', core]],
  [469539631, ['full-regression', all]],
]);
const hour = 3600_000;
const isSha = s => typeof s === 'string' && /^[0-9a-f]{40}$/.test(s);

function jobs(runs, now, since) {
  const result = [];
  for (const run of runs) {
    const spec = workflows.get(run.workflow_id);
    const created = Date.parse(run.created_at);
    if (!spec || run.path !== '.github/workflows/' + spec[0] + '.yml' ||
        run.event !== 'workflow_dispatch' || run.run_attempt !== 1 ||
        !Number.isSafeInteger(run.id) || !isSha(run.head_sha) ||
        run.repository?.id !== repoId || run.head_repository?.id !== repoId ||
        run.actor?.id !== owner || run.triggering_actor?.id !== owner ||
        run.conclusion === 'cancelled' || run.conclusion === 'skipped' ||
        !(created >= since && now - created >= 0 && now - created < hour)) continue;
    for (const lane of spec[1]) {
      result.push({key: 'manual-' + run.id + '-' + lane, lane, sha: run.head_sha});
    }
  }
  return result;
}

// Run the AWS checks each night, even if GitHub scheduling is late.
function night(now, since) {
  const day = new Date(now).toISOString().slice(0, 10);
  const start = Date.parse(day + 'T01:47:00Z');
  return start >= since && now >= start && now - start < hour ? day : null;
}

async function api(path) {
  const response = await fetch('https://api.github.com/repos/' + repo + path, {
    headers: {'User-Agent': 'slopcore-ci', Accept: 'application/vnd.github+json'},
    signal: AbortSignal.timeout(12000), redirect: 'error',
  });
  if (!response.ok) throw Error('Public repository query failed: ' + response.status);
  return response.json();
}

async function submit(job, client) {
  const {key, lane, sha} = job;
  if (!isSha(sha) || !all.includes(lane)) throw Error('Invalid job');
  if (await client.done(key)) return;
  const id = await client.start(key, lane, sha);
  if (!id) throw Error('No build ID');
  await client.record(key, id);
  console.log(JSON.stringify({key, sha, id}));
}

exports.handler = async () => {
  const {CodeBuildClient, StartBuildCommand} = require('@aws-sdk/client-codebuild');
  const {DynamoDBClient, GetItemCommand, PutItemCommand} = require('@aws-sdk/client-dynamodb');
  const db = new DynamoDBClient({});
  const cb = new CodeBuildClient({});
  const TableName = process.env.LEDGER;
  const now = Date.now(), since = Date.parse(process.env.SINCE);
  if (!TableName || !Number.isFinite(since)) throw Error('Missing trigger configuration');
  const client = {
    async done(key) {
      return (await db.send(new GetItemCommand({
        TableName, Key: {id: {S: key}}, ConsistentRead: true,
      }))).Item;
    },
    async start(key, lane, sha) {
      const result = await cb.send(new StartBuildCommand({
        projectName: 'slopcore-ci-' + lane.replace(/-v1$/, ''), sourceVersion: sha, idempotencyToken: key,
        ...(lane.endsWith('-v1') ? {environmentVariablesOverride: [
          {name: 'CI_VECTOR', value: '1', type: 'PLAINTEXT'},
        ]} : {}),
      }));
      return result.build?.id;
    },
    async record(key, id) {
      await db.send(new PutItemCommand({TableName, Item: {
        id: {S: key}, build: {S: id}, expires: {N: String(Math.floor(now / 1000) + 172800)},
      }}));
    },
  };
  const pending = [];
  const day = night(now, since);
  if (day) {
    for (const lane of all) {
      const key = 'night-' + day + '-' + lane;
      if (!(await client.done(key))) pending.push({key, lane});
    }
    if (pending.length) {
      const {sha} = await api('/commits/main');
      for (const job of pending) job.sha = sha;
    }
  }
  const result = await api('/actions/runs?event=workflow_dispatch&actor=bubblebabyboi&per_page=100');
  pending.push(...jobs(result.workflow_runs, now, since));
  let failed = 0;
  for (const job of pending) {
    try { await submit(job, client); }
    catch (e) { console.error(job.key, e.name); failed++; }
  }
  if (failed) throw Error('Unsubmitted builds: ' + failed);
  return {eligible: pending.length};
};
exports.jobs = jobs;
exports.night = night;
exports.submit = submit;
