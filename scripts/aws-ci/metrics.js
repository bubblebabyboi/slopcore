// Parse the worker records in order. Ignore compiler and CodeBuild output.
// The caller checks the build status and revision before supplying these logs.
'use strict';
const {isDeepStrictEqual} = require('node:util');
const benches = ['core_tb', 'core_tb_fpga', 'core_tb_ooo', 'core_tb_ooo_fpga'];
const vectorShards = ['vector-int-a', 'vector-int-b', 'vector-fp', 'vector-mem-a', 'vector-mem-b'];
// Explicitly allowed in sw/act4-core/waivers.txt. Count only observed failures.
const allowedWaivers = {
  scalar: ['PMPSm_cfg_A_tor_zero-00', 'InterruptsS_wfi_timeout_S-00', 'InterruptsSm_wfi_timeout_S-00',
    'InterruptsS_wfi_timeout_U-00', 'InterruptsSm_wfi_timeout_U-00'],
  'vector-int-a': ['SmV_vset-00', 'SmV_vl_walk-01', 'SmV_vl_walk-02', 'SmV_vl_walk-03'],
};

function check(ok, lane) {
  if (!ok) throw Error('Incomplete or inconsistent test results in ' + lane);
}

function records(logs, lane, match) {
  check(typeof logs?.[lane] === 'string', lane);
  return logs[lane].split(/\r?\n/).filter(line => match.test(line));
}

// CI_COMPLETE runs ooo-open and ooo-alone on the full set, then the in-order
// smoke subset. Compare names across builds and count each test once.
exports.isa = function isa(logs) {
  let full, smoke;
  for (const vector of [0, 1]) {
    const lane = vector ? 'scalar-v1' : 'scalar';
    const lines = records(logs, lane, /^(?:slop-ci:|(?:PASS|SKIP) rv64|FAIL |riscv-tests rv64)/);
    for (const subset of [false, false, true]) {
      const names = new Set();
      while (lines[0]?.startsWith('PASS rv64')) {
        const row = /^PASS (rv64\w+-p-[\w-]+) \([1-9]\d* cycles\)$/.exec(lines.shift());
        check(row && !names.has(row[1]), lane);
        names.add(row[1]);
      }
      const result = /^riscv-tests rv64ui\+um\+ua\+uf\+ud\+uc\+mi\+si: (\d+)\/(\d+) PASS, 0 FAIL$/.exec(lines.shift());
      check(result && names.size > 0 && +result[1] === names.size && +result[2] === names.size, lane);
      if (subset) {
        smoke ??= names;
        check(isDeepStrictEqual(names, smoke) && [...names].every(name => full.has(name)), lane);
      } else {
        full ??= names;
        check(isDeepStrictEqual(names, full), lane);
      }
    }
    check(smoke.size < full.size && lines.length === 1 && lines[0] === 'slop-ci: PASS scalar ' + vector, lane);
  }
  return {passed: full.size, total: full.size, waived: 0};
};

function shardResult(logs, shard, vector) {
  const lane = 'act-' + shard + (vector ? '-v1' : '');
  const lines = records(logs, lane, /^(?:slop-ci:|ELFs:|ACT \(slop-core\)|FAIL[: ]|row-count mismatch)/);
  const prefix = 'slop-ci: ACT ' + shard + ' VECTOR=' + vector + ' ';
  const start = lines.shift();
  check(start?.startsWith(prefix + 'extensions='), lane);
  const extensions = start.slice((prefix + 'extensions=').length).split(',');
  const built = /^ELFs: (\d+) in third_party\/riscv-arch-test\/work\/slop-core-v([01])\/elfs\/$/.exec(lines.shift());
  check(built && +built[2] === vector && Number.isSafeInteger(+built[1]) && +built[1] > 0, lane);
  const total = +built[1];
  let failures;
  for (const bench of benches) {
    check(lines.shift() === prefix + bench, lane);
    const row = /^ACT \(slop-core\): (\d+)\/(\d+) PASS, (\d+) FAIL; rows=(\d+) unique=(\d+) elfs=(\d+); wall \d+s$/.exec(lines.shift());
    check(row && [2, 4, 5, 6].every(i => +row[i] === total) && +row[1] === total - +row[3], lane);
    const names = new Set();
    while (lines[0]?.startsWith('FAIL (waived): ')) {
      const name = lines.shift().slice('FAIL (waived): '.length);
      check(allowedWaivers[shard]?.includes(name) && !names.has(name), lane);
      names.add(name);
    }
    failures ??= names;
    check(names.size === +row[3] && isDeepStrictEqual(names, failures), lane);
  }
  check(lines.length === 1 && lines[0] === 'slop-ci: PASS act ' + vector, lane);
  return {extensions, total, failures};
}

exports.act = function act(logs) {
  const scalar = shardResult(logs, 'scalar', 0);
  const extensions = new Set();
  let total = 0, waived = 0;
  for (const shard of ['scalar', ...vectorShards]) {
    const result = shardResult(logs, shard, 1);
    if (shard === 'scalar') check(isDeepStrictEqual(result, scalar), 'act-scalar-v1');
    for (const ext of result.extensions) {
      check(/^[a-zA-Z0-9]+$/.test(ext) && !extensions.has(ext), shard);
      extensions.add(ext);
    }
    total += result.total;
    waived += result.failures.size;
    check(Number.isSafeInteger(total), shard);
  }
  return {passed: total - waived, total, waived};
};
