// One line of ASCII input. No shell, filesystem, history service or network.
// @big_o {"function":"terminal.attachTerminal","id":"console","n":"paste bytes","work":"characters handled","model":"O(1)","basis":"80 byte limit"}
async function attachTerminal(host, handle) {
  await GhosttyWeb.init()
  const term = new GhosttyWeb.Terminal({
    fontFamily:'"Berkeley Mono",ui-monospace,monospace', fontSize:14, cols:72, rows:6, scrollback:0,
    cursorStyle:'block', cursorBlink:false,
    theme:{background:'#193549', foreground:'#f4f8fb',cursor:'#ffc600',yellow:'#ffc600'}
  })
  host.hidden = false
  host.parentElement.hidden = false
  // Ghostty 0.4 calls focus() on open, which schedules a second focus.
  // Suppress both at their source, without changing other terminals.
  term.focus = () => {}
  try { term.open(host) } finally { delete term.focus }
  // Ghostty can focus either the editable host or its keyboard textarea.
  const syncCursor = () => {
    term.options.cursorBlink = document.hasFocus() && host.matches(':focus-within')
  }
  host.addEventListener('focusin', syncCursor)
  host.addEventListener('focusout', syncCursor)
  window.addEventListener('focus', syncCursor)
  window.addEventListener('blur', syncCursor)
  syncCursor()
  const fit = () => {
    const cols = Math.max(22, Math.floor(host.clientWidth / 9))
    if (term.cols !== cols) term.resize(cols, 6)
  }
  fit()
  new ResizeObserver(fit).observe(host)
  let line = ''
  const prompt = () => term.write('\x1b[33mid > \x1b[0m')
  function show(command, result) {
    line = ''
    term.write('\x1b[2J\x1b[H')
    if (command) term.writeln('$ ' + command)
    term.writeln('\x1b[38;2;200;250;115m' + result + '\x1b[0m')
    prompt()
  }
  term.onData(data => {
    if (data.length > 80 || data.includes('\x1b')) return
    for (const c of data) {
      if (c === '\r' || c === '\n') {
        const value = line
        line = ''
        handle(value)
        break
      } else if (c === '\x7f' || c === '\b') {
        if (line) { line = line.slice(0,-1); term.write('\b \b') }
      } else if (/^[ -~]$/.test(c) && line.length < 40) {
        line += c
        term.write(c)
      }
    }
  })
  if (matchMedia('(min-width: 850px) and (not (pointer: coarse))').matches &&
      document.activeElement === document.body && !location.hash && !scrollY) {
    host.focus({preventScroll:true})
  }
  return show
}
