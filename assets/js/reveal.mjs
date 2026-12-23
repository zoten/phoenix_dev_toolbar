// The Ecto tab's links between a query and its transaction (ADR 20): brings the
// element the server marked into view and focuses it, so a keyboard and a
// screen reader land there too.
export const reveal = (document, id) => {
  if (typeof id !== "string") return false
  const element = document.getElementById(id)
  if (!element) return false
  if (element.scrollIntoView) element.scrollIntoView({block: "center"})
  if (element.focus) element.focus({preventScroll: true})
  return true
}
