// Offline checks. Loading dispatch.js does not import the Lambda SDK or make requests.
'use strict';
const assert = require('node:assert/strict');
const test = require('node:test');
const {jobs, night, submit, poll, buildRequest} = require('./dispatch.js');

const now = Date.parse('2026-12-30T01:47:00Z');
const hour = 3600000;
const sha = '5b2ac817'.repeat(5);
const run = {
  id: 101, workflow_id: 469539631, path: '.github/workflows/full-regression.yml',
  event: 'workflow_dispatch', run_attempt: 1, created_at: new Date(now).toISOString(),
  head_sha: sha, repository: {id: 1416198669}, head_repository: {id: 1416198669},
  actor: {id: 29047827}, triggering_actor: {id: 29047827}, conclusion: null,
};
const rtl = {key: 'manual-101-rtl', lane: 'rtl', sha};
const vector = {key: 'manual-101-vector', lane: 'vector', sha};
// Mirror the full-regression.yml Plan job directly from the checked-in suites.
const shardNames = require('node:fs').readFileSync(__dirname + '/../../sw/act4-core/suites.txt', 'utf8')
  .split('\n').filter(line => line.trim() && !line.startsWith('#')).map(line => line.split(/\s+/)[0])
  .flatMap(name => name.startsWith('vector-') ? ['act-' + name + '-v1']
    : ['act-' + name, 'act-' + name + '-v1']);
const fullOnly = ['linux-fpga', 'linux-fpga-v1', 'linux-ooo-fpga', 'linux-ooo-fpga-v1',
  'linux-default', 'linux-default-v1', 'linux-inorder', 'linux-inorder-v1', ...shardNames]
  .map(lane => ({key: 'manual-101-' + lane, lane, sha}));
const matrix = ['scalar', 'unit', 'reference', 'sdk', 'crypto', 'soc', 'directed', 'act',
  'scalar-v1', 'unit-v1', 'reference-v1', 'sdk-v1', 'crypto-v1', 'soc-v1', 'directed-v1', 'act-v1']
  .map(lane => ({key: 'manual-101-' + lane, lane, sha}));

test('each approved button requests exactly its projects at the dispatched commit', () => {
  assert.deepEqual(jobs([run], now, now), [rtl, vector, ...matrix, ...fullOnly]);
  const one = (workflow_id, file) => jobs([{
    ...run, workflow_id, path: '.github/workflows/' + file + '.yml',
  }], now, now);
  assert.deepEqual(one(382655838, 'regression'), [rtl]);
  assert.deepEqual(one(385010449, 'core-regression'), [vector, ...matrix]);
  assert.deepEqual(one(385010449, 'regression'), []);
  assert.deepEqual(one(472392146, 'clean-install').map(r => r.lane), ['clean']);
  assert.deepEqual(one(469863819, 'formal').map(r => r.lane), ['formal']);
  assert.deepEqual(one(472721152, 'debian-qemu').map(r => r.lane), ['debian', 'debian-v1']);
  assert.deepEqual(one(472074273, 'random-programs'), []); // inputs unavailable
  assert.deepEqual(one(382655836, 'compliance'), []);
});

test('ignore unauthorized, malformed, cancelled or replayed dispatches', () => {
  for (const bad of [
    {actor: {id: 1}}, {triggering_actor: {id: 1}}, {triggering_actor: null},
    {repository: {id: 2}}, {head_repository: {id: 2}}, {head_repository: null},
    {workflow_id: 1}, {path: '.github/workflows/other.yml'}, {event: 'push'},
    {id: '101'}, {id: Number.MAX_SAFE_INTEGER + 1}, {run_attempt: 2},
    {conclusion: 'cancelled'}, {conclusion: 'skipped'}, {created_at: 'invalid'},
    {head_sha: 'main'}, {head_sha: sha.slice(1)}, {head_sha: sha + '0'}, {head_sha: 'z'.repeat(40)},
  ]) assert.deepEqual(jobs([{...run, ...bad}], now, now), [], JSON.stringify(bad));
  assert.deepEqual(jobs([run], now + 1, now + 1), []); // Before installation.
  assert.deepEqual(jobs([run], now - 1, now - hour), []); // Future timestamp.
  assert.deepEqual(jobs([run], now + hour - 1, now), [rtl, vector, ...matrix, ...fullOnly]);
  assert.deepEqual(jobs([run], now + hour, now), []);
});

test('nightly UTC window starts at 01:47 and never backfills before installation', () => {
  assert.equal(night(now - 1, now - hour), null);
  assert.equal(night(now, now), '2026-12-30');
  assert.equal(night(now + hour - 1, now), '2026-12-30');
  assert.equal(night(now + hour, now), null);
  assert.equal(night(now + 2, now + 1), null);
  assert.equal(night(now + 24 * hour, now), '2026-12-31');
});

test('retry only failed projects and allow a fresh request at the same SHA', async t => {
  const client = fakeClient(t, 2);
  const {ledger, starts} = client;
  await submit(rtl, client);
  await assert.rejects(submit(vector, client), /busy/);
  assert.deepEqual([...ledger], [[rtl.key, 'build-1']]);
  for (const job of jobs([run, run, {...run, id: 102}], now, now)) await submit(job, client);
  assert.deepEqual(starts, [rtl, vector, vector, ...matrix, ...fullOnly,
    ...[rtl, vector, ...matrix, ...fullOnly].map(job => ({...job, key: job.key.replace('101', '102')}))]);
  assert.equal(ledger.get(vector.key), 'build-3');
});

test('invalid requests and missing build IDs never enter the ledger', async () => {
  const client = {done: () => false, start: () => undefined, record: () => assert.fail('unexpected record')};
  await assert.rejects(submit({...rtl, sha: 'main'}, client), /Invalid job/);
  await assert.rejects(submit({...rtl, lane: 'other'}, client), /Invalid job/);
  await assert.rejects(submit(rtl, client), /No build ID/);
});

function fakeClient(t, failAt) {
  t.mock.method(console, 'log', () => {});
  t.mock.method(console, 'error', () => {});
  const ledger = new Map();
  const starts = [];
  return {
    ledger, starts,
    source: key => ledger.get(key),
    pin(key, commit) {
      assert.ok(!ledger.has(key));
      ledger.set(key, commit);
    },
    done: key => ledger.has(key),
    start(key, lane, commit) {
      starts.push({key, lane, sha: commit});
      if (starts.length === failAt) throw Error('busy');
      return 'build-' + starts.length;
    },
    record: (key, id) => ledger.set(key, id),
  };
}

const scheduledOnly = ['clean', 'formal', 'spike-inorder', 'spike-inorder-v1',
  'spike-ooo', 'spike-ooo-v1', 'spike-fpga', 'spike-fpga-v1','evidence'].map(lane => ({lane, sha}));
const nightly = [rtl, vector, ...matrix, ...fullOnly, ...scheduledOnly].map(job =>
  ({...job, key: 'night-2026-12-30-' + job.lane}));

test('pin every build and request both vector settings and serialized OOO tests', () => {
  for (const {key, lane} of nightly) {
    const r = buildRequest(key, lane, sha);
    assert.equal(r.idempotencyToken, key);
    assert.equal(r.sourceVersion, sha);
    const name = lane.replace(/-v1$/, '');
    assert.equal(r.projectName, 'slopcore-ci-' + name.replace(/^(linux|spike|act)-.*/, '$1'));
    const env = Object.fromEntries(r.environmentVariablesOverride.map(e => [e.name, e.value]));
    assert.equal(env.CI_CORE, /^(spike|linux)-/.test(name) ? name.slice(6) : undefined);
    assert.equal(env.CI_DAY, name.startsWith('spike-') ? '2026-12-30' : undefined);
    assert.equal(env.CI_SHARD, name.startsWith('act-') ? name.slice(4) : undefined);
    assert.equal(env.CI_VECTOR, lane.endsWith('-v1') ? '1' : '0');
    assert.equal(env.CI_COMPLETE, lane.startsWith('scalar') ? '1' : undefined);
  }
});

test('one compliance build on Monday at 07:17 UTC', async t => {
  const client = fakeClient(t);
  const api = path => path === '/commits/main' ? {sha} : {workflow_runs: []};
  const monday = Date.parse('2027-01-04T07:17:00Z');
  for (const offset of [-1, 3600000, 86400000]) await poll(monday + offset, now, client, api);
  await poll(monday, monday + 1, client, api);
  assert.deepEqual(client.starts, []);
  for (const offset of [0, 180000]) await poll(monday + offset, now, client, api);
  assert.deepEqual(client.starts, [{key: 'week-2027-01-04-compliance', lane: 'compliance', sha}]);
});

test('retry a rejected nightly build at the original commit after main moves', async t => {
  const client = fakeClient(t, 2);
  let reads = 0;
  const api = path => path === '/commits/main' ?
    {sha: ++reads === 1 ? sha : 'a'.repeat(40)} : {workflow_runs: []};
  await assert.rejects(poll(now, now, client, api), /Trigger failures: 1/);
  assert.deepEqual(client.starts, nightly);
  await poll(now + 180000, now, client, api);
  assert.equal(reads, 1);
  assert.deepEqual(client.starts, [...nightly, nightly[1]]);
});

test('run the healthy batch even when the other endpoint fails', async t => {
  const client = fakeClient(t);
  const down = () => { throw Error('unavailable'); };
  await assert.rejects(poll(now, now, client,
    path => path === '/commits/main' ? down() : {workflow_runs: [run]}), /Trigger failures: 1/);
  assert.deepEqual(client.starts, [rtl, vector, ...matrix, ...fullOnly]);
  client.starts.length = 0;
  await assert.rejects(poll(now, now, client,
    path => path === '/commits/main' ? {sha} : down()), /Trigger failures: 1/);
  assert.deepEqual(client.starts, nightly);
});

test('a failed source write prevents unpinned nightly starts', async t => {
  const client = fakeClient(t);
  client.pin = () => { throw Error('ledger unavailable'); };
  await assert.rejects(poll(now, now, client,
    path => path === '/commits/main' ? {sha} : {workflow_runs: []}), /Trigger failures: 1/);
  assert.deepEqual(client.starts, []);
});

test('only authorized main runs and the pinned night update the public index', async t => {
  const client = fakeClient(t), records = [];
  client.track = (...entry) => records.push(entry);
  const workflow_runs = [{...run, head_branch:'main'}, {...run, id:102, head_branch:'feature'},
    {...run, id:103, head_branch:'main', actor:{id:1}}];
  await poll(now, now, client, path => path === '/commits/main' ? {sha} : {workflow_runs});
  assert.deepEqual(records.sort((a,b) => a[1].localeCompare(b[1])), [
    [['rtl','core','act'],'manual-101-',sha,now],
    [['rtl','core','act','evidence'],'night-2026-12-30-',sha,now],
  ]);
});
