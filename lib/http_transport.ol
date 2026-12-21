//! Stateless Streamable HTTP transport for MCP 2026-07-28 (+ optional 2025-11-25 session header).

use lib.error { InvalidRequest, AuthError }
use lib.protocol_meta { HEADER_METHOD, HEADER_NAME, HEADER_SESSION_ID }
use lib.jsonrpc { parse_rpc_message, rpc_error, encode_rpc }
use lib.auth { protected_resource_metadata, www_authenticate_header, verify_bearer_request }
use lib.server { handle_request }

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

share fn http_handler(server, opts = {}) = {
    let mcp_path = opts.path ?? "/mcp"
    let oauth_cfg = opts.oauth ?? server.oauth
    let verifier = opts.verify_bearer ?? ()
    let required_scopes = opts.required_scopes ?? []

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

        if method == "DELETE" && req_path == mcp_path => {
            let sid = map_get(headers, HEADER_SESSION_ID)
            if sid != () => {
                cell.update(server.sessions, (m) => {
                    let mut next = #{}
                    for k in map_keys(m) {
                        if k != sid => { next = map_set(next, k, map_get(m, k)) }
                    }
                    next
                })
            }
            return http.response(204, "")
        }

        if method != "POST" || req_path != mcp_path => {
            return http.response(404, "not found")
        }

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
            Err(err) => return http.response_with_headers(400, encode_rpc(rpc_error((), err)), #{ "content-type": "application/json" }),
        }

        // Validate optional routing header consistency when Mcp-Method / Mcp-Name are supplied.
        let hdr_method = map_get(headers, HEADER_METHOD)
        let rpc_method = to_string(map_get(msg, "method") ?? "")
        if hdr_method != () && hdr_method != rpc_method => {
            let err = InvalidRequest(`Mcp-Method header '${hdr_method}' does not match body method '${rpc_method}'`)
            return http.response_with_headers(400, encode_rpc(rpc_error(map_get(msg, "id"), err)), #{ "content-type": "application/json" })
        }
        let hdr_name = map_get(headers, HEADER_NAME)
        if hdr_name != () => {
            let msg_params = map_get(msg, "params") ?? #{}
            let expected_name = if rpc_method == "tools/call" || rpc_method == "prompts/get" => map_get(msg_params, "name")
                else if rpc_method == "resources/read" => map_get(msg_params, "uri")
                else => ()
            if expected_name != () && hdr_name != to_string(expected_name) => {
                let err = InvalidRequest(`Mcp-Name header '${hdr_name}' does not match body target '${expected_name}'`)
                return http.response_with_headers(400, encode_rpc(rpc_error(map_get(msg, "id"), err)), #{ "content-type": "application/json" })
            }
        }

        let sid_in = map_get(headers, HEADER_SESSION_ID)
        let outcome = match handle_request(server, msg, { principal, scopes, session_id: sid_in }) {
            Ok(out) => out,
            Err(err) => return http.response_with_headers(500, encode_rpc(rpc_error(map_get(msg, "id"), err)), #{ "content-type": "application/json" }),
        }

        if outcome.response == () && len(outcome.notifications) == 0 => {
            return http.response(202, "")
        }

        let mut resp_headers = #{}
        if outcome.session_id != () => { resp_headers = map_set(resp_headers, HEADER_SESSION_ID, outcome.session_id) }
        if len(outcome.notifications) > 0 => {
            resp_headers = map_set(resp_headers, "content-type", "text/event-stream")
            http.response_with_headers(200, format_sse_events(outcome.notifications, outcome.response), resp_headers)
        } else => {
            resp_headers = map_set(resp_headers, "content-type", "application/json")
            http.response_with_headers(200, encode_rpc(outcome.response), resp_headers)
        }
    }
}

share fn serve_http(server, opts = {}) = {
    let port = opts.port ?? 8080
    let handler = http_handler(server, opts)
    http.serve(port, handler)
}
