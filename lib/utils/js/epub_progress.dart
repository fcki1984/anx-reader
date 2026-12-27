/// Installed in the main native WebView after Foliate has restored its history.
/// A view relocation alone is just a new screen layout. Renderer events still
/// carry the navigation reason, and history preserves explicit point targets.
const watchEpubProgress = r'''
(() => {
  const view = window.reader.view;
  const { renderer, history, isFixedLayout } = view;
  if (view.anxWatchingProgress) return;
  view.anxWatchingProgress = true;
  let section = isFixedLayout ? renderer.index : renderer.getContents()[0]?.index;
  let previous = view.lastLocation?.cfi;
  let scrolling = false, jumping = 0, back, narrated;
  const report = (target, fraction = view.lastLocation?.fraction, seekId) => {
    const cfi = typeof target === 'string' && target.startsWith('epubcfi(')
      ? target : view.lastLocation?.cfi;
    if (cfi && Number.isFinite(fraction))
      window.flutter_inappwebview.callHandler('onReadingPosition', { cfi, percentage: fraction, seekId });
  };
  const mark = event => {
    if (event.ctrlKey || event.touches?.length > 1) return;
    if (renderer.getAttribute('flow') === 'scrolled') scrolling = true;
  };
  const listen = doc => {
    for (const type of ['wheel', 'touchmove'])
      doc?.addEventListener(type, mark, { passive: true, capture: true });
  };
  listen(document);
  for (const { doc } of renderer.getContents()) listen(doc);
  renderer.addEventListener('load', ({ detail }) => listen(detail.doc));
  renderer.addEventListener('relocate', ({ detail: { reason, index } }) => {
    const cfi = view.lastLocation?.cfi;
    const changed = cfi && previous !== cfi;
    const crossed = !isFixedLayout && section != null && index !== section;
    const focus = renderer.inert && cfi && !cfi.includes(',');
    const scroll = reason === 'scroll' && scrolling;
    const speaking = view.oldValue && narrated !== view.oldValue;
    narrated = view.oldValue;
    previous = cfi;
    section = index;
    scrolling = false;
    const target = back;
    back = undefined;
    if (jumping) return;
    if (target !== undefined) report(target);
    else if (changed && (crossed || reason === 'page' || reason === 'snap' || scroll || focus || speaking))
      report(speaking ? narrated : undefined);
  });
  history.addEventListener('popstate', e => { back = e.detail.state; }, true);
  history.addEventListener('pushstate', e => { if (!jumping) report(e.detail); });

  // Do not publish intermediate chapters during verified searches, failed
  // jumps or coalesced slider seeks. Flutter commits a verified search itself.
  const verified = window.goToCfiVerified;
  window.goToCfiVerified = async (...args) => {
    jumping++;
    try { return await verified(...args); } finally { jumping--; }
  };
  const seek = window.goToPercent;
  window.goToPercent = async (...args) => {
    jumping++;
    try {
      const ok = await seek(...args);
      if (ok) report(undefined, undefined, args[1]);
      return ok;
    } finally { jumping--; }
  };
  window.anxContinueAt = async (cfi, fraction) => {
    jumping++;
    try {
      const resolved = await view.goTo(cfi);
      if (resolved && (await view.verifiedLocation(resolved.index)).resolved)
        report(cfi, fraction);
    } finally { jumping--; }
  };
})();
''';
