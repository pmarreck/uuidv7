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

function connectCore(engine, pairs, start, cli) {
  return ({tag,seq,nano,id,gap,args}) => {
    if (!Number.isSafeInteger(seq) || seq < 0) throw Error('Invalid request number.')
    switch (tag) {
      case 'reset':
        cli.reset()
        return
      case 'compare':
        if (!Number.isInteger(gap) || gap < 0 || gap > 1000) throw Error('Invalid delay.')
        return {tag:'compared',seq,pair:comparePair(pairs,start,gap)}
      case 'inspect':
        if (typeof nano !== 'boolean' || typeof id !== 'string') throw Error('Invalid inspection.')
        return {tag:'inspected',seq,result:inspect(engine,id,nano)}
      case 'execute': {
        if (typeof nano !== 'boolean') throw Error('Invalid precision.')
        let source = 'The command supplied an explicit Unix timestamp.'
        const random = buffer => {
          try { return crypto.getRandomValues(buffer) }
          catch { throw Error('Browser randomness unavailable. You can still inspect an ID.') }
        }
        const clock = () => {
          const reading = browserTime(random(new BigUint64Array(1))[0])
          source = reading.note
          return reading.time
        }
        const {status,stdout,stderr,generated,inspected} = cli.run(args,clock,random)
        // Preserve C's diagnostics in plain text, including the -ns warning.
        const output = (stderr+stdout).replace(/\x1b\[[0-9;]*m/g,'')
        let observation = null
        if (generated) {
          const result = inspect(engine,stdout.trim(),nano)
          observation = {result,nano,time:engine.extract(result.id,true),source}
        } else if (inspected) {
          // The CLI accepts some inputs outside the visualizer's layout.
          // Keep its successful output even when we cannot draw that ID.
          try {
            const result = inspect(engine,inspected.id,inspected.nano)
            observation = {result,nano:inspected.nano,time:null,source:''}
          } catch {}
        }
        return {tag:'executed',seq,status,output,observation}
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

async function boot(flags, wasm, command) {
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
    const decode = encoded => Uint8Array.from(atob(encoded), c => c.charCodeAt(0))
    const bytes = decode(wasm)
    const engine = await createEngine(bytes)
    core = connectCore(engine,await createEngine(bytes),BigInt(engine.extract(flags.result.id,true)),await createCli(decode(command)))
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
