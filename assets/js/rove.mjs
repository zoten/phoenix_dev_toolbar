// One tab stop per group of lanes (the Ecto tab's Transactions view): arrow
// keys, Home and End move inside a `data-pdt-rove` element between its
// `data-pdt-rove-item`s. Delegated on the document, so re-rendered groups work.
const STEP = {ArrowLeft: -1, ArrowUp: -1, ArrowRight: 1, ArrowDown: 1}

const groupOf = (target) => {
  const item = target && target.closest && target.closest("[data-pdt-rove-item]")
  const group = item && item.closest("[data-pdt-rove]")
  return group ? {item, items: [...group.querySelectorAll("[data-pdt-rove-item]")]} : null
}

const stopAt = (items, current) => {
  items.forEach((item) => item.setAttribute("tabindex", item === current ? "0" : "-1"))
}

export const rove = (document) => {
  document.addEventListener("keydown", (event) => {
    const found = groupOf(event.target)
    if (!found || event.altKey || event.ctrlKey || event.metaKey) return
    const {item, items} = found
    const at = items.indexOf(item)
    let next = null
    if (event.key === "Home") next = 0
    else if (event.key === "End") next = items.length - 1
    else if (event.key in STEP) next = Math.max(0, Math.min(items.length - 1, at + STEP[event.key]))
    if (next === null) return
    event.preventDefault()
    stopAt(items, items[next])
    items[next].focus()
  })

  document.addEventListener("click", (event) => {
    const found = groupOf(event.target)
    if (found) stopAt(found.items, found.item)
  })
}
