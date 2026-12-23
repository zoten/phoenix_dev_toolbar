import {test} from "node:test"
import assert from "node:assert/strict"

import {reveal} from "../reveal.mjs"

const page = (element) => ({getElementById: (id) => (id === "pdt-query-7" ? element : null)})

test("the element is brought to the middle and focused without scrolling again", () => {
  const calls = []
  const element = {
    scrollIntoView: (options) => calls.push(["scroll", options]),
    focus: (options) => calls.push(["focus", options])
  }

  assert.equal(reveal(page(element), "pdt-query-7"), true)
  assert.deepEqual(calls, [["scroll", {block: "center"}], ["focus", {preventScroll: true}]])
})

test("a missing element or a bad id does nothing", () => {
  assert.equal(reveal(page({}), "pdt-query-8"), false)
  assert.equal(reveal(page({}), undefined), false)
})
