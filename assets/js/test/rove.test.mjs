import {test} from "node:test"
import assert from "node:assert/strict"

import {FakeEvent, installDom} from "./support/fake_dom.mjs"
import {rove} from "../rove.mjs"

const lanes = (dom) => {
  const item = (id, tabindex) => ["button", {id, tabindex, "data-pdt-rove-item": true}]
  dom.document.body.append(
    dom.build(["div", {"data-pdt-rove": true}, item("one", "0"), item("two", "-1"), item("three", "-1")]),
  )
  dom.document.body.append(dom.build(["button", {id: "outside"}]))
  rove(dom.document)
}

const press = (dom, id, key) => {
  const event = new FakeEvent("keydown", {key})
  dom.document.getElementById(id).dispatchEvent(event)
  return event
}

const stops = (dom) =>
  ["one", "two", "three"].map((id) => dom.document.getElementById(id).getAttribute("tabindex"))

test("arrows move focus and the one tab stop inside a group, stopping at the ends", (t) => {
  const dom = installDom()
  t.after(dom.restore)
  lanes(dom)

  assert.equal(press(dom, "one", "ArrowRight").defaultPrevented, true)
  assert.equal(dom.document.activeElement.id, "two")
  assert.deepEqual(stops(dom), ["-1", "0", "-1"])

  press(dom, "two", "ArrowDown")
  press(dom, "three", "ArrowRight")
  assert.equal(dom.document.activeElement.id, "three")

  press(dom, "three", "ArrowUp")
  assert.equal(dom.document.activeElement.id, "two")

  press(dom, "two", "Home")
  assert.equal(dom.document.activeElement.id, "one")
  press(dom, "one", "End")
  assert.equal(dom.document.activeElement.id, "three")
})

test("a click makes the element the group's tab stop", (t) => {
  const dom = installDom()
  t.after(dom.restore)
  lanes(dom)

  dom.document.getElementById("three").click()
  assert.deepEqual(stops(dom), ["-1", "-1", "0"])
})

test("other keys and elements outside a group are left alone", (t) => {
  const dom = installDom()
  t.after(dom.restore)
  lanes(dom)

  assert.equal(press(dom, "one", "Enter").defaultPrevented, false)
  assert.equal(press(dom, "outside", "ArrowRight").defaultPrevented, false)
})
