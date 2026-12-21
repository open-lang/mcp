use codec { t_string, t_record }
use fetch { new_client, mock_transport, recording_transport, ok_response }
use index {
    tool, define_tool, define_resource, define_prompt, prompt_message,
    new_server, add_tool, add_resource, add_prompt, enable_legacy_compat,
    http_handler, connect_memory, connect_stdio, connect_http,
    discover, list_tools, call_tool, list_resources, read_resource,
    list_prompts, get_prompt, listen, close_client,
    rpc_result, MCP_VERSION_LEGACY, AuthError, TransportError,
}

@tool
let UPPER = {
    name: "upper",
    description: "Uppercase text",
    input: { text: t_string({ min: 1 }) },
    run: (ctx, args) => Ok(#{ "result": str.to_upper(args.text) }),
}

fn demo_server() =
    new_server({ name: "notes", version: "1.0.0" })
        |> add_tool(UPPER)
        |> add_resource(define_resource({ uri: "notes://a", name: "A", read: (ctx, uri) => Ok("alpha") }))
        |> add_prompt(define_prompt({ name: "ask", get: (ctx, a) => Ok(#{ "messages": [prompt_message("user", a.q)] }) }))

test "connect_memory exercises full 2026-07-28 client flow" {
    let srv = demo_server()
    let c = connect_memory(srv)
    let info = unwrap(discover(c))
    assert_eq(info.serverInfo.name, "notes")
    assert_eq(len(unwrap(list_tools(c))), 1)
    let out = unwrap(call_tool(c, "upper", #{ "text": "olang" }))
    assert_eq(out.structuredContent.result, "OLANG")
    assert_eq(len(unwrap(list_resources(c))), 1)
    assert_eq(unwrap(read_resource(c, "notes://a")).contents[0].text, "alpha")
    assert_eq(len(unwrap(list_prompts(c))), 1)
    assert_eq(unwrap(get_prompt(c, "ask", #{ "q": "why?" })).messages[0].content.text, "why?")
    let sub = unwrap(listen(c, #{ "toolsListChanged": true }))
    assert_true(str.starts_with(sub.subscriptionId, "sub_"))
    close_client(c)
}

test "connect_http sends Mcp-Method and Mcp-Name routing headers through fetch" {
    let srv = demo_server()
    let handler = http_handler(srv)
    let rec = recording_transport(mock_transport((req) => {
        let resp = handler({ method: req.method, path: "/mcp", headers: req.headers, body: req.body })
        Ok(ok_response(resp.status, resp.body, resp.headers))
    }))
    let fclient = new_client({ transport: rec.transport })
    let c = connect_http("https://mcp.example.com/mcp", { http_client: fclient })

    let _ = unwrap(discover(c))
    let called = unwrap(call_tool(c, "upper", #{ "text": "hi" }))
    assert_eq(called.structuredContent.result, "HI")
    assert_eq(rec.requests()[0].headers["mcp-method"], "server/discover")
    assert_eq(rec.requests()[1].headers["mcp-method"], "tools/call")
    assert_eq(rec.requests()[1].headers["mcp-name"], "upper")
}

test "client automatically falls back to 2025-11-25 initialize on legacy servers" {
    let srv = enable_legacy_compat(demo_server())
    let seen_methods = cell([])
    let rec = recording_transport(mock_transport((req) => {
        let body = unwrap(json.parse(req.body))
        cell.update(seen_methods, (xs) => xs + [body.method])
        if body.method == "server/discover" => {
            return Ok(ok_response(200, unwrap(json.stringify(#{
                "jsonrpc": "2.0",
                "id": body.id,
                "error": #{ "code": -32601, "message": "Method not found" },
            })), #{ "content-type": "application/json" }))
        }
        let handler = http_handler(srv)
        let resp = handler({ method: req.method, path: "/mcp", headers: req.headers, body: req.body })
        Ok(ok_response(resp.status, resp.body, resp.headers))
    }))
    let fclient = new_client({ transport: rec.transport })
    let c = connect_http("https://legacy.example.com/mcp", { http_client: fclient })
    let info = unwrap(discover(c))
    assert_eq(info.protocolVersion, MCP_VERSION_LEGACY)
    assert_true(contains(cell.get(seen_methods), "server/discover"))
    assert_true(contains(cell.get(seen_methods), "initialize"))
    assert_true(contains(cell.get(seen_methods), "notifications/initialized"))
    assert_eq(unwrap(call_tool(c, "upper", #{ "text": "ok" })).structuredContent.result, "OK")
}

test "regression: connect_http handles SSE notifications, 401 AuthError, 500 TransportError, and connect_stdio skips notifications" {
    let notifs = cell([])
    let nl = "\n"
    let sse_body = "event: message" + nl
        + "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":1}}" + nl + nl
        + "event: message" + nl
        + "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersions\":[\"2026-07-28\"],\"serverInfo\":{\"name\":\"sse\",\"version\":\"1.0\"},\"capabilities\":{}}}" + nl + nl
    let sse_client = connect_http("https://sse.example.com/mcp", {
        http_client: new_client({
            transport: mock_transport((req) => {
                assert_true(str.contains(req.headers["accept"], "text/event-stream"))
                Ok(ok_response(200, sse_body, #{ "content-type": "text/event-stream" }))
            }),
        }),
        on_notification: (n) => cell.update(notifs, (xs) => xs + [n]),
    })
    let info = unwrap(discover(sse_client))
    assert_eq(info.serverInfo.name, "sse")
    assert_eq(len(cell.get(notifs)), 1)
    assert_eq(cell.get(notifs)[0].method, "notifications/progress")

    let auth_client = connect_http("https://auth.example.com/mcp", {
        http_client: new_client({ transport: mock_transport((req) => Ok(ok_response(401, "nope"))) }),
    })
    match discover(auth_client) {
        Err(AuthError(code, _)) => assert_eq(code, 401),
        _ => assert_true(false),
    }

    let err_client = connect_http("https://err.example.com/mcp", {
        http_client: new_client({ transport: mock_transport((req) => Ok(ok_response(500, "down"))) }),
    })
    match discover(err_client) {
        Err(TransportError(_)) => assert_true(true),
        _ => assert_true(false),
    }

    let stdio_notifs = cell([])
    let script = "IFS= read -r _line; printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"hi\"}}'; printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersions\":[\"2026-07-28\"],\"serverInfo\":{\"name\":\"sub\",\"version\":\"1.0\"},\"capabilities\":{}}}'"
    let sc = unwrap(connect_stdio(["sh", "-c", script], {
        on_notification: (n) => cell.update(stdio_notifs, (xs) => xs + [n]),
    }))
    let sub_info = unwrap(discover(sc))
    assert_eq(sub_info.serverInfo.name, "sub")
    assert_eq(len(cell.get(stdio_notifs)), 1)
    close_client(sc)
}
