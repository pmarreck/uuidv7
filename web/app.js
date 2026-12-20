const byId = id => document.getElementById(id)
const sample = byId('uuid').textContent
const input = byId('input'), ns = byId('ns'), status = byId('status')
const error = byId('error')
let showTerminal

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
  const engine = await createEngine(Uint8Array.from(atob('@@WASM@@'), c => c.charCodeAt(0)))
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
    try {
      const seed = crypto.getRandomValues(new BigUint64Array(1))[0]
      display(engine.next(BigInt(Date.now()) * 1000000n, seed), ns.checked)
    } catch {
      error.textContent = 'Browser randomness unavailable. You can still inspect an ID.'
    }
  }
  byId('inspect').onsubmit = event => {
    event.preventDefault()
    display(input.value.trim(), ns.checked)
  }
  ns.onchange = () => display(input.value.trim(), ns.checked)
  byId('generate').onclick = generate
  byId('reset').onclick = () => { engine.reset(); display(sample, false) }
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
