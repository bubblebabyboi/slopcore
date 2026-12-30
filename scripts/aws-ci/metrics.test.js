// Offline worker transcripts. Keep the runner's line order and relevant noise.
'use strict';
const assert = require('node:assert/strict');
const test = require('node:test');
const fs = require('node:fs');
const {isa, act} = require('./metrics.js');

function scalarLog(vector, size) {
  const pass = n => Array.from({length: n}, (_, i) => 'PASS rv64ui-p-test_' + i + ' (912 cycles)')
    .concat('riscv-tests rv64ui+um+ua+uf+ud+uc+mi+si: ' + n + '/' + n + ' PASS, 0 FAIL').join('\n');
  return [pass(size), 'PASS [fpga] test.bin', pass(size), pass(2), 'slop-ci: PASS scalar ' + vector].join('\n');
}

test('ISA counts each full program once, excluding the repeated run and smoke', () => {
  for (const n of [123, 7]) {
    assert.deepEqual(isa({scalar: scalarLog(0, n), 'scalar-v1': scalarLog(1, n)}),
      {passed: n, total: n, waived: 0});
  }
});

test('ISA requires both full sets and their smoke subset on both builds', () => {
  const log = scalarLog(1, 7);
  for (const bad of [undefined, scalarLog(1, 8), scalarLog(0, 7),
    log.replace('7/7', '6/7'), log.replace('0 FAIL', '1 FAIL'), log.replace('PASS rv64', 'FAIL rv64'),
    log.replace('test_0', 'test_1'), log.replaceAll('test_0', 'other'),
    log.slice(log.indexOf('PASS [fpga]')), log.replace(/2\/2.*\n/, ''), log.replace(/slop-ci:.*/, ''),
    log.replace(/test_1 \(912 cycles\)\nriscv-tests (.*: 2\/2)/, 'other (912 cycles)\nriscv-tests $1')]) {
    assert.throws(() => isa({scalar: scalarLog(0, 7), 'scalar-v1': bad}));
  }
});

function config(file) {
  return fs.readFileSync(__dirname + '/../../sw/act4-core/' + file + '.txt', 'utf8')
    .split('\n').filter(line => line && !line.startsWith('#')).map(line => line.split(/\s+/));
}
const suites = Object.fromEntries(config('suites'));
const waivers = config('waivers').map(([name]) => name);
const scalar = waivers.filter(n => !n.startsWith('SmV_'));
const vectorInt = waivers.filter(n => n.startsWith('SmV_'));

function shardLog(shard, vector, total, failed) {
  const prefix = 'slop-ci: ACT ' + shard + ' VECTOR=' + vector + ' ';
  const lines = [prefix + 'extensions=' + suites[shard], 'ELFs: ' + total +
    ' in third_party/riscv-arch-test/work/slop-core-v' + vector + '/elfs/'];
  for (const bench of ['core_tb', 'core_tb_fpga', 'core_tb_ooo', 'core_tb_ooo_fpga']) {
    lines.push(prefix + bench, ...failed.map(name => name + ': CORE TB FAIL'),
      'ACT (slop-core): ' + (total - failed.length) + '/' + total + ' PASS, ' + failed.length +
      ' FAIL; rows=' + total + ' unique=' + total + ' elfs=' + total + '; wall 58s',
      ...failed.map(name => 'FAIL (waived): ' + name));
  }
  return lines.concat('slop-ci: PASS act ' + vector, '[Container] Phase complete').join('\r\n');
}

function actLogs(failed = scalar) {
  const logs = {'act-scalar': shardLog('scalar', 0, 670, failed)};
  for (const shard of Object.keys(suites)) {
    logs['act-' + shard + '-v1'] = shardLog(shard, 1, shard === 'scalar' ? 670 : 17,
      shard === 'scalar' ? failed : shard === 'vector-int-a' ? vectorInt : []);
  }
  return logs;
}

test('ACT counts the vector build once and only observed waivers', () => {
  assert.deepEqual(act(actLogs()), {passed: 746, total: 755, waived: 9});
  assert.deepEqual(act(actLogs([])), {passed: 751, total: 755, waived: 4});
});

test('ACT rejects incomplete or inconsistent shards, benches and inventories', () => {
  const logs = actLogs();
  for (const lane of Object.keys(logs)) assert.throws(() => act({...logs, [lane]: undefined}));
  const s = logs['act-scalar'];
  for (const bad of [s.replace('core_tb_fpga', 'core_tb'), s.replace('ACT scalar', 'ACT smoke'),
    s.replace('VECTOR=0', 'VECTOR=1'), s.replace('ELFs: 670', 'ELFs: 671'),
    s.replace('665/670', '664/670'), s.replace('rows=670', 'rows=669'), s.replace('unique=670', 'unique=669'),
    s.replace('elfs=670', 'elfs=671'), s.replace('PASS act 0', 'PASS act 1'), s.replace(/slop-ci: PASS.*/, ''),
    s + '\n' + s, shardLog('scalar', 0, 669, scalar), shardLog('scalar', 0, 670, scalar.slice(1))]) {
    assert.throws(() => act({...logs, 'act-scalar': bad}));
  }
});

test('ACT rejects unwaived, absent, duplicated, wrong-shard or inconsistent waived names', () => {
  const logs = actLogs(scalar.slice(1));
  const s = logs['act-scalar'];
  const line = 'FAIL (waived): ' + scalar[1];
  for (const bad of [s.replace(line, 'FAIL: bogus'), s.replace(line, ''), s + '\nFAIL: stray',
    ...[scalar[0], scalar[2], vectorInt[0], 'unknown'].map(name => s.replace(line, 'FAIL (waived): ' + name))]) {
    assert.throws(() => act({...logs, 'act-scalar': bad}));
  }
  assert.throws(() => act(actLogs(['unknown'])));
});
