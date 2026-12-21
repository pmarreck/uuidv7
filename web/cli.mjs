// WASI preview 1 host for this command. Compile once, then give each main()
// fresh libc state, argv and streams. Only the page's counter survives exit.
export async function createCli(bytes) {
  const module = await WebAssembly.compile(bytes)
  const encoder = new TextEncoder()
  const decoder = new TextDecoder()
  let counter

  function run(args, now, random = buffer => crypto.getRandomValues(buffer)) {
    if (!Array.isArray(args) || args.length > 96 ||
        args.some(a => typeof a !== 'string' || a.includes('\0')) ||
        args.join(' ').length > 96) throw Error('Invalid command arguments.')
    const argv = ['uuidv7',...args].map(a => encoder.encode(a+'\0'))
    const streams = [[],[],[]]
    const exit = {}
    let memory, status = 0, inspected = null, generated = false
    // libc may grow memory. Take new views at each call boundary.
    const view = () => new DataView(memory.buffer)
    const region = (ptr,len) => new Uint8Array(memory.buffer,ptr,len)
    const put = (ptr,n) => view().setUint32(ptr,n,true)
    const wasi_snapshot_preview1 = {
      args_sizes_get(count,size) {
        put(count,argv.length)
        put(size,argv.reduce((n,arg)=>n+arg.length,0))
        return 0
      },
      args_get(list,data) {
        for (const arg of argv) {
          put(list,data)
          region(data,arg.length).set(arg)
          list += 4
          data += arg.length
        }
        return 0
      },
      environ_sizes_get(count,size) { put(count,0); put(size,0); return 0 },
      environ_get() { return 0 },
      fd_write(fd,iov,count,written) {
        if (fd !== 1 && fd !== 2) return 8 // BADF
        const data = view()
        let total = 0
        for (let i=0; i<count; i++, iov+=8) {
          const len = data.getUint32(iov+4,true)
          streams[fd].push(region(data.getUint32(iov,true),len).slice())
          total += len
        }
        put(written,total)
        return 0
      },
      fd_close() { return 8 },
      fd_seek() { return 70 }, // SPIPE
      fd_fdstat_get(fd,ptr) {
        if (fd !== 1 && fd !== 2) return 8
        region(ptr,24).fill(0)
        view().setUint8(ptr,2) // character device
        return 0
      },
      proc_exit(code) { status = code; throw exit }
    }
    const uuidv7 = {
      now: () => now(),
      random(ptr,len) { random(region(ptr,len)); return 1 },
      load(ptr,len) {
        if (!counter) return 0
        region(ptr,len).set(counter)
        return 1
      },
      save(ptr,len) {
        counter = region(ptr,len).slice()
        generated = true
      },
      inspected(ptr,len,ns) {
        inspected = {id:decoder.decode(region(ptr,len)),nano:Boolean(ns)}
      }
    }
    const instance = new WebAssembly.Instance(module,{wasi_snapshot_preview1,uuidv7})
    memory = instance.exports.memory
    try { instance.exports._start() }
    catch (error) { if (error !== exit) throw error }
    const read = fd => decoder.decode(Uint8Array.from(streams[fd].flatMap(chunk=>Array.from(chunk))))
    return {status,stdout:read(1),stderr:read(2),inspected,generated}
  }
  return {run,reset(){counter = undefined}}
}
