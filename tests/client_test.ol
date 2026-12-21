use codec { t_string, t_record }
use fetch { new_client, mock_transport, recording_transport, ok_response }
use index {
    tool, define_tool, define_resource, define_prompt, prompt_message,
    new_server, new_broker, add_tool, add_resource, add_prompt, enable_legacy_compat,
    http_handler, connect_memory, connect_stdio, connect_http,
    discover, get_task, list_tools, call_tool, list_resources, read_resource,
    list_prompts, get_prompt, listen, close_client,
    rpc_result, server_info_of, MCP_VERSION_LEGACY, AuthError, HttpError,
}

@tool
let UPPER = {
    name: "upper",
    description: "Uppercase text",
    input: { text: t_string({ min: 1 }) },
    run: (ctx, args) => Ok(#{ "result": str.to_upper(args.text) }),
}

fn demo_server() =
    new_server({ name: "notes", version: "1.0.0", broker: new_broker() })
        |> add_tool(UPPER)
        |> add_resource(define_resource({ uri: "notes://a", name: "A", read: (ctx, uri) => Ok("alpha") }))
        |> add_prompt(define_prompt({ name: "ask", get: (ctx, a) => Ok(#{ "messages": [prompt_message("user", a.q)] }) }))

test "connect_memory exercises full 2026-07-28 client flow" {
    let srv = demo_server()
    let c = connect_memory(srv)
    let info = unwrap(discover(c))
    assert_eq(server_info_of(info).name, "notes")
    assert_eq(len(unwrap(list_tools(c))), 1)
    let out = unwrap(call_tool(c, "upper", #{ "text": "olang" }))
    assert_eq(out.structuredContent.result, "OLANG")
    assert_eq(len(unwrap(list_resources(c))), 1)
    assert_eq(unwrap(read_resource(c, "notes://a")).contents[0].text, "alpha")
    assert_eq(len(unwrap(list_prompts(c))), 1)
    assert_eq(unwrap(get_prompt(c, "ask", #{ "q": "why?" })).messages[0].content.text, "why?")
    let sub = unwrap(listen(c, #{ "toolsListChanged": true }))
    assert_eq(sub.notifications, #{ "toolsListChanged": true })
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

test "regression: connect_http handles SSE notifications, 401 AuthError, 500 HttpError, and connect_stdio skips notifications" {
    let notifs = cell([])
    let nl = "\n"
    let sse_body = "event: message" + nl
        + "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":1}}" + nl + nl
        + "event: message" + nl
        + "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"supportedVersions\":[\"2026-07-28\"],\"serverInfo\":{\"name\":\"sse\",\"version\":\"1.0\"},\"capabilities\":{}}}" + nl + nl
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
    assert_eq(server_info_of(info).name, "sse")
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
        Err(HttpError(status, _)) => assert_eq(status, 500),
        _ => assert_true(false),
    }

    let stdio_notifs = cell([])
    let script = "IFS= read -r _line; printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"hi\"}}'; printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"supportedVersions\":[\"2026-07-28\"],\"serverInfo\":{\"name\":\"sub\",\"version\":\"1.0\"},\"capabilities\":{}}}'"
    let sc = unwrap(connect_stdio(["sh", "-c", script], {
        on_notification: (n) => cell.update(stdio_notifs, (xs) => xs + [n]),
    }))
    let sub_info = unwrap(discover(sc))
    assert_eq(server_info_of(sub_info).name, "sub")
    assert_eq(len(cell.get(stdio_notifs)), 1)
    close_client(sc)
}

test "the client falls back on any answer that is not a modern one, and on nothing else" {
    let answers = cell([])
    let client_of = (status, body) => connect_http("https://x.example/mcp", {
        http_client: new_client({ transport: mock_transport((req) => {
            let method = unwrap(json.parse(req.body)).method
            cell.update(answers, (xs) => xs + [method])
            if method == "server/discover" => Ok(ok_response(status, body))
            else if method == "initialize" => Ok(ok_response(200, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{}}}"))
            else => Ok(ok_response(202, ""))
        }) }),
    })
    let error = (code, data = "null") => `{"jsonrpc":"2.0","id":1,"error":{"code":${code},"message":"no","data":${data}}}`
    for (status, body, falls_back) in [
        (400, "", true), (404, "not found", true), (405, "", true), (200, error(-32602), true), (400, error(-32000), true),
        (400, error(-32022, "{\"supported\":[\"2025-11-25\"],\"requested\":\"2026-07-28\"}"), true),
        (400, error(-32022, "{\"supported\":[\"2027-01-01\"],\"requested\":\"2026-07-28\"}"), false),
        (400, error(-32020), false), (401, "", false), (500, "", false),
    ] {
        cell.set(answers, [])
        assert_eq(is_ok(discover(client_of(status, body))), falls_back, `${status} ${body}`)
        assert_eq(contains(cell.get(answers), "initialize"), falls_back)
    }
}

test "the client follows pages, repeats marked arguments as headers, and drops a tool it cannot call" {
    let schema = #{ "type": "object", "properties": #{ "at": #{ "type": "object", "properties": #{ "n": #{ "type": "integer", "x-mcp-header": "N" } } } } }
    let broken = #{ "type": "object", "properties": #{ "xs": #{ "type": "array", "items": #{ "type": "string", "x-mcp-header": "X" } } } }
    let rec = recording_transport(mock_transport((req) => {
        let msg = unwrap(json.parse(req.body))
        let result = if msg.method == "tools/call" => #{ "content": [] }
            else if msg.params.cursor == () => #{ "tools": [#{ "name": "broken", "inputSchema": broken }], "nextCursor": "p2" }
            else => #{ "tools": [#{ "name": "größe", "inputSchema": schema }] }
        Ok(ok_response(200, unwrap(json.stringify(rpc_result(msg.id, result)))))
    }))
    let c = connect_http("https://x.example/mcp", { http_client: new_client({ transport: rec.transport }) })
    assert_eq(map(unwrap(list_tools(c)), (t) => t.name), ["größe"])
    let _ = unwrap(call_tool(c, "größe", #{ "at": #{ "n": 7 } }))
    let sent = last(rec.requests()).headers
    assert_eq(map_get(sent, "mcp-param-n"), "7")
    assert_eq(map_get(sent, "mcp-name"), "=?base64?Z3LDtsOfZQ==?=")
    assert_eq(map_get(sent, "mcp-protocol-version"), "2026-07-28")
}

fn program(name: String) = [unwrap(os.exe_path()), unwrap(os.cwd()) + "/tests/" + name]

test "a stdio server answers, subscribes, and stops a subscription that is cancelled" {
    let heard = cell([])
    let c = unwrap(connect_stdio(program("stdio_server.ol"), { on_notification: (n) => cell.update(heard, (xs) => xs + [n.method]) }))
    assert_eq(server_info_of(unwrap(discover(c))).name, "stdio-test")
    let sub = unwrap(listen(c, #{ "toolsListChanged": true, "promptsListChanged": true }))
    assert_eq(sub.notifications, #{ "toolsListChanged": true })
    assert_eq(unwrap(call_tool(c, "touch")).content[0].text, "1 heard")
    assert_true(contains(cell.get(heard), "notifications/tools/list_changed"))
    let _ = (c.send_fn)(#{ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": #{ "requestId": sub.subscriptionId } }, #{}, ())
    assert_eq(unwrap(call_tool(c, "touch")).content[0].text, "0 heard")
    close_client(c)
}

test "an HTTP server answers real clients from its worker threads" {
    let port = 20000 + unwrap(str.parse_int(str.substring(to_string(time.now_ms()), 8, 13))) % 30000
    let child = unwrap(proc.spawn(program("http_server.ol") + [to_string(port)]))
    assert_eq(unwrap(proc.read_line(child)), "ready")
    let c = connect_http(`http://127.0.0.1:${port}/mcp`, { capabilities: #{ "extensions": #{ "io.modelcontextprotocol/tasks": #{} } } })
    let mut tries = 0
    while is_err(discover(c)) && tries < 50 {
        time.sleep(50)
        tries = tries + 1
    }
    assert_eq(server_info_of(unwrap(discover(c))).name, "http-test")
    let started = unwrap(call_tool(c, "slow"))
    let mut task = unwrap(get_task(c, started.taskId))
    let mut polls = 0
    while task.status == "working" && polls < 50 {
        time.sleep(20)
        polls = polls + 1
        task = unwrap(get_task(c, started.taskId))
    }
    assert_eq(task.result.content[0].text, "done")
    assert_eq(unwrap(listen(c, #{ "toolsListChanged": true })).notifications, #{ "toolsListChanged": true })
    let _ = proc.kill(child)
}
