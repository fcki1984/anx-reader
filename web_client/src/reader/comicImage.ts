export type Scan = {
  width: number;
  height: number;
  left: number;
  top: number;
  right: number;
  bottom: number;
};

export function scanSize(img: HTMLImageElement, trim: boolean): Scan {
  const width = img.naturalWidth,
    height = img.naturalHeight;
  const full = { width, height, left: 0, right: 0, top: 0, bottom: 0 };
  if (!trim || width < 32 || height < 32 || width * height > 4000000) return full;
  const canvas = document.createElement('canvas');
  try {
    canvas.width = width;
    canvas.height = height;
    const context = canvas.getContext('2d', { willReadFrequently: true });
    if (!context) return full;
    context.drawImage(img, 0, 0);
    return comicMargins(context.getImageData(0, 0, width, height).data, width, height) ?? full;
  } catch {
    return full;
  } finally {
    canvas.width = canvas.height = 0;
  }
}

// Match comic_margins.dart. A single dark or transparent pixel protects
// that edge. Large empty space can be intentional and remains visible.
export function comicMargins(rgba: Uint8ClampedArray, width: number, height: number): Scan | null {
  function edge(origin: number, step: number, stride: number, length: number, depth: number) {
    for (let n = 0; n <= Math.floor(depth / 5); n++) {
      let i = (origin + n * step) * 4;
      for (let j = 0; j < length; j++, i += stride * 4) {
        if (rgba[i] < 249 || rgba[i + 1] < 249 || rgba[i + 2] < 249 || rgba[i + 3] !== 255)
          return Math.max(0, n - Math.max(2, Math.floor(depth / 250)));
      }
    }
    return -1;
  }
  const left = edge(0, 1, width, height, width),
    right = edge(width - 1, -1, width, height, width);
  const top = edge(0, width, 1, width, height),
    bottom = edge(width * (height - 1), -width, 1, width, height);
  if ([left, right, top, bottom].includes(-1)) return null;
  return { width, height, left, right, top, bottom };
}
