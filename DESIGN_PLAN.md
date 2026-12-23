# Design Plan — Kitchenware Rentals Ltd

Approved: 2026-12-23 · Direction: Industrial kitchen · Scope: whole system (login, index, admin, data pages)
Process: generated with the aitmpl `frontend-design` skill workflow (plan → critique → build).

## Subject

A commercial kitchenware hire business — steel pans, enamel trays, banquet sets going out
and coming back. Primary users: office staff running invoices, alerts, rentals daily;
managers/owners reviewing occasionally. Primary job: move invoices, alerts, and stock
through the day without friction.

## Color — token system

| Token | Hex | Role |
|---|---|---|
| `--galvanized` | `#8A9296` | Secondary structure: table headers, borders, meta text |
| `--enamel` | `#FAF9F7` | Page background — cool white, not cream |
| `--cast-iron` | `#23262A` | All text + primary nav (near-black with blue-steel cast) |
| `--copper` | `#B0562B` | The one accent. Once per screen: primary button, active nav, alert count |
| `--tandoor` | `#3E6B4F` | Success/returned status only |
| `--burnt` | `#A33A2A` | Error/overdue status only |

Notes:
- Logo keeps its existing berry/espresso colors; UI retires them. Copper chosen to sit
  beside the logo, not fight it.
- Semantic status colors (`--tandoor` success, `--burnt` error) are functional only —
  never decorative.

## Typography

- **One family: Archivo** (fallback: Inter). Grotesque with slightly condensed labels —
  industrial signage character, no display serif.
- Type scale (4 sizes, no more):

| Role | Size / Weight |
|---|---|
| Page titles | 22 / 700 |
| Body | 15 / 500 |
| Table headers | 13 / 600 |
| Meta | 13 / 400 |

- No all-caps eyebrows. No letter-spaced labels. Section names in sentence case.

## Layout

Left-aligned, table-first, full-width — a work tool, not a brochure.

```
┌──────────────────────────────────────────────┐
│ [logo] Invoices Alerts Users [staff] │ ← flat nav, copper = current page
├──────────────────────────────────────────────┤
│ Invoices [New +] │ ← title + single action, nothing else
│ │
│ № Customer Due Status │ ← dense rows, hairline rules
│ 1042 Riverside Cafe 24 Dec ● Outstanding
│ 1041 Bay Hotel 22 Dec ● Paid
└──────────────────────────────────────────────┘
```

- Login page: the one bold element — full-height split, oversized logo mark on cast-iron,
  form quiet on enamel. Everything else stays disciplined.
- No cards-in-cards. No soft grey shadows under everything. One shadow class, for
  dropdowns only.

## Principles

1. Steel and enamel carry the structure; color means status, never decoration.
2. Staff should never hunt: overdue rows are visible at a glance via `--burnt` dot,
   not a modal.
3. The copper accent must never appear twice on one screen — if it does, one of them
   gets demoted.

## Self-critique (against AI-default cliché list)

- ✗ No cream background (enamel is cool white)
- ✗ No serif display face
- ✗ No numbered eyebrows / all-caps labels
- ✗ No card kit with uniform radius + soft shadows
- ✗ No `→` appended to buttons/links
- Flag considered: `--tandoor` green near the "dark + acid accent" cliché — accepted
  because it appears only as a status dot on a small fraction of pixels (functional,
  not a look).

## CSS variable mapping (for future implementation)

```css
:root {
  --bg: var(--enamel);        /* replaces #F5F1EB cream */
  --text: var(--cast-iron);   /* replaces #1C1814 */
  --border: #E4E5E6;          /* cool border to match enamel */
  --accent: var(--copper);    /* replaces --berry for UI focus/actions */
  --success: var(--tandoor);
  --danger: var(--burnt);
}
```
