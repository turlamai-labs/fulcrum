# MCP — Fulcrum's side of the fence (design note)

**Status: v1 read-only server in place; v2 action server behind the
settings-page ladder.** This note answers #55: which side of the MCP fence
Fulcrum stands on, in what order, and why. The server is
[`app/mcp.rkt`](../app/mcp.rkt) (`scripts/mcp/server.rkt` is the
development entry); its contract lives in
[`app/agent/operations.rkt`](../app/agent/operations.rkt), its
authorization in [`app/agent/policy.rkt`](../app/agent/policy.rkt), and
both are checked by `tests/agent-operations-test.rkt`.

## The decision, in one paragraph

Fulcrum does **both, in this order**: first **Fulcrum as an MCP server**
(the differentiated side — Fulcrum becomes the local action layer that
external agents drive), then **Fulcrum as an MCP client** (the Raycast-shaped
side — third-party MCP tools surface inside the launcher), and the client
direction is explicitly gated on FPP2's permission ladder reaching proxy
enforcement. Neither direction ships user data anywhere: both speak stdio to
local processes only, consistent with the no-cloud contract.

## Why this order

- **The server direction is ours to define.** A launcher is where intent
  lives — the thing an agent needs to *act*. Making Fulcrum the MCP server
  lets an IDE agent, a CLI agent, or another machine's agent ask "what's in
  the clipboard", "find the receipts PDF", "convert 100 usd to eur" through
  the same Racket brain the native UIs use. That is a category position, not
  a feature.
- **The server direction is the lower risk.** The tools Fulcrum exposes are
  first-party, reviewed here, and gated by code we own. The client direction
  ingests *third-party tool output* — untrusted text flowing into an AI
  surface that can take actions. That is exactly the threat the FPP2 staged
  permission ladder ([docs/fpp2.md](fpp2.md)) is being built for, and it
  should land after that ladder enforces, not before.
- **Architecturally they are the same seam.** An MCP server is a daemon-mode
  plugin with a different wire dialect. The lifecycle (spawn, health,
  timeout, crash isolation) and the permission model should be the FPP2
  machinery, reused — not a parallel stack.

## What the server exposes

`app/agent/operations.rkt` declares Fulcrum's agent-facing contract as a
Keel operation table over the same backend the native hosts drive. Every
operation has a name, typed parameters, a typed result and a permission
level; Keel validates arguments before the handler runs and the result
after it. The same table feeds the MCP server (`scripts/mcp/server.rkt`,
generated through the family library `mcp-stdio`) and would feed a CLI
through `keel/cli`, so the two entry points cannot drift apart.

Slice 1 exposes exactly two **read-only** operations:

- `search` — one ranked search over the launcher engine (apps, clipboard,
  snippets, quicklinks, calculator, inline conversions), returned as `Row`
  records (id, title, subtitle, kind, arg, icon, hint, badge — the same
  eight columns the native panel renders);
- `clipboard-history` — the on-device clipboard history, optionally
  filtered, with sensitive rows masked exactly as in the native panel.

`tests/agent-operations-test.rkt` drives the table directly and then runs
the real MCP handshake over pipes (initialize → tools/list → tools/call),
asserting the product's acceptance scenario (`12*12` → `144`), that a
wrongly typed argument fails as `invalid-args` before reaching the engine,
and that a tool the user has not granted is not listed and fails at the
protocol level.

Two **write** operations sit behind the ladder below:

- `run-action` — launch an installed app (`id "app.launch"`) or open a
  quicklink (`id "link.open"`), both taken from a `search` row. Any other
  action id is refused as `not-agent-runnable`; settings, AI, plugins,
  updates, system commands and window tiling never leave the native panel.
- `snippet-save` — save a new snippet and return its id.

## Who may call what: the settings-page ladder

The switches live under Settings → Privacy → External agents and are off
until the user turns them on (`app/agent/policy.rkt` reads them):

1. **Let agents read Fulcrum** (`mcp-enabled`) — grants `search` and
   `clipboard-history`. Off (the default), the server prints why and exits
   with code 2 instead of serving.
2. **Let agents run actions** (`mcp-allow-actions`) — adds `run-action`
   and `snippet-save`.
3. **Tools agents may use** (`mcp-tools`) — a comma-separated list that
   narrows either level; empty keeps the reading tools.

A call that was not granted is refused as `not-authorized` with a message
naming the switch to flip, so an agent can tell the user what to do.
Ungranted tools are also left out of `tools/list`.

## One writer per data file

The desktop app and the server may run at the same time against the same
data directory. `app/core/writer.rkt` keeps exactly one writer: a lease
file (`writer-lease.json`) names the holder's pid and role. The desktop
app claims it at boot; the server boots as a reader (no cache writes, no
plugin processes, no file-index scanner) and takes the lease only for the
duration of one write. While the desktop app is open, every write from
the server is refused as `writer-busy` and the files are left alone; when
it is not, the write goes through and the lease is returned. All JSON
stores go through `core/store.rkt`, which is where the rule is enforced.

## Shipping

The release builds `app/mcp.rkt` into a standalone executable
(`raco exe`, `--embed-dlls` on Windows); CI builds it on all three
platforms and runs it once to prove the off-by-default path. Point an MCP
client at that executable:

```json
{ "mcpServers": { "fulcrum": { "command": "<path to fulcrum-mcp>" } } }
```

Placing the executable inside the installer bundles (and, on macOS,
signing a second binary inside the app) needs an "extra executables"
declaration in Rivet's packager; until that lands, the executable ships
as a separate release asset per platform.

## Threat model

**Prompt injection via tool results.** Any tool output is untrusted text.
The server's defense is structural: external agents get read-only tools, and
the AI surface renders answers as rows a human explicitly selects. The rule
for every future write path: *tool-derived text is data, never an action
selection*. No auto-chaining from a tool result to `run-action` — an agent
may propose, only the user disposes (the same grammar as the ⌘K panel).

**Local malware driving the server.** stdio MCP has no authentication: any
local process can spawn the shim. We say this honestly. The v1 surface is
read-only, which exposes nothing the spawning process could not read anyway
(same user, same machine, same files). When action tools arrive, they arrive
behind an explicit, off-by-default Fulcrum setting ("Allow external agents
to run actions") plus a per-tool grant list — and the settings page names the
residual risk.

**Key exposure.** BYOK AI keys (`ai-keys.json`) are local-only secrets and
are never exposed through MCP: the shim never reads the keys file, and no
tool returns anything the AI provider sent. Plugin secrets
(`plugin-secrets.json`) are likewise outside the MCP surface.

**Data minimization.** Tools return rows (title/subtitle/kind), not raw
store dumps; clipboard rows are truncated previews exactly like the ones the
native panel shows. The full text of a row is available only via a future,
explicitly-granted `fulcrum_get_row` — not in v1.

## Relation to FPP2

- **Client direction = daemon-mode plugin.** A configured MCP server becomes
  an FPP2 plugin whose manifest declares `"transport": "mcp"`; the daemon
  supervisor owns lifecycle; each MCP tool surfaces as a command row; each
  tool declaration maps onto the permission ladder (`network:`-style scopes,
  displayed at install, enforced when the proxy stage lands). Nothing in
  FPP1/FPP2 changes meaning.
- **Server direction = the backend behind a dialect shim.** The server is the
  production shape: MCP stdio in, calls against the operation table over the
  embedded backend — no business logic outside `app/`. The settings page
  (two switches plus the tool list) and the single-writer rule against
  the running desktop app's data files are in place; what remains is
  placing the executable inside the installer bundles (see Shipping).

## Roadmap

1. **v1 (read-only server)** — done (#308): operation table, generated
   server, settings-page switches, single-writer rule, standalone build.
2. **v2 (action server)** — done behind the ladder (#308): `run-action`
   and `snippet-save` need the actions switch plus a per-tool grant, and
   every write obeys the single-writer rule. Still open: an audit log of
   agent-initiated runs and a confirmation badge in the desktop panel.
   Shipping inside the installer bundles waits on Rivet's packager (see
   Shipping).
3. **v3 (client)** — MCP servers as FPP2 plugins, gated on the FPP2 proxy
   enforcement stage; the `ai` surface may compose MCP tools, with the same
   "propose, don't dispose" grammar.

## What would change this decision

- If MCP consolidates on a remote/managed transport with real auth earlier
  than expected, the client direction's risk drops and can move up.
- If the registry work ([docs/registry.md](registry.md)) lands with a
  security story stronger than the FPP2 ladder, revisit the v3 gate.
