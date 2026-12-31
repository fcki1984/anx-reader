// Match the server without normalizing unrelated provider paths, ports or
// schemes. Only a bare authority (with or without /) implies /search.
export function searchEndpoint(address: string) {
  const url = address.trim();
  const root = /^(https?:\/\/[^/?#\\\s@]+)\/?$/.exec(url);
  return root ? root[1] + '/search' : url;
}

export function sameSearchTarget(saved?: string, draft?: string) {
  return !!saved && !!draft && searchEndpoint(saved) === searchEndpoint(draft);
}
