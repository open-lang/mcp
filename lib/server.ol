//! The server: what it has, and what it answers to one message. It keeps nothing
//! between requests, so every transport calls the same `handle_request`.

use lib.error {
    McpError, MethodNotFound, InvalidParams, UnsupportedProtocolVersion, ToolNotFound,
    MissingClientCapability, ResourceNotFound, ProtocolError,
    RPC_INTERNAL_ERROR, RPC_LEGACY_RESOURCE_NOT_FOUND, format_mcp_error,
}
use lib.protocol_meta {
    MCP_VERSION_LATEST,
    META_PROTOCOL_VERSION, META_CLIENT_CAPABILITIES, META_CLIENT_INFO,
    META_SERVER_INFO, META_LOG_LEVEL, META_SUBSCRIPTION_ID,
}
use lib.jsonrpc { deep_to_map, rpc_result, rpc_error, rpc_notification }
use lib.tool { tool_descriptor, invoke_tool }
use lib.resource { resource_descriptor, template_descriptor, read_resource_entry }
use lib.prompt { prompt_descriptor }
use lib.subscribe { normalize_subscription_filter, subscription_ack }
use lib.extension { dispatch_extension, EXT_TASKS_ID }

share fn new_server(opts = {}) = {
    name: opts.name ?? "mcp-server",
    version: opts.version ?? "0.1.0",
    title: opts.title ?? (),
    instructions: opts.instructions ?? (),
    // How long a client may keep an answer, and whether other callers may share it.
    discover_cache: opts.discover_cache ?? #{ "ttlMs": 300000, "cacheScope": "public" },
    list_cache: opts.list_cache ?? #{ "ttlMs": 0, "cacheScope": "private" },
    compat: opts.compat ?? [],
    oauth: opts.oauth ?? (),
    tools: [],
    resources: [],
    resource_templates: [],
    prompts: [],
    extensions: [],
    tool_middlewares: [],
    // From `new_broker()`, for a server whose lists and resources change.
    broker: opts.broker ?? (),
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
    let changes = if server.broker != () => #{ "listChanged": true } else => #{}
    if len(server.tools) > 0 => { caps = map_set(caps, "tools", changes) }
    if len(server.resources) > 0 || len(server.resource_templates) > 0 => {
        caps = map_set(caps, "resources", if server.broker != () => map_set(changes, "subscribe", true) else => changes)
    }
    if len(server.prompts) > 0 => { caps = map_set(caps, "prompts", changes) }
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

let CACHEABLE = ["tools/list", "resources/list", "resources/templates/list", "resources/read", "prompts/list"]

// What every modern result carries besides its own fields.
fn finish_result(server, method: String, result: Map) -> Map = {
    let mut out = map_set(result, "_meta", map_set(map_get(result, "_meta") ?? #{}, META_SERVER_INFO, server_info(server)))
    if !map_has_key(out, "resultType") => { out = map_set(out, "resultType", "complete") }
    if contains(CACHEABLE, method) && out.resultType == "complete" => map_merge(server.list_cache, out) else => out
}

fn is_map(value) -> Bool = contains(["Map", "Object", "JsonObject"], typeof(value))

fn has_capability(caps: Map, needed: Map) -> Bool =
    len(filter(map_keys(needed), (k) => {
        let have = map_get(caps, k)
        !is_map(have) || !has_capability(have, map_get(needed, k))
    })) == 0

fn input_capability(request) -> Map = {
    let method = map_get(request, "method")
    if method == "elicitation/create" => {
        let mode = map_get(map_get(request, "params") ?? #{}, "mode") ?? "form"
        // A client that declares elicitation and names no mode has the form.
        if mode == "url" => #{ "elicitation": #{ "url": #{} } } else => #{ "elicitation": #{} }
    }
    else if method == "sampling/createMessage" => #{ "sampling": #{} }
    else => #{ "roots": #{} }
}

// A client gets a request for input or a task only when it said it can take one.
fn check_result_kind(result: Map, caps: Map) -> Result<Map, McpError> = {
    let kind = map_get(result, "resultType") ?? "complete"
    let mut needed = #{}
    if kind == "task" => { needed = #{ "extensions": map_set(#{}, EXT_TASKS_ID, #{}) } }
    if kind == "input_required" => {
        let requests = map_get(result, "inputRequests") ?? #{}
        for key in map_keys(requests) { needed = map_merge(needed, input_capability(map_get(requests, key))) }
    }
    if has_capability(caps, needed) => Ok(result) else => Err(MissingClientCapability(needed))
}

// A legacy client hears of no changes: this library sends them on
// `subscriptions/listen` only.
fn legacy_capabilities(server) -> Map = {
    let caps = server_capabilities(server)
    fold(map_keys(caps), #{}, (acc, k) => if k == "extensions" => acc else => map_set(acc, k, #{}))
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
        "log_level": map_get(req_meta, META_LOG_LEVEL),
        "meta": req_meta,
        "input_responses": map_get(params, "inputResponses") ?? #{},
        "request_state": map_get(params, "requestState"),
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
    let mut out = map_merge(server.discover_cache, #{
        "supportedVersions": supported_versions(server),
        "capabilities": server_capabilities(server),
    })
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

share fn dispatch_core(server, method: String, params: Map, ctx) -> Result<Map, McpError> = {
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
    else => dispatch_extension(server.extensions, method, ctx, params)
}

/// Whether the message is a request of an older revision that this server takes:
/// it has no protocol version in `_meta`, or one of those.
share fn is_legacy_request(server, msg: Map) -> Bool = {
    let older = server.compat ?? []
    if len(older) == 0 => return false
    let version = map_get(meta_of(params_of(msg)), META_PROTOCOL_VERSION)
    version == () || contains(older, version)
}

// The revision the client asked for when this server takes it. Otherwise the
// newest it takes, and the client decides whether to go on.
fn agreed_version(server, params: Map) -> String = {
    let asked = map_get(params, "protocolVersion")
    if contains(server.compat, asked) => asked else => last(sort(server.compat))
}

/// The `_meta` every modern request needs, checked before anything runs.
share fn check_request_meta(server, msg: Map) -> Result<(), McpError> = {
    let req_meta = meta_of(params_of(msg))
    let version = map_get(req_meta, META_PROTOCOL_VERSION)
    if version == () => Err(InvalidParams(`_meta is missing ${META_PROTOCOL_VERSION}`, ()))
    else if to_string(version) != MCP_VERSION_LATEST =>
        Err(UnsupportedProtocolVersion(to_string(version), supported_versions(server)))
    else if !is_map(map_get(req_meta, META_CLIENT_CAPABILITIES)) =>
        Err(InvalidParams(`_meta is missing ${META_CLIENT_CAPABILITIES}`, ()))
    else => Ok(())
}

fn params_of(msg: Map) -> Map = {
    let params = map_get(msg, "params")
    if is_map(params) => deep_to_map(params) else => #{}
}

fn meta_of(params: Map) -> Map = {
    let req_meta = map_get(params, "_meta")
    if is_map(req_meta) => req_meta else => #{}
}

fn legacy_result(server, method: String, params: Map, ctx) -> Result<Map, McpError> = {
    if method == "initialize" => {
        let out = #{
            "protocolVersion": agreed_version(server, params),
            "capabilities": legacy_capabilities(server),
            "serverInfo": server_info(server),
        }
        return Ok(if server.instructions != () => map_set(out, "instructions", server.instructions) else => out)
    }
    if method == "ping" => return Ok(#{})
    if method == "server/discover" => return Err(MethodNotFound(method))
    match dispatch_core(server, method, params, ctx) {
        Ok(result) => check_result_kind(result, #{}),
        Err(ResourceNotFound(uri)) => Err(ProtocolError(RPC_LEGACY_RESOURCE_NOT_FOUND, format_mcp_error(ResourceNotFound(uri)))),
        Err(err) => Err(err),
    }
}

// What the client asked to hear of, less what this server has nothing of.
fn honored_filter(server, asked: Map) -> Map = {
    if server.broker == () => return #{}
    let caps = server_capabilities(server)
    let owner = #{
        "toolsListChanged": "tools", "promptsListChanged": "prompts",
        "resourcesListChanged": "resources", "resourceSubscriptions": "resources",
    }
    fold(map_keys(normalize_subscription_filter(asked)), #{}, (acc, k) =>
        if map_has_key(caps, map_get(owner, k)) => map_set(acc, k, map_get(asked, k)) else => acc)
}

/// Answers one message with `{ response, notifications, session_id, subscription }`.
/// `response` is `()` for a notification and for a subscription that stays open.
///
/// Options: `on_notification` gets each notification as it is made, `cancel` is
/// the token a tool sees as `ctx.cancel`, `principal` and `scopes` say who asks,
/// and `keep_open` tells that the transport can deliver events after the answer.
share fn handle_request(server, msg: Map, opts = {}) -> Result<Map, McpError> = {
    let req_id = map_get(msg, "id")
    let method = to_string(map_get(msg, "method") ?? "")
    let params = params_of(msg)
    let req_meta = meta_of(params)
    let notifs = cell([])
    let emit = (n) => {
        cell.update(notifs, (xs) => xs + [n])
        if opts.on_notification != () => { (opts.on_notification)(n) }
    }
    let answer = (response, session_id = (), subscription = ()) =>
        Ok(#{ "response": response, "notifications": cell.get(notifs), "session_id": session_id, "subscription": subscription })

    if !map_has_key(msg, "id") => {
        if method == "notifications/cancelled" && opts.on_cancel != () => {
            (opts.on_cancel)(map_get(params, "requestId"), map_get(params, "reason"))
        }
        return answer(())
    }

    let ctx = build_context(params, { ...opts, on_notification: emit }, req_meta)
    if is_legacy_request(server, msg) => {
        let mut session_id = opts.session_id
        if method == "initialize" => {
            session_id = `sess_${crypto.random_hex(16)}`
        }
        return answer(match legacy_result(server, method, params, ctx) {
            Ok(result) => rpc_result(req_id, result),
            Err(err) => rpc_error(req_id, err),
        }, session_id)
    }

    match check_request_meta(server, msg) {
        Err(err) => return answer(rpc_error(req_id, err)),
        Ok(_) => {},
    }

    if method == "subscriptions/listen" => {
        let asked = map_get(params, "notifications")
        if !is_map(asked) => return answer(rpc_error(req_id, InvalidParams("params.notifications is missing", ())))
        let honored = honored_filter(server, asked)
        // The acknowledgement has to come before the first event.
        emit(subscription_ack(req_id, honored))
        if opts.keep_open ?? false => {
            let key = if len(map_keys(honored)) == 0 || opts.on_notification == () => ()
                else => (server.broker.subscribe)(req_id, honored, opts.on_notification)
            return answer((), (), key)
        }
        let closed = #{ "_meta": map_set(#{}, META_SUBSCRIPTION_ID, req_id) }
        return answer(rpc_result(req_id, finish_result(server, method, closed)))
    }

    let caps = map_get(req_meta, META_CLIENT_CAPABILITIES)
    let outcome = match dispatch_core(server, method, params, ctx) {
        Ok(result) => check_result_kind(deep_to_map(result), caps),
        Err(err) => Err(err),
    }
    answer(match outcome {
        Ok(result) => rpc_result(req_id, finish_result(server, method, result)),
        Err(err) => rpc_error(req_id, err),
    })
}
