const byId = id => document.getElementById(id)
const sample = byId('uuid').textContent
const input = byId('input'), ns = byId('ns'), status = byId('status')
const error = byId('error')
let showTerminal

// @big_o {"function":"app.browserTime","id":"clock","n":"previous reads","work":"clock reads","model":"O(1)"}
function browserTime(random) {
  let time
  try { time = globalThis.Temporal?.Now?.instant()?.epochNanoseconds } catch {}
  const temporal = typeof time === 'bigint'
  if (!temporal) time = BigInt(Date.now()) * 1000000n
  const source = temporal ? 'Temporal' : 'Date.now()'
  // Alignment describes this reading, not the precision of the clock.
  const step = time % 1000000n === 0n ? 1000000n : time % 1000n === 0n ? 1000n : 1n
  if (step === 1n) return {time, note:'Temporal supplied all nine digits. The browser may still round its clock.'}
  const digits = step === 1000000n ? 6 : 3
  return {
    time:time + random % step,
    note:source + ' returned whole ' + (digits === 6 ? 'milliseconds' : 'microseconds') +
      '. The last ' + digits + ' digits were randomized for demonstration only.'
  }
}

function comparison(engine, start) {
  const slider = byId('gap')
  function update(gap) {
    const {a, b, index} = comparePair(engine, start, gap)
    for (const [key, row] of [['a',a], ['b',b]]) {
      byId(key+'Before').textContent = row.id.slice(0,index)
      byId(key+'Digit').textContent = row.id[index]
      byId(key+'After').textContent = row.id.slice(index+1)
      byId(key+'Time').textContent = row.utc
      byId(key+'Counter').textContent = row.counter
    }
    slider.value = String(gap)
    byId('gapValue').textContent = '+' + gap + ' ns'
    byId('sameMs').ariaPressed = String(gap > 0)
    byId('sameNs').ariaPressed = String(gap === 0)
    byId('later').hidden = gap === 0
    byId('tied').hidden = gap > 0
  }
  slider.oninput = () => update(Number(slider.value))
  byId('sameMs').onclick = () => update(1)
  byId('sameNs').onclick = () => update(0)
  byId('pairControls').disabled = false
  return update
}

// @big_o {"function":"app.drawFields","id":"uuid_fields","n":"previous IDs","work":"DOM writes","model":"O(1)"}
function drawFields({id, digits}, nano) {
  byId('face').dataset.precision = nano ? 'ns' : 'ms'
  byId('prefix').textContent = id.slice(0,13)
  const tail = byId('tail')
  if (!nano) {
    tail.textContent = id.slice(13)
    return
  }
  function highlight(text, part = 'full') {
    const span = document.createElement('span')
    span.className = part
    span.textContent = text
    return span
  }
  // The first 12 bits follow the version. The next 8 skip the variant,
  // sharing one hex digit with it and another with the counter.
  tail.replaceChildren(id.slice(13,15), highlight(id.slice(15,18)), '-',
    highlight(id[19], 'right'), highlight(id[20]), highlight(id[21], 'left'), id.slice(22))
  byId('fraction').textContent = String(Number(digits.slice(-6)))
}

async function boot() {
  const bytes = Uint8Array.from(atob('@@WASM@@'), c => c.charCodeAt(0))
  const engine = await createEngine(bytes)
  const updatePair = comparison(await createEngine(bytes), BigInt(engine.extract(sample, true)))
  let generated, clockNote, lastTime, sourceNote
  function display(id, nano) {
    try {
      const r = inspect(engine, id, nano)
      ns.checked = nano
      input.value = r.id
      drawFields(r, nano)
      byId('utc').textContent = r.utc
      byId('digits').textContent = r.digits
      byId('unit').textContent = nano ? 'nanoseconds' : 'milliseconds'
      byId('command').textContent = r.command
      byId('clock').textContent = r.id === generated ? clockNote : ''
      byId('copy').textContent = 'Copy command'
      error.textContent = ''
      showTerminal?.(r.command, r.digits)
    } catch (e) {
      ns.checked = byId('unit').textContent === 'nanoseconds'
      error.textContent = e.message + ' The last result is still shown.'
      showTerminal?.('', e.message)
    }
  }
  function generate() {
    let entropy
    try {
      entropy = crypto.getRandomValues(new BigUint64Array(2))
    } catch {
      error.textContent = 'Browser randomness unavailable. You can still inspect an ID.'
      return
    }
    try {
      const [seed, random] = entropy
      const {time, note} = browserTime(random)
      generated = engine.next(time, seed)
      const encoded = engine.extract(generated, true)
      if (encoded !== lastTime) sourceNote = note
      clockNote = (encoded === lastTime ? 'The generator kept the previous time and incremented the counter. ' : '') +
        sourceNote + ' Encoded offset: ' + Number(encoded.slice(-6)) + ' ns into the millisecond.'
      lastTime = encoded
      display(generated, ns.checked)
    } catch (e) {
      error.textContent = 'Could not generate an ID. ' + e.message
    }
  }
  byId('inspect').onsubmit = event => {
    event.preventDefault()
    display(input.value.trim(), ns.checked)
  }
  ns.onchange = () => display(input.value.trim(), ns.checked)
  byId('generate').onclick = generate
  byId('reset').onclick = () => {
    engine.reset()
    generated = clockNote = lastTime = sourceNote = undefined
    updatePair(1)
    display(sample, false)
  }
  updatePair(1)
  byId('copy').onclick = async event => {
    const button = event.currentTarget
    try {
      await navigator.clipboard.writeText(byId('command').textContent)
      button.textContent = 'Copied'
    } catch {
      const range = document.createRange()
      range.selectNodeContents(byId('command'))
      getSelection().removeAllRanges()
      getSelection().addRange(range)
      button.textContent = 'Selection ready'
    }
  }
  display(sample, false)
  byId('controls').disabled = false
  status.textContent = 'Local WASM'
  try {
    showTerminal = await attachTerminal(byId('tty'), value => {
      if (value === 'new') generate()
      else display(value.trim(), ns.checked)
    })
    showTerminal(byId('command').textContent, byId('digits').textContent)
  } catch {
    byId('terminal').hidden = true
    status.textContent = 'Local WASM · form only'
  }
}
boot().catch(() => { status.textContent = 'Static example · WebAssembly unavailable' })
