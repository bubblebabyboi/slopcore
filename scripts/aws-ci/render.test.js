'use strict';
const assert = require('node:assert/strict');
const test = require('node:test');
const {svg, html} = require('./render.js');

const repo = 'https://github.com/bubblebabyboi/slopcore';
const updated = '2026-12-30T18:15:01.100Z';
const sha = '5b2ac817'.repeat(5);
const samples = [
  ['rtl', 'RTL', 'passing', 'passing'],
  ['core', 'Core', 'running 11/17', 'running'],
  ['isa', 'riscv-tests', '123/123', 'passing'],
  ['act', 'ACT', '2720/2729 · 9 waived', 'passing'],
  ['f2', 'F2 release', 'Debian 23/23', 'passing'],
  ['license', 'Project licence', 'GPLv3', 'passing'],
].map(([id, label, value, state]) => ({id, label, value, state, sha, time: updated}));

test('badges fit their two labels and contain no remote resources', () => {
  for (const b of samples) {
    const image = svg(b);
    assert.ok(image.includes('>' + b.label + '</text>'));
    assert.ok(image.includes('>' + b.value + '</text>'));
    const widths = [...image.matchAll(/textLength="(\d+)"/g)].map(m => +m[1]);
    assert.equal(widths.length, 2);
    assert.equal(+image.match(/width="(\d+)"/)[1], widths[0] + widths[1] + 28);
    assert.match(image, /role="img" aria-label="/);
    assert.doesNotMatch(image, /<script|<image|href=|url\(/i);
  }
  const fills = ['passing', 'failing', 'running', 'unknown'].map(state =>
    svg({id: 'rtl', state}).match(/<path fill="[^"]+"[^>]+>\s*<path fill="([^"]+)"/)[1]);
  assert.equal(new Set(fills).size, 4);
});

test('six linked sections, dated evidence and expandable jobs', () => {
  const url = repo + '/blob/main/docs/evidence/README.md#results';
  const badges = samples.map(b => ({...b, links: [{title: 'Release log', url}],
    jobs: [{name: 'act-vector-int-a-v1', state: 'passing', minutes: 42.37}]}));
  badges[0].jobs.push({name: 'formal', state: 'failing', minutes: null});
  const page = html({updated, badges});
  for (const {id} of badges) {
    assert.ok(page.includes('href="#' + id + '"') && page.includes('id="' + id + '"'));
  }
  assert.equal(page.match(/<details/g).length, 6);
  assert.equal(page.match(/<details open>/g).length, 1);
  assert.ok(page.includes(repo + '/commit/' + sha));
  assert.ok(page.includes(url));
  assert.match(page, /30 · 18:15 UTC/);
  assert.match(page, /Vector integers A · vectors on/);
  assert.match(page, /42\.4 min/);
  assert.match(page, /1 failing/);
  assert.doesNotMatch(page, /<script|<img|<link |@import|url\(/i);
});

test('missing or unrecognised states never imply a successful run', () => {
  for (const state of [null, 'unknown', '__proto__']) {
    const b = {...samples[0], state, time: null, sha: null};
    assert.match(svg(b), />unknown<\/text>/);
    const page = html({updated, badges: [b]});
    assert.equal(page.match(/class="pill unknown"/g).length, 6);
    assert.doesNotMatch(page, /class="pill passing"|\/commit\/|Invalid Date/);
  }
});

test('escape both formats and allow only public repository evidence', () => {
  const bad = '\u0000<&"\'><script>alert(1)</script>';
  const b = {...samples[0], label: bad, note: bad, value: bad, sha: bad, time: bad,
    jobs: [{name: 'rtl', state: bad, minutes: bad, buildId: 'private-id', log: 'secret-log'}],
    links: [{title: bad, url: repo + '/tree/main/docs/evidence/'},
      ...['javascript:alert(1)', repo + '-fork/blob/main/test', repo + '/blob/../../../elsewhere',
        repo + '/blob/main/file?token=private-id', repo + '/tree/main/%2e%2e', repo + '/actions/runs/1',
        repo + '/blob/main/' + bad].map(url => ({url, title: 'blocked'}))]};
  for (const text of [svg(b), html({updated: bad, badges: [b]})]) {
    assert.match(text, /&lt;&amp;&quot;&#39;&gt;&lt;script&gt;/);
    assert.doesNotMatch(text, /\x00|<script>|blocked|private-id|secret-log/);
  }
});
