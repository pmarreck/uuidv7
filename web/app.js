const byId = id => document.getElementById(id)
const sample = byId('uuid').textContent
const input = byId('input'), ns = byId('ns'), status = byId('status')
const error = byId('error')
let current = sample, showTerminal

async function boot() {
  const engine = await createEngine(Uint8Array.from(atob('@@WASM@@'), c => c.charCodeAt(0)))
  function display(id, nano) {
    try {
      const r = inspect(engine, id, nano)
      current = r.id
      ns.checked = nano
      input.value = current
      byId('prefix').textContent = current.slice(0,13)
      byId('tail').textContent = current.slice(13)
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
      display(engine.next(BigInt(Date.now()) * 1000000n, seed), false)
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
      else display(value.trim(), false)
    })
    showTerminal(byId('command').textContent, byId('digits').textContent)
  } catch {
    byId('terminal').hidden = true
    status.textContent = 'Local WASM · form only'
  }
}
boot().catch(() => { status.textContent = 'Static example · WebAssembly unavailable' })
