'use strict';

// Static responses for the public status page and its README badges.
const repo = 'https://github.com/bubblebabyboi/slopcore';
const sections = {
  rtl: ['RTL', 'RTL regression'], core: ['Core', 'Core regression'],
  isa: ['riscv-tests', 'RISC-V ISA tests'], act: ['ACT', 'Architecture tests (ACT)'],
  f2: ['F2 release', 'AWS F2 release'], license: ['Project licence', 'Project licence'],
};
const colours = {passing: '#087459', failing: '#b12943', running: '#3159bc', unknown: '#586477'};
const state = s => typeof s === 'string' && Object.hasOwn(colours, s) ? s : 'unknown';
const value = b => state(b.state) === 'unknown' ? 'unknown' : b.value || b.state;
const entities = {'&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'};
const esc = text => String(text ?? '').replace(/[^\t\n\r\x20-\uD7FF\uE000-\uFFFD\u{10000}-\u{10FFFF}]/gu, '')
  .replace(/[&<>"']/g, c => entities[c]);

// Approximate Verdana advances at 11px. textLength keeps both sides centred
// even when a README viewer substitutes a different local font.
function width(text) {
  return Math.ceil([...text].reduce((n, c) => n + (/[ ilI.,'·]/.test(c) ? 3.8 :
    /[MWmw@]/.test(c) ? 10 : /[A-Z]/.test(c) ? 7.8 : /[frt()]/.test(c) ? 4.8 : 7), 0));
}

function svg(b) {
  const label = String(b.label || sections[b.id]?.[0] || 'Slopcore');
  const result = String(value(b));
  const left = width(label) + 14, right = width(result) + 14, total = left + right;
  const title = esc(label + ' · ' + result + (result.includes(state(b.state)) ? '' : ' · ' + state(b.state)));
  const text = (x, w, str) => `<text x="${x}" y="14" textLength="${w - 14}" lengthAdjust="spacingAndGlyphs">${esc(str)}</text>`;
  return `<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label="${title}" width="${total}" height="20" viewBox="0 0 ${total} 20">
<title>${title}</title>
<path fill="#29344a" d="M3 0H${left}V20H3Q0 20 0 17V3Q0 0 3 0Z"/>
<path fill="${colours[state(b.state)]}" d="M${left} 0H${total - 3}q3 0 3 3v14q0 3-3 3H${left}Z"/>
<g fill="white" font-family="Verdana,DejaVu Sans,sans-serif" font-size="11" text-anchor="middle">${text(left / 2, left, label)}${text(left + right / 2, right, result)}</g></svg>`;
}

const names = {
  rtl: 'RTL and host tools', vector: 'Vector core', scalar: 'Out-of-order core', unit: 'Unit tests',
  reference: 'Reference core', sdk: 'SDK examples', crypto: 'Crypto library', soc: 'FPGA system',
  directed: 'Directed tests', act: 'ACT smoke', 'act-scalar': 'Scalar instructions',
  'act-vector-int-a': 'Vector integers A', 'act-vector-int-b': 'Vector integers B',
  'act-vector-fp': 'Vector floating point', 'act-vector-mem-a': 'Vector memory A',
  'act-vector-mem-b': 'Vector memory B', 'linux-default': 'Linux on the out-of-order core',
  'linux-inorder': 'Linux on the reference core', 'linux-fpga': 'Linux on the FPGA reference core',
  'linux-ooo-fpga': 'Linux on the FPGA out-of-order core', 'spike-inorder': 'Spike · reference core',
  'spike-ooo': 'Spike · out-of-order core', 'spike-fpga': 'Spike · FPGA settings',
  clean: 'Clean install', formal: 'Formal proofs', debian: 'Debian in QEMU',
  compliance: 'ACT on Sail', evidence: 'Published evidence',
};

function job({name, state: status, minutes}) {
  const lane = String(name).replace(/-v1$/, '');
  const title = Object.hasOwn(names, lane) ? names[lane] : 'Other job';
  const duration = Number.isFinite(minutes) && minutes >= 0 ? `${+minutes.toFixed(1)} min` : '—';
  return `<li><span>${title}${lane !== name ? ' · vectors on' : ''}</span>
    <span class="${state(status)}">${state(status)}</span><span>${duration}</span></li>`;
}

function time(iso) {
  if (typeof iso !== 'string' || !Number.isFinite(Date.parse(iso))) return '';
  const utc = new Date(iso).toISOString();
  return `<time datetime="${utc}">${utc.slice(0, 10)} · ${utc.slice(11, 16)} UTC</time>`;
}

// No signed links, raw build logs or off-site destinations.
function evidence({title, url}) {
  if (!title || typeof url !== 'string' || !url.startsWith(repo + '/')) return '';
  const path = url.slice(repo.length + 1).replace(/\/$/, '');
  if (!/^(blob|tree|commit|releases\/tag)\/[\w./-]+(#[\w.-]+)?$/.test(path) ||
      path.split('/').some(part => !part || part === '.' || part === '..')) return '';
  return `<a href="${esc(url)}">${esc(title)} ↗</a>`;
}

function section(b) {
  const {id, sha, links = [], jobs = []} = b;
  const commit = typeof sha === 'string' && /^[0-9a-f]{40}$/i.test(sha) ?
    `<a href="${repo}/commit/${sha}"><code>${sha.slice(0, 8)}</code></a>` : '';
  const status = state(b.state);
  const refs = links.map(evidence).filter(Boolean).join('');
  const failed = jobs.filter(j => j.state === 'failing').length;
  return `<section id="${id}">
    <div class="row"><h2>${sections[id][1]}</h2>
      <span class="pill ${status}" title="${status}"><i></i>${esc(value(b))}</span></div>
    ${b.note ? `<p>${esc(b.note)}</p>` : ''}
    <div class="meta">${commit}${time(b.time)}</div>
    ${refs ? `<div class="links">${refs}</div>` : ''}
    ${jobs.length ? `<details${failed ? ' open' : ''}><summary>${jobs.length} job${jobs.length === 1 ? '' : 's'}
      ${failed ? `<span class="failing"> · ${failed} failing</span>` : ''}</summary>
      <ul>${jobs.map(job).join('')}</ul></details>` : ''}
  </section>`;
}

const style = `
*{box-sizing:border-box}
body{margin:0;background:#f5f7fc;color:#182443;font:15px/1.55 system-ui,sans-serif}
main{max-width:1030px;margin:auto;padding:0 4% 60px}
a{color:#344ac1;text-decoration:none}
a:hover{text-decoration:underline}
a:focus-visible,summary:focus-visible{outline:3px solid #5970de;outline-offset:4px}
.row,header,nav a{display:flex;align-items:center;justify-content:space-between;gap:12px}
header{border-bottom:1px solid #dbe1ed;padding:20px 0;font-size:14px}
strong{font-size:21px;letter-spacing:-.04em;display:flex;align-items:center;gap:10px}
strong:before{content:'S';font:italic 900 23px/33px system-ui;text-align:center;width:33px;border-radius:10px;background:#283bb0;color:#c8fa84}
h1,h2,p{margin:0}
h1{font-size:clamp(27px,4vw,40px);letter-spacing:-.045em;margin:28px 0 2px}
h2{font-size:19px;line-height:1.3;letter-spacing:-.025em}
.grid{display:grid;grid-template-columns:180px minmax(0,1fr);gap:36px;margin-top:28px}
nav{position:sticky;top:24px;align-self:start}
nav a{justify-content:start;font-weight:600;color:#34405c;padding:10px;border-radius:8px}
nav a:hover{background:#e8edfb;text-decoration:none}
i{display:inline-block;flex:none;width:8px;height:8px;border-radius:50%;background:currentColor}
${Object.entries(colours).map(([k, colour]) => `.${k}{color:${colour}}`).join('')}
section{border:1px solid #dae1ee;background:#fff;border-radius:16px;padding:20px 24px;scroll-margin-top:20px;overflow-wrap:anywhere}
section+section{margin-top:16px}
section:target{border-color:#6679dd;box-shadow:0 0 0 3px #e2e8ff}
.row{flex-wrap:wrap}
.pill{display:inline-flex;align-items:center;gap:8px;background:#f1f4f9;font-weight:650;font-size:14px;padding:5px 12px;border-radius:20px}
.passing.pill{background:#e3f7f0}
.failing.pill{background:#ffedf0}
.running.pill{background:#eaf0ff}
p{color:#42516c;margin-top:12px}
.meta,.links{display:flex;gap:8px 18px;align-items:center;flex-wrap:wrap}
.meta:not(:empty),.links{margin-top:14px}
.updated,.meta,li span:last-child{color:#566583;font-size:13px;font-variant-numeric:tabular-nums}
code{background:#f0f2fa;padding:3px 6px;border-radius:5px}
.links,details{font-size:14px}
details{margin-top:16px;border-top:1px solid #e6ebf4}
summary{cursor:pointer;padding-top:14px;font-weight:600}
summary::marker{color:#5364c8}
ul{list-style:none;margin:8px 0 0;padding:0}
li{display:grid;grid-template-columns:1fr auto 70px;gap:10px;padding:8px 0}
li+li{border-top:1px solid #eff2f7}
li span:last-child{text-align:right}
@media(max-width:720px){
.grid{display:block;margin-top:18px}
nav{position:static;display:grid;grid-template-columns:1fr 1fr;margin-bottom:16px;font-size:14px}
nav a{padding:7px 4px;gap:8px}
section{padding:16px}
li{grid-template-columns:1fr auto auto;font-size:13px}
}`;

function html(report) {
  const badges = Object.keys(sections).map(id => report.badges.find(b => b.id === id) || {id});
  const updated = time(report.updated);
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>Slopcore · Verification status</title><style>${style}</style></head>
<body><main>
<header><strong>Slopcore</strong><a href="${repo}">GitHub ↗</a></header>
<h1>Verification status</h1><div class="updated">${updated ? 'Updated ' + updated : 'Update time unknown'}</div>
<div class="grid"><nav aria-label="Results">${badges.map(b =>
    `<a href="#${b.id}"><i class="${state(b.state)}"></i>${esc(b.label || sections[b.id][0])}</a>`).join('')}</nav>
<div>${badges.map(section).join('')}</div></div></main></body></html>`;
}

module.exports = {svg, html};
