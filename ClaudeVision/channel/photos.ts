/** Cuts and shrinks inspection photos. Kept in plain JavaScript so nothing extra has to be installed on the Mac. */

import jpeg from 'jpeg-js'

type Pixels = { width: number; height: number; data: Uint8Array }

const decode = (file: Uint8Array): Pixels => jpeg.decode(file, { useTArray: true, formatAsRGBA: true, maxMemoryUsageInMB: 1024 })
const encode = ({ width, height, data }: Pixels, quality: number) => jpeg.encode({ width, height, data }, quality).data

function crop({ width, data }: Pixels, x: number, y: number, w: number, h: number): Pixels {
  const out = new Uint8Array(w * h * 4)
  for (let row = 0; row < h; row++) {
    const from = ((y + row) * width + x) * 4
    out.set(data.subarray(from, from + w * 4), row * w * 4)
  }
  return { width: w, height: h, data: out }
}

/** Averages the pixels that fall into each new one, so thin scratches fade instead of vanishing. */
function shrink(p: Pixels, longSide: number): Pixels {
  const ratio = Math.max(p.width, p.height) / longSide
  if (ratio <= 1) return p
  const width = Math.max(1, Math.round(p.width / ratio)), height = Math.max(1, Math.round(p.height / ratio))
  const out = new Uint8Array(width * height * 4)
  for (let y = 0; y < height; y++) {
    const y0 = Math.floor(y * p.height / height), y1 = Math.max(y0 + 1, Math.floor((y + 1) * p.height / height))
    for (let x = 0; x < width; x++) {
      const x0 = Math.floor(x * p.width / width), x1 = Math.max(x0 + 1, Math.floor((x + 1) * p.width / width))
      let r = 0, g = 0, b = 0
      for (let sy = y0; sy < y1; sy++) {
        for (let i = (sy * p.width + x0) * 4, end = (sy * p.width + x1) * 4; i < end; i += 4) {
          r += p.data[i]; g += p.data[i + 1]; b += p.data[i + 2]
        }
      }
      const n = (y1 - y0) * (x1 - x0), o = (y * width + x) * 4
      out[o] = r / n; out[o + 1] = g / n; out[o + 2] = b / n; out[o + 3] = 255
    }
  }
  return { width, height, data: out }
}

const isJpeg = (file: Uint8Array) => file[0] === 0xff && file[1] === 0xd8

/** A copy small enough for the PDF and for email. Anything unreadable comes back as it is. */
export function smallCopy(file: Uint8Array): Uint8Array {
  if (!isJpeg(file) || file.length < 400_000) return file
  try {
    return encode(shrink(decode(file), 1600), 80)
  } catch {
    return file
  }
}

export type Region = { left: number; top: number; width: number; height: number }

/** Cuts a photo into overlapping pieces that keep every pixel, or cuts out one region (0 to 1 of the photo). */
export function pieces(file: Uint8Array, region?: Region): { place: string; file: Uint8Array }[] {
  if (!isJpeg(file)) throw new Error('Only JPEG photos can be zoomed.')
  const photo = decode(file)
  const px = (n: number, size: number) => Math.min(size, Math.max(0, Math.round(n * size)))
  if (region) {
    const x = px(region.left, photo.width - 1), y = px(region.top, photo.height - 1)
    const w = Math.max(1, px(region.left + region.width, photo.width) - x), h = Math.max(1, px(region.top + region.height, photo.height) - y)
    return [{ place: 'region', file: encode(shrink(crop(photo, x, y, w, h), 2000), 90) }]
  }
  const portrait = photo.height > photo.width
  const across = portrait ? ['left', 'right'] : ['left', 'middle', 'right']
  const down = portrait ? ['top', 'middle', 'bottom'] : ['top', 'bottom']
  const overlap = 0.05
  return down.flatMap((row, r) => across.map((column, c) => {
    const x = px(c / across.length - overlap, photo.width), y = px(r / down.length - overlap, photo.height)
    const right = px((c + 1) / across.length + overlap, photo.width), bottom = px((r + 1) / down.length + overlap, photo.height)
    return { place: `${row} ${column}`, file: encode(crop(photo, x, y, right - x, bottom - y), 90) }
  }))
}
