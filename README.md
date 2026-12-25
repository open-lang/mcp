# mcp

Servers and clients for the
[Model Context Protocol](https://modelcontextprotocol.io) in
[olang](https://github.com/open-lang/olang). It speaks the 2026-07-28 revision of
the protocol, over stdio and HTTP. With `enable_legacy_compat` a server also
answers clients of the four revisions before it, back to 2024-11-05. A client
falls back to 2025-11-25 by itself.

```olang
use codec { t_record, t_string, t_int, t_list, t_default, describe }
use mcp { tool, define_tool, new_server, add_tool, connect_memory, call_tool }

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
let result = unwrap(call_tool(client, "search_notes", #{ "query": "intro" }))
println(result.structuredContent.matches[0])   // intro.md
```

The code that `@tool` writes uses `define_tool` and `t_record`, so import them
too.

`serve_stdio(server)` answers a client that started the program, and
`serve_http(server, { port: 8080 })` answers over HTTP. `connect_stdio` and
`connect_http` are the other side of each.

## Install

```bash
otc add open-lang/mcp
otc add open-lang/codec
```

It needs olang 1.2.2 or newer. It depends on
[codec](https://github.com/open-lang/codec) for the shapes of arguments and
results, and on [fetch](https://github.com/open-lang/fetch) for HTTP.

## What it has

| module | does |
|---|---|
| `lib/tool.ol`, `lib/macro.ol` | tools with checked arguments and results, and `@tool`, which writes a struct for each |
| `lib/resource.ol`, `lib/prompt.ol` | resources, resource templates and prompts |
| `lib/elicit.ol` | asking the person for input in the middle of a call |
| `lib/extension.ol` | the tasks extension for long work, the apps extension, and your own |
| `lib/subscribe.ol` | telling clients that a list or a resource changed |
| `lib/server.ol` | the server, its middleware and its policy hooks |
| `lib/stdio.ol`, `lib/http_transport.ol` | the two transports |
| `lib/client.ol` | the client, over stdio, HTTP or in memory |
| `lib/compat.ol` | the older revisions |
| `lib/auth.ol`, `lib/handle.ol` | bearer tokens with protected resource metadata, and signed handles |

A tool runs on a thread of its own, so it cannot use a `cell` made outside it.
Keep state that tools change in `shared.new` or in a database.

Over HTTP the server refuses requests whose `Origin` is another site. Name the
sites you allow in `allowed_origins`.

## Status

Version 0.1. The API can change before 1.0. The tests run this library's client
against its own server, over stdio and HTTP. They have not run against another
implementation yet, and that is first on the [roadmap](docs/roadmap.md).

Not there yet:

- Over HTTP a subscription answers its acknowledgement and ends, because olang's `http.serve` sends whole responses. Over stdio it stays open.
- A server answers a list whole, without pages. The client does follow pages.
- `completion/complete`, sampling and roots.
- A resource template has one `{name}` in each part of its path. The other forms of RFC 6570 are not read.
- A client goes back no further than 2025-11-25. A server does not serve the older revisions' `resources/subscribe`, and does not read the batches of 2025-03-26.

`@tool` does not work yet in a program packaged with `olang build --app` when
it is used in a module the main file imports. olang 1.2.2 does not find the
macro there, and the program stops when it starts. In the main file it works.
Elsewhere, use `define_tool`.

## Development

```bash
otc install
tools/verify.sh
```

The second command checks the types, runs the tests and runs the example.

## License

MIT. See [LICENSE](LICENSE).
