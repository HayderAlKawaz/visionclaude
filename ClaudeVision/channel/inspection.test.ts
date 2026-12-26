import { beforeEach, expect, test } from 'bun:test'
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from 'fs'
import jpeg from 'jpeg-js'
import { tmpdir } from 'os'
import { join } from 'path'
import { PDFDocument } from 'pdf-lib'
import { adminChargeLimit, cleanPlate, costOf, DEFAULT_RATES, Inspections, vinIsValid, type Damage } from './inspection'

let root: string, inbox: string, state: string, cloud: string, now: Date
const make = () => new Inspections({ root, inbox, state, cloud }, () => now)
// The smallest valid JPEG: one grey pixel.
const JPEG = Buffer.from('/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==', 'base64')
const photo = (name: string) => {
  writeFileSync(join(inbox, name), JPEG)
  return join(inbox, name)
}
const same = (n: number) => ({ low: n, high: n })
const scratch = {
  panel: 'Left rear door', type: 'scratch', severity: 'minor', operation: 'repair',
  body_hours: { low: 1, high: 2 }, paint_hours: { low: 2, high: 3 },
}
const done = { explanation: 'A scratch.' }

beforeEach(() => {
  const base = mkdtempSync(join(tmpdir(), 'inspection-'))
  root = join(base, 'Downloads')
  inbox = join(base, 'inbox')
  state = join(base, 'state')
  cloud = join(base, 'icloud', 'VisionClaude')
  mkdirSync(inbox)
  mkdirSync(join(base, 'icloud'))
  now = new Date('2026-12-26T18:00:00Z')
})

test('matches the totals an appraiser gets from the same hours', () => {
  // 11.6 body, 6.8 paint, 2 mechanical, $36.70 parts, materials $55: $2,356.53 with 7.75% tax.
  const work = {
    ...scratch, operation: 'repair', body_hours: same(11.6), paint_hours: same(6.8), mechanical_hours: same(2), parts: same(36.7), other: same(0),
  } as unknown as Damage
  const cost = costOf(work, { ...DEFAULT_RATES, mechanical_per_hour: same(175), paint_materials_per_hour: same(55) })
  expect(cost.tax.low).toBe(31.83)
  expect(cost.total).toEqual(same(2356.53))
})

test('adds tax and shop steps once, and uses the company rates when set', async () => {
  const i = make()
  await i.start({ plate: '8abc 123' })
  i.setRates({ body_per_hour: 100, paint_per_hour: 100, mechanical_per_hour: 100, paint_materials_per_hour: 0, sales_tax_percent: 10 })
  // Item 300 to 500. Steps: (1.4 to 1.8 + 0.5 + 1) * 100 + 28 * 1.1 + 5 = 325.80 to 365.80
  expect(i.addDamage(scratch)).toContain('$300 to $500. Total so far: $626 to $866')
  expect(i.addDamage(scratch)).toContain('Total so far: $926 to $1,366')
})

test('caps repair labor at replacement cost, and takes discounts off parts', async () => {
  const i = make()
  await i.start({ plate: 'ABC123' })
  i.setRates({ body_per_hour: 100, parts_discount_percent: 10, sales_tax_percent: 0 })
  // Labor 1000, replacement 100 + 300 * 0.9 = 370
  expect(i.addDamage({ ...scratch, body_hours: same(10), paint_hours: same(0), replacement: { labor_hours: same(1), parts: same(300) } })).toContain(': $370.')
  expect(i.addDamage({ ...scratch, operation: 'replace', body_hours: same(1), paint_hours: same(0), parts: same(200) })).toContain('Total so far: $650')
})

test('administrative charge tiers', () => {
  expect([100, 100.01, 500, 500.01, 1500, 1500.01].map(adminChargeLimit)).toEqual([0, 50, 50, 100, 100, 150])
})

test('earlier damage is recorded but not charged', async () => {
  const i = make()
  await i.start({ plate: 'ABC123', stage: 'pickup' })
  i.addDamage(scratch)
  await i.finish(done)
  now = new Date('2026-12-28T18:00:00Z')
  expect(await i.start({ plate: 'ABC-123', stage: 'return' })).toContain('1 earlier inspection.')
  expect(i.history({ plate: 'ABC123' })).toContain('Left rear door: scratch')
  expect(i.addDamage({ ...scratch, already_there: 'yes' })).toContain('Total so far: $0')
})

test('saves the PDF, photos and staff notes under the plate, and copies them to the cloud', async () => {
  const i = make()
  expect(i.addPhoto(photo('a.jpg'))).toBeUndefined()
  await i.start({ plate: 'ABC123', photo_path: join(inbox, 'a.jpg') })
  i.addPhoto(photo('b.jpg'))
  i.addPhoto(photo('c.jpg'))
  writeFileSync(join(inbox, 'broken.jpg'), 'not a photo')
  i.addPhoto('broken.jpg')
  i.addDamage({ ...scratch, description: 'خدش 🚗 '.repeat(40) + 'x'.repeat(300), photo_paths: [join(inbox, 'b.jpg')] })
  const result = await i.finish({ explanation: 'A scratch.\nIt needs paint.' })
  expect(result).toContain('iCloud Drive')
  const dir = i.lastFolder!
  expect(dir.startsWith(join(root, 'ABC123'))).toBe(true)
  for (const at of [dir, dir.replace(root, cloud)]) {
    for (const file of ['Claim report.pdf', 'Staff notes.txt', 'inspection.json', 'photos/a.jpg', 'photos/c.jpg']) expect(existsSync(join(at, file))).toBe(true)
  }
  expect((await PDFDocument.load(readFileSync(join(dir, 'Claim report.pdf')))).getPageCount()).toBeGreaterThan(0)
  expect(existsSync(join(dir, 'Conversation.txt'))).toBe(false)
  expect(result).toContain('ABC123 claim package.zip')
  const zipped = Bun.spawnSync(['unzip', '-l', join(dir, 'ABC123 claim package.zip')]).stdout.toString()
  expect(zipped).toContain('photos/b.jpg')
  expect(zipped).not.toContain('Staff notes')
  expect(result).toContain('Missing for a claim: VIN')
  expect(() => i.addDamage(scratch)).toThrow('No inspection is open')
})

test('keeps the conversation only while the customer agrees', async () => {
  const i = make()
  await i.start({ plate: 'ABC123' })
  i.logSpeech('Heard', 'before asking')
  expect(() => i.setConversation({ agreed: true })).toThrow('answer')
  i.setConversation({ agreed: true, answer: 'yes, fine' })
  i.logSpeech('Heard', 'نعم')
  i.logSpeech('Claude', 'The total is about three hundred dollars.')
  i.setConversation({ agreed: false })
  i.logSpeech('Heard', 'after stopping')
  await i.finish(done)
  const notes = readFileSync(join(i.lastFolder!, 'Conversation.txt'), 'utf8')
  expect(notes).toContain('yes, fine')
  expect(notes).toContain('Heard: نعم')
  expect(notes).toContain('Claude: The total')
  expect(notes).not.toContain('before asking')
  expect(notes).not.toContain('after stopping')
  // The next car needs its own answer.
  await i.start({ plate: 'XYZ789' })
  i.logSpeech('Heard', 'next customer')
  await i.finish(done)
  expect(existsSync(join(i.lastFolder!, 'Conversation.txt'))).toBe(false)
})

test('a refusal saves nothing', async () => {
  const i = make()
  await i.start({ plate: 'ABC123' })
  i.setConversation({ agreed: false, answer: 'no' })
  i.logSpeech('Heard', 'private')
  await i.finish(done)
  expect(existsSync(join(i.lastFolder!, 'Conversation.txt'))).toBe(false)
})

test('VIN check and areas left to photograph', async () => {
  expect(vinIsValid('1M8GDM9AXKP042788')).toBe(true)
  expect(vinIsValid('1M8GDM9AXKP042789')).toBe(false)
  const i = make()
  await i.start({ plate: 'ABC123' })
  expect(i.recordDetails({ vin: '1M8GDM9AXKP04278' })).toContain('VIN not saved')
  const left = i.recordDetails({ vin: '1M8GDM9AXKP042788', area: 'VIN', photo_path: photo('v.jpg'), odometer: '10 miles' })
  expect(left).not.toContain('VIN')
  expect(left).toContain('Next: license plate')
  expect(() => i.recordDetails({ area: 'engine' })).toThrow('area')
})

test('photos taken while the plate is being read go to the new car, not the last one', async () => {
  const i = make()
  await i.start({ plate: 'AAA111' })
  i.receive(photo('old.jpg'), 'hood')
  i.receive(photo('plate.jpg'), 'license plate')
  i.receive(photo('front.jpg'), 'front')
  i.receive(photo('dent.jpg'))
  expect(() => i.addDamage(scratch)).toThrow('start_inspection')
  await i.start({ plate: 'BBB222', photo_path: join(inbox, 'plate.jpg') })
  const first = JSON.parse(readFileSync(join(i.lastFolder!, 'inspection.json'), 'utf8'))
  expect(first.photos).toEqual(['old.jpg'])
  await i.finish(done)
  const second = JSON.parse(readFileSync(join(i.lastFolder!, 'inspection.json'), 'utf8'))
  expect(second.photos).toEqual(['plate.jpg', 'front.jpg', 'dent.jpg'])
  expect(second.areas.map((a: { area: string }) => a.area)).toEqual(['license plate', 'front'])
})

test('a rejected photo stays out of the report until it is retaken', async () => {
  const i = make()
  await i.start({ plate: 'ABC123' })
  for (const name of ['blurry.jpg', 'sharp.jpg']) writeFileSync(join(inbox, name), 'x')
  i.receive(join(inbox, 'blurry.jpg'), 'hood')
  i.retake({ area: 'hood' })
  const { dir } = JSON.parse(readFileSync(join(state, 'open-inspection.json'), 'utf8'))
  const saved = () => JSON.parse(readFileSync(join(dir, 'inspection.json'), 'utf8'))
  expect(JSON.stringify(saved())).not.toContain('blurry')
  i.receive(join(inbox, 'sharp.jpg'), 'hood')
  expect(JSON.stringify(saved())).toContain('sharp')
  expect(() => i.retake({ area: 'moon' })).toThrow()
})

test('zooms in without losing detail, and packs small photos', async () => {
  // A 3000x4000 photo with one 6-pixel dark chip near the bottom right.
  const width = 3000, height = 4000, data = new Uint8Array(width * height * 4).fill(200)
  for (let y = 3500; y < 3506; y++) for (let x = 2500; x < 2506; x++) data.fill(0, (y * width + x) * 4, (y * width + x) * 4 + 3)
  // Noise, so the file is as big as a real photo.
  for (let i = 0; i < data.length; i += 4) if (data[i]) data[i] = 180 + (i * 7919 % 61)
  writeFileSync(join(inbox, 'glass.jpg'), jpeg.encode({ width, height, data }, 85).data)

  const i = make()
  await i.start({ plate: 'ABC123' })
  i.receive(join(inbox, 'glass.jpg'), 'windshield driver half')
  const paths = (await i.zoom({ photo_path: join(inbox, 'glass.jpg') })).match(/\/.*\.jpg/g)!
  expect(paths.length).toBe(6)
  const darkest = (path: string) => {
    const image = jpeg.decode(readFileSync(path), { useTArray: true })
    let min = 255
    for (let p = 1; p < image.data.length; p += 4) min = Math.min(min, image.data[p])
    return min
  }
  expect(paths.map(p => darkest(p) < 60)).toEqual([false, false, false, false, false, true])
  const region = (await i.zoom({ photo_path: 'glass.jpg', region: { left: 0.8, top: 0.85, width: 0.1, height: 0.1 } })).match(/\/.*\.jpg/)![0]
  expect(jpeg.decode(readFileSync(region)).width).toBe(301)
  await expect(i.zoom({ photo_path: 'glass.jpg', region: { left: 2, top: 0, width: 1, height: 1 } })).rejects.toThrow('region')

  i.addDamage({ ...scratch, photo_paths: [paths[5]] })
  await i.finish(done)
  const dir = i.lastFolder!
  expect(jpeg.decode(readFileSync(join(dir, 'photos', 'glass.jpg'))).width).toBe(3000)
  expect(Bun.spawnSync(['unzip', '-o', '-q', join(dir, 'ABC123 claim package.zip'), '-d', join(state, 'zip')]).exitCode).toBe(0)
  expect(jpeg.decode(readFileSync(join(state, 'zip', 'photos', 'glass.jpg'))).height).toBe(1600)
  expect(readdirSync(inbox)).toEqual([])
  expect(readdirSync(dir)).not.toContain('.package')
}, 30_000)

test('resumes after a restart, but not the next day', async () => {
  await make().start({ plate: 'ABC123' })
  expect(make().addDamage(scratch)).toContain('Saved item 1')
  now = new Date('2026-12-27T18:00:00Z')
  expect(() => make().addDamage(scratch)).toThrow('No inspection is open')
})

test('switching cars closes the first and keeps its estimate', async () => {
  const i = make()
  await i.start({ plate: 'AAA111' })
  i.addDamage(scratch)
  expect(await i.start({ plate: 'BBB222' })).toContain('Closed the unfinished inspection of AAA111 and saved')
})

test('rejects bad input', async () => {
  const i = make()
  expect(() => cleanPlate('../..')).toThrow()
  expect(cleanPlate('../abc')).toBe('ABC')
  await i.start({ plate: 'ABC123' })
  expect(() => i.addDamage({ ...scratch, body_hours: { low: 3, high: 1 } })).toThrow('body_hours')
  expect(() => i.addDamage({ ...scratch, body_hours: undefined, paint_hours: undefined })).toThrow('inspect')
  expect(() => i.addDamage({ ...scratch, photo_paths: ['/etc/passwd'] })).toThrow('No photo named')
  expect(() => i.setRates({ body_per_hour: -1 })).toThrow()
})
