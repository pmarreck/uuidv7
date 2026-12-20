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

// One instance holds the tab counter. A separate instance replays time ties.
function connectCore(engine, pairs, start) {
  return ({tag,seq,nano,id,gap}) => {
    if (!Number.isSafeInteger(seq) || seq < 0) throw Error('Invalid request number.')
    switch (tag) {
      case 'reset':
        engine.reset()
        return
      case 'compare':
        if (!Number.isInteger(gap) || gap < 0 || gap > 1000) throw Error('Invalid delay.')
        return {tag:'compared',seq,pair:comparePair(pairs,start,gap)}
      case 'inspect':
        if (typeof nano !== 'boolean' || typeof id !== 'string') throw Error('Invalid inspection.')
        return {tag:'inspected',seq,result:inspect(engine,id,nano)}
      case 'generate': {
        if (typeof nano !== 'boolean') throw Error('Invalid precision.')
        let entropy
        try { entropy = crypto.getRandomValues(new BigUint64Array(2)) }
        catch { throw Error('Browser randomness unavailable. You can still inspect an ID.') }
        const {time,note} = browserTime(entropy[1])
        const uuid = engine.next(time,entropy[0])
        return {tag:'generated',seq,time:engine.extract(uuid,true),source:note,result:inspect(engine,uuid,nano)}
      }
      default:
        throw Error('Unknown UUID operation.')
    }
  }
}

async function copyCommand(text) {
  try {
    await navigator.clipboard.writeText(text)
    return 'Copied'
  } catch {
    const range = document.createRange()
    range.selectNodeContents(document.getElementById('command'))
    getSelection().removeAllRanges()
    getSelection().addRange(range)
    return 'Selection ready'
  }
}

async function boot(flags, wasm) {
  const app = Elm.Main.init({node:document.getElementById('demo'),flags})
  const send = app.ports.response.send
  let core, terminal
  async function handle(message) {
    const {tag,seq} = message
    try {
      switch (tag) {
        case 'mount':
          try {
            // Elm makes the terminal visible on the next paint.
            await new Promise(resolve=>requestAnimationFrame(resolve))
            terminal = await attachTerminal(document.getElementById('tty'),send,message)
          } catch { send({tag:'formOnly'}) }
          break
        case 'edit':
        case 'print':
          terminal?.render(message)
          break
        case 'copy':
          send({tag:'copied',seq,message:await copyCommand(message.text)})
          break
        default: {
          const reply = core(message)
          if (reply) send(reply)
        }
      }
    } catch (error) {
      send({tag:'failed',seq,message:error.message})
    }
  }
  app.ports.request.subscribe(handle)
  try {
    const bytes = Uint8Array.from(atob(wasm), c => c.charCodeAt(0))
    const engine = await createEngine(bytes)
    core = connectCore(engine,await createEngine(bytes),BigInt(engine.extract(flags.result.id,true)))
    send({tag:'ready'})
  } catch {
    send({tag:'offline',message:'Static example'})
  }
  window.addEventListener('pagehide',event=>{
    if (!event.persisted) {
      app.ports.request.unsubscribe(handle)
      terminal?.dispose()
    }
  })
}
