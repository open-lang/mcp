use codec { t_string, t_int, t_enum, t_list, t_default, t_record, describe }
use index {
    tool, define_tool, tool_descriptor, invoke_tool,
    define_resource, define_resource_template, match_uri_template, read_resource_entry,
    define_prompt, prompt_message,
    parse_rpc_message, rpc_request,
    mint_handle, verify_handle,
    resource_link, icon, tool_annotations,
    InvalidRequest, ResourceNotFound,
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

@tool
let HYPHEN_TOOL = {
    name: "find-notes",
    description: "Hyphenated tool with numeric enum and output validation",
    input: {
        level: t_enum([1, 2, 3]),
    },
    output: {
        ok: t_string(),
    },
    run: (ctx, args) => {
        if args.level == 3 => Ok(#{ "ok": 123 })
        else => Ok(#{ "ok": `level-${args.level}` })
    },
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
        Ok(out) => {
            assert_eq(out.isError, true)
            assert_true(str.contains(out.content[0].text, "query"))
        },
        Err(_) => assert_true(false),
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

test "regression: JSON-RPC validation, deep_to_map, @tool hyphen/enum/output, URI template suffix, and read panic containment" {
    assert_true(is_err(parse_rpc_message("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{\"code\":-32600,\"message\":\"x\"}}")))
    assert_true(is_err(parse_rpc_message("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":123}")))
    assert_true(is_err(parse_rpc_message("{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}")))
    let deep = unwrap(parse_rpc_message("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"nested\":{\"a\":1}}}"))
    assert_eq(typeof(deep.params), "Map")
    assert_eq(typeof(deep.params.nested), "Map")

    let ok_out = unwrap(invoke_tool(HYPHEN_TOOL, #{}, #{ "level": 2 }))
    assert_eq(ok_out.structuredContent.ok, "level-2")
    let bad_out = unwrap(invoke_tool(HYPHEN_TOOL, #{}, #{ "level": 3 }))
    assert_eq(bad_out.isError, true)

    assert_eq(match_uri_template("file:///docs/{name}.md", "file:///docs/intro.md").name, "intro")
    assert_eq(match_uri_template("file:///docs/{name}.md", "file:///docs/intro.txt"), ())

    let panicking_r = define_resource({
        uri: "notes://boom",
        name: "Boom",
        read: (ctx, uri) => raise("kaboom"),
    })
    assert_true(is_err(read_resource_entry([panicking_r], [], #{}, "notes://boom")))
}

test "define_tool checks the arguments that input describes, as a record of fields or a codec" {
    let fields = { name: t_string({ min: 1 }), n: t_default(t_int(), 1) }
    for input in [fields, #{ "name": t_string({ min: 1 }), "n": t_default(t_int(), 1) }, t_record(fields)] {
        let greet = define_tool({ name: "greet", input: input, run: (ctx, args) => Ok(`hi ${args.name} ${args.n}`) })
        assert_eq(tool_descriptor(greet).inputSchema.required, ["name"])
        assert_eq(unwrap(invoke_tool(greet, #{}, #{ "name": "ada" })).content[0].text, "hi ada 1")
        assert_eq(unwrap(invoke_tool(greet, #{}, #{ "name": "" })).isError, true)
    }
    let total = define_tool({ name: "total", output: { total: t_int() }, run: (ctx, args) => Ok({ total: "x" }) })
    assert_eq(unwrap(invoke_tool(total, #{}, #{})).isError, true)
    // a field of the name `kind` is a field, and a JSON Schema is not a codec
    let kinds = define_tool({ name: "kinds", input: { kind: t_string() }, run: (ctx, args) => Ok(args.kind) })
    assert_eq(unwrap(invoke_tool(kinds, #{}, #{ "kind": "a" })).content[0].text, "a")
    assert_true(is_err(attempt(() => define_tool({ name: "bad", input: #{ "type": "object" }, run: (ctx, args) => Ok("") }))))
}
