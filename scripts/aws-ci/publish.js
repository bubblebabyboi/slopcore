// Only the scheduled publisher can overwrite the public files. No credentials,
// private log lines or AWS identifiers are sent to the browser.
'use strict';
const {groups, buildRequest} = require('./dispatch');
const metrics = require('./metrics');
const {html, svg} = require('./render');
const repo = 'https://github.com/bubblebabyboi/slopcore';
const shaOK = value => typeof value === 'string' && /^[0-9a-f]{40}$/.test(value);
const states = {SUCCEEDED:'passing', FAILED:'failing', FAULT:'failing',
  TIMED_OUT:'failing', STOPPED:'failing', IN_PROGRESS:'running'};

function job(name, build, sha) {
  const pending = state => ({name,state,minutes:null});
  if (!build) return pending('unknown');
  const expected = buildRequest('report', name, sha);
  const settings = Object.fromEntries(build.environment.environmentVariables.map(e => [e.name, e.value]));
  if (build.projectName !== expected.projectName || build.sourceVersion !== sha ||
      build.source.location !== repo + '.git' || settings.CI_SUITE !== build.projectName.slice(12) ||
      expected.environmentVariablesOverride.some(e => settings[e.name] !== e.value) ||
      (name === 'act' || name === 'act-v1') && settings.CI_SHARD) return pending('unknown');
  if (build.buildStatus === 'IN_PROGRESS') return pending('running');
  if (!states[build.buildStatus] || build.buildStatus === 'SUCCEEDED' &&
      (!build.buildComplete || build.resolvedSourceVersion !== sha)) return pending('unknown');
  return {name,state:states[build.buildStatus],minutes:(build.endTime - build.startTime)/60000};
}

const labels = {rtl:'RTL', core:'Core', isa:'riscv-tests', act:'ACT', f2:'F2 release', license:'Project licence'};
const details = {
  rtl:['RTL, host checks, lint and synthesis.', 'RTL suite', '.github/workflows/regression.yml'],
  core:['Full core regression on main, with vectors off and on. The badge requires all 17 AWS builds for one commit.', 'Core tests', '.github/workflows/core-regression.yml'],
  isa:['Unique test names checked on both scalar builds. The smoke subset is checked separately.', 'ISA coverage', 'docs/COMPLIANCE.md'],
  act:['Unique tests with vectors enabled. Each shard must agree on both cores and their FPGA variants. The scalar suite also runs without vectors.', 'Documented exceptions', 'sw/act4-core/waivers.txt'],
  f2:['CodeBuild verifies the saved Debian boot and test results from the 250 MHz F2 release. This checks the release record without flashing a new image.', 'Hardware run', 'docs/evidence/f2-250mhz-release-2026-12-30/debian.txt#L31-L62'],
  license:['The project licence covers original Slopcore code and documentation. Separately licensed files and third-party components retain their own terms.', 'Licence text', 'LICENSE'],
};

function describe(id, record, select) {
  const jobs = record ? select.map(name => job(name,record.builds[name],record.sha)) : [];
  const passed = jobs.filter(j => j.state === 'passing').length;
  const state = jobs.some(j => j.state === 'failing') ? 'failing' :
    !jobs.length || jobs.some(j => j.state === 'unknown') ? 'unknown' :
    jobs.length === passed ? 'passing' : 'running';
  const [note,title,path] = details[id];
  const sha = record?.sha ?? null;
  const links = sha ? [{title,url:repo+'/blob/'+sha+'/'+path}] : [];
  const value = state === 'running' && jobs.length > 1 ? 'running '+passed+'/'+jobs.length : state;
  return {id, label:labels[id], jobs, state, value, note, sha, time:record?.time ?? null, links};
}

async function report(records, read, now = new Date()) {
  const core = describe('core', records.core, groups.core);
  const isa = describe('isa', records.core, ['scalar','scalar-v1']);
  const act = describe('act', records.act, groups.act);
  const f2 = describe('f2', records.evidence, groups.evidence);
  const license = describe('license', records.evidence, groups.evidence);
  function missing(b) { b.state = b.value = 'unknown'; }
  for (const [b, group] of [[isa,records.core],[act,records.act]]) {
    if (b.state !== 'passing') continue;
    try {
      const data = {};
      for (const {name} of b.jobs) data[name] = await read(group.builds[name]);
      const {passed,total,waived} = metrics[b.id](data);
      b.value = passed+'/'+total+(waived ? ' · '+waived+' waived' : '');
    } catch (e) { console.error('Unverified counts', b.id, e.name); missing(b); }
  }
  if (f2.state === 'passing') {
    try {
      const lines = new Set((await read(records.evidence.builds.evidence)).split(/\r?\n/));
      if (!lines.has('slop-ci: PASS evidence')) throw Error('Incomplete evidence');
      if (lines.has('slop-ci: F2 Debian 23/23')) f2.value = 'Debian 23/23'; else missing(f2);
      if (lines.has('slop-ci: LICENSE GPLv3')) license.value = 'GPLv3'; else missing(license);
    } catch (e) { console.error('Missing release record',e.name); missing(f2); missing(license); }
  }
  return {updated:now.toISOString(),badges:[describe('rtl',records.rtl,groups.rtl),core,isa,act,f2,license]};
}

exports.handler = async () => {
  const {DynamoDBClient, GetItemCommand} = require('@aws-sdk/client-dynamodb');
  const {CodeBuildClient, BatchGetBuildsCommand, ListBuildsForProjectCommand} = require('@aws-sdk/client-codebuild');
  const {CloudWatchLogsClient, GetLogEventsCommand} = require('@aws-sdk/client-cloudwatch-logs');
  const {S3Client, PutObjectCommand} = require('@aws-sdk/client-s3');
  const db = new DynamoDBClient({}), cb = new CodeBuildClient({});
  const logs = new CloudWatchLogsClient({}), bucket = new S3Client({});
  const get = async id => (await db.send(new GetItemCommand({
    TableName:process.env.LEDGER, Key:{id:{S:id}}, ConsistentRead:true
  }))).Item;
  const batch = async ids => ids.length ? (await cb.send(new BatchGetBuildsCommand({ids}))).builds : [];
  async function load(group) {
    const row = await get('latest-'+group);
    if (!row || +row.expires.N * 1000 <= Date.now()) return null;
    const sha = row.sha.S, prefix = row.prefix.S;
    if (!shaOK(sha) || !/^(manual-\d+|night-\d{4}-\d\d-\d\d|initial-[a-f0-9]{40})-$/.test(prefix)) return null;
    const ids = await Promise.all(groups[group].map(async lane => (await get(prefix+lane))?.build?.S));
    const unique = [...new Set(ids.filter(Boolean))];
    const builds = await batch(unique);
    const entries = groups[group].map((lane,i) => [lane, builds.find(b => b.id === ids[i])]);
    return {sha,time:new Date(+row.started.N).toISOString(),builds:Object.fromEntries(entries)};
  }
  const records = {};
  for (const key of Object.keys(groups)) {
    try { records[key] = await load(key); }
    catch (e) { console.error('Cannot read group',key,e.name); }
  }
  // The owner-push RTL project also runs between nightlies. Prefer a newer
  // build only after independently checking the exact main branch SHA.
  try {
    const response = await fetch('https://api.github.com/repos/bubblebabyboi/slopcore/commits/main',{
      headers:{'User-Agent':'slopcore-ci-results'},signal:AbortSignal.timeout(8000),redirect:'error'
    });
    if (response.ok) {
      const {sha} = await response.json();
      const list = await cb.send(new ListBuildsForProjectCommand({projectName:'slopcore-ci-rtl'}));
      const matches = (await batch(list.ids.slice(0,40))).filter(b => b.sourceVersion === sha && shaOK(sha))
        .sort((a,b) => b.buildNumber - a.buildNumber);
      if (matches.length) {
        const rtl = matches[0];
        records.rtl = {sha,time:rtl.startTime.toISOString(),builds:{rtl}};
      }
    }
  } catch (e) { console.error('RTL lookup',e.name); }

  async function read(build) {
    const logGroupName = '/aws/codebuild/'+build.projectName;
    const logStreamName = build.id.split(':')[1];
    let nextToken, text = '';
    for (let i=0;i<32;i++) {
      const page = await logs.send(new GetLogEventsCommand({logGroupName,logStreamName,
        startFromHead:true,nextToken}));
      for (const event of page.events) text += event.message+'\n';
      if (!page.nextForwardToken || page.nextForwardToken === nextToken) return text;
      nextToken = page.nextForwardToken;
    }
    throw Error('Oversize log');
  }
  const data = await report(records,read);
  const put = (Key,ContentType,Body) => bucket.send(new PutObjectCommand({
    Bucket:process.env.BUCKET, Key, ContentType, Body, CacheControl:'public, max-age=60, must-revalidate'
  }));
  await put('index.html','text/html; charset=utf-8',html(data));
  for (const badge of data.badges) await put(badge.id+'.svg','image/svg+xml',svg(badge));
  const result = data.badges.map(b => [b.id,b.value,b.sha?.slice(0,8)]);
  console.log(JSON.stringify(result));
  return result;
};
exports.report = report;
exports.job = job;
