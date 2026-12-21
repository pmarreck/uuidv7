import { readFileSync, writeFileSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { dirname } from 'node:path'
import assert from 'node:assert/strict'
import { createEngine, inspect, comparePair } from './engine.mjs'

const [markdown, wasm, license, out, elm, cli] = process.argv.slice(2)
const read = path => readFileSync(path, 'utf8')
const source = name => read(new URL(name, import.meta.url))
const repo = 'https://github.com/pmarreck/uuidv7'
const base = 'https://pmarreck.github.io/uuidv7/'
const md = read(markdown)
const bytes = readFileSync(wasm)
const engine = await createEngine(bytes)

// @big_o {"function":"generate.section","id":"markdown","n":"Markdown bytes","work":"bytes scanned","model":"O(n)"}
function section(start, end) {
  const a = md.indexOf(start), b = md.indexOf(end, a + start.length)
  assert(a >= 0 && b > a, 'Missing README section ' + start)
  return md.slice(a,b).trim()
}
const html = input => execFileSync('pandoc', ['-f','gfm','-t','html5','--no-highlight','--wrap=none'], {input, encoding:'utf8'})
const escape = s => s.replaceAll('&','&amp;').replaceAll('<','&lt;')
// @big_o {"function":"generate.licenseText","id":"license","n":"license bytes","work":"bytes escaped","model":"O(n)"}
function licenseText(path) {
  // Preserve paragraph breaks and let the browser wrap the original prose.
  return escape(read(path).trim()).split(/\r?\n\r?\n/).map(p => '<p>' + p + '</p>').join('\n')
}
const [line,digits] = section('```console\n','\n```').split('\n').slice(1)
const r = inspect(engine, line.split(' ').at(-1))
assert.equal('$ ' + r.command, line)
assert.equal(r.digits, digits)
assert(md.includes('**' + r.utc + '**'))
const exact = inspect(engine, r.id, true)
const pair = comparePair(engine, BigInt(exact.digits), 1)
const pairRows = [pair.a, pair.b].map((row,i) => {
  const k = i ? 'b' : 'a'
  const {id, utc, counter} = row
  const n = pair.index
  return `<div class="pairRow">
<b>${k.toUpperCase()}</b>
<span class="pairId"><span id="${k}Before">${id.slice(0,n)}</span><mark id="${k}Digit">${id[n]}</mark><span id="${k}After">${id.slice(n+1)}</span></span>
<time id="${k}Time">${utc}</time>
<span>Counter <strong id="${k}Counter">${counter}</strong></span>
</div>`
}).join('\n')
const meta = {schema:1,kind:'guide',language:'en',title:'uuidv7',demo:'uuidv7_extract',sources:[repo + '/blob/yolo/README.md']}
const parts = {
  TITLE:'uuidv7 · Inspect and generate time-ordered UUIDs',
  DESC:'Paste a UUIDv7 to see its timestamp in UTC, generate an ID locally and copy the CLI command.',
  REPO:repo, URL:base+'README.html', IMAGE:base+'preview.png', ALT:'UUIDv7 timestamp highlighted and decoded to ' + r.utc,
  META:JSON.stringify(meta).replaceAll('<','\\u003c'),
  LEAD:html(md.split("\n\n")[2]),
  PRECISION:html(section('The first 48 bits','## Features').replace('](CODE_REVIEW.md)', ']('+repo+'/blob/yolo/CODE_REVIEW.md)')),
  INSTALL:html(section('## Install','### Machine-wide')),
  PERF:html(section('## Performance','## Install').replaceAll('](bench/', ']('+repo+'/blob/yolo/bench/')),
  ID:r.id, PREFIX:r.id.slice(0,13), TAIL:r.id.slice(13), UTC:r.utc, DIGITS:digits, COMMAND:r.command,
  NS:exact.digits, NSUTC:exact.utc, PAIR:pairRows,
  STYLE:source('style.css'), ICON:source('icon.svg').split('\n').slice(1,-2).join('\n'),
  GHOSTTY:read('package/dist/ghostty-web.umd.cjs'),
  ENGINE:(source('engine.mjs') + '\n' + source('cli.mjs')).replace(/^export /gm,''),
  APP:read(elm) + '\n;' + read('renderer.js') + '\n' + source('terminal.js') + '\n' + source('app.js') +
    '\nboot(' + JSON.stringify({result:r,pair}).replaceAll('<','\\u003c') +
    ',"' + bytes.toString('base64') + '","' + readFileSync(cli).toString('base64') + '")',
  LICENSE:'<h3>uuidv7</h3>' + licenseText(license) +
    '<h3>Ghostty and Ghostty Web 0.4.0</h3><p>Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors</p>' +
    licenseText('package/LICENSE') +
    '<h3>Elm packages</h3>' + licenseText(dirname(elm) + '/licenses.txt')
}
const page = source('page.html').replace(/@@([A-Z]+)@@/g, (_, key) => {
  assert(Object.hasOwn(parts,key),key)
  return parts[key]
})
assert(!page.includes('@@WASM@@'))
assert.equal(page.match(/<\/script>/gi).length, 3)
writeFileSync(out+'/README.html',page)
writeFileSync('preview.svg', `<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630">
<rect width="1200" height="630" fill="#112c3f"/>
<g font-family="DejaVu Sans Mono" font-size="44" fill="#fff">
<text x="90" y="135" fill="#86ead8">uuidv7</text>
<text x="90" y="245" font-size="58">Read the time inside a UUID.</text>
<text x="90" y="345"><tspan fill="#c8fa73">${parts.PREFIX}</tspan>${parts.TAIL}</text>
<path stroke="#c8fa73" stroke-width="7" d="M90 374H430"/>
<text x="90" y="488" fill="#86ead8">${r.utc}</text>
</g></svg>`)
