// Match headings away from the rendering thread. Report forward progress
// while scanning large documents so only a stalled expression times out.
self.onmessage = ({ data: { pattern, labels } }) => {
    const matches = []
    let last = performance.now()
    for (const label of labels) {
        matches.push(label !== null && pattern.test(label))
        if (performance.now() - last > 100) {
            self.postMessage(null)
            last = performance.now()
        }
    }
    self.postMessage(matches)
}
