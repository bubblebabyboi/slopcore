'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {buildRequest,groups} = require('./dispatch');
const {report,job} = require('./publish');
const sha = '0123456789'.repeat(4);
function build(name, buildStatus='SUCCEEDED') {
  const r = buildRequest('test',name,sha);
  const env = [{name:'CI_SUITE',value:r.projectName.slice(12)},...r.environmentVariablesOverride];
  return {projectName:r.projectName, source:{location:'https://github.com/bubblebabyboi/slopcore.git'},
    environment:{environmentVariables:env}, sourceVersion:sha, resolvedSourceVersion:sha,
    buildStatus,buildComplete:buildStatus!=='IN_PROGRESS',startTime:new Date(0),endTime:new Date(120000)};
}
function fixture() {
  return Object.fromEntries(Object.entries(groups).map(([name,lanes]) =>
    [name,{sha,time:new Date(0).toISOString(),builds:Object.fromEntries(lanes.map(l => [l,build(l)]))}]));
}
const evidence = ['slop-ci: F2 Debian 23/23','slop-ci: LICENSE GPLv3','slop-ci: PASS evidence'].join('\n');
const read = async b => b.projectName.endsWith('-evidence') ? evidence : '';
test('every one of the 17 core jobs matters, even when 16 pass', async () => {
  assert.equal(groups.core.length,17);
  const data = fixture();
  data.act.builds = {};
  data.core.builds['scalar-v1'] = build('scalar-v1','IN_PROGRESS');
  let r = await report(data,read);
  assert.equal(r.badges[1].value,'running 16/17');
  for (const name of groups.core) {
    data.core.builds[name] = build(name,'FAILED');
    r = await report(data,read);
    assert.equal(r.badges[1].state,'failing');
    data.core.builds[name] = build(name);
  }
  assert.equal((await report(data,read)).badges[1].state,'passing');
  delete data.core.builds.unit;
  assert.equal((await report(data,read)).badges[1].state,'unknown');
});
test('a different revision, core, test scope or project cannot supply green', () => {
  for (const [name,b] of [['rtl',build('vector')],['scalar',build('scalar-v1')],
      ['act',build('act-scalar')],['rtl',{...build('rtl'), resolvedSourceVersion:'f'.repeat(40)}],
      ['unit',{...build('unit'),buildComplete:false}]]) assert.equal(job(name,b,sha).state,'unknown');
  for (const status of ['FAULT','STOPPED','TIMED_OUT']) assert.equal(job('rtl',build('rtl',status),sha).state,'failing');
});
test('unavailable logs never manufacture test counts, a licence or a hardware pass', async () => {
  let r = await report(fixture(),read);
  assert.deepEqual(r.badges.map(b => b.value),['passing','passing','unknown','unknown','Debian 23/23','GPLv3']);
  r = await report(fixture(),async () => '');
  assert.deepEqual(r.badges.slice(2).map(b => b.value),Array(4).fill('unknown'));
  assert.ok((await report({},read)).badges.every(b => b.state === 'unknown'));
});
