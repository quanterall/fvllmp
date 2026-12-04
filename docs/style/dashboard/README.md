# FVLLMP dashboard style

The look of the FVLLMP stack dashboard on `:9200`, exported so every service
UI — L0 (gate, provisioning), L1 (FVLLMP), L2 (development teams, audit),
L3 (component owners) and L4 — looks like one system.

- `fvllmp-dashboard.css` — tokens and components, all scoped under `.fvd`.
- `tokens.json` — the same values as data (Figma, slides, other stacks).
- `example.html` — one page using every component; open it in a browser.

Source of truth: the inline styles of `stack_dashboard/src/stack_dashboard_http.erl`.
When those change, change this export with them.

## Principles

- **A flat dark-slate ground and one restrained accent.** Colour carries
  meaning — ok, warn, error — never decoration. Nothing is equally loud.
- **Monospace for what is compared:** numbers, ids, ports, paths, tables.
  Aligned digits are the point of a technical UI.
- **Small, dense, calm:** 14 px body, 3–4 px radii, hairline borders, no
  shadows or gradients.

## Palette

| Token | Value | Use |
|---|---|---|
| `--bg` | `#22262c` | page ground, inputs, graph canvas |
| `--panel` | `#2b2f36` | cards, info boxes, the active tab |
| `--panel-2` | `#333841` | buttons, bar tracks |
| `--border` | `#424954` | hairlines, card and table rules |
| `--border-lt` | `#525a66` | input, button and pill borders |
| `--text` | `#e3e6ea` | primary text |
| `--text-dim` | `#a8aeb8` | labels, secondary text, table headers |
| `--text-faint` | `#828994` | unknown, disabled |
| `--accent` | `#8fb3d9` | links |
| `--accent-dim` | `#5d82a8` | selected and focus borders, bar fill |
| `--ok` | `#8fb87a` | up, healthy |
| `--warn` | `#d4b23f` | attention |
| `--err` | `#d08080` | down, failed |
| `--code-bg` | `#1b1e23` | `<pre>` ground |

**Live state** (inside `.live`, for views where running / done / failed must
read at a glance, like Live Trace): ok `#3fb950`, running `#58a6ff`, failed
`#f85149`, warn `#e3b341`, each with a 22–24 % background and a lighter text
shade. Saturated on purpose; use them for state only.

## Type

| Role | Face | Use |
|---|---|---|
| Sans | IBM Plex Sans, then the system UI font | everything else |
| Mono | ui-monospace, JetBrains Mono, IBM Plex Mono … | numbers, ids, tables, code, inputs |

Sizes: body 14 px; h1 1.35 em/600; h2 1.05 em/600; h3 1 em/600; tables
0.86 em; pills 0.78 em; code 0.82 em. IBM Plex Sans is optional (Google
Fonts); the system font is the fallback.

## Using it

```html
<link rel="stylesheet" href="fvllmp-dashboard.css">
<body class="fvd">
  <div class="container">
    <header><h1>Service name</h1><p class="subtitle">One line on what this is.</p></header>
    <div class="tabs"><button class="tab-button active">Overview</button><button class="tab-button">Jobs</button></div>
    <section class="tab-content active">
      <div class="grid"><div class="card">…</div></div>
    </section>
  </div>
</body>
```

Everything is scoped under `.fvd`, so the stylesheet can sit beside a
service's own styles without restyling anything outside that wrapper.
Class names are the dashboard's own: markup moves between the two unchanged.

## Components

| Class | What |
|---|---|
| `container`, `header`, `subtitle` | page frame, max 1500 px |
| `tab-groups` / `group-button` | the top-level group switch |
| `tabs` / `tab-button` / `tab-content` | tabs; `.active` marks the open one |
| `grid`, `card`, `info-box` | auto-fit grid of cards (min 300 px) |
| `metric-row` / `metric-label` / `metric-value` | label–value rows |
| `status` / `status-up` `-warn` `-down` `-unknown` | service state lines |
| `pill` (`.ok` `.warn` `.err`) | small mono tags |
| `bar-track` / `bar-fill` | usage bars |
| `actions`, `graph-controls`, `button`, inputs | controls |
| `table`, `pre`, `code`, `mono` | data and code |
| `graph-canvas` | a graph area (vis-network on the dashboard) |
| `live` | scope for the saturated live-state colours |

There is no light theme: the dashboard is dark only. A light variant would be
a second token block under `.fvd[data-theme=light]`; ask before adding one, so
every service stays the same.
