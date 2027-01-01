// A scan reuses its worker across the spine and sends one document at a time.
export function headingMatcher(url, pattern) {
    const worker = new Worker(url)
    return {
        close: () => worker.terminate(),
        match: labels => new Promise((resolve, reject) => {
            let timer
            const arm = () => {
                clearTimeout(timer)
                timer = setTimeout(() => reject(Error('分章表达式处理超时，请调整后重试。')), 2000)
            }
            worker.onmessage = ({ data }) => {
                if (data === null) return arm()
                clearTimeout(timer)
                resolve(data)
            }
            worker.onerror = worker.onmessageerror = () => {
                clearTimeout(timer)
                reject(Error('无法处理分章表达式，请重试。'))
            }
            worker.postMessage({ pattern, labels })
            arm()
        }),
    }
}
