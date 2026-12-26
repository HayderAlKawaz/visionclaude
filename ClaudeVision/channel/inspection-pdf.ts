/** The estimate as a PDF. The customer may see it, so staff notes are kept out. */

import { readFileSync } from 'fs'
import { join } from 'path'
import { PDFDocument, StandardFonts, rgb, type PDFFont, type PDFImage } from 'pdf-lib'
import {
  AREAS, costOf, describeRates, money, notChecked, shopStepsOf, totalOf, type Damage, type Inspection, type Range, type Rates,
} from './inspection'

const PAGE = { width: 612, height: 792, margin: 50 } // US Letter
const WIDTH = PAGE.width - 2 * PAGE.margin
const INK = rgb(0.11, 0.11, 0.12)
const GREY = rgb(0.4, 0.4, 0.43)
const LINE = rgb(0.8, 0.8, 0.82)

const OPERATIONS = { repair: 'Repair', replace: 'Replace', refinish: 'Repaint', inspect: 'A shop needs to look at it' }

export async function estimatePdf(data: Inspection, rates: Rates, photoDir: string): Promise<Uint8Array> {
  const doc = await PDFDocument.create()
  doc.setTitle(`Vehicle damage report ${data.plate}`)
  const regular = await doc.embedFont(StandardFonts.Helvetica)
  const bold = await doc.embedFont(StandardFonts.HelveticaBold)
  const known = new Set(regular.getCharacterSet())
  // The built-in fonts throw on characters they don't have, such as Arabic letters or emoji.
  const clean = (s: string) => [...s.replace(/\s+/g, ' ')].map(c => (known.has(c.codePointAt(0)!) ? c : '?')).join('')

  let page = doc.addPage([PAGE.width, PAGE.height])
  let y = PAGE.height - PAGE.margin
  const room = (height: number) => {
    if (y - height >= PAGE.margin) return
    page = doc.addPage([PAGE.width, PAGE.height])
    y = PAGE.height - PAGE.margin
  }

  function wrap(text: string, font: PDFFont, size: number, width: number): string[] {
    const lines: string[] = []
    let line = ''
    for (let word of clean(text).split(' ')) {
      if (line && font.widthOfTextAtSize(`${line} ${word}`, size) > width) {
        lines.push(line)
        line = ''
      }
      while (font.widthOfTextAtSize(word, size) > width) {
        let n = word.length - 1
        while (n > 1 && font.widthOfTextAtSize(word.slice(0, n), size) > width) n--
        lines.push(word.slice(0, n))
        word = word.slice(n)
      }
      line = line ? `${line} ${word}` : word
    }
    return [...lines, line]
  }

  function write(text: string, { font = regular, size = 10.5, color = INK, after = 4 } = {}) {
    for (const line of wrap(text, font, size, WIDTH)) {
      room(size * 1.4)
      y -= size * 1.4
      page.drawText(line, { x: PAGE.margin, y, size, font, color })
    }
    y -= after
  }

  /** Text on the left, an amount on the right. */
  function row(left: string, right: string, font = regular, size = 10.5) {
    const amount = clean(right)
    const amountWidth = font.widthOfTextAtSize(amount, size)
    const lines = wrap(left, font, size, WIDTH - amountWidth - 16)
    room(lines.length * size * 1.4 + 6)
    lines.forEach((line, i) => {
      y -= size * 1.4
      page.drawText(line, { x: PAGE.margin, y, size, font, color: INK })
      if (i === 0) page.drawText(amount, { x: PAGE.width - PAGE.margin - amountWidth, y, size, font, color: INK })
    })
    y -= 5
    page.drawLine({ start: { x: PAGE.margin, y }, end: { x: PAGE.width - PAGE.margin, y }, thickness: 0.5, color: LINE })
  }

  const heading = (text: string) => {
    room(150) // keep some of the section with its heading
    y -= 12
    write(text, { font: bold, size: 14 })
  }

  const images = new Map<string, PDFImage | undefined>()
  async function load(name: string) {
    if (!images.has(name)) {
      let image: PDFImage | undefined
      try {
        const bytes = readFileSync(join(photoDir, name))
        image = bytes[0] === 0x89 ? await doc.embedPng(bytes) : await doc.embedJpg(bytes)
      } catch {} // the photo is still in the folder, and the page says so
      images.set(name, image)
    }
    return images.get(name)
  }

  /** Photos two to a row, each with a caption. */
  async function photos(items: { name: string; caption: string }[]) {
    const width = (WIDTH - 12) / 2
    for (let i = 0; i < items.length; i += 2) {
      const cells = await Promise.all(items.slice(i, i + 2).map(async item => {
        const image = await load(item.name)
        const size = image ? image.scaleToFit(width, 200) : { width: 0, height: 0 }
        const caption = image ? item.caption : `${item.caption} (open photos/${item.name})`
        return { image, size, lines: caption.trim() ? wrap(caption, regular, 9, width) : [] }
      }))
      const photoHeight = Math.max(...cells.map(c => c.size.height))
      const height = photoHeight + Math.max(...cells.map(c => c.lines.length)) * 12 + 10
      room(height)
      cells.forEach((cell, column) => {
        const x = PAGE.margin + column * (width + 12)
        if (cell.image) page.drawImage(cell.image, { x, y: y - cell.size.height, ...cell.size })
        cell.lines.forEach((line, n) => page.drawText(line, { x, y: y - cell.size.height - 11 - n * 12, size: 9, font: regular, color: GREY }))
      })
      y -= height
    }
  }

  // ── Car ───────────────────────────────────────────────────────────────────
  const when = new Date(data.started_at).toLocaleString('en-US', { timeZone: 'America/Los_Angeles', dateStyle: 'long', timeStyle: 'short' })
  write('Vehicle damage report and estimate', { font: bold, size: 20, after: 6 })
  write(`${when}, ${data.stage === 'other' ? 'inspection' : `${data.stage} inspection`}`, { color: GREY, after: 8 })
  const facts: [string, string | undefined][] = [
    ['License plate', data.plate], ['VIN', data.vin], ['Vehicle', data.vehicle], ['Odometer', data.odometer], ['Fuel or charge', data.fuel],
    ['Warning lights', data.warning_lights], ['Rental agreement', data.rental_agreement],
  ]
  for (const [name, value] of facts) if (value) row(name, value.slice(0, 60))
  const claim: [string, string | undefined][] = [
    ['Date of damage', data.incident_date], ['Place', data.location], ['Police report', data.police_report], ['Insurance claim', data.insurance_claim],
  ]
  for (const [name, value] of claim) if (value) row(name, value.slice(0, 60))
  y -= 8
  write('This is an approximate, AI-assisted estimate made from photos. It is not a licensed appraisal, a repair quote or a bill. Photos can\'t show hidden damage, so the final cost may be higher or lower. It does not say who caused the damage.', { size: 9.5, color: GREY })

  // ── Money ─────────────────────────────────────────────────────────────────
  const total = totalOf(data.damages, rates)
  if (data.explanation) {
    heading('What was found')
    write(data.explanation)
  }
  if (data.what_happened) {
    heading('What happened, as reported')
    write(data.what_happened)
  }
  heading('Approximate cost')
  const steps = shopStepsOf(data.damages, rates)
  row('Labor', money(total.labor))
  row('Paint materials', money(total.materials))
  row('Parts and supplies', money(total.parts))
  if (total.other.high) row('Outside work and waste removal', money(total.other))
  row(`Sales tax, ${rates.sales_tax_percent}% on parts and materials`, money(total.tax))
  row('Approximate total', money(total.total), bold, 13)
  y -= 8

  // ── Damage ────────────────────────────────────────────────────────────────
  heading('Damage')
  if (!data.damages.length) write('No damage recorded.')
  for (const d of data.damages) {
    room(90)
    row(`${d.id}. ${d.panel}: ${d.type}`, d.operation === 'inspect' ? 'Not priced' : d.already_there === 'yes' ? 'Not in the total' : money(costOf(d, rates).total), bold, 11.5)
    if (d.description) write(d.description, { after: 2 })
    write(describeWork(d), { size: 9.5, color: GREY, after: 8 })
    await photos(d.photos.map(name => ({ name, caption: '' })))
  }
  if (steps.total.high) {
    row('Standard shop steps, once per repair', money(steps.total), bold, 11.5)
    write('Computer scans before and after, color matching, masking, corrosion protection, sanding and buffing, battery disconnect and waste removal.', { size: 9.5, color: GREY })
  }
  write(`Rates: ${describeRates(rates)} Repair hours and part prices are judged from photos. Amounts are rounded.`, { size: 9.5, color: GREY })

  // ── The rest of the car ───────────────────────────────────────────────────
  const inDamage = new Set(data.damages.flatMap(d => d.photos))
  const seen = new Set<string>()
  const inOrder = [...data.areas].sort((a, b) => AREAS.indexOf(a.area) - AREAS.indexOf(b.area))
  const others = inOrder.filter(a => a.photo).map(a => {
    seen.add(a.photo!)
    return { name: a.photo!, caption: `${a.area[0].toUpperCase()}${a.area.slice(1)}${a.condition ? `: ${a.condition}` : ''}` }
  })
  const rest = data.photos.filter(p => !inDamage.has(p) && !seen.has(p)).map(name => ({ name, caption: '' }))
  if (others.length + rest.length) {
    heading('Photos, panel by panel')
    await photos([...others, ...rest])
  }
  const missing = notChecked(data)
  if (missing.length) {
    heading('Not photographed')
    write(`${missing.join(', ')}.`)
  }

  const pages = doc.getPages()
  pages.forEach((p, i) => p.drawText(clean(`${data.plate}   Page ${i + 1} of ${pages.length}`), { x: PAGE.margin, y: 28, size: 8, font: regular, color: GREY }))
  return doc.save()
}

function describeWork(d: Damage): string {
  const hours = (r: Range, kind: string) => (r.high ? `${r.low === r.high ? r.low : `${r.low} to ${r.high}`} hours ${kind}` : '')
  return [
    `${OPERATIONS[d.operation]}, ${d.severity}`,
    d.size ? `size ${d.size}${d.size_source === 'measured' ? ' measured with the phone' : d.size_source === 'estimated' ? ' judged by eye' : ''}` : '',
    hours(d.body_hours, 'body labor'),
    hours(d.paint_hours, 'painting'),
    hours(d.mechanical_hours, 'mechanical labor'),
    d.parts.high ? `parts ${money(d.parts)}` : '',
    d.other.high ? `outside work ${money(d.other)}` : '',
    d.already_there === 'yes' ? 'recorded before this rental' : d.already_there === 'no' ? 'not seen at the earlier inspection' : 'not confirmed as new',
  ].filter(Boolean).join(', ') + '.'
}
