import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { createEngine, inspect, parse, comparePair } from './engine.mjs'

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

const {runInNewContext} = await import('node:vm')
const pairEngine = await createEngine(wasm)
for (const gap of [0,1,255,256,1000]) {
  const {a,b,index} = comparePair(pairEngine,BigInt(ns),gap)
  assert.equal(a.counter,'41')
  assert.equal(b.counter,gap ? '7' : '42')
  assert.equal(a.id.slice(0,13), b.id.slice(0,13))
  assert.equal(a.id.slice(0,index),b.id.slice(0,index))
  assert(a.id[index] < b.id[index])
  assert.equal(engine.extract(a.id,true),ns)
  assert.equal(BigInt(engine.extract(b.id,true)),BigInt(ns)+BigInt(gap))
}
assert.throws(() => comparePair(pairEngine,BigInt(ns),1000000), /same millisecond/)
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
const engines = [engine, pairEngine]
const context = {
  document:{getElementById:get, createElement:element},
  createEngine:async () => engines.shift(),
  inspect, comparePair, atob:() => '',
  Temporal:undefined, Date:{now:() => Number(ms)}, crypto:{getRandomValues:buffer => buffer.fill(1234567n)}
}
await runInNewContext(app, context)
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
assert.equal(get('digits').textContent, ms + '234567')
assert.equal(get('fraction').textContent, '234567')
assert.match(get('clock').textContent, /randomized/i)
const firstId = get('input').value
get('sameNs').onclick()
assert.equal(get('aTime').textContent, get('bTime').textContent)
assert.equal(get('bCounter').textContent,'42')
assert.equal(get('tied').hidden,false)
get('generate').onclick()
assert(firstId < get('input').value)
assert.match(get('clock').textContent,/incremented/)
get('sameMs').onclick()
assert.equal(get('bCounter').textContent,'7')
assert(get('aTime').textContent < get('bTime').textContent)
get('gap').value = '512'
get('gap').oninput()
assert.equal(get('gapValue').textContent,'+512 ns')
get('reset').onclick()
assert.equal(get('clock').textContent,'')
assert.equal(get('gap').value,'1')
assert.equal(get('face').dataset.precision, 'ms')
assert.equal(get('tail').textContent, sample.slice(13))
assert.equal(get('ns').checked, false)

for (const [fraction, expected, label] of [
  [0n, '234567', /6 digits were randomized/],
  [456000n, '456567', /3 digits were randomized/],
  [456789n, '456789', /supplied all nine digits/]
]) {
  context.Temporal = {Now:{instant:() => ({epochNanoseconds:BigInt(ms)*1000000n + fraction})}}
  get('generate').onclick()
  assert.equal(engine.extract(get('input').value,true),ms+expected)
  assert.match(get('clock').textContent,label)
  get('reset').onclick()
}
context.Temporal = {Now:{instant:() => {throw Error('Unavailable')}}}
get('generate').onclick()
assert.match(get('clock').textContent,/Date.now/)

// Only Ghostty should paint a caret in the editable prompt.
const css = readFileSync(new URL('./style.css', import.meta.url), 'utf8')
assert.match(css, /#tty\s*\{[^{}]*position:\s*relative\b/, 'Keep keyboard focus at the prompt during a drag')
const hiddenCarets = css.match(/([^{}]+)\{[^{}]*caret-color:\s*transparent\b/)
assert.deepEqual(hiddenCarets?.[1].trim().split(/\s*,\s*/).sort(),
  ['#tty', '#tty [contenteditable]', '#tty textarea'])

// Ghostty calls focus() from open(), including on phones.
const terminal = readFileSync(new URL('./terminal.js', import.meta.url), 'utf8')
for (const [desktop, hash, editing, expected] of [
  [false, '', false, 0], [true, '', false, 1],
  [true, '#install', false, 0], [true, '', true, 0]
]) {
  let focusCount = 0, within = false, active = true, options
  const window = new EventTarget()
  const host = Object.assign(new EventTarget(), {
    parentElement:{}, clientWidth:600,
    matches(selector){ assert.equal(selector, ':focus-within'); return within },
    focus(){ focusCount++; within = true; this.dispatchEvent(new Event('focusin')) }
  })
  class Terminal {
    constructor(config){ options = this.options = config }
    open(){ this.focus() }
    focus(){ throw Error('Ghostty attempted automatic focus') }
    resize(){}
    onData(){}
  }
  const body = {}
  await runInNewContext(terminal + '\nattachTerminal(host, () => {})', {
    GhosttyWeb:{Terminal, init(){}}, ResizeObserver:class { observe(){} },
    window, document:{body, activeElement: editing ? {} : body, hasFocus:() => active},
    location:{hash}, scrollY:0,
    matchMedia:() => ({matches:desktop}), host
  })
  assert.equal(focusCount, expected)
  assert.equal(options.cursorBlink, Boolean(expected))
  host.focus()
  assert.equal(options.cursorBlink, true)
  active = false
  window.dispatchEvent(new Event('blur'))
  assert.equal(options.cursorBlink, false)
  active = true
  window.dispatchEvent(new Event('focus'))
  assert.equal(options.cursorBlink, true)
  within = false
  host.dispatchEvent(new Event('focusout'))
  assert.equal(options.cursorBlink, false)
  window.dispatchEvent(new Event('focus'))
  assert.equal(options.cursorBlink, false)
}
