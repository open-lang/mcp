//! Stateless MCP 2026-07-28 core server dispatcher and tool middlewares.

use lib.error {
    McpError, MethodNotFound, InvalidParams, UnsupportedProtocolVersion, ToolNotFound,
    ProtocolError, RPC_INTERNAL_ERROR,
}
use lib.protocol_meta {
    MCP_VERSION_LATEST, MCP_VERSION_LEGACY,
    META_PROTOCOL_VERSION, META_CLIENT_CAPABILITIES, META_CLIENT_INFO,
    META_SERVER_INFO, META_LOG_LEVEL,
}
use lib.jsonrpc { deep_to_map, rpc_result, rpc_error, rpc_notification }
use lib.tool { tool_descriptor, invoke_tool }
use lib.resource { resource_descriptor, template_descriptor, read_resource_entry }
use lib.prompt { prompt_descriptor }
use lib.subscribe { new_broker, normalize_subscription_filter, subscription_ack }
use lib.extension { dispatch_extension }

share fn new_server(opts = {}) = {
    name: opts.name ?? "mcp-server",
    version: opts.version ?? "0.1.0",
    title: opts.title ?? (),
    instructions: opts.instructions ?? (),
    discover_cache: opts.discover_cache ?? #{ "ttlMs": 300000, "cacheScope": "public" },
    compat: opts.compat ?? [],
    oauth: opts.oauth ?? (),
    tools: [],
    resources: [],
    resource_templates: [],
    prompts: [],
    extensions: [],
    tool_middlewares: [],
    broker: opts.broker ?? new_broker(),
    sessions: cell(#{}),
    session_seq: cell(0),
}

fn upsert_by_key(items: [Any], key_fn, entry) -> [Any] = {
    let target_k = key_fn(entry)
    let mut replaced = false
    let mut out = []
    for item in items {
        if key_fn(item) == target_k => {
            out = out + [entry]
            replaced = true
        } else => {
            out = out + [item]
        }
    }
    if !replaced => { out = out + [entry] }
    out
}

share fn add_tool(server, tool) = { ...server, tools: upsert_by_key(server.tools, (t) => t.name, tool) }
share fn add_resource(server, res) = { ...server, resources: upsert_by_key(server.resources, (r) => r.uri, res) }
share fn add_resource_template(server, tmpl) = { ...server, resource_templates: upsert_by_key(server.resource_templates, (t) => t.uriTemplate, tmpl) }
share fn add_prompt(server, prompt) = { ...server, prompts: upsert_by_key(server.prompts, (p) => p.name, prompt) }
share fn add_extension(server, ext) = { ...server, extensions: server.extensions + [ext] }
share fn use_tool_middleware(server, mw) = { ...server, tool_middlewares: server.tool_middlewares + [mw] }
share fn with_compat(server, versions: [String]) = { ...server, compat: versions }

share fn server_info(server) -> Map = {
    let mut info = #{ "name": server.name, "version": server.version }
    if server.title != () => { info = map_set(info, "title", server.title) }
    info
}

share fn server_capabilities(server) -> Map = {
    let mut caps = #{}
    if len(server.tools) > 0 => { caps = map_set(caps, "tools", #{ "listChanged": true }) }
    if len(server.resources) > 0 || len(server.resource_templates) > 0 => {
        caps = map_set(caps, "resources", #{ "subscribe": true, "listChanged": true })
    }
    if len(server.prompts) > 0 => { caps = map_set(caps, "prompts", #{ "listChanged": true }) }
    if len(server.extensions) > 0 => {
        let mut exts = #{}
        for ext in server.extensions {
            exts = map_set(exts, ext.id, ext.capabilities)
        }
        caps = map_set(caps, "extensions", exts)
    }
    caps
}

fn supported_versions(server) -> [String] =
    [MCP_VERSION_LATEST] + (server.compat ?? [])

fn attach_server_meta(server, result: Map) -> Map = {
    let existing = map_get(result, "_meta") ?? #{}
    map_set(result, "_meta", map_set(existing, META_SERVER_INFO, server_info(server)))
}

fn find_tool(server, name: String) = {
    let hits = filter(server.tools, (t) => t.name == name)
    if len(hits) == 0 => () else => hits[0]
}

fn find_prompt(server, name: String) = {
    let hits = filter(server.prompts, (p) => p.name == name)
    if len(hits) == 0 => () else => hits[0]
}

fn build_context(params: Map, opts, req_meta: Map) -> Map = {
    let progress_tok = map_get(req_meta, "progressToken")
    let progress_sink = opts.on_notification ?? ((n) => ())
    let cancel_tok = opts.cancel ?? cancel.token()
    #{
        "protocol_version": map_get(req_meta, META_PROTOCOL_VERSION) ?? MCP_VERSION_LATEST,
        "client_capabilities": map_get(req_meta, META_CLIENT_CAPABILITIES) ?? #{},
        "client_info": map_get(req_meta, META_CLIENT_INFO),
        "log_level": map_get(req_meta, META_LOG_LEVEL) ?? "info",
        "meta": req_meta,
        "principal": opts.principal ?? "anonymous",
        "scopes": opts.scopes ?? [],
        "cancel": cancel_tok,
        "progress": (done, total = (), message = ()) => {
            if progress_tok != () => {
                let mut p_params = #{ "progressToken": progress_tok, "progress": done }
                if total != () => { p_params = map_set(p_params, "total", total) }
                if message != () => { p_params = map_set(p_params, "message", message) }
                progress_sink(rpc_notification("notifications/progress", p_params))
            }
        },
    }
}

share fn handle_discover(server) -> Map = {
    let mut out = #{
        "protocolVersions": supported_versions(server),
        "serverInfo": server_info(server),
        "capabilities": server_capabilities(server),
        "cache": server.discover_cache,
    }
    if server.instructions != () => { out = map_set(out, "instructions", server.instructions) }
    out
}

fn run_tool_with_middleware(server, tool, ctx, args) -> Result<Map, McpError> = {
    let mut next = (t, c, a) => invoke_tool(t, c, a)
    let mut i = len(server.tool_middlewares) - 1
    while i >= 0 {
        let mw = server.tool_middlewares[i]
        let cur_next = next
        next = (t, c, a) => mw(t, c, a, cur_next)
        i = i - 1
    }
    next(tool, ctx, args)
}

share fn with_tool_logging(server, hook) =
    use_tool_middleware(server, (t, ctx, args, next) => {
        let started = time.now_ms()
        let res = next(t, ctx, args)
        let elapsed = time.now_ms() - started
        let ok_flag = match res {
            Ok(out) => !(map_get(out, "isError") ?? false),
            Err(_) => false,
        }
        hook({ tool: t.name, ok: ok_flag, duration_ms: elapsed, principal: map_get(ctx, "principal") })
        res
    })

share fn with_tool_policy(server, guard_fn) =
    use_tool_middleware(server, (t, ctx, args, next) => {
        let check = guard_fn(t, ctx, args)
        match check {
            Ok(_) => next(t, ctx, args),
            Err(err) => Err(err),
        }
    })

share fn dispatch_core(server, method: String, params: Map, ctx, opts) -> Result<Map, McpError> = {
    if method == "server/discover" => Ok(handle_discover(server))
    else if method == "tools/list" => Ok(#{ "tools": map(server.tools, tool_descriptor) })
    else if method == "tools/call" => {
        let name = to_string(map_get(params, "name") ?? "")
        let found = find_tool(server, name)
        if found == () => return Err(ToolNotFound(name))
        let args = map_get(params, "arguments") ?? #{}
        run_tool_with_middleware(server, found, ctx, args)
    }
    else if method == "resources/list" => Ok(#{ "resources": map(server.resources, resource_descriptor) })
    else if method == "resources/templates/list" => Ok(#{ "resourceTemplates": map(server.resource_templates, template_descriptor) })
    else if method == "resources/read" => {
        let uri = to_string(map_get(params, "uri") ?? "")
        if uri == "" => return Err(InvalidParams("missing resource uri", ()))
        read_resource_entry(server.resources, server.resource_templates, ctx, uri)
    }
    else if method == "prompts/list" => Ok(#{ "prompts": map(server.prompts, prompt_descriptor) })
    else if method == "prompts/get" => {
        let name = to_string(map_get(params, "name") ?? "")
        let found = find_prompt(server, name)
        if found == () => return Err(InvalidParams(`unknown prompt '${name}'`, ()))
        let raw_args = map_get(params, "arguments") ?? #{}
        let args = if typeof(raw_args) == "Map" || typeof(raw_args) == "Object" || typeof(raw_args) == "JsonObject" =>
            deep_to_map(raw_args)
        else => #{}
        for arg_spec in found.arguments {
            let is_req = map_get(arg_spec, "required") ?? false
            let arg_name = to_string(map_get(arg_spec, "name") ?? "")
            if is_req && (!map_has_key(args, arg_name) || map_get(args, arg_name) == ()) => {
                return Err(InvalidParams(`missing required prompt argument '${arg_name}'`, ()))
            }
        }
        match attempt(() => (found.get)(ctx, args)) {
            Ok(inner) => inner,
            Err(raised) => Err(ProtocolError(RPC_INTERNAL_ERROR, to_string(raised))),
        }
    }
    else if method == "subscriptions/listen" => {
        let filter = normalize_subscription_filter(params)
        let long_lived_sink = opts.long_lived_sink ?? ((n) => ())
        let ack_sink = opts.on_notification ?? ((n) => ())
        let sub_id = (server.broker.subscribe)(filter, long_lived_sink, ack_sink)
        Ok(#{ "subscriptionId": sub_id, "filter": filter })
    }
    else => dispatch_extension(server.extensions, method, ctx, params)
}

share fn handle_request(server, msg: Map, opts = {}) -> Result<Map, McpError> = {
    let has_id = map_has_key(msg, "id")
    let req_id = map_get(msg, "id")
    let method = to_string(map_get(msg, "method") ?? "")
    let raw_params = map_get(msg, "params")
    let params = if raw_params != () && (typeof(raw_params) == "Map" || typeof(raw_params) == "Object" || typeof(raw_params) == "JsonObject") =>
        deep_to_map(raw_params)
    else => #{}
    let raw_meta = map_get(params, "_meta")
    let req_meta = if raw_meta != () && (typeof(raw_meta) == "Map" || typeof(raw_meta) == "Object" || typeof(raw_meta) == "JsonObject") =>
        deep_to_map(raw_meta)
    else => #{}
    let notifs = cell([])
    let emit = (n) => {
        cell.update(notifs, (xs) => xs + [n])
        if opts.on_notification != () => { (opts.on_notification)(n) }
    }
    let eff_opts = { ...opts, on_notification: emit, long_lived_sink: opts.on_notification }

    // Notifications require no JSON-RPC response.
    if !has_id => {
        if method == "notifications/cancelled" && opts.on_cancel != () => {
            (opts.on_cancel)(map_get(params, "requestId"), map_get(params, "reason"))
        }
        return Ok(#{ "response": (), "notifications": cell.get(notifs), "session_id": () })
    }

    // Legacy 2025-11-25 methods are handled when compat includes that version.
    let legacy_ok = contains(server.compat ?? [], MCP_VERSION_LEGACY)
    if method == "initialize" && legacy_ok => {
        let seq_n = cell.get(server.session_seq) + 1
        cell.set(server.session_seq, seq_n)
        let sid = `sess_${time.now_ms()}_${seq_n}`
        let legacy_res = #{
            "protocolVersion": MCP_VERSION_LEGACY,
            "capabilities": server_capabilities(server),
            "serverInfo": server_info(server),
        }
        cell.update(server.sessions, (m) => map_set(m, sid, true))
        return Ok(#{
            "response": rpc_result(req_id, legacy_res),
            "notifications": cell.get(notifs),
            "session_id": sid,
        })
    }
    if method == "ping" && legacy_ok => {
        return Ok(#{
            "response": rpc_result(req_id, #{}),
            "notifications": cell.get(notifs),
            "session_id": opts.session_id,
        })
    }
    if (method == "resources/subscribe" || method == "resources/unsubscribe") && legacy_ok => {
        return Ok(#{
            "response": rpc_result(req_id, #{}),
            "notifications": cell.get(notifs),
            "session_id": opts.session_id,
        })
    }

    // Enforce per-request protocol version on modern calls (except server/discover itself).
    if method != "server/discover" => {
        let requested_ver = map_get(req_meta, META_PROTOCOL_VERSION)
        if requested_ver != () && !contains(supported_versions(server), to_string(requested_ver)) => {
            let err = UnsupportedProtocolVersion(to_string(requested_ver), supported_versions(server))
            return Ok(#{
                "response": rpc_error(req_id, err),
                "notifications": cell.get(notifs),
                "session_id": (),
            })
        }
    }

    let ctx = build_context(params, eff_opts, req_meta)
    let outcome = dispatch_core(server, method, params, ctx, eff_opts)
    let response = match outcome {
        Ok(result) => rpc_result(req_id, attach_server_meta(server, result)),
        Err(err) => rpc_error(req_id, err),
    }
    Ok(#{
        "response": response,
        "notifications": cell.get(notifs),
        "session_id": opts.session_id,
    })
}
