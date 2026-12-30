// Runs in AWS, independent of the GitHub Actions runner queue. No GitHub token.
'use strict';
const repo = 'bubblebabyboi/slopcore';
const repoId = 1416198669;
const owner = 29047827;
const dual = ['scalar', 'unit', 'reference', 'sdk', 'crypto', 'soc', 'directed', 'act'];
const core = ['vector', ...dual, ...dual.map(lane => lane + '-v1')];
const boots = ['fpga', 'ooo-fpga', 'default', 'inorder']
  .flatMap(cpu => ['linux-' + cpu, 'linux-' + cpu + '-v1']);
const shards = ['act-scalar', 'act-scalar-v1', 'act-vector-int-a-v1', 'act-vector-int-b-v1',
  'act-vector-fp-v1', 'act-vector-mem-a-v1', 'act-vector-mem-b-v1'];
const all = ['rtl', ...core, ...boots, ...shards];
const spike = ['inorder', 'ooo', 'fpga'].flatMap(cpu => ['spike-' + cpu, 'spike-' + cpu + '-v1']);
const scheduled = [...all, 'clean', 'formal', ...spike, 'evidence'];
const allowed = new Set([...scheduled, 'debian', 'debian-v1', 'compliance']);
const workflows = new Map([
  [382655838, ['regression', ['rtl']]],
  [385010449, ['core-regression', core]],
  [469539631, ['full-regression', all]],
  [472392146, ['clean-install', ['clean']]],
  [469863819, ['formal', ['formal']]],
  [472721152, ['debian-qemu', ['debian', 'debian-v1']]],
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
  if (!isSha(sha) || !allowed.has(lane)) throw Error('Invalid job');
  if (await client.done(key)) return;
  const id = await client.start(key, lane, sha);
  if (!id) throw Error('No build ID');
  await client.record(key, id);
  console.log(JSON.stringify({key, sha, id}));
}

// Save one commit for the entire night before starting any build. A retry
// after a partial submission must not pick up a later push to main.
async function nightly(day, client, request, weekly = false) {
  const prefix = (weekly ? 'week-' : 'night-') + day + '-';
  const key = prefix + 'source';
  const saved = await client.source(key);
  const sha = saved ?? (await request('/commits/main')).sha;
  if (!isSha(sha)) throw Error('Invalid nightly source');
  if (saved == null) await client.pin(key, sha);
  if (!weekly && client.track) {
    await client.track(['rtl', 'core', 'act', 'evidence'], prefix, sha, Date.parse(day + 'T01:47:00Z'));
  }
  return (weekly ? ['compliance'] : scheduled).map(lane => ({key: prefix + lane, lane, sha}));
}

async function poll(now, since, client, request) {
  let eligible = 0, failed = 0;
  // One failing endpoint must not block the other source of builds.
  async function dispatch(source, discover) {
    let pending;
    try { pending = await discover(); }
    catch (e) { console.error(source, e.name); failed++; return; }
    eligible += pending.length;
    for (const job of pending) {
      try { await submit(job, client); }
      catch (e) { console.error(job.key, e.name); failed++; }
    }
  }
  const day = night(now, since);
  const today = new Date(now).toISOString().slice(0, 10);
  const monday = Date.parse(today + 'T07:17:00Z');
  const weekly = new Date(monday).getUTCDay() === 1 && monday >= since &&
    now >= monday && now - monday < hour;
  await Promise.all([
    day && dispatch('nightly', () => nightly(day, client, request)),
    weekly && dispatch('weekly', () => nightly(today, client, request, true)),
    dispatch('manual', async () => {
      const result = await request('/actions/runs?event=workflow_dispatch&actor=bubblebabyboi&per_page=100');
      const approved = jobs(result.workflow_runs, now, since);
      if (client.track) {
        const keys = new Set(approved.map(job => job.key));
        for (const run of result.workflow_runs) {
          if (run.head_branch !== 'main') continue;
          const prefix = 'manual-' + run.id + '-';
          const groups = [];
          if (keys.has(prefix + 'rtl')) groups.push('rtl');
          if (keys.has(prefix + 'scalar')) groups.push('core');
          if (keys.has(prefix + 'act-scalar')) groups.push('act');
          if (groups.length) await client.track(groups, prefix, run.head_sha, Date.parse(run.created_at));
        }
      }
      return approved;
    }),
  ]);
  if (failed) throw Error('Trigger failures: ' + failed);
  return {eligible};
}

function buildRequest(key, lane, sha) {
  if (!isSha(sha) || !allowed.has(lane)) throw Error('Invalid build request');
  let name = lane.replace(/-v1$/, '');
  const env = [{name: 'CI_VECTOR', value: lane.endsWith('-v1') ? '1' : '0', type: 'PLAINTEXT'}];
  if (name === 'scalar') env.push({name: 'CI_COMPLETE', value: '1', type: 'PLAINTEXT'});
  if (name.startsWith('linux-')) {
    env.push({name: 'CI_CORE', value: name.slice(6), type: 'PLAINTEXT'});
    name = 'linux';
  }
  if (name.startsWith('spike-')) {
    const date = /^night-(\d{4}-\d\d-\d\d)-/.exec(key);
    if (!date) throw Error('Missing Spike rotation date');
    env.push({name: 'CI_DAY', value: date[1], type: 'PLAINTEXT'},
      {name: 'CI_CORE', value: name.slice(6), type: 'PLAINTEXT'});
    name = 'spike';
  }
  if (name.startsWith('act-')) {
    env.push({name: 'CI_SHARD', value: name.slice(4), type: 'PLAINTEXT'});
    name = 'act';
  }
  return {projectName: 'slopcore-ci-' + name, sourceVersion: sha, idempotencyToken: key,
    environmentVariablesOverride: env};
}
exports.buildRequest = buildRequest;
exports.groups = {rtl: ['rtl'], core, act: shards, evidence: ['evidence']};

exports.handler = async () => {
  const {CodeBuildClient, StartBuildCommand} = require('@aws-sdk/client-codebuild');
  const {DynamoDBClient, GetItemCommand, PutItemCommand} = require('@aws-sdk/client-dynamodb');
  const db = new DynamoDBClient({});
  const cb = new CodeBuildClient({});
  const TableName = process.env.LEDGER;
  const now = Date.now(), since = Date.parse(process.env.SINCE);
  if (!TableName || !Number.isFinite(since)) throw Error('Missing trigger configuration');
  const expires = {N: String(Math.floor(now / 1000) + 172800)};
  async function item(key) {
    return (await db.send(new GetItemCommand({
      TableName, Key: {id: {S: key}}, ConsistentRead: true,
    }))).Item;
  }
  const client = {
    done: item,
    async track(groups, prefix, sha, at) {
      for (const group of groups) {
        try {
          await db.send(new PutItemCommand({TableName,
            ConditionExpression: 'attribute_not_exists(id) OR started < :at',
            ExpressionAttributeValues: {':at': {N: String(at)}},
            Item: {id: {S: 'latest-' + group}, prefix: {S: prefix}, sha: {S: sha},
              started: {N: String(at)}, expires},
          }));
        } catch (e) {
          if (e.name === 'ConditionalCheckFailedException') continue;
          // A reporting error must never suppress a regression.
          console.error('Cannot update badge index', group, e.name);
        }
      }
    },
    async source(key) { return (await item(key))?.sha?.S; },
    async pin(key, sha) {
      await db.send(new PutItemCommand({
        TableName, ConditionExpression: 'attribute_not_exists(id)',
        Item: {id: {S: key}, sha: {S: sha}, expires},
      }));
    },
    async start(key, lane, sha) {
      const result = await cb.send(new StartBuildCommand(buildRequest(key, lane, sha)));
      return result.build?.id;
    },
    async record(key, id) {
      await db.send(new PutItemCommand({TableName, Item: {
        id: {S: key}, build: {S: id}, expires,
      }}));
    },
  };
  return poll(now, since, client, api);
};
exports.jobs = jobs;
exports.night = night;
exports.submit = submit;
exports.poll = poll;
