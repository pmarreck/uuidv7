// Run from the repository root after nix build .#pages -o result-pages.
// Pass the published README URL as the first argument for release checks.
import {spawn} from 'node:child_process'
import fs from 'node:fs'
import assert from 'node:assert/strict'
import path from 'node:path'
import {pathToFileURL} from 'node:url'
const profile=fs.mkdtempSync(path.resolve('result-check-'))
const p=spawn('chromium',['--headless','--disable-gpu','--no-first-run','--disable-background-networking','--remote-debugging-pipe','--user-data-dir='+profile,'about:blank'],{stdio:['ignore','ignore','ignore','pipe','pipe']})
const errors=[]
let pageLoaded
let id=0,buf=''
const callbacks=new Map()
p.stdio[4].setEncoding('utf8').on('data',data=>{
 buf+=data
 while(buf.includes('\0')){
 const j=buf.indexOf('\0'),msg=JSON.parse(buf.slice(0,j))
 buf=buf.slice(j+1)
 if(msg.method==='Page.loadEventFired')pageLoaded?.()
 if(msg.method==='Runtime.exceptionThrown')errors.push(msg.params.exceptionDetails.exception?.description||msg.params.exceptionDetails.text)
 if(msg.method==='Runtime.consoleAPICalled'&&msg.params.type==='error')errors.push(msg.params.args)
 if(callbacks.has(msg.id)){callbacks.get(msg.id)(msg);callbacks.delete(msg.id)}
 }
})
const send=(method,params={},sessionId)=>new Promise((resolve,reject)=>{
 const current=++id
 callbacks.set(current,m=>m.error?reject(Error(m.error.message)):resolve(m.result))
 p.stdio[3].write(JSON.stringify({id:current,method,params,sessionId})+'\0')
})
try{
 const {targetId}=await send('Target.createTarget',{url:'about:blank'})
 const {sessionId}=await send('Target.attachToTarget',{targetId,flatten:true})
 const dom=(m,a)=>send(m,a,sessionId)
 const js=async expression=>{
 const r=await dom('Runtime.evaluate',{expression,returnByValue:true,awaitPromise:true})
 if(r.exceptionDetails)throw Error(r.exceptionDetails.exception?.description||r.exceptionDetails.text)
 return r.result.value
 }
 await dom('Page.enable')
 const url=process.argv[2]?new URL(process.argv[2]).href:pathToFileURL(path.resolve('result-pages/README.html')).href

 await dom('Page.bringToFront')
 await dom('Runtime.enable')
 await dom('Page.addScriptToEvaluateOnNewDocument',{source:`
   window.byId = id => document.getElementById(id)
   window.tick = 0
   performance.now = () => window.tick
   Object.defineProperty(navigator,'clipboard',{value:{writeText:async value=>{ window.copied = value }}})
   window.pixels = () => {
     const canvas=byId("tty").querySelector("canvas")
     return canvas.getContext("2d").getImageData(0,0,canvas.width,canvas.height)
   }
 `})
 const frames=()=>js('new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(()=>r(true))))')
 const ready=async expr=>{
   for(let i=0;i<300;i++){
     if(errors.length)throw Error(JSON.stringify(errors))
     if(await js(expr))return
     await frames()
   }
   throw Error('Did not reach '+expr+' '+await js('document.body.innerText.slice(0,550)'))
 }
 const size=async(width,height)=>{
   await dom('Emulation.setDeviceMetricsOverride',{width,height,deviceScaleFactor:1,mobile:width<600})
   await frames()
 }
 const load=async suffix=>{
   await dom('Page.navigate',{url:url+suffix})
   await ready('location.href==='+JSON.stringify(url+suffix)+' && document.readyState==="complete" && document.querySelector("#tty canvas")!=null')
   await frames()
 }
 const press=async key=>{
   const code=key.length===1?'Key'+key.toUpperCase():key
   const text=key==='Enter'?'\r':key.length===1?key:''
   const windowsVirtualKeyCode=({Enter:13,ArrowLeft:37,ArrowUp:38,ArrowDown:40,Home:36,End:35,Backspace:8,Delete:46})[key]??key.toUpperCase().charCodeAt(0)
   await dom('Input.dispatchKeyEvent',{type:'keyDown',key,code,text,windowsVirtualKeyCode})
   await dom('Input.dispatchKeyEvent',{type:'keyUp',key,code,windowsVirtualKeyCode})
   await frames()
 }
 const paste=async text=>{
   await js(`(()=>{const data=new DataTransfer();data.setData("text/plain",${JSON.stringify(text)})
    document.activeElement.dispatchEvent(new ClipboardEvent('paste',{clipboardData:data,bubbles:true,cancelable:true}))
   })()`)
   await frames()
 }
 const click=async id=>{await js('byId('+JSON.stringify(id)+').click()'); await frames()}
 const shot=async name=>fs.writeFileSync('result-'+name+'.png',Buffer.from((await dom('Page.captureScreenshot')).data,'base64'))
 const checkLayout=async width=>{
   assert(await js('document.documentElement.scrollWidth<=innerWidth'),'Overflow at '+width)
   assert(await js('Array.from(document.querySelectorAll("button:enabled,summary,.switch,#gap,#ns")).every(el=>getComputedStyle(el).cursor==="pointer")'))
   const boxes=await js('["inspector","compare"].map(id=>byId(id).getBoundingClientRect().left)')
   assert.equal(boxes[1]>boxes[0]+100,width>1800)
   const results=await js('Array.from(document.querySelectorAll("#performance ~ table tbody tr"),tr=>Array.from(tr.cells,c=>c.textContent.trim()))')
   assert.equal(results.length,2)
   for (const [i,name] of ['Zig','LuaJIT'].entries()) {
     const [implementation,rate,cost]=results[i]
     assert(implementation.startsWith(name))
     const perSecond=Number(rate.replaceAll(',','')), ns=Number(cost.replaceAll(',',''))
     assert(perSecond>0 && ns>0 && Math.abs(perSecond*ns/1e9-1)<0.01)
   }
   await shot('layout-'+width)
 }
 const caretCheck=async ()=>{
   assert(await js('Array.from(document.querySelectorAll("#tty,#tty [contenteditable],#tty textarea")).every(el=>getComputedStyle(el).caretColor==="rgba(0, 0, 0, 0)")'))
   assert(await js('getComputedStyle(byId("input")).caretColor!=="rgba(0, 0, 0, 0)"'))
 }
 const advance=async n=>{await js('window.tick+='+n);await frames()}
 const block=async()=>{
   await js('window.firstFrame=pixels()')
   await advance(500)
   const box=await js(`(()=>{
     const a=window.firstFrame,b=pixels()
     let x=a.width,y=a.height,right=-1,bottom=-1
     for(let i=0;i<a.data.length;i+=4)if(Math.abs(a.data[i]-b.data[i])>16){
       const col=(i/4)%a.width,row=Math.floor(i/4/a.width)
       x=Math.min(col,x);y=Math.min(row,y);right=Math.max(right,col);bottom=Math.max(bottom,row)
     }
     return [x,y,right-x+1,bottom-y+1]
   })()`)
   await advance(500)
   return box
 }
 await size(1360,860)
 await load('?desktop')
 await checkLayout(1360)
 await caretCheck()
 assert(await js('byId("tty").contains(document.activeElement) && window.scrollY===0'))
 const [x,y,w,h]=await block()
 console.log('Initial block',x,y,w,h)
 assert(w>4&&h>8&&x===w*5&&y===h*2)
 const red=()=>js('pixels().data[4*('+y+'*pixels().width+'+x+')]')
 const cycle=[await red()]
 for(let i=0;i<4;i++){await advance(250);cycle.push(await red())}
 console.log('Pulse samples',cycle)
 assert.equal(cycle[0],255)
 assert.equal(cycle[2],25)
 assert(Math.abs(cycle[1]-140)<=1 && cycle[1]===cycle[3] && cycle[0]===cycle[4])
 await advance(500)
 await js('byId("input").focus()')
 await frames()
 assert.equal(await red(),255)
 await advance(500)
 assert.equal(await red(),255)
 await js('document.querySelector("#tty textarea").focus({preventScroll:true})')
 await frames()
 assert.equal(await red(),255)
 await advance(500)
 assert.equal(await red(),25)
 await press('n')
 await press('w')
 await press('ArrowLeft')
 assert.deepEqual(await block(),[6*w,2*h,w,h])
 await press('e')
 await press('Enter')
 await ready('byId("digits").textContent!=="1700000000123"')
 assert.match(await js('byId("clock").textContent'),/randomized|nine digits/)
 const beforeHistory=await js('byId("uuid").textContent')
 await paste('nw\n')
 await press('ArrowLeft')
 assert.deepEqual(await block(),[6*w,2*h,w,h])
 await press('ArrowUp')
 assert.deepEqual(await block(),[8*w,2*h,w,h])
 await press('ArrowDown')
 assert.deepEqual(await block(),[6*w,2*h,w,h])
 assert.equal(await js('byId("uuid").textContent'),beforeHistory)
 await press('e')
 await press('Enter')
 await ready('byId("uuid").textContent>'+JSON.stringify(beforeHistory))
 await click('reset')
 await js('document.querySelector("#tty textarea").focus()')
 await paste('xew!')
 await press('Home')
 await press('Backspace')
 await press('Delete')
 await paste('n')
 await press('End')
 await press('Backspace')
 await press('ArrowLeft')
 assert.deepEqual(await block(),[7*w,2*h,w,h])
 await press('Enter')
 await ready('byId("digits").textContent!=="1700000000123"')
 await click('reset')
 await js('byId("tty").scrollIntoView({block:"start"})')
 await frames()
 const [left,top,scroll]=await js('(()=>{const r=byId("tty").querySelector("canvas").getBoundingClientRect();return [r.left+3,r.top+7,scrollY]})()')
 assert(scroll>0)
 for(const [type,dx] of [['mousePressed',0],['mouseMoved',55],['mouseReleased',55]]){
   await dom('Input.dispatchMouseEvent',{type,x:left+dx,y:top,button:'left',buttons:type==='mouseReleased'?0:1,clickCount:1})
   assert.equal(await js('scrollY'),scroll)
 }
 assert.equal(await js('window.copied'),'$ uuidv')
 console.log('Drag and clipboard passed')

 await load('?cli')
 const submit=async line=>{await paste(line);await press('Enter')}
 await submit('uuidv7 --help')
 assert.equal(await js('byId("error").textContent'),'')
 const help=await js('byId("cli-output").textContent')
 assert.match(help,/^uuidv7 - Generate UUIDv7/)
 assert.match(help,/Usage: uuidv7/)
 assert.match(help,/Generate UUID with a static timestamp\n$/)
 assert(await js('byId("cli-output").scrollHeight>byId("cli-output").clientHeight'))
 await submit('uuidv7 --bogus')
 assert.match(await js('byId("cli-output").textContent'),/unknown option '--bogus'/)
 assert.match(await js('byId("cli-status").textContent'),/exit 1/i)
 await submit('uuidv7 --test')
 assert.equal(await js('byId("cli-output").textContent'),'uuidv7: self-test passed\n')
 await submit('uuidv7 --hyphens 0')
 await ready('byId("digits").textContent==="0"')
 const epoch=await js('byId("uuid").textContent')
 assert.match(epoch,/^00000000-0000-7000-80[0-3][0-9a-f]-[0-9a-f]{12}$/)
 assert.equal(await js('byId("cli-output").textContent'),epoch+'\n')
 await submit('uuidv7 --extract-timestamp-ns '+epoch)
 assert.match(await js('byId("cli-output").textContent'),/WARNING: nanosecond extraction.*\n0\n$/)
 assert(await js('byId("ns").checked'))
 await submit('uuidv7 --extract-timestamp-ns --mute-warning '+epoch)
 assert.equal(await js('byId("cli-output").textContent'),'0\n')
 await submit('uuidv7 --daemon')
 assert.match(await js('byId("cli-output").textContent'),/native CLI/)
 await submit('help')
 assert.equal(await js('byId("cli-output").textContent'),help)
 await size(320,740)
 assert(await js('document.documentElement.scrollWidth<=innerWidth && byId("cli-output").scrollWidth<=byId("cli-output").clientWidth'))
 await click('reset')
 assert(await js('!byId("cli-output")'))
 await size(1360,860)
 console.log('C CLI help, errors, self-test, generation, extraction, warnings and reset passed')

 await load('?interactions')
 const typeForm=async text=>{
   await js('byId("input").focus();byId("input").select()')
   await dom('Input.insertText',{text})
   await frames()
   await press('Enter')
 }
 await typeForm('bad')
 await ready('!!byId("error").textContent')
 await typeForm('00000000-0001-7000-8000-000000000003')
 await ready('byId("digits").textContent==="1" && !byId("error").textContent')
 await click('reset')
 await click('ns')
 await ready('byId("digits").textContent==="1700000000123456789"')
 assert.equal(await js('byId("utc").textContent'),'2023-11-14T22:13:20.123456789Z')
 assert.equal(await js('byId("fraction").textContent'),'456789')
 assert.deepEqual(await js('Array.from(byId("tail").childNodes,n=>n.textContent)'),['-7','6f8','-','9','5','4','d-0b2ef7e55687'])
 assert.deepEqual(await js('Array.from(byId("tail").children,n=>n.className)'),['full','right','full','left'])
 assert(await js('getComputedStyle(document.querySelector(".high")).backgroundColor===getComputedStyle(document.querySelector(".low")).backgroundColor'))
 await click('copy')
 await ready('window.copied===byId("command").textContent')
 await click('sameNs')
 await ready('byId("aTime").textContent===byId("bTime").textContent && !byId("tied").hidden')
 assert.equal(await js('byId("bCounter").textContent'),'42')
 await click('generate')
 await ready('!!byId("clock").textContent')
 assert(await js('byId("ns").checked'))
 await click('reset')
 await ready('byId("clock").textContent==="" && byId("digits").textContent==="1700000000123" && byId("gap").value==="1"')
 assert.equal(await js('byId("bCounter").textContent'),'7')
 await js('document.querySelector("summary").focus()')
 await press('Enter')
 assert(await js('document.querySelector("details").open'))
 await press('Enter')
 await js("document.querySelector('a[href=\"#install\"]').click()")
 await ready('location.hash==="#install"')
 await js('history.back()')
 await ready('!location.hash')
 await js('history.forward()')
 await ready('location.hash==="#install"')
 await dom('Page.reload')
 await ready('location.hash==="#install" && !!document.querySelector("#tty canvas")')
 assert(await js('!byId("tty").contains(document.activeElement)'))
 await size(3440,1440)
 await load('?wide')
 await checkLayout(3440)
 await size(390,844)
 await load('?phone')
 await checkLayout(390)
 assert(await js('!byId("tty").contains(document.activeElement)'))
 await js('document.querySelector("#tty textarea").focus()')
 const cmd='uuidv7 --extract-timestamp-ms 00000000-0001-7000-8000-000000000003'
 await paste(cmd)
 await press('ArrowLeft')
 const pos = 5+cmd.length-1
 const wrapped = async ()=>{
   const [cols,rows]=await js('[byId("tty").querySelector("canvas").width/'+w+',byId("tty").querySelector("canvas").height/'+h+']')
   assert(rows>=6&&cols<pos)
   const start=Math.ceil(('$ uuidv7 --extract-timestamp-ms 018bcfe5-687b-76f8-954d-0b2ef7e55687').length/cols)+1
   assert.deepEqual(await block(),[pos%cols*w,(start+Math.floor(pos/cols))*h,w,h])
 }
 await wrapped()
 await size(320,740)
 await checkLayout(320)
 await wrapped()
 await js('byId("input").focus();document.querySelector("#tty textarea").focus()')
 await frames()
 await wrapped()
 await press('Enter')
 await ready('byId("digits").textContent==="1"')
 await dom('Emulation.setTouchEmulationEnabled',{enabled:true})
 await js('document.querySelector("summary").scrollIntoView({block:"center"})')
 await frames()
 const point=await js('(()=>{const r=document.querySelector("summary").getBoundingClientRect();return {x:r.right-12,y:r.top+r.height/2}})()')
 await dom('Input.dispatchTouchEvent',{type:'touchStart',touchPoints:[point]})
 await dom('Input.dispatchTouchEvent',{type:'touchEnd',touchPoints:[]})
 await ready('document.querySelector("details").open')
 assert(await js('document.querySelector(".licenses").innerText.includes("elm/core")'))
 await dom('Emulation.setTouchEmulationEnabled',{enabled:false})
 await dom('Page.addScriptToEvaluateOnNewDocument',{source:'window.WebAssembly=undefined'})
 await dom('Page.navigate',{url:url+'?without-wasm'})
 await ready('location.search==="?without-wasm" && document.getElementById("status")?.textContent.includes("unavailable")')
 assert.equal(await js('byId("digits").textContent'),'1700000000123')
 // With JavaScript disabled, observe the browser without page callbacks.
 await dom('Emulation.setScriptExecutionDisabled',{value:true})
 let timeout
 const loaded=new Promise((resolve,reject)=>{
   pageLoaded=resolve
   timeout=setTimeout(()=>reject(Error('Static navigation stalled')),30000)
 })
 try {
   await dom('Page.navigate',{url:url+'?static'})
   await loaded
 } finally { clearTimeout(timeout) }
 const {root}=await dom('DOM.getDocument')
 const {nodeId}=await dom('DOM.querySelector',{nodeId:root.nodeId,selector:'#status'})
 assert.match((await dom('DOM.getOuterHTML',{nodeId})).outerHTML,/>Static example</)
 assert.equal((await dom('DOM.querySelectorAll',{nodeId:root.nodeId,selector:'.pairId'})).nodeIds.length,2)
 const metrics=await dom('Page.getLayoutMetrics')
 assert(metrics.cssContentSize.width<=metrics.cssLayoutViewport.clientWidth)
 assert.deepEqual(errors,[])
 console.log('Inspector, comparison, editing, layout, scrolling, history and fallback passed')
}finally{await send('Browser.close')}
