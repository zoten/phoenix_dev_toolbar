// Rules for panel.css (ADR 04). Run with `mix test.js`.
import {test} from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

const CSS = readFileSync(new URL("../../css/panel.css", import.meta.url), "utf8").replace(/\/\*[\s\S]*?\*\//g, "")

// Removes `min(...)`/`clamp(...)` groups (nested parentheses included): a px cap there is intended.
function stripCaps(value) {
  let out = value
  for (;;) {
    const next = out.replace(/\b(?:min|clamp)\([^()]*\)/g, "")
    if (next === out) return out
    out = next
  }
}

test("font sizes are in rem, a px size only inside min() or clamp()", () => {
  const offenders = []
  for (const [, prop, value] of CSS.matchAll(/(?:^|[;{\s])(font(?:-size)?)\s*:\s*([^;}]+)/g)) {
    if (/\d(?:\.\d+)?px\b/.test(stripCaps(value).replace(/\/\s*[\d.]+px/, ""))) offenders.push(`${prop}: ${value.trim()}`)
  }
  assert.deepEqual(offenders, [])
})

// Physical declarations (ADR 04): flow relative properties are the rule; a rule whose meaning is
// a screen edge opts out with a `/* physical: <why> */` comment right before its selector.
const RAW = readFileSync(new URL("../../css/panel.css", import.meta.url), "utf8")
const PHYSICAL = [
  /(?:^|[;\s])(?:margin|padding|border)-(?:left|right|top|bottom)(?:-(?:width|color|style))?\s*:[^;]*/gi,
  /(?:^|[;\s])text-align\s*:\s*(?:left|right)\b[^;]*/gi,
  /(?:^|[;\s])(?:left|right|top|bottom)\s*:[^;]*/gi
]

test("physical margin, padding, border, text-align and offsets need a `physical:` comment", () => {
  const offenders = []
  const rule = /(?<![^}{])\s*((?:\/\*[\s\S]*?\*\/\s*)*)([^{}]*)\{([^{}]*)\}/g
  for (const [, comments, selector, body] of RAW.matchAll(rule)) {
    if (/\/\*\s*physical:/.test(comments)) continue
    const decls = body.replace(/\/\*[\s\S]*?\*\//g, "")
    for (const re of PHYSICAL) {
      for (const [decl] of decls.matchAll(re)) offenders.push(`${selector.trim()} { ${decl.trim()} }`)
    }
  }
  assert.deepEqual(offenders, [])
})

// Absolute children (.pdt-sr-only) of a scrolled list would otherwise grow the
// document, and scrollIntoView would scroll the toolbar's header away.
test("the scrolling section contains its absolute children", () => {
  const [, body] = CSS.match(/(?:^|})\s*\.pdt-section\s*\{([^}]*)\}/)
  assert.match(body, /position:\s*relative/)
})
