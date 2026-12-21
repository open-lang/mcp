# mcp

Model Context Protocol (`2026-07-28` native + `2025-11-25` dual-era compat) server and client library for [olang](https://github.com/open-lang/olang), powered by `codec` and `fetch`.

## Highlights (`2026-07-28`)

- **Stateless core:** No required handshake or session IDs; mandatory `server/discover` with cache hints (`ttlMs`, `cacheScope`).
- **Per-request `_meta`:** `io.modelcontextprotocol/protocolVersion`, `clientCapabilities`, `clientInfo`, `serverInfo`, with `-32022` (`UnsupportedProtocolVersionError`) negotiation.
- **Header-based routing:** `Mcp-Method` and `Mcp-Name` on stateless Streamable HTTP `POST /mcp` (no batching).
- **Subscriptions:** `subscriptions/listen` with `notifications/subscriptions/acknowledged` and `io.modelcontextprotocol/subscriptionId`.
- **Rich primitives:** `@tool` macro with `codec`-backed JSON Schema 2020-12 `inputSchema`/`outputSchema`, `structuredContent`, `icons`, `annotations`, `resource_link`, Form/URL elicitation, and RFC 6570 URI templates.
- **Extensions & Auth:** Formal Extensions registry (optional `tasks` and `apps` extensions), SEP-2567 HMAC-signed stateless handles, and OAuth 2.1 Protected Resource Metadata (RFC 9728 / RFC 8707).
- **Dual-era interop:** Optional `2025-11-25` server bridge and automatic client fallback from `server/discover` to `initialize` + `Mcp-Session-Id`.

## Quick start

```olang
use codec { t_string, t_int, t_list, t_default, t_record, describe }
use mcp { tool, define_tool, new_server, add_tool, connect_memory, discover, call_tool }

@tool
let SEARCH_NOTES = {
    name: "search_notes",
    description: "Search markdown notes",
    input: {
        query: t_string({ min: 1 }) |> describe("Search terms"),
        limit: t_default(t_int({ min: 1, max: 100 }), 10),
    },
    output: { matches: t_list(t_string()), total: t_int() },
    run: (ctx, args) => Ok(SearchNotesOutput { matches: [args.query + ".md"], total: 1 }),
}

let server = new_server({ name: "notes", version: "0.1.0" }) |> add_tool(SEARCH_NOTES)
let client = connect_memory(server)
let info = unwrap(discover(client))
let result = unwrap(call_tool(client, "search_notes", #{ "query": "intro" }))
```

## Development

```bash
otc install
olang check .
olang test
olang examples/notes_server.ol
tools/verify.sh
```

## License

MIT
