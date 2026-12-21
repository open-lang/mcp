use codec { t_string, t_int, t_list, t_default, t_record, describe }
use fetch { new_client, mock_transport, recording_transport, ok_response }
use index {
    tool, define_tool, new_server, new_broker, add_tool, resource_link,
    connect_memory, connect_http, http_handler, discover, call_tool, listen, server_info_of,
}

@tool
let SEARCH_NOTES = {
    name: "search_notes",
    title: "Search Notes",
    description: "Search markdown notes by query",
    input: {
        query: t_string({ min: 1 }) |> describe("Search terms"),
        limit: t_default(t_int({ min: 1, max: 100 }), 10),
    },
    output: {
        matches: t_list(t_string()),
        total: t_int(),
    },
    run: (ctx, args) => Ok({
        structured: SearchNotesOutput { matches: [`${args.query}.md`], total: 1 },
        links: [resource_link(`notes://${args.query}.md`, `${args.query}.md`, "text/markdown")],
    }),
}

let server = new_server({ name: "notes", version: "0.1.0", broker: new_broker() }) |> add_tool(SEARCH_NOTES)
let client = connect_memory(server)
let info = unwrap(discover(client))
println(`Discovered ${server_info_of(info).name} (${join(info.supportedVersions, ", ")})`)

let res = unwrap(call_tool(client, "search_notes", #{ "query": "architecture" }))
println(`Matches: ${join(res.structuredContent.matches, ", ")} (total=${res.structuredContent.total})`)

let sub = unwrap(listen(client, #{ "toolsListChanged": true }))
println(`Subscribed to: ${join(map_keys(sub.notifications), ", ")}`)

let handler = http_handler(server)
let rec = recording_transport(mock_transport((req) => {
    let r = handler({ method: req.method, path: "/mcp", headers: req.headers, body: req.body })
    Ok(ok_response(r.status, r.body, r.headers))
}))
let http_c = connect_http("https://notes.example.com/mcp", { http_client: new_client({ transport: rec.transport }) })
let _ = unwrap(call_tool(http_c, "search_notes", #{ "query": "roadmap" }))
println(`HTTP headers: Mcp-Method=${rec.requests()[0].headers["mcp-method"]}, Mcp-Name=${rec.requests()[0].headers["mcp-name"]}`)
