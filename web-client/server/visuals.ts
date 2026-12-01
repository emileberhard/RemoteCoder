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

const prelude = `<style>:root{color-scheme:var(--rc-color-scheme,light);font-family:var(--rc-font-family,system-ui,sans-serif);font-size:var(--rc-font-size,16px);color:var(--rc-text,CanvasText);-webkit-text-size-adjust:100%}html,body{margin:0;background:transparent}*,*::before,*::after{box-sizing:border-box}button,input,select,textarea{font:inherit;accent-color:var(--rc-accent)}img,video,svg,canvas{max-width:100%}</style><script>(()=>{const root=document.documentElement;const themeStyle=document.createElement("style");document.head.append(themeStyle);const variables={};const apply=(theme)=>{if(!theme||typeof theme!=="object")return;for(const[name,value]of Object.entries(theme))if(/^--rc-[a-z-]+$/.test(name)&&typeof value==="string"&&!/[;{}<>\\\\]/.test(value))variables[name]=value;themeStyle.textContent=":root{"+Object.entries(variables).map(([name,value])=>name+":"+value).join(";")+"}"};try{apply(JSON.parse(new URLSearchParams(location.search).get("theme")??"{}"))}catch{}addEventListener("message",(event)=>{if(event.source===parent)apply(event.data?.rcVisualTheme)});let last=0;const report=()=>{const height=Math.ceil(Math.max(root.getBoundingClientRect().height,document.body?.scrollHeight??0));if(height!==last){last=height;parent.postMessage({rcVisualHeight:height},"*")}};const resize=new ResizeObserver(report);resize.observe(root);document.addEventListener("DOMContentLoaded",()=>{if(document.body)resize.observe(document.body);report()});addEventListener("load",report);document.addEventListener("click",(event)=>{const link=event.target instanceof Element?event.target.closest("a[href]"):null;if(!link||event.defaultPrevented)return;const href=link.getAttribute("href")??"";if(href.startsWith("#"))return;let url;try{url=new URL(href,location.href)}catch{return}if(!["https:","http:","mailto:"].includes(url.protocol))return;event.preventDefault();open(url.href,"_blank","noopener,noreferrer")})})();</script>`;

const bridge = `<script>(()=>{
let port,sequence=0,gesture=-Infinity,sending=false,saveTimer,nextSave,lastPost=-Infinity,loading,running=0;
const pending=new Map(),queued=[],encoder=new TextEncoder();
const activates={pointerdown:(event)=>event.pointerType==="mouse",click:()=>true,keydown:(event)=>event.key!=="Escape"};
for(const[type,counts]of Object.entries(activates))addEventListener(type,(event)=>{if(event.isTrusted&&counts(event))gesture=performance.now()},true);
const request=(kind,fields={})=>new Promise((resolve,reject)=>{const id=++sequence;pending.set(id,{resolve,reject});const message={id,kind,...fields};if(port)port.postMessage(message);else queued.push(message)});
const receive=(event)=>{const data=event.data;if(data&&typeof data==="object"&&"state"in data){let detail=null;try{detail=data.state===null?null:JSON.parse(data.state)}catch{return}dispatchEvent(new CustomEvent("remotecoderstate",{detail}));return}const waiter=pending.get(data?.id);if(!waiter)return;pending.delete(data.id);if(data.error)waiter.reject(new Error(data.error));else waiter.resolve(data.value)};
addEventListener("message",(event)=>{if(port||event.source!==parent||event.data?.rcVisualBridge!==true||!event.ports[0])return;event.stopImmediatePropagation();port=event.ports[0];port.onmessage=receive;for(const message of queued.splice(0))port.postMessage(message)},true);
parent.postMessage({rcVisualReady:true},"*");
const post=()=>{clearTimeout(saveTimer);const save=nextSave;if(!save)return;nextSave=undefined;lastPost=performance.now();request("save",{json:save.json}).then(()=>save.waiters.forEach((waiter)=>waiter.resolve()),(error)=>save.waiters.forEach((waiter)=>waiter.reject(error)))};
const save=(value)=>{let json;try{json=JSON.stringify(value)}catch(error){return Promise.reject(error)}if(typeof json!=="string")return Promise.reject(new TypeError("save requires a JSON value."));if(encoder.encode(json).length>262144)return Promise.reject(new Error("Visual state exceeds 256 KiB."));return new Promise((resolve,reject)=>{if(!nextSave)nextSave={json,waiters:[]};nextSave.json=json;nextSave.waiters.push({resolve,reject});clearTimeout(saveTimer);saveTimer=setTimeout(post,Math.max(0,50-(performance.now()-lastPost)))})};
Object.defineProperty(window,"remotecoder",{value:Object.freeze({
async send(text){if(typeof text!=="string"||!text.trim()||encoder.encode(text).length>16384)throw new TypeError("send requires non-empty text of at most 16 KiB.");if(performance.now()-gesture>5000)throw new Error("Sending needs a tap.");if(sending)throw new Error("This visual is still sending a message.");gesture=-Infinity;sending=true;try{post();await request("send",{text})}finally{sending=false}},
load:()=>loading??=request("load").then((json)=>json===null?null:JSON.parse(json)).finally(()=>{loading=undefined}),
save,
async run(argv,options={}){if(running>=4)throw new Error("This page already has four commands running.");running++;try{const timeoutMs=options?.timeoutMs;if(timeoutMs!=null&&!Number.isFinite(timeoutMs))throw new TypeError("run timeoutMs must be a finite number.");return await request("run",{argv,cwd:options?.cwd,timeoutMs})}finally{running--}},
sent:null})});
addEventListener("pagehide",()=>post());
document.addEventListener("visibilitychange",()=>{if(document.hidden)post()});
const reported=new Set();
const reportError=(raw)=>{if(reported.size>=5)return;const bytes=new Uint8Array(500);const{written}=encoder.encodeInto(String(raw).slice(0,500),bytes);const message=new TextDecoder().decode(bytes.subarray(0,written));if(reported.has(message))return;reported.add(message);request("error",{message}).catch(()=>{})};
addEventListener("error",(event)=>{if(event.message)reportError(event.message)});
addEventListener("unhandledrejection",(event)=>reportError(event.reason));
})();</script>`;

export function visualDocument(html: string): string {
  return `<!doctype html>${prelude}${bridge}${html}`;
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

async function cappedBytes(response: Response, subject: string) {
  const declared = Number(response.headers.get("content-length") ?? 0);
  if (declared > maximumVisualBytes) throw new Error(`${subject} exceeds 2 MiB`);
  const reader = response.body?.getReader();
  if (!reader) throw new Error(`${subject} has no content`);
  const chunks: Uint8Array[] = [];
  let length = 0;
  for (;;) {
    const chunk = await reader.read();
    if (chunk.done) break;
    length += chunk.value.byteLength;
    if (length > maximumVisualBytes) {
      await reader.cancel();
      throw new Error(`${subject} exceeds 2 MiB`);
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
