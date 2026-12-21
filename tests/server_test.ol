use codec { t_string, t_int, t_record, t_default }
use index {
    tool, define_tool, define_resource, define_resource_template, define_prompt, prompt_message,
    new_server, add_tool, add_resource, add_resource_template, add_prompt, add_extension,
    with_tool_logging, with_tool_policy, handle_request,
    elicit_form_request, elicit_url_request, decode_elicitation_result,
    tasks_extension, apps_extension, app_ui_meta,
    protected_resource_metadata, www_authenticate_header, verify_bearer_request,
    http_handler, enable_legacy_compat,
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

fn build_server() = {
    let tasks = tasks_extension()
    new_server({
        name: "demo",
        version: "0.2.0",
        instructions: "Demo stateless MCP server",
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

    let disc = unwrap(handle_request(srv, rpc_request(1, "server/discover")))
    assert_eq(disc.response.result.protocolVersions, [MCP_VERSION_LATEST])
    assert_eq(disc.response.result.serverInfo.name, "demo")
    assert_eq(disc.response.result.cache.cacheScope, "public")
    assert_eq(map_get(disc.response.result["_meta"], META_SERVER_INFO).version, "0.2.0")

    let bad_params = with_request_meta(#{}, "1999-01-01", (), ())
    let mismatch = unwrap(handle_request(srv, rpc_request(2, "tools/list", bad_params)))
    assert_eq(mismatch.response.error.code, RPC_UNSUPPORTED_PROTOCOL_VERSION)
    assert_eq(mismatch.response.error.data.supportedVersions, [MCP_VERSION_LATEST])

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
    let seen = cell([])
    let sub_out = unwrap(handle_request(
        srv,
        rpc_request(1, "subscriptions/listen", #{
            "toolsListChanged": true,
            "resourceSubscriptions": ["notes://readme"],
        }),
        { on_notification: (n) => cell.update(seen, (xs) => xs + [n]) }
    ))
    let sub_id = sub_out.response.result.subscriptionId
    assert_eq(cell.get(seen)[0].method, "notifications/subscriptions/acknowledged")
    assert_eq(map_get(cell.get(seen)[0].params["_meta"], META_SUBSCRIPTION_ID), sub_id)

    assert_eq((srv.broker.publish)("notifications/tools/list_changed", #{}), 1)
    assert_eq((srv.broker.publish)("notifications/resources/updated", #{ "uri": "notes://readme" }), 1)
    assert_eq((srv.broker.publish)("notifications/resources/updated", #{ "uri": "notes://other" }), 0)
    assert_eq(len(cell.get(seen)), 3)
    (srv.broker.unsubscribe)(sub_id)
    assert_eq((srv.broker.count)(), 0)
}

test "elicitation, Tasks extension, Apps UI meta, and OAuth 2.1 metadata" {
    let form_c = t_record({ confirm: t_string() })
    let f_req = elicit_form_request(10, "Confirm?", form_c)
    assert_eq(f_req.params.mode, "form")
    assert_eq(f_req.params.requestedSchema.type, "object")
    let accepted = unwrap(decode_elicitation_result(#{ "action": "accept", "content": #{ "confirm": "yes" } }, form_c))
    assert_eq(accepted.content.confirm, "yes")
    assert_eq(unwrap(decode_elicitation_result(#{ "action": "decline" }, form_c)).action, "decline")

    let u_req = elicit_url_request(11, "Sign in", "https://auth.example.com", "el_1")
    assert_eq(u_req.params.mode, "url")

    let srv = build_server()
    let created = unwrap(handle_request(srv, rpc_request(1, "tasks/create", #{}), { principal: "alice" }))
    let tid = created.response.result.taskId
    assert_eq(created.response.result.status, "working")
    let forbidden = unwrap(handle_request(srv, rpc_request(2, "tasks/get", #{ "taskId": tid }), { principal: "bob" }))
    assert_true(map_has_key(forbidden.response, "error"))
    let cancelled = unwrap(handle_request(srv, rpc_request(3, "tasks/cancel", #{ "taskId": tid }), { principal: "alice" }))
    assert_eq(cancelled.response.result.status, "cancelled")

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

    let bad_name = handler({
        method: "POST",
        path: "/mcp",
        headers: #{ "Mcp-Method": "tools/call", "Mcp-Name": "other" },
        body: unwrap(json.stringify(rpc_request(1, "tools/call", #{ "name": "echo", "arguments": #{ "message": "hi" } }))),
    })
    assert_eq(bad_name.status, 400)

    cell.update(srv.sessions, (m) => map_set(m, "s_del", true))
    let del_resp = handler({ method: "DELETE", path: "/mcp", headers: #{ "Mcp-Session-Id": "s_del" } })
    assert_eq(del_resp.status, 204)
    assert_true(!map_has_key(cell.get(srv.sessions), "s_del"))

    // Verify duplicate add_tool replaces instead of appending.
    let srv_dup = srv |> add_tool(ECHO)
    assert_eq(len(srv_dup.tools), 1)
}
