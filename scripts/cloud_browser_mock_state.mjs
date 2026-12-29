// One temporary cloud per test run, shared by every browser context in it.
// A restore generation starts from a separate snapshot, even for the same ID.
export function createMockState(onChange) {
  const libraries = new Map();
  return (route) => {
    const req = route.request();
    const headers = req.headers();
    const scope = JSON.stringify([headers['x-anx-library'], headers['x-anx-generation']]);
    if (!libraries.has(scope)) libraries.set(scope, { revision: 0, entries: new Map() });
    const state = libraries.get(scope);
    if (req.method() === 'GET')
      return route.fulfill({
        json: { entries: Object.fromEntries(state.entries), revision: state.revision, full: true },
      });
    if (req.method() !== 'PATCH') return route.fulfill({ status: 405 });
    const { updates } = req.postDataJSON();
    const result = new Map();
    const baseRevision = state.revision;
    for (const { key, previous, value } of updates) {
      const current = state.entries.get(key) ?? null;
      if (current !== previous && current !== value) {
        // The server returns the winning cursor without replacing a newer
        // location or conversation choice. Draft conflicts stop the write.
        if (
          key === 'chat.active-tab' ||
          ['chat.last.', 'chat.position.', 'bookChapter.', 'epub-reference:'].some((p) => key.startsWith(p))
        ) {
          result.set(key, current);
          continue;
        }
        if (process.env.DETAIL) console.error('Mock cloud state conflict', key);
        return route.fulfill({
          status: 409,
          json: { error: 'web_state_changed', message: '云端已有其他修改' },
        });
      }
      result.set(key, value);
    }
    for (const [key, value] of result) {
      if ((state.entries.get(key) ?? null) === value) continue;
      if (value === null) state.entries.delete(key);
      else state.entries.set(key, value);
      state.revision = baseRevision + 1;
    }
    if (state.revision !== baseRevision) onChange?.(state.revision);
    return route.fulfill({
      json: { entries: Object.fromEntries(result), baseRevision, revision: state.revision },
    });
  };
}
