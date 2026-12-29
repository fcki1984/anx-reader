// The displayed chapter stays non-scriptable. Keep Foliate's live Range,
// pagination and highlights there. Run the book's exercise on its own copy of
// the original chapter, without the reader, translations, notes or credentials.
function exercisePage() {
  // Refuse to run a book if an embedding WebView exposes its privileged
  // bridge here, or if this document did not receive an opaque origin.
  if (self === top || window.origin !== 'null' || window.flutter_inappwebview?.callHandler) return;
  // Android may still install the raw Java object in every frame, and
  // WebView2 exposes its native transport separately from the Flutter API.
  // Suppress both before parsing book markup. If a browser does not allow
  // this, leave the chapter passive. The host also rejects subframe calls.
  try {
    const hidden = { value: undefined, writable: false, configurable: false };
    if (window.flutter_inappwebview) Object.defineProperty(window, 'flutter_inappwebview', hidden);
    if (window.chrome?.webview) Object.defineProperty(window, 'chrome', hidden);
  } catch {
    return;
  }
  window.addEventListener('message', function start(event) {
    if (event.source !== parent || event.ports.length !== 1) return;
    window.removeEventListener('message', start);
    const port = event.ports[0];
    const { html, scripts, onload } = event.data;
    const run = (text) => {
      const node = document.createElement('script');
      node.textContent = text;
      document.head.appendChild(node);
    };
    document.body.innerHTML = html;
    // Keep source indices even if HTML parsing normalized the XHTML tree.
    const nodes = [];
    const index = new Map();
    for (const node of document.querySelectorAll('[data-anx-exercise]')) {
      const id = Number(node.getAttribute('data-anx-exercise'));
      nodes[id] = node;
      index.set(node, id);
    }
    // Only send changed fields. A layout change on the reading side must
    // never cause an unrelated untouched paragraph to be replaced.
    const snapshot = (node) => ({
      hidden: node.hidden,
      display: node.style?.display,
      open: node.open,
      disabled: node.disabled,
      checked: node.checked,
      value: node.value,
      text: node.childElementCount ? null : node.textContent,
    });
    const previous = nodes.map(snapshot);
    function publish() {
      const changes = [];
      nodes.forEach((node, id) => {
        if (!node.isConnected) return;
        const state = snapshot(node);
        const delta = {};
        for (const field in state) if (state[field] !== previous[id]?.[field]) delta[field] = state[field];
        if (Object.keys(delta).length) {
          changes.push([id, delta]);
          previous[id] = state;
        }
      });
      if (changes.length) port.postMessage({ changes });
    }
    // A single button click can update several nodes. Publish only once per
    // change batch, also covering form property changes that do not mutate DOM.
    let queued = false;
    function schedulePublish() {
      if (queued) return;
      queued = true;
      queueMicrotask(() => {
        queued = false;
        publish();
      });
    }
    new MutationObserver(schedulePublish).observe(document.body, {
      subtree: true,
      childList: true,
      characterData: true,
      attributes: true,
    });
    const clickable = new Set();
    const listen = EventTarget.prototype.addEventListener;
    EventTarget.prototype.addEventListener = function (name, ...args) {
      if (name === 'click' && index.has(this)) clickable.add(index.get(this));
      return listen.call(this, name, ...args);
    };
    port.onmessage = ({ data: { id, type, value, checked, open, key } }) => {
      const node = nodes[id];
      if (!node) return;
      if (type === 'click') {
        node.click();
      } else if (type === 'toggle') {
        if (typeof open === 'boolean') node.open = open;
      } else {
        if (value !== undefined) node.value = value;
        if (checked !== undefined) node.checked = checked;
        node.dispatchEvent(
          type === 'keydown'
            ? new KeyboardEvent(type, { key, bubbles: true, cancelable: true })
            : new Event(type, { bubbles: true }),
        );
      }
      schedulePublish();
    };
    // These are classic scripts in document order, after the chapter DOM
    // is ready. This context has neither a library origin nor network access.
    for (const code of scripts) run(code);
    if (onload) document.body.setAttribute('onload', onload);
    document.dispatchEvent(new Event('DOMContentLoaded', { bubbles: true }));
    window.dispatchEvent(new Event('load'));
    nodes.forEach((node, id) => {
      if (node.onclick) clickable.add(id);
    });
    port.postMessage({ clickable: [...clickable] });
    schedulePublish();
  });
}

const runner =
  '<!doctype html><meta charset="utf-8">' +
  '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; ' +
  "style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'\">" +
  '<meta name="referrer" content="no-referrer"><body><script>(' +
  exercisePage.toString() +
  ')()</script>';

const active =
  'button,input,textarea,select,option,label,details,summary,[role=button],[onclick],[oninput],[onchange]';
const passive = 'script,style,link,meta,base,object,embed,iframe,frame,svg,math,noscript,template';
const displayMode = /^(?:none|inline|block|inline-block|flex|grid|)$/;

async function chapterData(book, section, doc) {
  // Do not pay for a second parse of a regular chapter.
  if (!doc.documentElement.hasAttribute('data-anx-exercises')) return;
  const source = await section.createDocument();
  if (!source?.body) return;
  const scripts = [];
  for (const script of source.querySelectorAll('script')) {
    if (script.type && !/^(?:text|application)\/(?:java|ecma)script$/i.test(script.type)) continue;
    const src = script.getAttribute('src');
    if (!src) {
      scripts.push(script.textContent);
      continue;
    }
    // Never use a browser URL to load code. Only entries in this EPUB.
    const href = section.resolveHref(src);
    if (typeof href !== 'string' || /^(?:[a-z]+:|\/\/)/i.test(href)) continue;
    const item = book.resources.getItemByHref(href);
    if (item && /(?:java|ecma)script/i.test(item.mediaType)) {
      const text = await book.loadText(item.href);
      if (text) scripts.push(text);
    }
  }
  const body = source.body;
  const onload = body.getAttribute('onload');
  if (
    !scripts.length &&
    !onload &&
    !body.querySelector('[onclick],[oninput],[onchange],[onkeydown],[ontoggle]')
  )
    return;
  for (const child of body.querySelectorAll(passive)) child.remove();
  for (const child of body.querySelectorAll('*')) {
    // Preserve the initial state for answers toggled via style.display.
    // Other inline CSS belongs only to the visible book.
    const display = child.style?.display;
    for (const attr of [...child.attributes]) {
      if (
        !/^(?:id|class|type|role|for|name|value|checked|selected|disabled|open|hidden|on[a-z]+|data-[\w-]+|aria-[\w-]+)$/i.test(
          attr.name,
        ) ||
        attr.name === 'data-anx-exercise'
      )
        child.removeAttributeNode(attr);
    }
    if (display && displayMode.test(display)) child.style.display = display;
  }
  // Prefer IDs. For unnamed fields, align by element type without counting
  // any content inserted by the translation or annotation layers.
  const groups = new Map();
  for (const child of doc.body.querySelectorAll('*')) {
    if (child.closest(passive + ',[data-translation-mark],[data-anx-layout-break]')) continue;
    if (!groups.has(child.localName)) groups.set(child.localName, []);
    groups.get(child.localName).push(child);
  }
  const targets = [];
  const counts = new Map();
  for (const child of body.querySelectorAll('*')) {
    const tag = child.localName;
    const ordinal = counts.get(tag) ?? 0;
    counts.set(tag, ordinal + 1);
    const target = child.id ? doc.getElementById(child.id) : groups.get(tag)?.[ordinal];
    if (!target || target.localName !== tag || target.id !== child.id || !doc.body.contains(target)) continue;
    child.setAttribute('data-anx-exercise', String(targets.length));
    targets.push(target);
  }
  return { targets, content: { html: body.innerHTML, scripts, onload } };
}

// This is the entire write interface from an opaque chapter to the visible
// one. In particular it cannot set URLs, stylesheets, HTML, handlers or IDs.
function apply(node, change) {
  if (!node?.isConnected || !change || typeof change !== 'object') return;
  if (typeof change.text === 'string' && !node.childElementCount && node.textContent !== change.text)
    node.textContent = change.text;
  for (const field of ['hidden', 'disabled', 'open', 'checked'])
    if (typeof change[field] === 'boolean' && field in node) node[field] = change[field];
  if (
    typeof change.value === 'string' &&
    node.matches('input:not([type=file]),textarea,select') &&
    node.value !== change.value
  )
    node.value = change.value;
  if (typeof change.display === 'string' && displayMode.test(change.display))
    node.style.display = change.display;
}

async function start(view, { doc, index }) {
  const section = view.book.sections[index];
  if (!section?.createDocument || !doc?.body) return;
  const data = await chapterData(view.book, section, doc);
  if (!data || !doc.defaultView?.frameElement?.isConnected) return;
  const { targets, content } = data;
  const ids = new Map(targets.map((node, i) => [node, i]));
  const frame = document.createElement('iframe');
  if (!('sandbox' in frame)) return;
  frame.setAttribute('sandbox', 'allow-scripts');
  frame.referrerPolicy = 'no-referrer';
  frame.hidden = true;
  frame.tabIndex = -1;
  // A srcdoc document inherits the reader's full URL as its fallback base,
  // including native file tokens and the Web frame token. A fresh blob has
  // its own address even if the book removes a <base> or the host restricts it.
  const url = URL.createObjectURL(new Blob([runner], { type: 'text/html' }));
  frame.src = url;
  const { port1, port2 } = new MessageChannel();
  const clickable = new Set();
  port1.onmessage = ({ data }) => {
    if (Array.isArray(data?.clickable)) {
      for (const id of data.clickable) if (Number.isInteger(id) && targets[id]) clickable.add(targets[id]);
    }
    if (!Array.isArray(data?.changes)) return;
    for (const change of data.changes) {
      if (Array.isArray(change) && Number.isInteger(change[0])) apply(targets[change[0]], change[1]);
    }
  };
  function forward(event) {
    if (event.defaultPrevented) return;
    let node = event.target;
    while (node && !node.matches?.(active) && !clickable.has(node)) node = node.parentElement;
    if (!node || !ids.has(node)) return;
    // Keep an exercise click out of the reader's page-turn/toggle handler.
    if (event.type === 'click') {
      event.stopPropagation();
      if (node.closest('a,button[type=submit]')) event.preventDefault();
      if (node.matches('label,summary')) return;
    }
    if (node.matches('input[type=file],input[type=password]')) return;
    port1.postMessage({
      id: ids.get(node),
      type: event.type,
      value: node.value,
      checked: node.checked,
      open: node.open,
      key: event.type === 'keydown' ? event.key : undefined,
    });
  }
  // Foliate captures arrows and Space for page turning at document level.
  // Leave native key handling intact when the reader is editing an answer.
  function controlKey(event) {
    if (!event.target?.matches?.('input,textarea,select,button,summary,[contenteditable=true]')) return;
    event.stopPropagation();
    if (!event.ctrlKey && !event.altKey && !event.metaKey && !event.isComposing) forward(event);
  }
  doc.defaultView.addEventListener('keydown', controlKey, true);
  const events = ['click', 'input', 'change', 'toggle'];
  for (const name of events) doc.addEventListener(name, forward, true);
  frame.addEventListener(
    'load',
    () => {
      URL.revokeObjectURL(url);
      frame.contentWindow.postMessage(content, '*', [port2]);
    },
    { once: true },
  );
  doc.defaultView.addEventListener(
    'pagehide',
    () => {
      URL.revokeObjectURL(url);
      port1.close();
      doc.defaultView?.removeEventListener('keydown', controlKey, true);
      frame.remove();
      for (const name of events) doc.removeEventListener(name, forward, true);
    },
    { once: true },
  );
  document.body.appendChild(frame);
}

const enabledViews = new WeakSet();
export function enableExercises(view) {
  if (!view?.renderer || enabledViews.has(view)) return;
  enabledViews.add(view);
  const seen = new WeakSet();
  const activate = (page) => {
    if (!page.doc || seen.has(page.doc)) return;
    seen.add(page.doc);
    const run = () => void start(view, page).catch(() => console.warn('无法加载此章的互动内容，仍可阅读原文。'));
    // Fixed layout may keep an entire spread or offscreen scrolling rows
    // loaded. Do not initialize a page until the reader can actually see it.
    if (!view.isFixedLayout) return run();
    const frame = page.doc.defaultView?.frameElement;
    if (!frame) return;
    const observer = new IntersectionObserver(([entry]) => {
      if (!entry.isIntersecting) return;
      observer.disconnect();
      run();
    });
    observer.observe(frame);
    page.doc.defaultView.addEventListener('pagehide', () => observer.disconnect(), { once: true });
  };
  view.renderer.addEventListener('load', ({ detail }) => activate(detail));
  for (const page of view.renderer.getContents()) activate(page);
}
