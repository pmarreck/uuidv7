import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { createEngine, inspect, parse } from './engine.mjs'

const wasm = readFileSync(process.argv[2])
const engine = await createEngine(wasm)
const sample = '018bcfe5-687b-76f8-954d-0b2ef7e55687'
const ms = '1700000000123'
const ns = ms + '456789'
assert.equal(inspect(engine, sample).utc, '2023-11-14T22:13:20.123Z')
assert.equal(inspect(engine, sample, true).utc, '2023-11-14T22:13:20.123456789Z')
assert.equal(parse(sample.toUpperCase().replaceAll('-', '')), sample)
for (const bad of ['', 'hello', sample.slice(1), sample + '0', sample.replace('76f8','46f8'),
  sample.replace('954d','f54d'), sample.replace('687b-', '-687b')]) assert.throws(() => parse(bad))
const max = 'ffffffff-ffff-7fff-bfff-ffffffffffff'
assert.equal(inspect(engine, max).digits, '281474976710655')
assert.throws(() => inspect(engine, max, true), /fraction/)
for (const [flag, digits] of [['ms', ms], ['ns', ns]]) {
  const args = ['--extract-timestamp-' + flag, sample]
  assert.equal(execFileSync(process.argv[3], args.concat('--mute-warning'), {encoding:'utf8'}).trim(), digits)
  assert.equal(inspect(engine, sample, flag === 'ns').command, 'uuidv7 ' + args.join(' '))
}
const zero = '00000000-0000-7000-8000-000000000000'
assert.equal(engine.next(0n, 0n), zero)
const first = engine.next(BigInt(ns), 0n)
const second = engine.next(BigInt(ns), 1n)
const third = engine.next(0n, 0n)
assert(first < second && second < third)
assert.equal(inspect(engine, third, true).digits, ns)
engine.reset()
assert.equal(engine.next(0n, 0n), zero)
console.log('README: native extraction, WASM layout, ordering and reset passed')

// The pinned Ghostty calls focus() from open(), including on phones. Exercise
// the adapter without requiring a graphical environment in the Nix sandbox.
const {runInNewContext} = await import('node:vm')
// Drive the actual checkbox handler. Checking just the extracted timestamp
// missed a stale diagram when switching precision.
const elements = new Map()
const element = () => ({
  textContent:'', dataset:{},
  replaceChildren(...parts) {
    this.parts = parts
    this.textContent = parts.map(p => p.textContent ?? p).join('')
  }
})
const get = id => {
  if (!elements.has(id)) elements.set(id, element())
  return elements.get(id)
}
get('uuid').textContent = sample
const app = readFileSync(new URL('./app.js', import.meta.url), 'utf8')
await runInNewContext(app, {
  document:{getElementById:get, createElement:element},
  createEngine:async () => engine, inspect, atob:() => '',
  Date:{now:() => Number(ms)}, crypto:{getRandomValues:buffer => buffer.fill(0n)}
})
assert.equal(get('digits').textContent, ms)
get('ns').checked = true
get('ns').onchange()
assert.equal(get('digits').textContent, ns)
assert.equal(get('face').dataset.precision, 'ns')
assert.equal(get('fraction').textContent, '456789')
assert.equal(get('prefix').textContent + get('tail').textContent, sample)
assert.deepEqual(Array.from(get('tail').parts, p => p.textContent ?? p),
  ['-7','6f8','-','9','5','4','d-0b2ef7e55687'])
assert.deepEqual(Array.from(get('tail').parts, p => p.className).filter(Boolean),
  ['full','right','full','left'])
get('generate').onclick()
assert.equal(get('ns').checked, true)
assert.equal(get('digits').textContent, ms + '000000')
assert.equal(get('fraction').textContent, '0')
get('reset').onclick()
assert.equal(get('face').dataset.precision, 'ms')
assert.equal(get('tail').textContent, sample.slice(13))
assert.equal(get('ns').checked, false)

const terminal = readFileSync(new URL('./terminal.js', import.meta.url), 'utf8')
for (const [desktop, hash, editing, expected] of [
  [false, '', false, 0], [true, '', false, 1],
  [true, '#install', false, 0], [true, '', true, 0]
]) {
  let focusCount = 0
  const host = {parentElement:{}, clientWidth:600, focus(){ focusCount++ }}
  class Terminal {
    open(){ this.focus() }
    focus(){ throw Error('Ghostty attempted automatic focus') }
    resize(){}
    onData(){}
  }
  const body = {}
  await runInNewContext(terminal + '\nattachTerminal(host, () => {})', {
    GhosttyWeb:{Terminal, init(){}}, ResizeObserver:class { observe(){} },
    document:{body, activeElement: editing ? {} : body}, location:{hash}, scrollY:0,
    matchMedia:() => ({matches:desktop}), host
  })
  assert.equal(focusCount, expected)
}
