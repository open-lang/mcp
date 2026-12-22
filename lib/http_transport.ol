//! The Streamable HTTP transport. `http.serve` sends a response when it is whole,
//! so progress arrives with the answer, and a `subscriptions/listen` stream is
//! acknowledged and closed at once.

use lib.error {
    McpError, InvalidRequest, AuthError, HeaderMismatch,
    RPC_METHOD_NOT_FOUND, RPC_HEADER_MISMATCH, RPC_MISSING_CLIENT_CAPABILITY, RPC_UNSUPPORTED_PROTOCOL_VERSION,
}
use lib.protocol_meta {
    HEADER_PROTOCOL_VERSION, HEADER_METHOD, HEADER_NAME, HEADER_SESSION_ID, META_PROTOCOL_VERSION,
    decode_header_value, routing_name, param_header_specs, param_header_value,
}
use lib.jsonrpc { parse_rpc_message, rpc_error, encode_rpc }
use lib.auth { protected_resource_metadata, www_authenticate_header, verify_bearer_request }
use lib.server { handle_request, is_legacy_request, check_request_meta }

fn lower_headers(headers) -> Map = {
    let mut out = #{}
    for k in map_keys(headers ?? #{}) {
        out = map_set(out, str.to_lower(k), to_string(map_get(headers, k)))
    }
    out
}

fn format_sse_events(notifications: [Map], final_response) -> String = {
    let nl = "\n"
    let mut chunks = map(notifications, (n) => "event: message" + nl + "data: " + encode_rpc(n) + nl + nl)
    if final_response != () => {
        chunks = chunks + ["event: message" + nl + "data: " + encode_rpc(final_response) + nl + nl]
    }
    join(chunks, "")
}

fn json_response(status: Int, value) =
    http.response_with_headers(status, encode_rpc(value), #{ "content-type": "application/json" })

fn mismatch(detail: String) = Err(HeaderMismatch(detail))

fn same_value(kind, sent: String, wanted: String) -> Bool =
    sent == wanted || (kind == "integer" && is_ok(str.parse_float(sent)) && str.parse_float(sent) == str.parse_float(wanted))

// A proxy may route on the headers and the server acts on the body, so the two
// have to say the same.
fn check_headers(server, headers: Map, msg: Map) -> Result<(), McpError> = {
    let method = to_string(map_get(msg, "method"))
    let params = map_get(msg, "params") ?? #{}
    let version = map_get(map_get(params, "_meta") ?? #{}, META_PROTOCOL_VERSION)
    let sent_version = map_get(headers, HEADER_PROTOCOL_VERSION)
    if sent_version == () => return mismatch("MCP-Protocol-Version is missing")
    if version != () && sent_version != version => return mismatch(`MCP-Protocol-Version is ${sent_version} and the body has ${version}`)
    let sent_method = map_get(headers, HEADER_METHOD)
    if sent_method != method => return mismatch(`Mcp-Method is ${sent_method ?? "missing"} and the body has ${method}`)

    let mut wanted = []
    let name = routing_name(method, params)
    if name != () => { wanted = [(HEADER_NAME, "string", name)] }
    if method == "tools/call" => {
        for tool in filter(server.tools, (t) => t.name == name) {
            for spec in unwrap_or(param_header_specs(tool.inputSchema), []) {
                wanted = wanted + [(spec.header, spec.kind, param_header_value(spec, map_get(params, "arguments") ?? #{}))]
            }
        }
    }
    for (header, kind, value) in wanted {
        let raw = map_get(headers, header)
        if raw == () && value != () => return mismatch(`${header} is missing`)
        if raw != () => match decode_header_value(raw) {
            Err(why) => return mismatch(`${header}: ${why}`),
            Ok(sent) => if value == () || !same_value(kind, sent, value) => return mismatch(`${header} is ${sent} and the body has ${value ?? "no value"}`),
        }
    }
    Ok(())
}

fn error_status(response) -> Int = {
    let code = map_get(map_get(response, "error") ?? #{}, "code")
    if code == RPC_METHOD_NOT_FOUND => 404
    else if contains([RPC_HEADER_MISMATCH, RPC_MISSING_CLIENT_CAPABILITY, RPC_UNSUPPORTED_PROTOCOL_VERSION], code) => 400
    else => 200
}

/// The handler for `http.serve`. Options: `path`, `verify_bearer`,
/// `required_scopes`, `oauth`, and `allowed_origins`, the web pages that may
/// call this server. A browser names the page it is on; other clients do not.
share fn http_handler(server, opts = {}) = {
    let mcp_path = opts.path ?? "/mcp"
    let oauth_cfg = opts.oauth ?? server.oauth
    let verifier = opts.verify_bearer ?? ()
    let required_scopes = opts.required_scopes ?? []
    let allowed_origins = opts.allowed_origins ?? []
    let legacy_on = len(server.compat ?? []) > 0

    (req) => {
        let method = str.to_upper(req.method ?? "GET")
        let req_path = req.path ?? mcp_path
        let headers = lower_headers(req.headers ?? #{})

        let scoped_meta_path = `/.well-known/oauth-protected-resource${mcp_path}`
        if method == "GET" && (req_path == "/.well-known/oauth-protected-resource" || req_path == scoped_meta_path) && oauth_cfg != () => {
            return http.response_with_headers(
                200,
                unwrap(json.stringify(protected_resource_metadata(oauth_cfg))),
                #{ "content-type": "application/json" }
            )
        }

        if req_path != mcp_path => return http.response(404, "not found")
        let origin = map_get(headers, "origin")
        if origin != () && !contains(allowed_origins, origin) => return http.response(403, "this origin is not allowed")
        // A legacy client ends its session this way. Nothing is kept for one.
        if method == "DELETE" && legacy_on => return http.response(204, "")
        if method != "POST" => return http.response_with_headers(405, "method not allowed", #{ "allow": "POST" })

        let mut principal = "anonymous"
        let mut scopes = []
        if verifier != () => {
            match verify_bearer_request(headers, verifier, required_scopes) {
                Ok(info) => {
                    principal = to_string(map_get(info, "subject") ?? "authenticated")
                    scopes = map_get(info, "scopes") ?? []
                },
                Err(AuthError(status, detail)) => {
                    let meta_url = if oauth_cfg != () => {
                        let base = if str.ends_with(oauth_cfg.resource, "/") =>
                            str.substring(oauth_cfg.resource, 0, str.length(oauth_cfg.resource) - 1)
                        else => oauth_cfg.resource
                        `${base}/.well-known/oauth-protected-resource`
                    } else => ""
                    let hdrs = #{
                        "content-type": "application/json",
                        "www-authenticate": www_authenticate_header(meta_url, required_scopes, if status == 403 => "insufficient_scope" else => "invalid_token"),
                    }
                    return http.response_with_headers(status, unwrap(json.stringify(#{ "error": detail })), hdrs)
                },
                Err(_) => return http.response(401, "unauthorized"),
            }
        }

        let msg = match parse_rpc_message(to_string(req.body ?? "")) {
            Ok(parsed) => parsed,
            Err(err) => return json_response(400, rpc_error((), err)),
        }
        if !map_has_key(msg, "method") => return json_response(400, rpc_error((), InvalidRequest("the body has to be a request or a notification")))
        let req_id = map_get(msg, "id")
        let legacy = is_legacy_request(server, msg)
        if req_id != () && !legacy => {
            match check_request_meta(server, msg) {
                Err(err) => return json_response(400, rpc_error(req_id, err)),
                Ok(_) => {},
            }
            match check_headers(server, headers, msg) {
                Err(err) => return json_response(400, rpc_error(req_id, err)),
                Ok(_) => {},
            }
        }

        let session_id = if legacy => map_get(headers, HEADER_SESSION_ID) else => ()
        let outcome = match handle_request(server, msg, { principal: principal, scopes: scopes, session_id: session_id }) {
            Ok(out) => out,
            Err(err) => return json_response(500, rpc_error(req_id, err)),
        }
        if outcome.response == () => return http.response(202, "")

        let mut resp_headers = #{ "content-type": "application/json" }
        if legacy && outcome.session_id != () => { resp_headers = map_set(resp_headers, HEADER_SESSION_ID, outcome.session_id) }
        if len(outcome.notifications) > 0 => {
            resp_headers = map_merge(resp_headers, #{ "content-type": "text/event-stream", "x-accel-buffering": "no" })
            return http.response_with_headers(200, format_sse_events(outcome.notifications, outcome.response), resp_headers)
        }
        let status = if legacy => 200 else => error_status(outcome.response)
        http.response_with_headers(status, encode_rpc(outcome.response), resp_headers)
    }
}

/// Serves on `opts.port`, on this machine only unless `opts.serve` has a `bind`.
/// `opts.serve` goes to `http.serve` as it is.
share fn serve_http(server, opts = {}) = {
    let port = opts.port ?? 8080
    let handler = http_handler(server, opts)
    http.serve(port, handler, opts.serve ?? {})
}
