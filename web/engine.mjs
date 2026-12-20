// @big_o {"function":"engine.parse","id":"uuid","n":"input characters","work":"characters read","model":"O(1)","basis":"36 character limit before parsing"}
export function parse(input) {
  if (input.length === 32) input = input.replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, '$1-$2-$3-$4-$5')
  if (input.length !== 36 || !/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(input))
    throw Error('Enter a UUIDv7 with 32 hex digits, optionally grouped 8-4-4-4-12. Check the version and variant.')
  return input.toLowerCase()
}

// @big_o {"function":"engine.createEngine","id":"load","n":"module bytes","work":"bytes loaded","model":"O(n)"}
export async function createEngine(bytes) {
  const {instance} = await WebAssembly.instantiate(bytes, {})
  const core = instance.exports
  // A fresh page beyond the module's data and stack. wasm32 usize is four bytes.
  const base = core.memory.grow(1) * 65536
  const ram = new Uint8Array(core.memory.buffer)
  const view = new DataView(ram.buffer)
  const state = base, input = base + 32, output = base + 80, length = base + 128
  const encoder = new TextEncoder(), decoder = new TextDecoder()
  let prior = 0
  function check(code) {
    if (code !== 0) throw Error('The UUID core rejected the request.')
  }
  const read = () => decoder.decode(ram.subarray(output, output + view.getUint32(length, true)))
  return {
    extract(id, ns) {
      ram.set(encoder.encode(parse(id)), input)
      check(core.uuidv7_extract(input, 36, Number(ns), output, 40, length))
      return read()
    },
    next(time, seed) {
      check(core.uuidv7_advance(prior, time, 0, seed, state, state + 16, state + 17))
      prior = state
      check(core.uuidv7_encode(view.getBigInt64(state, true), view.getBigUint64(state + 8, true), input, 16))
      check(core.uuidv7_format(input, 16, 1, output, 36, length))
      return read()
    },
    reset() {
      prior = 0
      ram.fill(0, base, length + 4)
    }
  }
}

// @big_o {"function":"engine.inspect","id":"extract","n":"UUIDs previously inspected","work":"core calls","model":"O(1)"}
export function inspect(engine, text, ns = false) {
  const id = parse(text)
  const ms = engine.extract(id, false)
  const digits = ns ? engine.extract(id, true) : ms
  const fraction = BigInt(digits) - BigInt(ms) * 1000000n
  if (ns && fraction >= 1000000n) throw Error('The fraction is outside the project layout. Use milliseconds.')
  const suffix = ns ? fraction.toString().padStart(6, '0') : ''
  const utc = new Date(Number(ms)).toISOString().replace('Z', suffix + 'Z')
  return {id, digits, utc, command: 'uuidv7 --extract-timestamp-' + (ns ? 'ns ' : 'ms ') + id}
}

// @big_o {"function":"engine.comparePair","id":"two_ticks","n":"gap in nanoseconds","work":"WASM allocations","model":"O(1)"}
// The comparison owns a separate engine. Each run starts from the same
// clock reading and seeds so changing only the gap explains the difference.
export function comparePair(engine, start, gap) {
  const end = start + BigInt(gap)
  if (end < start || end / 1000000n !== start / 1000000n)
    throw Error('Choose two readings in the same millisecond.')
  engine.reset()
  function row(time, seed) {
    const id = engine.next(time, seed)
    const utc = inspect(engine, id, true).utc
    const counter = BigInt('0x' + id.replaceAll('-', '')) & ((1n << 54n) - 1n)
    return {id, utc, counter:String(counter)}
  }
  const a = row(start, 41n), b = row(end, 7n)
  const index = [...a.id].findIndex((c, i) => c !== b.id[i])
  if (a.id >= b.id) throw Error('The UUIDs did not sort in generation order.')
  return {a, b, index}
}
