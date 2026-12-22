export const visualDigestPattern = /^[0-9a-f]{64}$/;
export const maximumVisualBytes = 2 * 1024 * 1024;

export const visualHeaders = {
  "Content-Type": "text/html; charset=utf-8",
  "Cache-Control": "private, max-age=31536000, immutable",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
  "Content-Security-Policy": [
    "sandbox allow-scripts allow-popups allow-popups-to-escape-sandbox",
    "default-src https: data: blob: 'unsafe-inline' 'unsafe-eval' 'wasm-unsafe-eval'",
    "connect-src https: wss: data: blob:",
    "object-src 'none'",
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'self'",
  ].join("; "),
  "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
};

const themeName = /^--rc-[a-z-]+$/;
const themeValueForbidden = /[;{}<>\\]/;
const baseStyle = `<style>:root{color-scheme:var(--rc-color-scheme,light);font-family:var(--rc-font-family,system-ui,sans-serif);font-size:var(--rc-font-size,16px);color:var(--rc-text,CanvasText);-webkit-text-size-adjust:100%}html,body{margin:0;background:transparent}*,*::before,*::after{box-sizing:border-box}button,input,select,textarea{font:inherit;accent-color:var(--rc-accent)}img,video,svg,canvas{max-width:100%}</style>`;
const prelude = `${baseStyle}<script>(()=>{const root=document.documentElement;const themeStyle=document.createElement("style");document.head.append(themeStyle);const variables={};const apply=(theme)=>{if(!theme||typeof theme!=="object")return;for(const[name,value]of Object.entries(theme))if(${themeName}.test(name)&&typeof value==="string"&&!${themeValueForbidden}.test(value))variables[name]=value;themeStyle.textContent=":root{"+Object.entries(variables).map(([name,value])=>name+":"+value).join(";")+"}"};try{apply(JSON.parse(new URLSearchParams(location.search).get("theme")??"{}"))}catch{}root.style.setProperty("overflow-x","clip","important");const margin=Number(new URLSearchParams(location.search).get("margin"));if(margin>0&&margin<=64)root.style.setProperty("padding-inline",margin+"px","important");addEventListener("message",(event)=>{if(event.source===parent)apply(event.data?.rcVisualTheme)});let last=0;const report=()=>{const height=Math.ceil(Math.max(root.getBoundingClientRect().height,document.body?.scrollHeight??0));if(height!==last){last=height;parent.postMessage({rcVisualHeight:height},"*")}};const resize=new ResizeObserver(report);resize.observe(root);document.addEventListener("DOMContentLoaded",()=>{if(document.body)resize.observe(document.body);report()});addEventListener("load",report);document.addEventListener("click",(event)=>{const link=event.target instanceof Element?event.target.closest("a[href]"):null;if(!link||event.defaultPrevented)return;const href=link.getAttribute("href")??"";if(href.startsWith("#")){if(document.baseURI!==location.href){event.preventDefault();location.hash=href}return}let url;try{url=new URL(href,location.href)}catch{return}if(!["https:","http:","mailto:"].includes(url.protocol))return;event.preventDefault();open(url.href,"_blank","noopener,noreferrer")})})();</script>`;

const bridge = `<script>(()=>{
let port,sequence=0,gesture=-Infinity,sending=false,saveTimer,nextSave,lastPost=-Infinity,loading,running=0,commands=0;
const pending=new Map(),queued=[],encoder=new TextEncoder();
const activates={pointerdown:(event)=>event.pointerType==="mouse",click:()=>true,keydown:(event)=>event.key!=="Escape"};
for(const[type,counts]of Object.entries(activates))addEventListener(type,(event)=>{if(event.isTrusted&&counts(event))gesture=performance.now()},true);
const request=(kind,fields={})=>new Promise((resolve,reject)=>{const id=++sequence;pending.set(id,{resolve,reject});const message={id,kind,...fields};if(port)port.postMessage(message);else queued.push(message)});
const restore=(x,y)=>{const go=()=>scrollTo({left:x,top:y,behavior:"instant"}),there=()=>Math.abs(scrollX-x)<=1&&Math.abs(scrollY-y)<=1;go();if(there())return;const gestures=["pointerdown","touchstart","wheel","keydown"];const stop=()=>{observer.disconnect();clearTimeout(timer);for(const gesture of gestures)removeEventListener(gesture,stop,true)};const observer=new ResizeObserver(()=>{go();if(there())stop()});const timer=setTimeout(stop,2000);for(const gesture of gestures)addEventListener(gesture,stop,true);observer.observe(document.documentElement)};
const receive=(event)=>{const data=event.data;if(data&&typeof data==="object"&&"scroll"in data){const[x,y]=Array.isArray(data.scroll)?data.scroll:[];if(Number.isFinite(x)&&Number.isFinite(y))restore(x,y);return}if(data&&typeof data==="object"&&"point"in data){point=data.point===true;pins=Array.isArray(data.pins)?data.pins:[];document.documentElement.style.cursor=point?"crosshair":"";draw();return}if(data&&typeof data==="object"&&"state"in data){let detail=null;try{detail=data.state===null?null:JSON.parse(data.state)}catch{return}dispatchEvent(new CustomEvent("remotecoderstate",{detail}));return}const waiter=pending.get(data?.id);if(!waiter)return;pending.delete(data.id);if(data.error)waiter.reject(new Error(data.error));else waiter.resolve(data.value)};
addEventListener("message",(event)=>{if(port||event.source!==parent||event.data?.rcVisualBridge!==true||!event.ports[0])return;event.stopImmediatePropagation();port=event.ports[0];port.onmessage=receive;for(const message of queued.splice(0))port.postMessage(message)},true);
parent.postMessage({rcVisualReady:true},"*");
const post=()=>{clearTimeout(saveTimer);const save=nextSave;if(!save)return;nextSave=undefined;lastPost=performance.now();request("save",{json:save.json}).then(()=>save.waiters.forEach((waiter)=>waiter.resolve()),(error)=>save.waiters.forEach((waiter)=>waiter.reject(error)))};
const save=(value)=>{let json;try{json=JSON.stringify(value)}catch(error){return Promise.reject(error)}if(typeof json!=="string")return Promise.reject(new TypeError("save requires a JSON value."));if(encoder.encode(json).length>262144)return Promise.reject(new Error("Visual state exceeds 256 KiB."));return new Promise((resolve,reject)=>{if(!nextSave)nextSave={json,waiters:[]};nextSave.json=json;nextSave.waiters.push({resolve,reject});clearTimeout(saveTimer);saveTimer=setTimeout(post,Math.max(0,50-(performance.now()-lastPost)))})};
const expected=new WeakSet();
const live=async(argv,{cwd,timeoutMs,onText,onBytes,signal})=>{
for(const callback of[onText,onBytes])if(callback!=null&&typeof callback!=="function")throw new TypeError("onText and onBytes must be functions.");
if(onText&&onBytes)throw new TypeError("run takes onText or onBytes, not both.");
signal?.throwIfAborted();
const id=++commands,collecting=!onText&&!onBytes,collected={stdout:"",stderr:""},room={stdout:1048576,stderr:1048576},decoders={stdout:new TextDecoder(),stderr:new TextDecoder()};
const deliver=onText??((text,stream)=>{collected[stream]+=text});
const follow=async()=>{await request("start",{live:id,argv,cwd,timeoutMs:collecting?Math.min(timeoutMs??120000,120000):timeoutMs});
for(;;){signal?.throwIfAborted();const event=await request("read",{live:id});signal?.throwIfAborted();
if(event.stopped){const left=new DOMException("The command stopped because this page left the screen.","AbortError");expected.add(left);throw left}
if(event.stream===undefined){if(!onBytes)for(const stream of["stdout","stderr"]){const rest=decoders[stream].decode();if(rest)await deliver(rest,stream)}return{exitCode:event.exitCode,...collected}}
let bytes=event.data;if(onBytes){await onBytes(bytes,event.stream);continue}
if(collecting){bytes=bytes.subarray(0,room[event.stream]);room[event.stream]-=bytes.length}
const text=decoders[event.stream].decode(bytes,{stream:true});if(text)await deliver(text,event.stream)}};
const aborted=Promise.withResolvers();
const abort=()=>{if(signal.reason instanceof Object)expected.add(signal.reason);aborted.reject(signal.reason)};signal?.addEventListener("abort",abort,{once:true});
try{return await Promise.race([aborted.promise,follow()])}finally{signal?.removeEventListener("abort",abort);request("stop",{live:id}).catch(()=>{})}};
Object.defineProperty(window,"remotecoder",{value:Object.freeze({
async send(text){if(typeof text!=="string"||!text.trim()||encoder.encode(text).length>16384)throw new TypeError("send requires non-empty text of at most 16 KiB.");if(performance.now()-gesture>5000)throw new Error("Sending needs a tap.");if(sending)throw new Error("This visual is still sending a message.");gesture=-Infinity;sending=true;try{post();await request("send",{text})}finally{sending=false}},
load:()=>loading??=request("load").then((json)=>json===null?null:JSON.parse(json)).finally(()=>{loading=undefined}),
save,
async run(argv,options={}){if(running>=4)throw new Error("This page already has four commands running.");running++;try{const timeoutMs=options?.timeoutMs;if(timeoutMs!=null&&!Number.isFinite(timeoutMs))throw new TypeError("run timeoutMs must be a finite number.");if(options?.onText!=null||options?.onBytes!=null||options?.signal!=null)return await live(argv,options);return await request("run",{argv,cwd:options?.cwd,timeoutMs})}finally{running--}},
live:true,
sent:null})});
addEventListener("pagehide",()=>post());
document.addEventListener("visibilitychange",()=>{if(document.hidden)post()});
const reported=new Set();
const reportError=(raw)=>{if(reported.size>=5)return;const bytes=new Uint8Array(500);const{written}=encoder.encodeInto(String(raw).replaceAll(/visual-assets[/][a-f0-9-]+[/]/gi,"visual-assets/[redacted]/").slice(0,500),bytes);const message=new TextDecoder().decode(bytes.subarray(0,written));if(reported.has(message))return;reported.add(message);request("error",{message}).catch(()=>{})};
const textless=new Set(["button","checkbox","color","file","hidden","image","radio","range","reset","submit"]);
const takesText=(element)=>element instanceof HTMLTextAreaElement||element instanceof HTMLInputElement&&!textless.has(element.type)||element instanceof HTMLElement&&element.isContentEditable;
let typing=false,placeTimer;
const place=()=>{clearTimeout(placeTimer);placeTimer=undefined;request("place",{x:scrollX,y:scrollY,typing}).catch(()=>{})};
const type=(active)=>{if(active!==typing){typing=active;place()}};
addEventListener("scroll",()=>{placeTimer??=setTimeout(place,100)},{passive:true});
document.addEventListener("focusin",(event)=>type(takesText(event.target)),true);
document.addEventListener("focusout",()=>queueMicrotask(()=>type(document.hasFocus()&&takesText(document.activeElement))),true);
addEventListener("blur",()=>type(false));
addEventListener("error",(event)=>{if(event.message)reportError(event.message)});
addEventListener("unhandledrejection",(event)=>{if(expected.has(event.reason))event.preventDefault();else reportError(event.reason)});
let point=false,pins=[];const layer=document.createElement("div");layer.style.cssText="position:absolute;left:0;top:0;width:0;height:0;z-index:2147483647";
const draw=()=>{layer.replaceChildren();if(!point||!pins.length){layer.remove();return}if(!layer.isConnected)(document.body??document.documentElement).append(layer);for(const pin of pins){if(!pin||typeof pin.selector!=="string"||!Number.isInteger(pin.n))continue;let target=null;try{target=document.querySelector(pin.selector)}catch{}if(!target||layer.contains(target))continue;const bounds=target.getBoundingClientRect();const marker=document.createElement("button");marker.type="button";marker.dataset.rcPin=pin.selector;marker.textContent=String(pin.n);marker.setAttribute("aria-label","Remove pin "+pin.n);marker.style.cssText="position:absolute;width:24px;height:24px;margin:-12px 0 0 -12px;padding:0;border:2px solid var(--rc-background,#fff);border-radius:12px;background:var(--rc-accent,#0a84ff);color:#fff;font:600 12px/20px system-ui,sans-serif;text-align:center;cursor:pointer;box-shadow:0 1px 4px rgb(0 0 0/.35)";marker.style.left=Math.round(bounds.left+scrollX+Math.min(bounds.width/2,24))+"px";marker.style.top=Math.round(bounds.top+scrollY+Math.min(bounds.height/2,24))+"px";layer.append(marker)}};
new ResizeObserver(()=>{if(point)draw()}).observe(document.documentElement);
const selectorFor=(element)=>{const parts=[];for(let node=element;node&&node!==document.documentElement;node=node.parentElement){if(node.id&&document.querySelectorAll("#"+CSS.escape(node.id)).length===1){parts.unshift("#"+CSS.escape(node.id));return parts.join(" > ")}let index=1;for(let sibling=node.previousElementSibling;sibling;sibling=sibling.previousElementSibling)if(sibling.localName===node.localName)index++;parts.unshift(node.localName+":nth-of-type("+index+")")}return ":root > "+parts.join(" > ")};
const labelFor=(element)=>[...(element.closest("[data-rc-label]")?.getAttribute("data-rc-label")||element.getAttribute("aria-label")||element.textContent||element.localName).replace(/\\s+/g," ").trim()].slice(0,80).join("")||element.localName;
const capture=(event)=>{if(!point||!event.isTrusted||!(event.target instanceof Element))return;event.preventDefault();event.stopImmediatePropagation();if(event.type!=="click")return;const marker=event.target.closest("[data-rc-pin]");if(marker&&layer.contains(marker)){request("unpin",{selector:marker.dataset.rcPin}).catch(()=>{});return}if(event.target===document.documentElement||event.target===document.body)return;request("pin",{label:labelFor(event.target),selector:selectorFor(event.target)}).catch(()=>{})};
for(const type of["click","pointerdown","mousedown","pointerup","mouseup","dblclick","auxclick","contextmenu"])addEventListener(type,capture,true);
})();</script>`;

export function visualDocument(html: string): string {
  return `<!doctype html>${prelude}${bridge}${html}`;
}

export const exportedVisualHeaders = {
  ...visualHeaders,
  "Cache-Control": "no-store",
  "Content-Disposition": "attachment",
};

export function exportedVisual(html: string, theme: string | null): string {
  let parsed: unknown;
  try {
    parsed = JSON.parse(theme ?? "{}");
  } catch {
    parsed = {};
  }
  const variables =
    parsed && typeof parsed === "object"
      ? Object.entries(parsed).filter(
          ([name, value]) =>
            themeName.test(name) && typeof value === "string" && !themeValueForbidden.test(value),
        )
      : [];
  const themeStyle = variables.length
    ? `<style>:root{${variables.map(([name, value]) => `${name}:${value}`).join(";")}}body{background:var(--rc-background,Canvas)}</style>`
    : "";
  return `<!doctype html><meta charset="utf-8">${baseStyle}${themeStyle}${html}`;
}

export const unavailableVisualHeaders = { ...visualHeaders, "Cache-Control": "no-store" };

export function unavailableVisual(reason: string): string {
  return visualDocument(
    `<p style="margin:0;padding:14px 16px;border-radius:14px;background:var(--rc-surface);color:var(--rc-secondary-text)">${reason}</p>`,
  );
}

export const hostDocumentHeaders = {
  ...visualHeaders,
  "Cache-Control": "no-store",
  "Content-Security-Policy": visualHeaders["Content-Security-Policy"].replace(
    "sandbox allow-scripts",
    "sandbox allow-scripts allow-modals",
  ),
};
export const hostDocumentPattern = /^\/[^\0]*\.(html?|xhtml)$/i;

export async function verifiedVisual(response: Response, digest: string): Promise<string> {
  const bytes = await cappedBytes(response, "Visual");
  if (new Bun.CryptoHasher("sha256").update(bytes).digest("hex") !== digest)
    throw new Error("Visual does not match its reference");
  return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
}

export async function hostDocument(response: Response): Promise<string> {
  return new TextDecoder().decode(await cappedBytes(response, "This HTML file"));
}

export async function cappedBytes(response: Response, subject: string, limit = maximumVisualBytes) {
  const declared = Number(response.headers.get("content-length") ?? 0);
  if (declared > limit) throw new Error(`${subject} exceeds ${limit / (1 << 20)} MiB`);
  const reader = response.body?.getReader();
  if (!reader) throw new Error(`${subject} has no content`);
  const chunks: Uint8Array[] = [];
  let length = 0;
  for (;;) {
    const chunk = await reader.read();
    if (chunk.done) break;
    length += chunk.value.byteLength;
    if (length > limit) {
      await reader.cancel();
      throw new Error(`${subject} exceeds ${limit / (1 << 20)} MiB`);
    }
    chunks.push(chunk.value);
  }
  const bytes = new Uint8Array(length);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return bytes;
}
