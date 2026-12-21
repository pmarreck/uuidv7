// Elm owns the command, editor and history. The shared adapter owns the
// canvas, focus lifecycle, selection and cursor position on resize.
async function attachTerminal(host, send, initial) {
  await GhosttyWeb.init()
  const term = new GhosttyWeb.Terminal({
    fontFamily:ghosttyFont, fontSize:14, cols:72, rows:10, scrollback:0,
    cursorStyle:'block', cursorBlink:false,
    theme:{background:'#193549', foreground:'#f4f8fb', cursor:'#ffc600', cursorAccent:'#193549', yellow:'#ffc600'}
  })
  const prompt = openGhostty(term,host,{
    label:'UUIDv7 prompt',
    onData(text){ if (text.length<=256) send({tag:'keys',text}) },
    onPaste(text){ send({tag:'paste',text:text.slice(0,256)}) }
  })
  let output = []
  function render({command,output:answer,text='',cursor=0}) {
    if (answer !== undefined) {
      output = command ? ['$ '+command,...answer.split('\n')] : answer.split('\n')
    }
    prompt.paint({output,prefix:'id > ',text,cursor})
  }
  render(initial)
  // Also respect existing scroll position and the guide's tablet breakpoint.
  if (matchMedia('(min-width: 850px) and (not (pointer: coarse))').matches &&
      document.activeElement === document.body && !location.hash && !scrollY) {
    host.focus({preventScroll:true})
  }
  return {render,dispose:prompt.dispose}
}
