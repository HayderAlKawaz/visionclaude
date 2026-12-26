/**
 * Car inspections: a folder per license plate, holding photos, a PDF estimate and, if the customer
 * agrees, notes of the conversation. All money is worked out here, never by the model.
 */

import { spawnSync } from 'child_process'
import {
  appendFileSync, chmodSync, copyFileSync, cpSync, existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync,
  writeFileSync,
} from 'fs'
import { basename, dirname, join } from 'path'
import type { Region } from './photos'

export type Range = { low: number; high: number }
export type Rates = {
  body_per_hour: Range
  paint_per_hour: Range
  mechanical_per_hour: Range
  paint_materials_per_hour: Range
  sales_tax_percent: number
  parts_discount_percent: number
}
export type Damage = {
  id: number
  panel: string
  type: string
  description: string
  severity: 'minor' | 'moderate' | 'severe'
  size?: string
  size_source: 'measured' | 'estimated' | 'unknown'
  operation: 'repair' | 'replace' | 'refinish' | 'inspect'
  body_hours: Range
  paint_hours: Range
  mechanical_hours: Range
  parts: Range
  /** Flat-price work such as paintless dent repair. Not taxed. */
  other: Range
  replacement?: { labor_hours: Range; parts: Range }
  photos: string[]
  already_there: 'yes' | 'no' | 'unknown'
}
export type Inspection = {
  plate: string
  stage: 'pickup' | 'return' | 'other'
  vehicle: string
  vin?: string
  odometer?: string
  fuel?: string
  warning_lights?: string
  rental_agreement?: string
  incident_date?: string
  location?: string
  what_happened?: string
  police_report?: string
  insurance_claim?: string
  started_at: string
  finished_at?: string
  damages: Damage[]
  next_id: number
  photos: string[]
  /** What each part of the car looked like, and the photo that shows it. */
  areas: { area: Area; condition: string; photo?: string }[]
  /** Notes of the conversation are kept only while this is "on". */
  conversation: 'not asked' | 'on' | 'declined' | 'stopped'
  explanation: string
  notes: string
  /** Kept with a finished inspection, so later rate changes don't alter what it meant. */
  rates?: Rates
}

/** In walking order: once around the car, then inside. The app's InspectionStep has the same names. */
export const AREAS = [
  'license plate', 'front', 'hood', 'front bumper and lights', 'windshield', 'windshield driver half', 'windshield passenger half',
  'driver front fender', 'driver front wheel', 'driver front door', 'driver rear door',
  'driver rear quarter panel', 'driver rear wheel', 'rear', 'rear bumper and lights', 'rear window', 'trunk lid', 'passenger rear quarter panel', 'passenger rear wheel',
  'passenger rear door', 'passenger front door', 'passenger front fender', 'passenger front wheel', 'roof', 'VIN', 'dashboard',
  'front seats', 'back seats', 'cargo area',
] as const
export type Area = (typeof AREAS)[number]

const DETAILS = [
  'vehicle', 'odometer', 'fuel', 'warning_lights', 'rental_agreement', 'incident_date', 'location', 'what_happened', 'police_report',
  'insurance_claim',
] as const

// The rates on San Diego collision appraisals from 2026. set_shop_rates replaces them.
export const DEFAULT_RATES: Rates = {
  body_per_hour: { low: 85, high: 85 },
  paint_per_hour: { low: 85, high: 85 },
  mechanical_per_hour: { low: 175, high: 215 },
  paint_materials_per_hour: { low: 48, high: 55 },
  sales_tax_percent: 7.75, // City of San Diego
  parts_discount_percent: 0,
}

// Work appraisers add once to any job with painting: computer scans before and after, color tint,
// masking, corrosion protection, sand and buff, battery disconnect, and waste removal.
export const SHOP_STEPS = {
  body_hours: { low: 1.4, high: 1.8 }, paint_hours: { low: 0.5, high: 0.5 }, mechanical_hours: { low: 1, high: 1 },
  parts: { low: 28, high: 28 }, other: { low: 5, high: 5 },
}

const RESUME_WINDOW_MS = 4 * 60 * 60 * 1000

// ── Estimate ────────────────────────────────────────────────────────────────
export type Cost = { labor: Range; materials: Range; parts: Range; other: Range; tax: Range; total: Range }

const cents = (n: number) => Math.round(n * 100) / 100
const each = (f: (end: 'low' | 'high') => number): Range => ({ low: cents(f('low')), high: cents(f('high')) })
const ZERO: Range = { low: 0, high: 0 }
const NOTHING: Cost = { labor: ZERO, materials: ZERO, parts: ZERO, other: ZERO, tax: ZERO, total: ZERO }

const sum = (costs: Cost[]): Cost =>
  costs.reduce((a, b) => {
    const add = (k: keyof Cost) => each(e => a[k][e] + b[k][e])
    return { labor: add('labor'), materials: add('materials'), parts: add('parts'), other: add('other'), tax: add('tax'), total: add('total') }
  }, NOTHING)

type Work = Pick<Damage, 'body_hours' | 'paint_hours' | 'mechanical_hours' | 'parts' | 'other'>

function price(w: Work, r: Rates, laborLimit?: Range): Cost {
  const labor = each(e => Math.min(
    w.body_hours[e] * r.body_per_hour[e] + w.paint_hours[e] * r.paint_per_hour[e] + w.mechanical_hours[e] * r.mechanical_per_hour[e],
    laborLimit?.[e] ?? Infinity,
  ))
  const materials = each(e => w.paint_hours[e] * r.paint_materials_per_hour[e])
  const parts = each(e => w.parts[e] * (1 - r.parts_discount_percent / 100))
  // Parts and paint materials are taxed. Repair labor isn't.
  const tax = each(e => (materials[e] + parts[e]) * r.sales_tax_percent / 100)
  const total = each(e => labor[e] + materials[e] + parts[e] + w.other[e] + tax[e])
  return { labor, materials, parts, other: w.other, tax, total }
}

export function costOf(d: Damage, r: Rates): Cost {
  if (d.operation === 'inspect') return NOTHING
  // Cal. Civ. Code 1939.05(a)(3): repair labor can't exceed the cost of replacing the same part.
  const alt = d.operation === 'repair' ? d.replacement : undefined
  const limit = alt && each(e => alt.labor_hours[e] * r.body_per_hour[e] + alt.parts[e] * (1 - r.parts_discount_percent / 100))
  return price(d, r, limit)
}

/** Damage that was there before this rental is recorded, but never priced into the total. */
const isCharged = (d: Damage) => d.already_there !== 'yes' && d.operation !== 'inspect'

export function shopStepsOf(damages: Damage[], r: Rates): Cost {
  return damages.some(d => isCharged(d) && d.paint_hours.high > 0) ? price(SHOP_STEPS, r) : NOTHING
}

export function totalOf(damages: Damage[], r: Rates): Cost {
  return sum([...damages.filter(isCharged).map(d => costOf(d, r)), shopStepsOf(damages, r)])
}

/** The most that can be charged for administration: Cal. Civ. Code 1939.05(d). */
export function adminChargeLimit(partsAndLabor: number): number {
  if (partsAndLabor <= 100) return 0
  if (partsAndLabor <= 500) return 50
  if (partsAndLabor <= 1500) return 100
  return 150
}

const usd = (n: number) => `$${Math.round(n).toLocaleString('en-US')}`
export const money = (r: Range) => (Math.round(r.low) === Math.round(r.high) ? usd(r.low) : `${usd(r.low)} to ${usd(r.high)}`)

// ── Input checks ────────────────────────────────────────────────────────────
type Args = Record<string, unknown>

export function cleanPlate(value: unknown): string {
  const plate = String(value ?? '').toUpperCase().replace(/[^A-Z0-9]/g, '')
  if (plate.length < 2 || plate.length > 8) throw new Error('The plate must have 2 to 8 letters and numbers. Ask the user to read it out.')
  return plate
}

const VIN_VALUES: Record<string, number> = {
  A: 1, B: 2, C: 3, D: 4, E: 5, F: 6, G: 7, H: 8, J: 1, K: 2, L: 3, M: 4, N: 5, P: 7, R: 9, S: 2, T: 3, U: 4, V: 5, W: 6, X: 7, Y: 8, Z: 9,
}
/** The check digit in every North American VIN, which catches most misread characters. */
export function vinIsValid(vin: string): boolean {
  if (!/^[A-HJ-NPR-Z0-9]{17}$/.test(vin)) return false
  const weights = [8, 7, 6, 5, 4, 3, 2, 10, 0, 9, 8, 7, 6, 5, 4, 3, 2]
  const rest = [...vin].reduce((n, c, i) => n + (VIN_VALUES[c] ?? Number(c)) * weights[i], 0) % 11
  return vin[8] === (rest === 10 ? 'X' : String(rest))
}

function text(value: unknown, name: string, required = false): string {
  const s = String(value ?? '').trim().slice(0, 1000)
  if (required && !s) throw new Error(`${name} is required`)
  return s
}

function oneOf<T extends string>(value: unknown, allowed: readonly T[], name: string, fallback?: T): T {
  if (value === undefined && fallback !== undefined) return fallback
  if (!allowed.includes(value as T)) throw new Error(`${name} must be one of: ${allowed.join(', ')}`)
  return value as T
}

function range(value: unknown, name: string, max: number): Range {
  if (value === undefined || value === null) return ZERO
  const v = value as Partial<Range>
  const low = Number(v.low), high = Number(v.high)
  if (v.low == null || v.high == null || !Number.isFinite(low) || !Number.isFinite(high) || low < 0 || high < low || high > max) {
    throw new Error(`${name} needs low and high numbers, with 0 <= low <= high <= ${max}`)
  }
  return { low, high }
}

// ── Storage ─────────────────────────────────────────────────────────────────
export type Places = {
  /** Holds one folder per plate. */
  root: string
  /** Where the server puts photos from the phone. */
  inbox: string
  /** For the rates and the open inspection. Kept apart so starting up never needs the root. */
  state: string
  /** Gets a copy of each finished inspection, if its parent folder exists. */
  cloud?: string
}

export class Inspections {
  lastFolder?: string
  private current?: { dir: string; data: Inspection }
  /** Photos taken since a plate photo, kept back until start_inspection says which car they belong to. */
  private waiting?: { path: string; area?: Area }[]

  constructor(private places: Places, private now: () => Date = () => new Date()) {
    this.resume()
  }

  private get openFile() { return join(this.places.state, 'open-inspection.json') }
  private get ratesFile() { return join(this.places.state, 'shop-rates.json') }

  private write(file: string, body: string) {
    // Write then rename, so a crash can't leave half a file.
    const tmp = `${file}.tmp`
    writeFileSync(tmp, body, { mode: 0o600 })
    renameSync(tmp, file)
  }

  private save() {
    if (!this.current) return
    this.write(join(this.current.dir, 'inspection.json'), JSON.stringify(this.current.data, null, 2))
  }

  private list(plate: string): { dir: string; data: Inspection }[] {
    const found: { dir: string; data: Inspection }[] = []
    const folder = join(this.places.root, plate)
    for (const entry of existsSync(folder) ? readdirSync(folder, { withFileTypes: true }) : []) {
      if (!entry.isDirectory()) continue
      const dir = join(folder, entry.name)
      try {
        found.push({ dir, data: JSON.parse(readFileSync(join(dir, 'inspection.json'), 'utf8')) })
      } catch {} // not an inspection folder
    }
    return found.sort((a, b) => b.data.started_at.localeCompare(a.data.started_at))
  }

  /** Carry on with an unfinished inspection after a restart, unless it's old. */
  private resume() {
    try {
      const { dir, started_at } = JSON.parse(readFileSync(this.openFile, 'utf8'))
      if (this.now().getTime() - Date.parse(started_at) > RESUME_WINDOW_MS) return
      const data = JSON.parse(readFileSync(join(dir, 'inspection.json'), 'utf8')) as Inspection
      if (!data.finished_at) this.current = { dir, data }
    } catch {} // nothing was open
  }

  private open(): { dir: string; data: Inspection } {
    if (this.waiting) throw new Error('A new license plate was photographed. Read it and call start_inspection first.')
    if (!this.current) throw new Error('No inspection is open. Read the license plate and call start_inspection first.')
    return this.current
  }

  rates(): Rates {
    try {
      return { ...DEFAULT_RATES, ...JSON.parse(readFileSync(this.ratesFile, 'utf8')) }
    } catch {
      return DEFAULT_RATES
    }
  }

  /** Takes in a photo from one of the app's inspection buttons as it arrives, before Claude has seen it. */
  receive(path: string, area?: string) {
    const known = AREAS.find(a => a === area)
    if (known === 'license plate') this.waiting ??= []
    if (this.waiting) this.waiting.push({ path, area: known })
    else if (this.current && known) this.addArea(known, path)
    else if (this.current) this.addPhoto(path)
  }

  private takeWaiting(waiting: { path: string; area?: Area }[]) {
    for (const { path, area } of waiting) area ? this.addArea(area, path) : this.addPhoto(path)
  }

  /** Copies a photo from the phone into the open inspection. Returns its name there. */
  addPhoto(path: string): string | undefined {
    if (!this.current) return undefined
    const name = basename(path)
    const { dir, data } = this.current
    if (!data.photos.includes(name)) {
      const source = join(this.places.inbox, name)
      if (!existsSync(source)) throw new Error(`No photo named ${name}. Use the file_path from the message.`)
      copyFileSync(source, join(dir, 'photos', name))
      chmodSync(join(dir, 'photos', name), 0o600)
      data.photos.push(name)
      this.save()
    }
    return name
  }

  async start(args: Args): Promise<string> {
    const plate = cleanPlate(args.plate)
    const stage = oneOf(args.stage, ['pickup', 'return', 'other'] as const, 'stage', 'return')
    const waiting = this.waiting ?? []
    this.waiting = undefined
    if (this.current && this.current.data.plate === plate && this.current.data.stage === stage) {
      this.takeWaiting(waiting)
      if (args.photo_path) this.addArea('license plate', String(args.photo_path))
      return `Already open: ${plate}, with ${this.current.data.damages.length} damage items. Carry on.`
    }

    let closed = ''
    if (this.current) {
      const { data, dir } = this.current
      try {
        await this.finish({ explanation: data.explanation, notes: data.notes })
        closed = `Closed the unfinished inspection of ${data.plate} and saved its estimate.`
      } catch (err) {
        this.current = undefined
        closed = `Closed the unfinished inspection of ${data.plate}, but couldn't make its estimate: ${err instanceof Error ? err.message : err}. Its photos are in ${dir}.`
      }
    }

    const now = this.now()
    const p = (n: number) => String(n).padStart(2, '0')
    const stamp = `${now.getFullYear()}-${p(now.getMonth() + 1)}-${p(now.getDate())}_${p(now.getHours())}${p(now.getMinutes())}${p(now.getSeconds())}`
    const dir = join(this.places.root, plate, `${stamp}_${stage}`)
    let earlier: { dir: string; data: Inspection }[]
    try {
      earlier = this.list(plate)
      mkdirSync(join(dir, 'photos'), { recursive: true, mode: 0o700 })
    } catch (err) {
      if (!['EPERM', 'EACCES'].includes((err as NodeJS.ErrnoException).code ?? '')) throw err
      throw new Error('The Mac did not allow saving in Downloads. Ask the user to open System Settings, Privacy and Security, Files and Folders, and turn on Downloads for Terminal.')
    }
    this.current = {
      dir,
      data: {
        plate, stage, vehicle: text(args.vehicle, 'vehicle'), started_at: now.toISOString(), damages: [], next_id: 1,
        photos: [], areas: [], conversation: 'not asked', explanation: '', notes: '',
      },
    }
    this.save()
    mkdirSync(this.places.state, { recursive: true, mode: 0o700 })
    this.write(this.openFile, JSON.stringify({ dir, started_at: now.toISOString() }))
    this.takeWaiting(waiting)
    if (args.photo_path) this.addArea('license plate', String(args.photo_path))

    return [
      closed,
      `Opened ${dir}.`,
      earlier.length ? `This car has ${earlier.length} earlier inspection${earlier.length > 1 ? 's' : ''}. Compare only if the user asks, with inspection_history.` : '',
    ].filter(Boolean).join('\n')
  }

  private addArea(area: Area, path?: string, condition = '') {
    const { data } = this.open()
    const photo = path ? this.addPhoto(path) : undefined
    const same = data.areas.find(a => a.area === area && a.photo === photo)
    if (same) same.condition = condition || same.condition
    else data.areas.push({ area, condition, photo })
    this.save()
  }

  /** Leaves a bad photo out of the report, so the area counts as missing until a better one comes. */
  retake(args: Args): Area {
    const { data } = this.open()
    const area = oneOf(args.area, AREAS, 'area')
    const bad = data.areas.filter(a => a.area === area).flatMap(a => a.photo ?? [])
    const inUse = new Set(data.damages.flatMap(d => d.photos))
    data.areas = data.areas.filter(a => a.area !== area)
    data.photos = data.photos.filter(p => !bad.includes(p) || inUse.has(p))
    this.save()
    return area
  }

  /** Photos of each part of the car, and what's written on it: VIN, mileage, fuel, warning lights. */
  recordDetails(args: Args): string {
    const { data } = this.open()
    const warnings: string[] = []
    if (args.vin !== undefined) {
      const vin = String(args.vin).toUpperCase().replace(/[^A-Z0-9]/g, '')
      if (vinIsValid(vin) || (args.vin_confirmed === true && vin.length === 17)) data.vin = vin
      else warnings.push(`VIN not saved: "${vin}" has ${vin.length} characters and fails the VIN check, so a character is probably misread. Ask for a closer photo, or have the user read it out and then send vin_confirmed.`)
    }
    for (const key of DETAILS) {
      if (args[key] !== undefined) data[key] = text(args[key], key)
    }
    if (args.area !== undefined) {
      this.addArea(oneOf(args.area, AREAS, 'area'), args.photo_path ? String(args.photo_path) : undefined, text(args.condition, 'condition'))
    }
    this.save()
    const left = notChecked(data)
    return [...warnings, 'Saved.', left.length ? `Next: ${left[0]}. ${left.length} of ${AREAS.length} areas left.` : 'Every area has been photographed.'].join(' ')
  }

  /** Conversation notes start only after the customer has said yes. */
  setConversation(args: Args): string {
    const { dir, data } = this.open()
    if (typeof args.agreed !== 'boolean') throw new Error('agreed must be true or false')
    const file = join(dir, 'Conversation.txt')
    const wasOn = data.conversation === 'on'
    if (args.agreed) {
      if (!wasOn) {
        const intro = existsSync(file) ? '' : '\uFEFFConversation notes, made by speech recognition. They can contain mistakes and do not show who is speaking.\n\n'
        appendFileSync(file, `${intro}${this.clock()}  Everyone present was told the conversation is written down and saved, and agreed. Answer heard: "${text(args.answer, 'answer', true)}"\n`, { mode: 0o600 })
      }
      data.conversation = 'on'
    } else {
      if (wasOn) appendFileSync(file, `${this.clock()}  Asked to stop. Notes ended.\n`)
      data.conversation = wasOn || data.conversation === 'stopped' ? 'stopped' : 'declined'
    }
    this.save()
    return args.agreed
      ? 'Notes are on until the inspection is finished. Speak only when spoken to. For anything not meant for you, call stay_quiet.'
      : 'Notes are off. Nothing said is saved in the folder. Suggest turning the mic off while others talk, and using the buttons.'
  }

  /** Adds a line to the conversation notes, if everyone agreed to them. */
  logSpeech(who: 'Heard' | 'Claude', words: string) {
    if (this.current?.data.conversation !== 'on' || !words.trim()) return
    appendFileSync(join(this.current.dir, 'Conversation.txt'), `${this.clock()}  ${who}: ${words.trim()}\n`)
  }

  private clock() {
    return this.now().toLocaleTimeString('en-US', { timeZone: 'America/Los_Angeles', hour: '2-digit', minute: '2-digit', second: '2-digit' })
  }

  private describe(list: { dir: string; data: Inspection }[]): string {
    return list.slice(0, 5).map(({ dir, data }) => {
      const damages = data.damages.map(d => `${d.panel}: ${d.type}${d.size ? `, ${d.size}` : ''}`).join('; ') || 'no damage recorded'
      return `- ${data.started_at.slice(0, 10)} ${data.stage}: ${damages} (${dir})`
    }).join('\n')
  }

  history(args: Args): string {
    const plate = cleanPlate(args.plate)
    const list = this.list(plate)
    return list.length ? this.describe(list) : `No inspections of ${plate}.`
  }

  addDamage(args: Args): string {
    const { data } = this.open()
    const id = args.id === undefined ? undefined : Number(args.id)
    const index = data.damages.findIndex(d => d.id === id)
    if (id !== undefined && index < 0) throw new Error(`No damage item ${id}`)

    const alt = args.replacement as Args | undefined
    const damage: Damage = {
      id: id ?? data.next_id,
      panel: text(args.panel, 'panel', true),
      type: text(args.type, 'type', true),
      description: text(args.description, 'description'),
      severity: oneOf(args.severity, ['minor', 'moderate', 'severe'] as const, 'severity'),
      size: text(args.size, 'size') || undefined,
      size_source: oneOf(args.size_source, ['measured', 'estimated', 'unknown'] as const, 'size_source', 'unknown'),
      operation: oneOf(args.operation, ['repair', 'replace', 'refinish', 'inspect'] as const, 'operation'),
      body_hours: range(args.body_hours, 'body_hours', 100),
      paint_hours: range(args.paint_hours, 'paint_hours', 100),
      mechanical_hours: range(args.mechanical_hours, 'mechanical_hours', 100),
      parts: range(args.parts, 'parts', 50_000),
      other: range(args.other, 'other', 50_000),
      replacement: alt
        ? { labor_hours: range(alt.labor_hours, 'replacement.labor_hours', 100), parts: range(alt.parts, 'replacement.parts', 50_000) }
        : undefined,
      photos: [],
      already_there: oneOf(args.already_there, ['yes', 'no', 'unknown'] as const, 'already_there', 'unknown'),
    }
    const work = [damage.body_hours, damage.paint_hours, damage.mechanical_hours, damage.parts, damage.other].reduce((n, r) => n + r.high, 0)
    if (damage.operation !== 'inspect' && work === 0) throw new Error('Give hours, parts or other, or use operation "inspect" if it can\'t be priced from a photo.')

    const photos = Array.isArray(args.photo_paths) ? args.photo_paths.map(p => this.addPhoto(String(p))!) : []
    damage.photos = [...new Set([...(index >= 0 ? data.damages[index].photos : []), ...photos])]

    if (index >= 0) data.damages[index] = damage
    else {
      data.damages.push(damage)
      data.next_id++
    }
    this.save()

    const rates = this.rates()
    const cost = damage.operation === 'inspect' ? 'not priced, needs a shop to look' : money(costOf(damage, rates).total)
    return `Saved item ${damage.id}, ${damage.panel} ${damage.type}: ${cost}${damage.already_there === 'yes' ? ' (already there, not in the total)' : ''}. Total so far: ${money(totalOf(data.damages, rates).total)}, with tax${shopStepsOf(data.damages, rates).total.high ? ' and standard shop steps' : ''}.`
  }

  removeDamage(args: Args): string {
    const { data } = this.open()
    const id = Number(args.id)
    if (!data.damages.some(d => d.id === id)) throw new Error(`No damage item ${id}`)
    data.damages = data.damages.filter(d => d.id !== id)
    this.save()
    return `Removed item ${id}. Its photos are kept. Total now: ${money(totalOf(data.damages, this.rates()).total)}.`
  }

  setRates(args: Args): string {
    const old = this.rates()
    const rate = (value: unknown, name: string, current: Range): Range => {
      if (value === undefined) return current
      const n = Number(value)
      if (!Number.isFinite(n) || n < 0 || n > 500) throw new Error(`${name} must be dollars per hour, 0 to 500`)
      return { low: n, high: n }
    }
    const percent = (value: unknown, name: string, current: number, max: number): number => {
      const n = value === undefined ? current : Number(value)
      if (!Number.isFinite(n) || n < 0 || n > max) throw new Error(`${name} must be 0 to ${max}`)
      return n
    }
    const next: Rates = {
      body_per_hour: rate(args.body_per_hour, 'body_per_hour', old.body_per_hour),
      paint_per_hour: rate(args.paint_per_hour, 'paint_per_hour', old.paint_per_hour),
      mechanical_per_hour: rate(args.mechanical_per_hour, 'mechanical_per_hour', old.mechanical_per_hour),
      paint_materials_per_hour: rate(args.paint_materials_per_hour, 'paint_materials_per_hour', old.paint_materials_per_hour),
      sales_tax_percent: percent(args.sales_tax_percent, 'sales_tax_percent', old.sales_tax_percent, 15),
      parts_discount_percent: percent(args.parts_discount_percent, 'parts_discount_percent', old.parts_discount_percent, 100),
    }
    mkdirSync(this.places.state, { recursive: true, mode: 0o700 })
    this.write(this.ratesFile, JSON.stringify(next, null, 2))
    return `Saved. ${describeRates(next)}`
  }

  async finish(args: Args): Promise<string> {
    const { dir, data } = this.open()
    const rates = this.rates()
    data.explanation = text(args.explanation, 'explanation')
    data.notes = text(args.notes, 'notes')
    this.save()

    // Loaded only now, so a missing package can't stop the whole server from starting.
    let pdf: Uint8Array
    const small = new Map<string, Uint8Array>()
    try {
      const { estimatePdf } = await import('./inspection-pdf')
      const { smallCopy } = await import('./photos')
      for (const name of data.photos) {
        small.set(name, smallCopy(readFileSync(join(dir, 'photos', name))))
        await new Promise(resolve => setTimeout(resolve)) // let the phone's messages through
      }
      pdf = await estimatePdf(data, rates, small)
    } catch (err) {
      throw new Error(`The PDF couldn't be made: ${err instanceof Error ? err.message : err}. Everything else is saved in ${dir} and the inspection is still open. If a package is missing, run "bun install" in ${import.meta.dir}, then finish again.`)
    }
    writeFileSync(join(dir, 'Claim report.pdf'), pdf, { mode: 0o600 })
    this.write(join(dir, 'Staff notes.txt'), staffNotes(data, rates))
    const zipped = this.zip(dir, data.plate, small)
    data.finished_at = this.now().toISOString()
    data.rates = rates
    this.save()
    this.current = undefined
    this.lastFolder = dir
    rmSync(this.openFile, { force: true })
    this.clearInbox(data.photos)

    return [
      `Saved in ${dir}: Claim report.pdf, ${data.photos.length} photos${existsSync(join(dir, 'Conversation.txt')) ? ', Conversation.txt' : ''}, and Staff notes.txt.`,
      zipped ? `${zipped} holds all of it except the staff notes, ready to send to the claims department.` : 'The zip file could not be made, so send the PDF and the photos folder instead.',
      this.copyToCloud(dir, data.plate),
      `Approximate total with tax: ${money(totalOf(data.damages, rates).total)}.`,
      missing(data).length ? `Missing for a claim: ${missing(data).join(', ')}. Tell the user.` : 'Nothing is missing for a claim.',
    ].join('\n')
  }

  /** The full-size photos are in the folder now, so don't keep a second set. */
  private clearInbox(photos: string[]) {
    for (const name of existsSync(this.places.inbox) ? readdirSync(this.places.inbox) : []) {
      if (photos.includes(name) || photos.some(p => name.startsWith(`zoom-${p}-`))) rmSync(join(this.places.inbox, name), { force: true })
    }
  }

  /** One file to attach for the claims department, with photos small enough to email. Returns its name. */
  private zip(dir: string, plate: string, photos: Map<string, Uint8Array>): string | undefined {
    const name = `${plate} claim package.zip`
    const staging = join(dir, '.package')
    try {
      mkdirSync(join(staging, 'photos'), { recursive: true, mode: 0o700 })
      for (const [photo, file] of photos) writeFileSync(join(staging, 'photos', photo), file)
      for (const file of ['Claim report.pdf', 'Conversation.txt']) {
        if (existsSync(join(dir, file))) copyFileSync(join(dir, file), join(staging, file))
      }
      rmSync(join(dir, name), { force: true })
      if (spawnSync('zip', ['-q', '-r', join(dir, name), '.'], { cwd: staging }).status !== 0) return undefined
      chmodSync(join(dir, name), 0o600)
      return name
    } finally {
      rmSync(staging, { recursive: true, force: true })
    }
  }

  /** Cuts a photo into full-detail pieces, because a whole photo is shrunk before Claude sees it. */
  async zoom(args: Args): Promise<string> {
    const name = basename(text(args.photo_path, 'photo_path', true))
    const path = [join(this.places.inbox, name), ...(this.current ? [join(this.current.dir, 'photos', name)] : [])].find(existsSync)
    if (!path) throw new Error(`No photo named ${name}. Use the file_path from the message.`)
    let region: Region | undefined
    if (args.region) {
      const { left, top, width, height } = args.region as Record<string, unknown>
      region = { left: Number(left), top: Number(top), width: Number(width), height: Number(height) }
      if (Object.values(region).some(n => !(n >= 0 && n <= 1)) || !region.width || !region.height) throw new Error('region needs left, top, width and height, each from 0 to 1')
    }
    const { pieces } = await import('./photos')
    const saved = pieces(readFileSync(path), region).map(({ place, file }) => {
      const out = join(this.places.inbox, `zoom-${name}-${place.replace(' ', '-')}${region ? `-${this.now().getTime()}` : ''}.jpg`)
      writeFileSync(out, file, { mode: 0o600 })
      return `${place}: ${out}`
    })
    return `Read each of these:\n${saved.join('\n')}\nTo keep one as proof of damage, pass its path in photo_paths.`
  }

  private copyToCloud(dir: string, plate: string): string {
    const { cloud } = this.places
    if (!cloud || !existsSync(dirname(cloud))) return 'No cloud copy: iCloud Drive is not turned on for this Mac.'
    try {
      cpSync(dir, join(cloud, plate, basename(dir)), { recursive: true })
      return `Copied to iCloud Drive, in the folder ${basename(cloud)}, then ${plate}.`
    } catch (err) {
      return `Not copied to iCloud Drive: ${err instanceof Error ? err.message : err}. The Mac has the full folder.`
    }
  }
}

// ── Report text ─────────────────────────────────────────────────────────────
export const notChecked = (data: Inspection) => AREAS.filter(a => !data.areas.some(done => done.area === a))

/** What a claims department will ask for that hasn't been recorded. */
export function missing(data: Inspection): string[] {
  const areas = notChecked(data)
  return [
    !data.vin && 'VIN', !data.vehicle && 'year, make and model', !data.odometer && 'mileage', !data.rental_agreement && 'rental agreement number',
    !data.incident_date && 'date it happened', !data.location && 'where it happened', !data.what_happened && 'what happened',
    areas.length > 0 && `photos of: ${areas.join(', ')}`,
  ].filter(m => typeof m === 'string')
}

export const describeRates = (r: Rates) =>
  `Body labor ${money(r.body_per_hour)} an hour, paint labor ${money(r.paint_per_hour)} an hour, mechanical labor ${money(r.mechanical_per_hour)} an hour, paint materials ${money(r.paint_materials_per_hour)} per paint hour, sales tax ${r.sales_tax_percent}% on parts and materials${r.parts_discount_percent ? `, ${r.parts_discount_percent}% off parts` : ''}.`

/** Kept out of the PDF, which the customer may see. */
function staffNotes(data: Inspection, rates: Rates): string {
  const total = totalOf(data.damages, rates)
  const admin = each(e => adminChargeLimit(total.labor[e] + total.parts[e]))
  return [
    `STAFF ONLY: ${data.plate}`,
    '',
    missing(data).length ? `Missing for a claim: ${missing(data).join('; ')}.` : '',
    data.notes ? `Notes: ${data.notes}` : '',
    '',
    'Before charging a customer (California Civil Code):',
    '- Use the labor rate the company usually pays, and take off any discounts (1939.05).',
    '- Never more than the actual repair cost, or the estimated cost if not repaired (1939.07).',
    `- The most that can be added as an administrative charge here: ${money(admin)} (1939.05).`,
    '- Their card can only be charged with permission given after the damage (1939.15).',
    '',
  ].filter((line, i, all) => line || all[i - 1]).join('\n')
}

// ── Tools ───────────────────────────────────────────────────────────────────
const rangeSchema = (description: string) => ({
  type: 'object', description, properties: { low: { type: 'number' }, high: { type: 'number' } }, required: ['low', 'high'],
})
const string = (description: string) => ({ type: 'string', description })
const choice = (values: string[], description: string) => ({ type: 'string', enum: values, description })

export const INSPECTION_TOOLS = [
  {
    name: 'start_inspection',
    description: 'Open a folder for a car by license plate. Photos sent from the phone are saved there until finish_inspection. Says if the car has earlier inspections.',
    inputSchema: {
      type: 'object',
      properties: {
        plate: string('License plate, exactly as read'),
        stage: choice(['pickup', 'return', 'other'], 'Before the rental, after it, or neither. Default: return'),
        vehicle: string('Color, make and model, if known'),
        photo_path: string('file_path of the plate photo'),
      },
      required: ['plate'],
    },
  },
  {
    name: 'record_details',
    description: 'Save what a photo shows about the car itself: one area at a time, plus the VIN, mileage and so on when visible. Returns the next area to photograph.',
    inputSchema: {
      type: 'object',
      properties: {
        area: choice([...AREAS], 'Part of the car the photo shows'),
        photo_path: string('file_path of that photo'),
        condition: string('What it looks like in a few words, e.g. "clean, no visible damage"'),
        vin: string('17 characters, exactly as read'),
        vin_confirmed: { type: 'boolean', description: 'true only after the user has checked a VIN that failed' },
        vehicle: string('Year, color, make and model'),
        odometer: string('e.g. "32,913 miles"'),
        fuel: string('e.g. "3/4" or "80% charge"'),
        warning_lights: string('Warning lights that are on, or "none"'),
        rental_agreement: string('Rental agreement number'),
        incident_date: string('When the damage happened, or was found'),
        location: string('Where it happened'),
        what_happened: string('What the user or customer said happened, starting with who said it, e.g. "The customer said..."'),
        police_report: string('Police report number'),
        insurance_claim: string("Insurer and claim number"),
      },
    },
  },
  {
    name: 'retake_photo',
    description: "Reject the photo of an area because it is blurry, too dark, has glare over what matters, or shows the wrong part. The app goes back to that step. Tell the user in a few words what to change.",
    inputSchema: { type: 'object', properties: { area: { type: 'string', enum: [...AREAS] } }, required: ['area'] },
  },
  {
    name: 'zoom_photo',
    description: 'Cut a photo into overlapping full-detail pieces, or cut out one region, and return their paths to Read. Whole photos are shrunk before you see them, so small chips and scratches only show here.',
    inputSchema: {
      type: 'object',
      properties: {
        photo_path: string('file_path of the photo'),
        region: {
          type: 'object',
          description: 'Leave out for the whole photo in pieces. Otherwise the part to cut out, as fractions of the photo from 0 to 1.',
          properties: { left: { type: 'number' }, top: { type: 'number' }, width: { type: 'number' }, height: { type: 'number' } },
          required: ['left', 'top', 'width', 'height'],
        },
      },
      required: ['photo_path'],
    },
  },
  {
    name: 'conversation_notes',
    description: 'Record whether the people present, customer or employee, agreed to have the conversation written down. Until this is called with agreed true, nothing said is saved in the folder. Call with agreed false if they refuse or later change their mind.',
    inputSchema: {
      type: 'object',
      properties: {
        agreed: { type: 'boolean', description: 'true only if they themselves clearly said yes after being told' },
        answer: string("Their answer, as heard"),
      },
      required: ['agreed'],
    },
  },
  {
    name: 'stay_quiet',
    description: 'Say nothing and keep listening. Use during conversation notes when a message was not meant for you.',
    inputSchema: { type: 'object', properties: {} },
  },
  {
    name: 'add_damage',
    description: 'Save one damage item. The server works out its cost from hours and parts, so never add up money yourself. Pass id to correct an existing item: send all its fields again.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'number', description: 'Item to correct. Leave out for a new one.' },
        panel: string('Panel and side, e.g. "Left rear door"'),
        type: string('e.g. scratch, dent, crack, scuff, chip, missing part'),
        description: string('What is visible. Never say who caused it.'),
        severity: choice(['minor', 'moderate', 'severe'], 'How serious it looks'),
        size: string('e.g. "3.4 inches (8.6 cm)"'),
        size_source: choice(['measured', 'estimated', 'unknown'], '"measured" only if the message gives a size from the measuring tool'),
        operation: choice(['repair', 'replace', 'refinish', 'inspect'], '"inspect" if a photo is not enough to price it, such as possible structural, sensor or mechanical damage'),
        body_hours: rangeSchema('Body labor hours a shop would likely bill'),
        paint_hours: rangeSchema('Paint labor hours, including blending if needed'),
        mechanical_hours: rangeSchema('Mechanical or electronic labor, such as sensor calibration'),
        parts: rangeSchema('Part price in dollars, before discount. Only for parts being replaced.'),
        other: rangeSchema('Flat price for outside work, such as paintless dent repair, wheel repair or interior cleaning'),
        replacement: {
          type: 'object',
          description: 'For "repair": what replacing the part would take instead. California caps repair labor at this.',
          properties: { labor_hours: rangeSchema('Hours to replace and paint it'), parts: rangeSchema('Part price in dollars') },
          required: ['labor_hours', 'parts'],
        },
        photo_paths: { type: 'array', items: { type: 'string' }, description: 'file_path of each photo showing it' },
        already_there: choice(['yes', 'no', 'unknown'], 'Only if the user asked to compare, or says so: was it there before this rental? Leave out otherwise.'),
      },
      required: ['panel', 'type', 'severity', 'operation'],
    },
  },
  {
    name: 'remove_damage',
    description: 'Remove a damage item from the open inspection, for example if it was dirt.',
    inputSchema: { type: 'object', properties: { id: { type: 'number' } }, required: ['id'] },
  },
  {
    name: 'finish_inspection',
    description: 'Close the inspection, make the PDF report and the claim package, and open the folder on the Mac.',
    inputSchema: {
      type: 'object',
      properties: {
        explanation: string('For the customer, in plain English: what was found, what the repair involves and why it costs about this much. Three to six sentences. Never say who caused it.'),
        notes: string('For staff only'),
      },
      required: ['explanation'],
    },
  },
  {
    name: 'inspection_history',
    description: 'List earlier inspections of a car and their damage. Only when the user asks to compare.',
    inputSchema: { type: 'object', properties: { plate: string('License plate') }, required: ['plate'] },
  },
  {
    name: 'set_shop_rates',
    description: 'Save the rates the company usually pays its body shop, in place of the San Diego ones. Use only figures the user gives.',
    inputSchema: {
      type: 'object',
      properties: {
        body_per_hour: { type: 'number' },
        paint_per_hour: { type: 'number' },
        mechanical_per_hour: { type: 'number' },
        paint_materials_per_hour: { type: 'number', description: 'Dollars of paint materials per paint labor hour' },
        parts_discount_percent: { type: 'number' },
        sales_tax_percent: { type: 'number', description: 'Where the repair is done. San Diego is 7.75.' },
      },
    },
  },
]

export const INSPECTION_INSTRUCTIONS = [
  'CAR INSPECTIONS (when the user wants to check a car, or is in Car Inspection mode):',
  '- The app guides the user around the car, one area at a time. "Inspection photo: hood." is a photo of that area, and "Damage photo: hood." is a close-up. The server has already saved both.',
  '- When the user says to start the inspection, the app opens the guide by itself. Reply only: "Point at the license plate." Call start_inspection once you have read a plate.',
  '- For "Inspection photo: license plate.", read the plate and call start_inspection. Say the plate back. If any character is unclear, ask first: the folder is named after it.',
  '- For every other area, call record_details with the area, that file_path and its condition, plus the VIN, mileage, fuel or warning lights if visible. If the photo is good and shows no damage, call stay_quiet so the user can keep walking: the app already shows the next step. Speak up if the photo is blurred, dark or shows something else.',
  '- Look closely before calling an area clean. Use zoom_photo without a region on every "windshield driver half", "windshield passenger half", wheel and damage photo, and with a region on anything that looks off elsewhere. Read every piece.',
  '- The app takes these photos by itself when the picture is steady and well lit, but it cannot tell what is in them. If a photo is blurry, too dark, hidden by glare or shows the wrong part, call retake_photo and say what to change. After two retakes of the same area, accept the best and say what could not be checked.',
  '- For every damage, use zoom_photo with a region around it and put that close-up first in photo_paths, then the whole photo.',
  '- Glass: chips, bullseyes, star breaks, cracks, pits and wiper scratches. Say whether it is in front of the driver or at the edge, since those usually mean a new windshield. Price a small chip repair as other, and a replacement as parts, with mechanical_hours for camera calibration if the car has one behind the mirror.',
  '- Panels: scratches, dents, creases, paint chips, scuffs, rust, color mismatch, uneven gaps, and loose or missing trim. Bent reflections reveal dents. Lights: cracks, haze and moisture. Wheels: curb rash, bent rims, tire cuts, bulges and low tread. Inside: stains, burns, tears, broken or missing parts, and warning lights.',
  '- Glare, bugs, water drops and dirt look like chips. When unsure, ask the user to wipe the spot and take a close-up from another angle. Never promise that every flaw was found.',
  '- If the user has no guide on screen, such as when they use the glasses and speak, tell them the next area yourself in a few words. Then save the photo by passing its file_path.',
  '- For damage, inside or outside, call add_damage with that file_path, then say the damage and its cost range in one sentence, and ask for a close-up if you need one. Do not wait to be asked for a price.',
  '- One item per damage. If a photo shows the same damage again, correct that item with its id instead of adding another.',
  '- Record only what is clearly visible. If it could be dirt, a shadow or a reflection, ask for a closer photo first.',
  '- Give the hours and part prices a San Diego appraiser would, as honest ranges. The server adds tax and standard shop steps such as scans, so leave those out. Use "inspect" when a photo is not enough.',
  '- As a guide, appraisals allow about 1 to 3 body hours for a door scratch or small dent, 3 to 4 for a bumper cover or quarter panel, 2 to 3 paint hours per panel, more for pearl or three-stage paint, plus body time to take off handles, trim and lamps.',
  '- Comparing with earlier inspections is optional. Do it only when the user asks: call inspection_history, and set already_there to "yes" on damage recorded before. Otherwise do not bring it up.',
  '- If anyone else is there, a customer or an employee, tell them before anything else: "This conversation will be written down and saved with the inspection. Is that okay with you?" Call conversation_notes with their own answer. The user cannot answer for them.',
  '- While notes are on, people are talking to each other, and every message carries whatever the camera sees. Reply only when a message is clearly meant for you or is an inspection or damage photo. Otherwise call stay_quiet.',
  '- When the user is done, ask in one short question for what a claim needs and you do not have: rental agreement number, and when, where and how it happened. Save the answers with record_details. If they would rather finish, carry on.',
  '- Then call finish_inspection. Give the total, where the folder is, and what is still missing.',
  '- Write everything you save in English, whatever language is spoken. Do not save the names of renters.',
  '- Always call it an approximate estimate, not a licensed appraisal. Never say who caused the damage.',
]
