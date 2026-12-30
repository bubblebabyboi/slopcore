// Offline checks. Loading dispatch.js does not import the Lambda SDK or make requests.
'use strict';
const assert = require('node:assert/strict');
const test = require('node:test');
const {jobs, night, submit} = require('./dispatch.js');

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
const matrix = ['scalar', 'unit', 'reference', 'sdk', 'crypto',
  'scalar-v1', 'unit-v1', 'reference-v1', 'sdk-v1', 'crypto-v1']
  .map(lane => ({key: 'manual-101-' + lane, lane, sha}));

test('each approved button requests exactly its projects at the dispatched commit', () => {
  assert.deepEqual(jobs([run], now, now), [rtl, vector, ...matrix]);
  const one = (workflow_id, file) => jobs([{
    ...run, workflow_id, path: '.github/workflows/' + file + '.yml',
  }], now, now);
  assert.deepEqual(one(382655838, 'regression'), [rtl]);
  assert.deepEqual(one(385010449, 'core-regression'), [vector, ...matrix]);
  assert.deepEqual(one(385010449, 'regression'), []);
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
  assert.deepEqual(jobs([run], now + hour - 1, now), [rtl, vector, ...matrix]);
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

test('retry only failed projects and allow a fresh request at the same SHA', async () => {
  const ledger = new Map();
  const starts = [];
  const client = {
    done: key => ledger.has(key),
    start(key, lane, commit) {
      starts.push({key, lane, sha: commit});
      if (starts.length === 2) throw Error('busy');
      return 'build-' + starts.length;
    },
    record: (key, id) => ledger.set(key, id),
  };
  await submit(rtl, client);
  await assert.rejects(submit(vector, client), /busy/);
  assert.deepEqual([...ledger], [[rtl.key, 'build-1']]);
  for (const job of jobs([run, run, {...run, id: 102}], now, now)) await submit(job, client);
  assert.deepEqual(starts, [rtl, vector, vector, ...matrix,
    ...[rtl, vector, ...matrix].map(job => ({...job, key: job.key.replace('101', '102')}))]);
  assert.equal(ledger.get(vector.key), 'build-3');
});

test('invalid requests and missing build IDs never enter the ledger', async () => {
  const client = {done: () => false, start: () => undefined, record: () => assert.fail('unexpected record')};
  await assert.rejects(submit({...rtl, sha: 'main'}, client), /Invalid job/);
  await assert.rejects(submit({...rtl, lane: 'other'}, client), /Invalid job/);
  await assert.rejects(submit(rtl, client), /No build ID/);
});
