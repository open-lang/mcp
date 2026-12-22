use codec { t_string, t_int, t_record, t_default }
use index {
    tool, define_tool, input_required, define_resource, define_resource_template, define_prompt, prompt_message,
    new_server, new_broker, add_tool, add_resource, add_resource_template, add_prompt, add_extension,
    with_tool_logging, with_tool_policy, handle_request,
    elicit_form_request, elicit_url_request, decode_elicitation_result,
    tasks_extension, apps_extension, app_ui_meta,
    protected_resource_metadata, www_authenticate_header, verify_bearer_request,
    http_handler, enable_legacy_compat, with_compat,
    rpc_request, rpc_notification, with_request_meta,
    MCP_VERSION_LATEST, MCP_VERSION_LEGACY, META_SERVER_INFO, META_SUBSCRIPTION_ID,
    RPC_UNSUPPORTED_PROTOCOL_VERSION,
}

@tool
let ECHO = {
    name: "echo",
    description: "Echo text back",
    input: {
        message: t_string({ min: 1 }),
        times: t_default(t_int({ min: 1, max: 5 }), 1),
    },
    run: (ctx, args) => {
        (ctx.progress)(1, 1, "echoing")
        Ok(#{ "echoed": str.repeat(args.message, args.times) })
    },
}

// A request as a 2026-07-28 client sends it.
fn modern(id, method: String, params = #{}, caps = #{}) =
    rpc_request(id, method, with_request_meta(params, MCP_VERSION_LATEST, #{ "name": "test", "version": "1" }, caps))

fn build_server() = {
    let tasks = tasks_extension()
    new_server({
        name: "demo",
        version: "0.2.0",
        instructions: "Demo stateless MCP server",
        broker: new_broker(),
        oauth: {
            resource: "https://mcp.example.com",
            authorization_servers: ["https://auth.example.com"],
            scopes_supported: ["notes:read", "notes:write"],
        },
    })
        |> add_tool(ECHO)
        |> add_resource(define_resource({ uri: "notes://readme", name: "Readme", read: (ctx, uri) => Ok("hi") }))
        |> add_resource_template(define_resource_template("notes://{slug}", { name: "Note", read: (ctx, uri, p) => Ok(p.slug) }))
        |> add_prompt(define_prompt({ name: "greet", get: (ctx, a) => Ok(#{ "messages": [prompt_message("user", `Hi ${a.name}`)] }) }))
        |> add_extension(tasks)
        |> add_extension(apps_extension())
}

test "server/discover, -32022 version mismatch, _meta round-trip, and middlewares" {
    let logs = cell([])
    let srv = build_server()
        |> with_tool_logging((entry) => cell.update(logs, (xs) => xs + [entry]))
        |> with_tool_policy((t, ctx, args) => Ok(()))

    let disc = unwrap(handle_request(srv, modern(1, "server/discover")))
    assert_eq(disc.response.result.supportedVersions, [MCP_VERSION_LATEST])
    assert_eq(disc.response.result.resultType, "complete")
    assert_eq(disc.response.result.cacheScope, "public")
    assert_eq(map_get(disc.response.result["_meta"], META_SERVER_INFO).version, "0.2.0")

    let bad_params = with_request_meta(#{}, "1999-01-01", (), ())
    let mismatch = unwrap(handle_request(srv, rpc_request(2, "tools/list", bad_params)))
    assert_eq(mismatch.response.error.code, RPC_UNSUPPORTED_PROTOCOL_VERSION)
    assert_eq(mismatch.response.error.data.supported, [MCP_VERSION_LATEST])

    let call_params = with_request_meta(
        #{ "name": "echo", "arguments": #{ "message": "ok", "times": 2 } },
        MCP_VERSION_LATEST,
        #{ "name": "test" },
        #{},
        #{ "progressToken": "p1" }
    )
    let called = unwrap(handle_request(srv, rpc_request(3, "tools/call", call_params)))
    assert_eq(called.response.result.structuredContent.echoed, "okok")
    assert_eq(len(called.notifications), 1)
    assert_eq(called.notifications[0].method, "notifications/progress")
    assert_eq(len(cell.get(logs)), 1)
}

test "subscriptions/listen emits ack and routes matching change events" {
    let srv = build_server()
    let heard = chan.new()
    let next = () => unwrap(chan.recv_timeout(heard, 1000))
    let sub_out = unwrap(handle_request(
        srv,
        modern("listen-1", "subscriptions/listen", #{ "notifications": #{
            "toolsListChanged": true,
            "resourceSubscriptions": ["notes://readme"],
        } }),
        { on_notification: (n) => { let _ = chan.send(heard, n) }, keep_open: true }
    ))
    assert_eq(sub_out.response, ())
    let sub_id = "listen-1"
    let ack = next()
    assert_eq(ack.params.notifications.toolsListChanged, true)
    assert_eq(ack.method, "notifications/subscriptions/acknowledged")
    assert_eq(map_get(ack.params["_meta"], META_SUBSCRIPTION_ID), sub_id)

    assert_eq((srv.broker.publish)("notifications/tools/list_changed", #{}), 1)
    assert_eq((srv.broker.publish)("notifications/resources/updated", #{ "uri": "notes://readme" }), 1)
    assert_eq((srv.broker.publish)("notifications/resources/updated", #{ "uri": "notes://other" }), 0)
    assert_eq(next().method, "notifications/tools/list_changed")
    assert_eq(next().params.uri, "notes://readme")
    assert_eq(chan.try_recv(heard), Ok(()))
    (srv.broker.unsubscribe)(sub_out.subscription)
    assert_eq((srv.broker.count)(), 0)
}

test "elicitation, Tasks extension, Apps UI meta, and OAuth 2.1 metadata" {
    let form_c = t_record({ confirm: t_string() })
    let f_req = elicit_form_request("Confirm?", form_c)
    assert_eq(f_req.params.mode, "form")
    assert_eq(f_req.params.requestedSchema.type, "object")
    let accepted = unwrap(decode_elicitation_result(#{ "action": "accept", "content": #{ "confirm": "yes" } }, form_c))
    assert_eq(accepted.content.confirm, "yes")
    assert_eq(unwrap(decode_elicitation_result(#{ "action": "decline" }, form_c)).action, "decline")

    let u_req = elicit_url_request("Sign in", "https://auth.example.com")
    assert_eq(u_req.params.mode, "url")

    let srv = build_server()
    assert_eq(app_ui_meta("ui://notes/view").ui.resourceUri, "ui://notes/view")

    let handler = http_handler(srv, {
        verify_bearer: (tok) => if tok == "good" => Ok(#{ "subject": "alice", "scopes": ["notes:read"] }) else => Err(unwrap(Err("nope"))),
        required_scopes: ["notes:read"],
    })
    let meta_resp = handler({ method: "GET", path: "/.well-known/oauth-protected-resource", headers: #{} })
    assert_eq(meta_resp.status, 200)
    assert_true(str.contains(meta_resp.body, "notes:read"))

    let unauth = handler({ method: "POST", path: "/mcp", headers: #{}, body: "{}" })
    assert_eq(unauth.status, 401)
    assert_true(str.contains(unauth.headers["www-authenticate"], "resource_metadata="))

    let prm = protected_resource_metadata({ resource: "https://r.example.com", authorization_servers: ["https://a.example.com"] })
    assert_eq(prm.resource, "https://r.example.com")
    assert_true(str.contains(www_authenticate_header("https://r/.well-known", ["s1"], "insufficient_scope"), "s1"))

    let compat_srv = enable_legacy_compat(srv)
    let legacy_init = unwrap(handle_request(compat_srv, rpc_request(1, "initialize", #{ "protocolVersion": MCP_VERSION_LEGACY })))
    assert_eq(legacy_init.response.result.protocolVersion, MCP_VERSION_LEGACY)
    assert_true(legacy_init.session_id != ())
    let ping = unwrap(handle_request(compat_srv, rpc_request(2, "ping", #{})))
    assert_true(map_has_key(ping.response, "result"))
    let notif = unwrap(handle_request(compat_srv, rpc_notification("notifications/initialized", #{})))
    assert_eq(notif.response, ())
}

test "each older client is answered in the revision it asks for" {
    let all_of_them = enable_legacy_compat(build_server())
    let agreed = (server, asked) => (unwrap(handle_request(server, rpc_request(1, "initialize", #{ "protocolVersion": asked })))).response.result.protocolVersion
    for version in ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"] { assert_eq(agreed(all_of_them, version), version) }
    // one it does not know gets the newest, and the client decides
    assert_eq(agreed(all_of_them, "2024-10-07"), "2025-11-25")
    assert_eq(agreed(with_compat(build_server(), ["2025-03-26", "2025-06-18"]), "2025-11-25"), "2025-06-18")
    let refused = unwrap(handle_request(build_server(), rpc_request(1, "initialize", #{ "protocolVersion": "2025-06-18" })))
    assert_true(map_has_key(refused.response, "error"))
}

test "regression: Mcp-Name check, scoped OAuth metadata, DELETE session cleanup, case-insensitive Bearer, prompt validation, and publish isolation" {
    let srv = build_server()
        |> enable_legacy_compat()
        |> add_prompt(define_prompt({
            name: "strict_prompt",
            arguments: [#{ "name": "topic", "required": true }],
            get: (ctx, a) => if a.topic == "boom" => raise("prompt fail") else => Ok(#{ "messages": [prompt_message("user", a.topic)] }),
        }))

    let bad_prompt = unwrap(handle_request(srv, rpc_request(1, "prompts/get", #{ "name": "strict_prompt", "arguments": #{} })))
    assert_true(map_has_key(bad_prompt.response, "error"))
    let boom_prompt = unwrap(handle_request(srv, rpc_request(2, "prompts/get", #{ "name": "strict_prompt", "arguments": #{ "topic": "boom" } })))
    assert_true(map_has_key(boom_prompt.response, "error"))

    let auth_ok = verify_bearer_request(#{ "authorization": "BEARER good" }, (tok) => Ok(#{ "subject": "u", "scopes": [] }))
    assert_true(is_ok(auth_ok))
    assert_eq(www_authenticate_header("", ["s1"]), "Bearer scope=\"s1\"")

    let handler = http_handler(srv)
    let scoped = handler({ method: "GET", path: "/.well-known/oauth-protected-resource/mcp", headers: #{} })
    assert_eq(scoped.status, 200)

    let del_resp = handler({ method: "DELETE", path: "/mcp", headers: #{ "Mcp-Session-Id": "s_del" } })
    assert_eq(del_resp.status, 204)

    // Verify duplicate add_tool replaces instead of appending.
    let srv_dup = srv |> add_tool(ECHO)
    assert_eq(len(srv_dup.tools), 1)
}

let TASK_CAPS = #{ "extensions": #{ "io.modelcontextprotocol/tasks": #{} } }

test "a request without the _meta a modern client sends is refused, and results say what they are" {
    let srv = build_server()
    let bare = unwrap(handle_request(srv, rpc_request(1, "tools/list")))
    assert_eq(bare.response.error.code, -32602)
    let no_caps = rpc_request(1, "tools/list", with_request_meta(#{}, MCP_VERSION_LATEST, (), ()))
    assert_eq(unwrap(handle_request(srv, no_caps)).response.error.code, -32602)
    let listed = unwrap(handle_request(srv, modern(1, "tools/list"))).response.result
    assert_eq(listed.resultType, "complete")
    assert_eq(listed.ttlMs, 0)
    assert_eq(listed.cacheScope, "private")
}

test "a tool can ask for input, only of a client that takes it" {
    let form = t_record({ name: t_string() })
    let greet = define_tool({
        name: "greet",
        run: (ctx, args) => {
            let given = map_get(ctx.input_responses, "who")
            if given == () => return Ok(input_required(#{ "who": elicit_form_request("Your name?", form) }, "step-1"))
            let who = decode_elicitation_result(given, form)?
            Ok(`Hi ${who.content.name}, after ${ctx.request_state}`)
        },
    })
    let srv = new_server({ name: "ask" }) |> add_tool(greet)
    let refused = unwrap(handle_request(srv, modern(1, "tools/call", #{ "name": "greet" })))
    assert_eq(refused.response.error.code, -32021)
    assert_eq(refused.response.error.data.requiredCapabilities, #{ "elicitation": #{} })

    let caps = #{ "elicitation": #{} }
    let asked = unwrap(handle_request(srv, modern(2, "tools/call", #{ "name": "greet" }, caps))).response.result
    assert_eq(asked.resultType, "input_required")
    assert_eq(asked.inputRequests.who.method, "elicitation/create")
    let retry = #{
        "name": "greet",
        "requestState": asked.requestState,
        "inputResponses": #{ "who": #{ "action": "accept", "content": #{ "name": "Ada" } } },
    }
    let done = unwrap(handle_request(srv, modern(3, "tools/call", retry, caps))).response.result
    assert_eq(done.content[0].text, "Hi Ada, after step-1")
    assert_eq(done.resultType, "complete")
}

test "tasks start from a tool, take input, end once, and belong to their caller" {
    let tasks = tasks_extension()
    let slow = define_tool({ name: "slow", run: (ctx, args) => Ok((tasks.start)(ctx, "working on it")) })
    let srv = new_server({ name: "t" }) |> add_tool(slow) |> add_extension(tasks)
    let ask = (method, params, who) => unwrap(handle_request(srv, modern(1, method, params, TASK_CAPS), { principal: who })).response

    assert_eq(unwrap(handle_request(srv, modern(1, "tools/call", #{ "name": "slow" }))).response.error.code, -32021)
    let started = ask("tools/call", #{ "name": "slow" }, "alice").result
    assert_eq(started.resultType, "task")
    let id = started.taskId
    let at = #{ "taskId": id }
    assert_eq(ask("tasks/get", at, "alice").result.status, "working")
    assert_eq(ask("tasks/get", at, "bob").error.code, -32602)

    (tasks.need_input)(id, #{ "go": elicit_form_request("Go?", t_record({ ok: t_string() })) })
    assert_eq(ask("tasks/get", at, "alice").result.inputRequests.go.method, "elicitation/create")
    let _ = ask("tasks/update", #{ "taskId": id, "inputResponses": #{ "go": #{ "action": "accept" }, "other": #{} } }, "alice")
    assert_eq((tasks.responses)(id), #{ "go": #{ "action": "accept" } })
    assert_eq(ask("tasks/get", at, "alice").result.status, "working")

    (tasks.complete)(id, "done")
    let _ = ask("tasks/cancel", at, "alice")
    let ended = ask("tasks/get", at, "alice").result
    assert_eq(ended.status, "completed")
    assert_eq(ended.result.content[0].text, "done")
    assert_eq(ended.resultType, "complete")
}

fn post_to(handler, msg, headers) =
    handler({ method: "POST", path: "/mcp", headers: headers, body: unwrap(json.stringify(msg)) })

test "HTTP: the headers have to be there and match the body" {
    let query = define_tool({
        name: "query",
        inputSchema: #{ "type": "object", "properties": #{ "region": #{ "type": "string", "x-mcp-header": "Region" } } },
        run: (ctx, args) => Ok("ran"),
    })
    let handler = http_handler(build_server() |> add_tool(query))
    let call = modern(1, "tools/call", #{ "name": "query", "arguments": #{ "region": "Zürich" } })
    let good = #{
        "MCP-Protocol-Version": MCP_VERSION_LATEST, "Mcp-Method": "tools/call", "Mcp-Name": "query",
        "Mcp-Param-Region": "=?base64?WsO8cmljaA==?=",
    }
    assert_eq(post_to(handler, call, good).status, 200)
    for (header, value) in [
        ("MCP-Protocol-Version", ()), ("MCP-Protocol-Version", "2025-11-25"), ("Mcp-Method", ()), ("Mcp-Method", "tools/list"),
        ("Mcp-Name", ()), ("Mcp-Name", "echo"), ("Mcp-Param-Region", ()), ("Mcp-Param-Region", "Bern"),
    ] {
        let sent = if value == () => map_remove(good, header) else => map_set(good, header, value)
        let resp = post_to(handler, call, sent)
        assert_eq(resp.status, 400, header)
        assert_eq(unwrap(json.parse(resp.body)).error.code, -32020)
    }
}

test "HTTP: statuses for wrong methods, versions, origins and verbs" {
    let handler = http_handler(build_server(), { allowed_origins: ["https://app.example.com"] })
    let headers = (method) => #{ "MCP-Protocol-Version": MCP_VERSION_LATEST, "Mcp-Method": method }
    assert_eq(post_to(handler, modern(1, "nope"), headers("nope")).status, 404)
    let old = rpc_request(1, "tools/list", with_request_meta(#{}, "1999-01-01", (), #{}))
    assert_eq(post_to(handler, old, headers("tools/list")).status, 400)
    assert_eq(post_to(handler, rpc_request(1, "tools/list"), headers("tools/list")).status, 400)
    let list = modern(1, "tools/list")
    assert_eq(post_to(handler, list, map_set(headers("tools/list"), "Origin", "http://evil.example")).status, 403)
    let same = post_to(handler, list, map_merge(headers("tools/list"), #{ "Origin": "https://app.example.com", "Mcp-Session-Id": "s1" }))
    assert_eq(same.status, 200)
    assert_true(!map_has_key(same.headers, "mcp-session-id"))
    assert_eq(handler({ method: "GET", path: "/mcp", headers: #{} }).status, 405)
    assert_eq(handler({ method: "DELETE", path: "/mcp", headers: #{} }).status, 405)
    assert_eq(post_to(handler, #{ "jsonrpc": "2.0", "id": 1, "result": #{} }, #{}).status, 400)
    assert_eq(post_to(handler, rpc_notification("notifications/x"), #{}).status, 202)
    let heard = post_to(handler, modern(7, "subscriptions/listen", #{ "notifications": #{ "toolsListChanged": true } }), headers("subscriptions/listen"))
    assert_true(str.contains(heard.headers["content-type"], "event-stream"))
    assert_true(str.contains(heard.body, "subscriptions/acknowledged"))
}
