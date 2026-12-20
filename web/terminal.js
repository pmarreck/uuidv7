// Ghostty Web 0.4.0 paints a solid rectangle after drawing the line.
// Restore the bare cell first, then fade just its existing cursor pass.
function promptCursor(term, host) {
  const renderer = term.renderer
  const paint = renderer.renderCursor
  const motion = matchMedia('(prefers-reduced-motion: reduce)')
  const listeners = new AbortController()
  let active = false, epoch = 0
  function restart() { epoch = performance.now() }
  function sync() {
    active = !motion.matches && !document.hidden && document.hasFocus() && host.matches(':focus-within')
    restart()
  }
  for (const [target,events] of [[host,['focusin','focusout']], [window,['focus','blur']],
    [document,['visibilitychange']], [motion,['change']]]) {
    for (const event of events) target.addEventListener(event,sync,{signal:listeners.signal})
  }
  sync()
  renderer.renderCursor = function(x,y) {
    const line = this.currentBuffer.getLine(y)
    if (!line) return
    const u = active ? Math.abs(1 - ((performance.now() - epoch) % 1000) / 500) : 1
    const {ctx,metrics} = this
    ctx.save()
    try {
      ctx.beginPath()
      ctx.rect(x*metrics.width,y*metrics.height,metrics.width,metrics.height)
      ctx.clip()
      this.renderLine(line,y,term.cols)
      ctx.globalAlpha = u*u*(3-2*u)
      paint.call(this,x,y)
      const glyph = line[x]?.codepoint
      if (glyph > 32) {
        ctx.fillStyle = this.theme.background
        ctx.fillText(String.fromCodePoint(glyph),x*metrics.width,y*metrics.height+metrics.baseline)
      }
    } finally { ctx.restore() }
  }
  return {restart,dispose(){ listeners.abort(); renderer.renderCursor = paint }}
}

// A six-row minimum lets short UUID commands fit alongside their result.
async function attachTerminal(host, send, initial) {
  await GhosttyWeb.init()
  const term = new GhosttyWeb.Terminal({
    fontFamily:'"Berkeley Mono",ui-monospace,monospace',fontSize:14,cols:72,rows:6,scrollback:0,
    cursorStyle:'block',cursorBlink:false,
    theme:{background:'#193549',foreground:'#f4f8fb',cursor:'#ffc600',yellow:'#ffc600'}
  })
  // Ghostty calls focus twice during open, even on phones.
  term.focus = () => {}
  try { term.open(host) } finally { delete term.focus }
  const pulse = promptCursor(term,host)
  const prefix = 'id > '
  let frame = {...initial,text:'',cursor:0}
  let width = 0
  function draw() {
    const {command,output,text,cursor} = frame
    const cols = Math.max(18,Math.floor(host.clientWidth / term.renderer.metrics.width))
    const lines = str => Math.max(1,Math.ceil(str.length/cols))
    const start = (command ? lines('$ '+command) : 0) + lines(output)
    const rows = Math.max(6,start+1+Math.floor((prefix.length+text.length)/cols))
    if (term.cols!==cols || term.rows!==rows) term.resize(cols,rows)
    width = host.clientWidth
    const cell = prefix.length + cursor
    const row = start + 1 + Math.floor(cell/cols)
    const col = 1 + cell%cols
    pulse.restart()
    term.write('\x1b[2J\x1b[H'+(command ? '$ '+command+'\r\n' : '')+
      '\x1b[38;2;200;250;115m'+output+'\x1b[0m\r\n\x1b[33m'+prefix+'\x1b[0m'+text+
      '\x1b['+row+';'+col+'H')
  }
  function render(message) {
    const next = {...frame,...message}
    // Keep diagnostics bounded and strip control sequences before writing them.
    next.output = String(next.output).slice(0,180).replace(/[^ -~]/g,' ')
    if (![next.text,next.command,next.output].every(s=>typeof s==='string' && /^[ -~]*$/.test(s)) ||
        next.text.length>96 || !Number.isInteger(next.cursor) || next.cursor<0 || next.cursor>next.text.length)
      throw Error('Invalid prompt data.')
    frame = next
    draw()
  }
  const resize = new ResizeObserver(()=>{ if(width!==host.clientWidth)draw() })
  resize.observe(host)
  const keys = term.onData(text=>{ if(text.length<=256)send({tag:'keys',text}) })
  function paste(event) {
    event.preventDefault()
    event.stopImmediatePropagation()
    send({tag:'paste',text:event.clipboardData.getData('text/plain').slice(0,256)})
  }
  host.addEventListener('paste',paste,true)
  draw()
  if (matchMedia('(min-width: 850px) and (not (pointer: coarse))').matches &&
      document.activeElement === document.body && !location.hash && !scrollY) {
    host.focus({preventScroll:true})
  }
  return {render,dispose(){
    host.removeEventListener('paste',paste,true)
    keys.dispose()
    resize.disconnect()
    pulse.dispose()
    term.dispose()
  }}
}
