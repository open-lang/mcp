use codec { t_string, t_int, t_list, t_default, t_record, describe }
use index {
    tool, define_tool, tool_descriptor, invoke_tool,
    define_resource, define_resource_template, match_uri_template, read_resource_entry,
    define_prompt, prompt_message,
    parse_rpc_message, rpc_request,
    mint_handle, verify_handle,
    resource_link, icon, tool_annotations,
    InvalidRequest, InvalidParams, ResourceNotFound,
    MCP_VERSION_LATEST,
}

@tool
share let SEARCH_NOTES = {
    name: "search_notes",
    title: "Search Notes",
    description: "Search notes by query",
    icons: [icon("https://example.com/search.svg", { mimeType: "image/svg+xml" })],
    annotations: tool_annotations({ readOnlyHint: true, idempotentHint: true }),
    input: {
        query: t_string({ min: 1 }) |> describe("Search query"),
        limit: t_default(t_int({ min: 1, max: 50 }), 10),
    },
    output: {
        matches: t_list(t_string()),
        total: t_int(),
    },
    run: (ctx, args) => Ok({
        structured: SearchNotesOutput { matches: [args.query + ".md"], total: 1 },
        links: [resource_link("notes://intro.md", "intro.md", "text/markdown")],
    }),
}

test "@tool generates structs, JSON Schema 2020-12, validates input, and packs structuredContent" {
    let desc = tool_descriptor(SEARCH_NOTES)
    assert_eq(desc.name, "search_notes")
    assert_eq(desc.inputSchema.properties.query.minLength, 1)
    assert_eq(desc.outputSchema.properties.total.type, "integer")
    assert_eq(len(desc.icons), 1)
    assert_eq(desc.annotations.readOnlyHint, true)

    let ok_res = unwrap(invoke_tool(SEARCH_NOTES, #{}, #{ "query": "intro" }))
    assert_eq(ok_res.structuredContent.matches, ["intro.md"])
    assert_eq(ok_res.structuredContent.total, 1)
    assert_eq(ok_res.content[1].type, "resource_link")

    match invoke_tool(SEARCH_NOTES, #{}, #{ "query": "" }) {
        Err(InvalidParams(msg, data)) => {
            assert_true(str.contains(msg, "query"))
            assert_true(len(data.issues) > 0)
        },
        _ => assert_true(false),
    }
}

test "parse_rpc_message accepts single messages and rejects batches" {
    let single = unwrap(parse_rpc_message(unwrap(json.stringify(rpc_request(1, "server/discover")))))
    assert_eq(single.method, "server/discover")

    match parse_rpc_message("[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}]") {
        Err(InvalidRequest(_)) => assert_true(true),
        _ => assert_true(false),
    }
    assert_eq(MCP_VERSION_LATEST, "2026-07-28")
}

test "SEP-2567 signed handles verify, detect tampering, and expire" {
    let token = mint_handle("super-secret", "search", #{ "page": 2 }, { now_ms: 1000, ttl_ms: 500 })
    let payload = unwrap(verify_handle("super-secret", "search", token, { now_ms: 1200 }))
    assert_eq(payload.page, 2)

    assert_true(is_err(verify_handle("wrong-secret", "search", token, { now_ms: 1200 })))
    assert_true(is_err(verify_handle("super-secret", "other", token, { now_ms: 1200 })))
    assert_true(is_err(verify_handle("super-secret", "search", token, { now_ms: 2000 })))
}

test "resources, RFC 6570 URI templates, and prompts" {
    let static_r = define_resource({
        uri: "notes://index",
        name: "Index",
        read: (ctx, uri) => Ok("hello index"),
    })
    let tmpl_r = define_resource_template("notes://{folder}/{slug}", {
        name: "Note",
        mimeType: "text/markdown",
        read: (ctx, uri, params) => Ok(`# ${params.folder}/${params.slug}`),
    })
    assert_eq(match_uri_template("notes://{folder}/{slug}", "notes://work/todo").slug, "todo")
    assert_eq(match_uri_template("notes://{folder}/{slug}", "notes://only"), ())

    let r1 = unwrap(read_resource_entry([static_r], [tmpl_r], #{}, "notes://index"))
    assert_eq(r1.contents[0].text, "hello index")
    let r2 = unwrap(read_resource_entry([static_r], [tmpl_r], #{}, "notes://work/todo"))
    assert_eq(r2.contents[0].text, "# work/todo")
    match read_resource_entry([static_r], [tmpl_r], #{}, "notes://missing") {
        Err(ResourceNotFound(_)) => assert_true(true),
        _ => assert_true(false),
    }

    let p = define_prompt({
        name: "summarize",
        get: (ctx, args) => Ok(#{ "messages": [prompt_message("user", `Summarize ${args.topic}`)] }),
    })
    let out = unwrap((p.get)(#{}, #{ "topic": "olang" }))
    assert_eq(out.messages[0].content.text, "Summarize olang")
}
