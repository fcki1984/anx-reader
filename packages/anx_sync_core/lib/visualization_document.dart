import 'dart:convert';
import 'dart:math';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;

const visualizationMaxBytes = 256 * 1024;

bool visualizationFits(String html) =>
    html.length <= visualizationMaxBytes &&
    utf8.encode(html).length <= visualizationMaxBytes;

/// Builds a standalone document for an isolated, network-disabled WebView.
/// Never install a native bridge, grant permissions or allow navigation in this
/// WebView. The host can only poll anxReady(), anxFailed() and anxTakeDraft().
///
/// Only the trusted renderer touches the DOM. Visualization code runs in an
/// opaque-origin worker, with a small DOM facade and no page or native handles.
String visualizationDocument({
  required String html,
  required bool dark,
  required String language,
  String? errorText,
  // Optional channel for a sandboxed web host. Native WebViews poll instead.
  String? webChannel,
}) {
  final random = Random.secure();
  final nonce = base64Encode(List.generate(18, (_) => random.nextInt(256)));
  final locale =
      RegExp(r'^[a-zA-Z]{2,8}(-[a-zA-Z0-9]{1,8})*$').hasMatch(language) &&
              language.length <= 64
          ? language
          : 'en';
  final context = {
    'theme': dark ? 'dark' : 'light',
    'language': locale,
    'direction':
        const {'ar', 'fa', 'he', 'ur'}.contains(locale.split('-').first)
            ? 'rtl'
            : 'ltr',
    'textScale': '1',
    'web': webChannel != null,
  };
  final error = errorText ??
      (locale.startsWith('zh')
          ? '部分交互未能加载，可查看原回复。'
          : 'Some controls could not load. The original reply is still available.');
  final csp = "default-src 'none'; script-src 'nonce-$nonce'; "
      "script-src-attr 'none'; style-src 'unsafe-inline'; "
      "img-src data:; connect-src 'none'; object-src 'none'; "
      "base-uri 'none'; form-action 'none'; frame-src 'none'; worker-src blob:";
  final head =
      '''<!doctype html><html lang="$locale" dir="${context['direction']}" data-theme="${context['theme']}"><head>
<meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="$csp">
<meta name="referrer" content="no-referrer">
<meta http-equiv="x-dns-prefetch-control" content="off">
<meta name="viewport" content="width=device-width, initial-scale=1">''';
  final source = webChannel != null || visualizationFits(html)
      ? base64Encode(utf8.encode(html))
      : '';
  // JSON strings are not by themselves safe in an HTML script element.
  // Encode the whole inner document again at the outer HTML boundary.
  String literal(Object value) => jsonEncode(value).replaceAll('<', r'\u003c');
  final child = '''$head<style>$_style</style></head>
<body><main id="visualization-root"></main><script nonce="$nonce">
($_renderer)(new TextDecoder().decode(Uint8Array.from(atob('$source'), c => c.charCodeAt(0))),
  ${literal(context)},${literal(_worker)});
</script></body></html>''';
  final payload = base64Encode(utf8.encode(child));
  return '''$head<style>
html,body{height:100%;margin:0;display:flex;flex-direction:column}
iframe{border:0;width:100%;flex:1;min-height:0}
#notice{font:14px/1.5 system-ui;padding:.5rem;color:${dark ? '#eee' : '#333'}}
</style></head><body>
<div id="notice" role="status" hidden>${const HtmlEscape().convert(error)}</div>
<iframe sandbox="allow-scripts" referrerpolicy="no-referrer"
 allow="camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'; payment 'none'; fullscreen 'none'"></iframe>
<script nonce="$nonce">
(() => {
  const frame = document.querySelector('iframe');
  const notice = document.getElementById('notice');
  let ready = false, failed = false, draft = '';
  const channel = ${literal(webChannel ?? '')};
  const report = (state, text) => {
    if (channel && parent !== window) parent.postMessage({channel, state, text}, '*');
  };
  window.anxReady = () => ready;
  window.anxFailed = () => failed;
  window.anxTakeDraft = () => { const result = draft; draft = ''; return result; };
  function fail() {
    failed = true; ready = false; draft = ''; notice.hidden = false; report('failed');
  }
  window.addEventListener('pagehide', fail, {once:true});
  window.addEventListener('message', event => {
    if (failed || event.source !== frame.contentWindow || event.origin !== 'null') return;
    if (event.data === 'ready') { ready = true; report('ready'); }
    if (event.data === 'failed') fail();
    const text = event.data?.draft;
    if (ready && !draft && typeof text === 'string' && (channel || text.length <= 16000)) {
      draft = text.trim();
      if (draft && channel) report('draft', window.anxTakeDraft());
    }
  });
  setTimeout(() => { if (!ready) fail(); }, 6000);
  try {
    frame.srcdoc = new TextDecoder().decode(Uint8Array.from(atob('$payload'), c => c.charCodeAt(0)));
  } catch (_) { fail(); }
})();
</script></body></html>''';
}

const _style = '''
:root{color-scheme:light;--owui-background:#fff;--owui-text:#202124;--owui-muted:#686b70;--owui-surface:#f5f6f7;--owui-border:#dbdee1;--owui-accent:#2165c7}
:root[data-theme=dark]{color-scheme:dark;--owui-background:#171819;--owui-text:#f2f3f4;--owui-muted:#b1b5b9;--owui-surface:#252729;--owui-border:#46494c;--owui-accent:#85baff}
*{box-sizing:border-box}
body{margin:0;padding:.5rem;font:15px/1.45 system-ui,sans-serif;background:var(--owui-background);color:var(--owui-text);overflow-wrap:anywhere}
button,input,select,textarea{font:inherit;color:inherit;accent-color:var(--owui-accent)}
button,select,textarea{padding:.3rem .6rem;border:1px solid var(--owui-border);border-radius:.375rem;background:var(--owui-surface)}
svg,canvas,img,input{max-width:100%}
button,summary{cursor:pointer}
@media(prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}
''';

// Treat every worker message as hostile, including handcrafted messages that
// bypass the facade. Rebuild static markup with the same tag/attribute policy.
const _renderer = r'''
(source, context, workerCode) => {
  'use strict';
  const root = document.getElementById('visualization-root');
  const notify = data => parent.postMessage(data, '*');
  const nodes = new Map([[0, root]]);
  const svgNS = 'http://www.w3.org/2000/svg';
  const htmlTags = new Set(('article aside section main header footer nav div span p br hr h1 h2 h3 h4 h5 h6 ' +
    'strong b i em s small sub sup code pre blockquote ol ul li dl dt dd figure figcaption ' +
    'table caption col colgroup thead tfoot tbody tr th td label input output select option optgroup ' +
    'textarea button details summary progress meter time mark abbr img canvas').split(' '));
  const svgTags = new Set(('svg g path circle ellipse line polyline polygon rect text tspan title desc ' +
    'defs clipPath mask marker pattern linearGradient radialGradient stop use symbol').split(' '));
  const events = new Set(('click input change pointerdown pointermove pointerup pointercancel ' +
    'mousedown mousemove mouseup mouseenter mouseleave touchstart touchmove touchend keydown keyup toggle focus blur').split(' '));
  const bindings = new Set();
  let worker, timer, url, failed = false, started = false, lastGesture = 0;
  let canvases = 0, styles = 0, totals = 0;
  function fail() {
    if (failed) return;
    failed = true;
    clearInterval(timer);
    worker?.terminate();
    if (url) URL.revokeObjectURL(url);
    notify('failed');
  }
  function cleanCSS(value) {
    // The CSP independently blocks network requests, including CSS requests.
    const normalized = value.replace(/\/\*[\s\S]*?\*\//g, '').replace(/url\(\s*['"]?#[\w.-]+['"]?\s*\)/gi, '');
    return /\\|@import|url\s*\(|image-set\s*\(|paint\s*\(/i.test(normalized) ? '' : value;
  }
  function make(tag, svg) {
    if (svg) return svgTags.has(tag) ? document.createElementNS(svgNS, tag) : null;
    if (!htmlTags.has(tag)) return null;
    if (tag === 'canvas' && ++canvases > 4) throw Error();
    const el = document.createElement(tag);
    if (tag === 'input' || tag === 'textarea') el.autocomplete = 'off';
    return el;
  }
  function attribute(el, key, value) {
    if (typeof key !== 'string' || !/^[a-zA-Z][\w-]*$/.test(key) || key.length > 100) return;
    const k = key.toLowerCase();
    if (k.startsWith('on') || /^(srcdoc|form|action|formaction|download|target|autofocus|contenteditable|is|nonce|srcset|ping|poster|background|autocapitalize|autocomplete)$/.test(k)) return;
    if (value === null) { el.removeAttribute(key); return; }
    if (typeof value !== 'string' || value.length > 262144) return;
    if (k === 'type' && el.localName === 'input' && !/^(range|number|checkbox|radio|text|button)$/.test(value)) return;
    if (k === 'src' && (el.localName !== 'img' || !/^data:image\/(png|jpeg|gif|webp);base64,[a-z0-9+/=]+$/i.test(value))) return;
    if (k === 'href' && (el.localName !== 'use' || !/^#[\w.-]+$/.test(value))) return;
    if (el.localName === 'canvas' && (k === 'width' || k === 'height') && !/^\d{1,4}$/.test(value)) return;
    if (el.localName === 'canvas' && (k === 'width' || k === 'height') && Number(value) > 2048) return;
    if (k === 'style' || /^(fill|stroke|clip-path|mask|filter|marker-)/.test(k)) value = cleanCSS(value);
    el.setAttribute(key, value);
  }
  const scripts = [];
  let serial = 0;
  function copy(parent, input, depth) {
    if (depth > 64 || ++totals > 6000 || nodes.size > 3000) throw Error();
    if (input.nodeType === 3) { parent.append(input.data); return; }
    if (input.nodeType !== 1) return;
    const tag = input.localName;
    if (tag === 'script') {
      if (!input.hasAttribute('src') && !input.hasAttribute('href') && !input.hasAttribute('xlink:href') &&
          /^(|text\/javascript|application\/javascript)$/i.test((input.getAttribute('type') || '').trim())) {
        scripts.push(input.textContent);
      }
      return;
    }
    if (tag === 'style') {
      if (++styles > 64) throw Error();
      const style = document.createElement('style');
      style.textContent = cleanCSS(input.textContent);
      document.head.append(style);
      return;
    }
    const el = make(tag, input.namespaceURI === svgNS);
    if (!el) return;
    for (const a of input.attributes) attribute(el, a.name, a.value);
    el.dataset.anxNode = String(++serial);
    nodes.set(serial, el);
    parent.append(el);
    for (const child of input.childNodes) copy(el, child, depth + 1);
  }
  const box = el => {
    const {x,y,width,height} = el.getBoundingClientRect();
    return {x,y,width,height,left:x,top:y,right:x+width,bottom:y+height};
  };
  function snapshot(el, id) {
    const attrs = Object.fromEntries([...el.attributes].map(a => [a.name, a.value]));
    return {id, tag:el.localName, attrs, parentId:Number(el.parentElement?.dataset.anxNode || 0),
      text:el.children.length ? '' : el.textContent, value:el.value, checked:el.checked, box:box(el)};
  }
  const drawMethods = new Set(('beginPath closePath moveTo lineTo arc arcTo ellipse rect roundRect ' +
    'quadraticCurveTo bezierCurveTo fill stroke clip fillRect clearRect strokeRect fillText strokeText ' +
    'save restore translate rotate scale setTransform resetTransform transform setLineDash').split(' '));
  const drawStyles = new Set(('fillStyle strokeStyle lineWidth lineCap lineJoin font textAlign textBaseline ' +
    'globalAlpha lineDashOffset globalCompositeOperation').split(' '));
  function apply([op,id,key,value]) {
    if (op === 'draft') {
      if (started && lastGesture && performance.now() - lastGesture < 1500 &&
          typeof key === 'string' && (context.web || key.length <= 16000) && key.trim()) {
        lastGesture = 0;
        notify({draft:key});
      }
      return;
    }
    if (!Number.isSafeInteger(id)) return;
    if (op === 'create') {
      if (id >= 0 || nodes.has(id) || nodes.size >= 3000) return;
      const child = make(key, value === true);
      if (child) nodes.set(id, child);
      return;
    }
    const el = nodes.get(id);
    if (!el) return;
    switch (op) {
      case 'attr': attribute(el, key, value); break;
      case 'text': if (typeof key === 'string' && (context.web || key.length <= 262144)) el.textContent = key; break;
      case 'value': if (typeof key === 'string' && (context.web || key.length <= 16000) && 'value' in el) el.value = key; break;
      case 'checked': if (el.localName === 'input') el.checked = key === true; break;
      case 'style': if (typeof key === 'string' && typeof value === 'string') el.style.setProperty(key, cleanCSS(value)); break;
      case 'remove': if (id !== 0) el.remove(); break;
      case 'append': if (key !== 0 && nodes.has(key)) el.append(nodes.get(key)); break;
      case 'listen':
        if (!events.has(key) || bindings.has(id + ':' + key)) break;
        if (bindings.size >= 3000) throw Error();
        bindings.add(id + ':' + key);
        el.addEventListener(key, event => {
          if (!event.isTrusted || failed) return;
          if (key === 'click' || (key === 'keydown' && event.key === 'Enter')) {
            lastGesture = performance.now() || 1;
          }
          const point = event.touches?.[0] || event;
          worker.postMessage({id, type:key, value:el.value, checked:el.checked, box:box(el),
            clientX:point.clientX, clientY:point.clientY, key:event.key,
            offsetX:event.offsetX, offsetY:event.offsetY, buttons:event.buttons});
        });
        break;
      case 'draw': {
        if (el.localName !== 'canvas') break;
        const ctx = el.getContext('2d');
        if (drawStyles.has(key) && ['number','string'].includes(typeof value)) ctx[key] = value;
        if (drawMethods.has(key) && Array.isArray(value) && value.length <= 10 &&
            value.every(v => Number.isFinite(v) || typeof v === 'boolean' ||
              (typeof v === 'string' && v.length <= 4096) ||
              (key === 'setLineDash' && Array.isArray(v) && v.length <= 64 && v.every(Number.isFinite)))) {
          ctx[key](...value);
        }
        break;
      }
    }
  }
  try {
    const template = document.createElement('template');
    template.innerHTML = source;
    for (const node of template.content.childNodes) copy(root, node, 0);
    if (!root.children.length && !root.textContent.trim() && !scripts.length) return fail();
    if (!scripts.length) { notify('ready'); return; }
    context.reducedMotion = matchMedia('(prefers-reduced-motion: reduce)').matches;
    const config = JSON.stringify({context, nodes:[...nodes].map(([id,el]) => snapshot(el,id))});
    url = URL.createObjectURL(new Blob(['(',workerCode,')(',config,');\n',scripts.join('\n;\n'),
      '\n;postMessage("ready");'], {type:'text/javascript'}));
    worker = new Worker(url);
    worker.onerror = event => { event.preventDefault(); fail(); };
    worker.onmessageerror = fail;
    // A non-yielding script must not freeze the host or consume a worker
    // forever. Bound the changes accepted between heartbeats as well.
    let pending = 0, last = performance.now(), count = 0, textSize = 0;
    worker.onmessage = event => {
      if (failed) return;
      const data = event.data;
      if (data === 'ready' && !started) {
        URL.revokeObjectURL(url);
        started = true; notify('ready'); return;
      }
      if (data === pending) { pending = 0; return; }
      if (!Array.isArray(data) || data.length > 4 || ++count > 16000) return fail();
      // A draft is gated by a single trusted gesture, never inserted into
      // the DOM. Keep the independent mutation and heartbeat guards.
      if (context.web && data[0] === 'draft') { apply(data); return; }
      for (const item of data) if (typeof item === 'string') textSize += item.length;
      if (textSize > 524288) return fail();
      try { apply(data); } catch (_) { fail(); }
    };
    timer = setInterval(() => {
      count = 0;
      textSize = 0;
      if (document.hidden) { pending = 0; return; }
      const now = performance.now();
      if (pending && now - last > 2400) return fail();
      if (!pending) { last = now; pending = Math.random() + 1; worker.postMessage(pending); }
    }, 500);
    window.addEventListener('pagehide', fail, {once:true});
  } catch (_) { fail(); }
}
''';

// Synchronous reads use the initial layout, local writes and the latest event.
// The worker has no access to the actual DOM, even through reflected methods.
const _worker = r'''
config => {
  'use strict';
  const {context, nodes} = config;
  const send = self.postMessage.bind(self);
  // Worker CSP and the opaque origin are the security boundary. Do not expose
  // extra worker creation, network or storage APIs to ordinary model code.
  for (const k of ['Worker','SharedWorker','WebSocket','WebTransport','EventSource',
      'XMLHttpRequest','fetch','importScripts','BroadcastChannel','indexedDB','caches']) {
    Object.defineProperty(self,k,{value:undefined});
  }
  const byKey = new Map(), listeners = new Map();
  let next = 0;
  function listen(el, type, fn) {
    if (typeof fn !== 'function') return;
    const k = el._key + ':' + type;
    if (!listeners.has(k)) { listeners.set(k, new Set()); send(['listen',el._key,type]); }
    listeners.get(k).add(fn);
  }
  function matches(el, selector) {
    const m = /^([\w-]+|\*)?([.#][\w-]+)?(?:\[([\w-]+)(?:=["']?([^'"\]]+)["']?)?\])?$/.exec(selector);
    if (!m) return false;
    const [,tag,mark,attr,value] = m;
    if (tag && tag !== '*' && el.tagName !== tag.toUpperCase()) return false;
    if (mark && !(mark[0] === '#' ? el.id === mark.slice(1) : el.classList.contains(mark.slice(1)))) return false;
    return !attr || (value == null ? el.hasAttribute(attr) : el.getAttribute(attr) === value);
  }
  function select(root, selector) {
    const found = new Set();
    for (const query of selector.split(',')) {
      let parents = [root];
      for (const part of query.trim().split(/\s+/)) {
        const choices = [];
        function visit(parent) {
          for (const el of parent.children) {
            if (matches(el,part)) choices.push(el);
            visit(el);
          }
        }
        parents.forEach(visit);
        parents = choices;
      }
      parents.forEach(el=>found.add(el));
    }
    return [...found];
  }
  const kebab = name => name.replace(/[A-Z]/g, c => '-' + c.toLowerCase());
  class Element {
    constructor({id,tag,attrs={},text='',value='',checked=false,box={}}) {
      this._key=id; this.tagName=tag.toUpperCase(); this._attrs=Object.assign(Object.create(null),attrs);
      this._text=text; this._value=value; this._checked=checked; this._box=box;
      this.children=[]; this.parentElement=null;
      byKey.set(id,this);
      this.style = new Proxy({
        setProperty:(name,v)=>send(['style',id,name,String(v)]),
        removeProperty:name=>send(['style',id,name,''])
      },{set:(o,k,v)=>{ o[k]=v; send(['style',id,kebab(k),String(v)]); return true; }});
      this.dataset = new Proxy({},{
        get:(_,k)=>this.getAttribute('data-'+kebab(k)) ?? undefined,
        set:(_,k,v)=>{this.setAttribute('data-'+kebab(k),v);return true;}
      });
      const names = () => this.className.split(/\s+/).filter(Boolean);
      this.classList = {
        contains:k=>names().includes(k),
        add:(...keys)=>{ this.className=[...new Set([...names(),...keys])].join(' '); },
        remove:(...keys)=>{ this.className=names().filter(k=>!keys.includes(k)).join(' '); },
        toggle:(k,b)=>{ const add=b ?? !this.classList.contains(k);
          if(add)this.classList.add(k); else this.classList.remove(k);return add; }
      };
    }
    get textContent() {return this._text+this.children.map(c=>c.textContent).join('');}
    set textContent(v) {this._text=String(v ?? '');this.children=[];send(['text',this._key,this._text]);}
    get innerText() {return this.textContent;}
    set innerText(v) {this.textContent=v;}
    get innerHTML() {return this.textContent;}
    set innerHTML(v) {if(v!=='')throw Error('Use textContent or appendChild');this.textContent='';}
    get value() {return this._value;}
    set value(v) {this._value=String(v);send(['value',this._key,this._value]);}
    get checked() {return this._checked;}
    set checked(v) {this._checked=!!v;send(['checked',this._key,this._checked]);}
    get clientWidth() {return this._box.width || 0;}
    get clientHeight() {return this._box.height || 0;}
    getBoundingClientRect() {return {...this._box};}
    getAttribute(k) {return this._attrs[k] ?? null;}
    hasAttribute(k) {return this.getAttribute(k)!==null;}
    setAttribute(k,v) {this._attrs[k]=String(v);send(['attr',this._key,k,String(v)]);}
    removeAttribute(k) {delete this._attrs[k];send(['attr',this._key,k,null]);}
    querySelectorAll(s) {return select(this,s);}
    querySelector(s) {return select(this,s)[0] || null;}
    addEventListener(type,fn) {listen(this,type,fn);}
    removeEventListener(type,fn) {listeners.get(this._key+':'+type)?.delete(fn);}
    remove() {
      if(this.parentElement)this.parentElement.children=this.parentElement.children.filter(c=>c!==this);
      this.parentElement=null; send(['remove',this._key]);
    }
    appendChild(child) {
      if(child.parentElement)child.remove();
      child.parentElement=this;this.children.push(child);send(['append',this._key,child._key]);return child;
    }
    append(...children) {children.forEach(child=>this.appendChild(child));}
    replaceChildren(...children) {this.textContent='';this.append(...children);}
    getContext(type) {
      if (this.tagName !== 'CANVAS' || type !== '2d') return null;
      const draw=(name,value)=>send(['draw',this._key,name,value]);
      return this._ctx ??= new Proxy({canvas:this},{
        get:(o,k)=>o[k] ?? ((...args)=>draw(k,args)),
        set:(o,k,v)=>{o[k]=v;draw(k,v);return true;}
      });
    }
  }
  for(const name of ['id','className','width','height','min','max','step','type','hidden','disabled']) {
    const attr = name === 'className' ? 'class' : name;
    Object.defineProperty(Element.prototype,name,{
      get() {
        if(name==='hidden'||name==='disabled')return this.hasAttribute(attr);
        if(name==='width'||name==='height')return Number(this.getAttribute(attr) || (name==='width'?300:150));
        return this.getAttribute(attr) || '';
      },
      set(v) {
        if((name==='hidden'||name==='disabled')&&!v)this.removeAttribute(attr);
        else this.setAttribute(attr,v);
      }
    });
  }
  for(const node of nodes) {
    const el=new Element(node);
    if(node.id!==0){el.parentElement=byKey.get(node.parentId);el.parentElement.children.push(el);}
  }
  const root=byKey.get(0);
  function create(tag,svg) {
    const id=--next;
    send(['create',id,tag,svg]);
    return new Element({id,tag});
  }
  self.document={
    body:root,documentElement:root,
    getElementById:id=>[...byKey.values()].find(el=>el.id===id) || null,
    querySelector:s=>root.querySelector(s),querySelectorAll:s=>root.querySelectorAll(s),
    createElement:tag=>create(tag,false),createElementNS:(ns,tag)=>create(tag,ns==='http://www.w3.org/2000/svg'),
    addEventListener:(type,fn)=>type==='DOMContentLoaded'?queueMicrotask(fn):listen(root,type,fn)
  };
  self.window=self;
  self.innerWidth=root.clientWidth;
  self.openwebui=Object.freeze({
    context:Object.freeze(context),
    sendMessage(text) {
      if (typeof text==='string' && text.trim() && (context.web || text.length<=16000)) send(['draft',0,text]);
      // Only a draft was requested. The worker never learns the reader's decision.
      return Promise.resolve({sent:false});
    }
  });
  self.addEventListener('message',({data})=>{
    if(typeof data==='number'){send(data);return;}
    const {id,type,value,checked,box}=data;
    const el=byKey.get(id);
    if(!el)return;
    el._value=value;el._checked=checked;el._box=box;
    const event={...data,target:el,currentTarget:el,preventDefault(){},stopPropagation(){}};
    for(const fn of listeners.get(id+':'+type) || [])fn.call(el,event);
  });
}
''';

/// Native callers keep their original WebView limits. Older messages may
/// lack a text alternative, so only newly accepted calls require one.
abstract final class VisualizationInput {
  static const _maxText = 4096;
  static const description =
      'Call this tool before explaining when the reader wants to vary inputs, '
      'explore a relationship or try an interactive example. Skip simple facts. '
      'Use established facts. Include a short standalone answer in text and in your final reply. '
      'Keep it small. Use plain offline HTML and one classic inline script at the end. '
      'For a calculator, a labeled input and live output suffice. '
      'Use getElementById/querySelector, addEventListener, textContent, '
      'value, checked, style, classList, setAttribute or canvas 2D. '
      'No innerHTML, onclick, onload, forms, links, libraries, CDN or network. '
      'A button may call openwebui.sendMessage(text) to suggest a draft '
      'for reader confirmation. Never claim it was sent.';
  static const schema = <String, dynamic>{
    'type': 'object',
    'properties': {
      'title': {
        'type': 'string',
        'description': 'Short title, up to 160 characters'
      },
      'text': {
        'type': 'string',
        'description':
            'Plain text alternative with the main result, up to 4096 characters. No markup.',
      },
      'html': {
        'type': 'string',
        'description': 'Complete local view, up to 256 KiB'
      },
      'sources': {
        'type': 'array',
        'items': {'type': 'integer'},
        'description':
            'Optional evidence numbers from this turn used in the view'
      },
    },
    'required': ['title', 'text', 'html'],
    'additionalProperties': false,
  };
  static String? textFromInput(Map<String, dynamic> input, {bool web = false}) {
    final value = input['text'];
    if (value is! String ||
        (!web && value.length > _maxText) ||
        value.trim().isEmpty) {
      return null;
    }
    return value.trim();
  }

  /// Older chats sometimes contain static labels and no accompanying reply.
  /// Read those on demand, without executing the document or exposing scripts.
  static String legacyText(String source, {bool web = false}) {
    if (!web && !visualizationFits(source)) return '';
    final body = html.parse(source).body;
    if (body == null) return '';
    final labels = <String>[];
    final pending = [for (final node in body.nodes.reversed) node];
    while (pending.isNotEmpty) {
      final node = pending.removeLast();
      if (node is dom.Text) {
        final label = node.data.trim();
        if (label.isNotEmpty) labels.add(label);
      } else if (node is dom.Element &&
          !const {'style', 'script', 'template', 'iframe', 'object'}
              .contains(node.localName) &&
          !node.attributes.containsKey('hidden')) {
        pending.addAll(node.nodes.reversed);
      }
    }
    return labels.join('\n');
  }

  static void validate(Map<String, dynamic> input, {bool web = false}) {
    final title = input['title'];
    final html = input['html'];
    final sources = input['sources'];
    // Older saved calls did not carry a text alternative.
    if (input.keys.any((key) =>
            !const {'title', 'text', 'html', 'sources'}.contains(key)) ||
        (input.containsKey('text') && textFromInput(input, web: web) == null) ||
        title is! String ||
        title.trim().isEmpty ||
        (!web && title.length > 160) ||
        html is! String ||
        (!web && !visualizationFits(html)) ||
        html.trim().isEmpty ||
        (sources != null &&
            (sources is! List ||
                (!web && sources.length > 64) ||
                sources.any((n) => n is! int || n < 1)))) {
      if (web) {
        throw const FormatException(
            'Use a title, plain text answer, local HTML and optional positive source numbers.');
      }
      throw const FormatException(
          'Use a short title, text answer, local HTML up to 256 KiB and optional positive source numbers. '
          'If the view is too large, answer in plain text.');
    }
  }

  static void validateMarkup(Map<String, dynamic> input, {bool web = false}) {
    validate(input, web: web);
    // The isolated viewer drops these dependencies. Tell the model while
    // it can still correct its work, before accepting a dead control.
    final document = html.parse(input['html'] as String);
    for (final element in document.querySelectorAll('*')) {
      if ((element.localName == 'script' &&
              (element.attributes.containsKey('src') ||
                  element.attributes.containsKey('href') ||
                  element.attributes['type'] == 'module')) ||
          element.attributes.keys.any(
              (key) => key is String && key.toLowerCase().startsWith('on'))) {
        throw const FormatException(
            'Offline view cannot use external scripts, modules or inline event attributes. '
            'Use a plain input and output with addEventListener in a final inline script. '
            'Omit third-party charts.');
      }
    }
  }
}
