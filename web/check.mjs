import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync } from 'node:fs'
import { execFileSync, spawnSync } from 'node:child_process'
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
const {createCli} = await import('./cli.mjs')
const cli = await createCli(readFileSync(process.argv[4]))
const stateDir = mkdtempSync(process.cwd()+'/result-cli-')
for (const args of [
  ['--help'], ['-h'], ['--about','0','-h'], ['--test'], ['--help','--bogus'],
  ['--daemon','bad'], ['--','-'], ['9223372036854775808'],
  ['--extract-timestamp',sample.toUpperCase().replaceAll('-','')],
  ['--extract-timestamp-ns',sample], ['--extract-timestamp-ns','--mute-warning',sample],
  ['--extract-timestamp-ms','bad'], ['--extract-timestamp-ms',sample,'extra'],
  ['--hyphens','0'], ['-','1','--','2'], ['9223372036854775807']
]) {
  const native = spawnSync(process.argv[3],args,{
    encoding:'utf8',env:{UUIDV7_STATE_DIR:stateDir,UUIDV7_NO_DAEMON:'1'}
  })
  const {stdout,stderr,status} = cli.run(args)
  assert.equal(status,native.status,args.join(' '))
  assert.equal(stderr,native.stderr,args.join(' '))
  if (['0','2','9223372036854775807'].includes(args.at(-1))) {
    // Independently seeded counters differ. Compare encoding and exact time.
    assert.equal(status,0)
    assert.equal(stdout.length,native.stdout.length)
    assert.equal(engine.extract(stdout.trim(),true),args.at(-1))
    assert.equal(engine.extract(native.stdout.trim(),true),args.at(-1))
  } else assert.equal(stdout,native.stdout,args.join(' '))
}
assert.match(cli.run(['-a']).stdout,/\(wasm32-wasi\)/)
for (const args of [['--daemon'],['--daemon','--service'],['--api','h'],['--socket-api','h'],['--raw','h']]) {
  const result = cli.run(args)
  assert.equal(result.status,1)
  assert.match(result.stderr,/native/)
}
console.log('README: C CLI stdout, stderr and exit codes match native')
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
// Exercise the same WASM requests Elm uses, with a controlled browser clock.
const app = readFileSync(new URL('./app.js', import.meta.url), 'utf8')
const context = {
  inspect,comparePair,engine,pairEngine,cli,Temporal:undefined,
  Date:{now:()=>Number(ms)}, crypto:{getRandomValues:buffer=>buffer.fill(buffer.BYTES_PER_ELEMENT===8?1234567n:0)}
}
const call = runInNewContext(app.slice(0,app.indexOf('async function boot')) +
  '\nconnectCore(engine,pairEngine,' + ns + 'n,cli)',context)
const execute = args => call({tag:'execute',seq:1,nano:true,args})
const generate = () => execute(['--hyphen']).observation
const reset = () => call({tag:'reset',seq:2})
reset()
assert.equal(execute(['-','0']).output,zero+'\n')
assert.equal(execute(['0']).output,'00000000000070008000000000000001\n')
assert.equal(execute(['--test']).status,0)
assert.equal(execute(['0']).output,'00000000000070008000000000000002\n')
reset()
assert.equal(execute(['--hyphens','0']).output,zero+'\n')
const extraction = execute(['--extract-timestamp-ns',sample])
assert.match(extraction.output,/WARNING/)
assert.equal(extraction.observation.result.digits,ns)
assert.equal(execute(['--extract-timestamp-ns',sample,'--mute-warning']).output,ns+'\n')
reset()
const result = call({tag:'inspect',seq:0,id:sample,nano:true}).result
assert.equal(result.digits,ns)
assert.equal(result.command,'uuidv7 --extract-timestamp-ns '+sample)
const generated = generate()
assert.match(generated.source,/randomized/)
assert.equal(generated.time,ms+'234567')
const tie = call({tag:'compare',seq:3,gap:0}).pair
assert.equal(tie.a.utc,tie.b.utc)
assert.equal(tie.b.counter,'42')
const next = generate()
assert(next.result.id > generated.result.id)
assert.equal(next.time,generated.time)
assert.equal(call({tag:'compare',seq:4,gap:512}).pair.b.counter,'7')
assert.throws(()=>call({tag:'compare',seq:5,gap:-1}))
assert.throws(()=>call({tag:'inspect',seq:6,id:sample,nano:1}))
assert.throws(()=>call({tag:'unknown',seq:7}))
for (const [fraction, expected, label] of [
  [0n, '234567', /6 digits were randomized/],
  [456000n, '456567', /3 digits were randomized/],
  [456789n, '456789', /supplied all nine digits/]
]) {
  reset()
  context.Temporal = {Now:{instant:() => ({epochNanoseconds:BigInt(ms)*1000000n + fraction})}}
  const value = generate()
  assert.equal(value.result.digits,ms+expected)
  assert.match(value.source,label)
}
context.Temporal = {Now:{instant:() => {throw Error('Unavailable')}}}
assert.match(generate().source,/Date.now/)
const novel = '00000000-0001-7000-8000-000000000003'
assert.equal(call({tag:'inspect',seq:8,id:novel,nano:false}).result.digits,
  execFileSync(process.argv[3],['--extract-timestamp-ms',novel],{encoding:'utf8'}).trim())

// Only Ghostty should paint a caret in the editable prompt.
const css = readFileSync(new URL('./style.css', import.meta.url), 'utf8')
assert.match(css, /#tty\s*\{[^{}]*position:\s*relative\b/, 'Keep keyboard focus at the prompt during a drag')
const hiddenCarets = css.match(/([^{}]+)\{[^{}]*caret-color:\s*transparent\b/)
assert.deepEqual(hiddenCarets?.[1].trim().split(/\s*,\s*/).sort(),
  ['#tty', '#tty [contenteditable]', '#tty textarea'])

// Simulate the renderer's actual cursor pass with a controlled clock.
const terminal = readFileSync('renderer.js','utf8') + '\n' + readFileSync(new URL('./terminal.js', import.meta.url), 'utf8')
for (const [desktop, hash, editing, expected] of [
  [false, '', false, 0], [true, '', false, 1],
  [true, '#install', false, 0], [true, '', true, 0]
]) {
  let focusCount = 0, within = false, active = true, now = 0, instance, strength
  const window = new EventTarget()
  const host = Object.assign(new EventTarget(), {
    clientWidth:600,style:{},contains(){return within},
    getAttribute(){return null},setAttribute(){},removeAttribute(){},
    querySelector(){return null},querySelectorAll(){return []},replaceChildren(){},
    focus(){ focusCount++; within = true; this.dispatchEvent(new Event('focusin')) }
  })
  class Terminal {
    constructor(config){
      instance = this
      this.options = config
      this.rows = config.rows
      assert.equal(config.cursorBlink,false)
      assert.equal(config.cursorStyle,'block')
      this.renderer = {
        metrics:{width:9,height:16},devicePixelRatio:1,currentBuffer:{getLine:()=>[]},
        getMetrics(){return this.metrics},render(){},renderCellText(){},renderCursor(){},
        setCursorBlink(blink){assert.equal(blink,false)},isInSelection(){return false},
        ctx:{save(){},restore(){},drawImage(){strength=this.globalAlpha}}
      }
    }
    open(){ this.focus() }
    focus(){ throw Error('Ghostty attempted automatic focus') }
    resize(cols,rows){ Object.assign(this,{cols,rows}) }
    write(value){ this.last = value }
    onData(){return {dispose(){}}}
    dispose(){}
  }
  const body = {}
  const document = Object.assign(new EventTarget(),{body,activeElement:editing?{}:body,hasFocus:()=>active})
  document.createElement = () => ({getContext:()=>({resetTransform(){},clearRect(){},setTransform(){}})})
  const motion = Object.assign(new EventTarget(),{matches:false})
  const client = await runInNewContext(terminal + '\nattachTerminal(host,()=>{},{command:"test",output:"1"})',{
    GhosttyWeb:{Terminal,init(){}},ResizeObserver:class {observe(){} disconnect(){}},
    window,document,location:{hash},scrollY:0,AbortController,performance:{now:()=>now},
    getComputedStyle:()=>({position:'relative'}),
    matchMedia:q=>q.includes('reduce')?motion:{matches:desktop},host
  })
  let column = 5
  const frame = time => {
    now = time
    strength = 0
    instance.renderer.renderCursor(column,2)
    return strength
  }
  assert.equal(focusCount,expected)
  assert.equal(frame(0),1)
  assert.equal(frame(500),expected?0:1)
  within = false
  host.dispatchEvent(new Event('focusout'))
  host.focus()
  assert.deepEqual([500,750,1000,1250,1500,2000].map(frame),[1,0.5,0,0.5,1,0])
  active = false
  window.dispatchEvent(new Event('blur'))
  assert.equal(frame(2500),1)
  active = true
  window.dispatchEvent(new Event('focus'))
  assert.equal(frame(2500),1)
  assert.equal(frame(3000),0)
  client.render({text:'nw',cursor:1})
  assert.match(instance.last,/\x1b\[3;7H$/)
  column = 6
  assert.equal(frame(3000),1)
  document.hidden = true
  document.dispatchEvent(new Event('visibilitychange'))
  assert.equal(frame(3500),1)
  document.hidden = false
  document.dispatchEvent(new Event('visibilitychange'))
  motion.matches = true
  motion.dispatchEvent(new Event('change'))
  assert.equal(frame(4000),1)
  motion.matches = false
  motion.dispatchEvent(new Event('change'))
  assert.equal(frame(4500),0)
  within = false
  host.dispatchEvent(new Event('focusout'))
  window.dispatchEvent(new Event('focus'))
  assert.equal(frame(5000),1)
  client.dispose()
}
