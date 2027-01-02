// Only scroll the list owning the reply. The book, surrounding dialogs and
// the parallel reading pane may have independent scroll positions.
export function focusMessage(list: HTMLElement, noteKey: string) {
  const item = Array.from(list.querySelectorAll<HTMLElement>('[data-thread-note]')).find(
    (el) => el.dataset.threadNote === noteKey,
  );
  if (!item) return;
  item.focus({ preventScroll: true });
  const here = item.getBoundingClientRect(),
    view = list.getBoundingClientRect();
  list.scrollTop += here.top - view.top - Math.max(0, (view.height - here.height) / 2);
}
