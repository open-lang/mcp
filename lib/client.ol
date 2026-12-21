//! MCP 2026-07-28 client with memory, stdio, and fetch-backed HTTP transports + 2025-11-25 fallback.

use fetch { new_client, post, with_headers, with_body, send }
use lib.error { McpError, TransportError, rpc_to_error }
use lib.protocol_meta {
    MCP_VERSION_LATEST, MCP_VERSION_LEGACY,
    HEADER_METHOD, HEADER_NAME, HEADER_SESSION_ID,
    with_request_meta,
}
use lib.jsonrpc { rpc_request, encode_rpc, parse_rpc_message }
use lib.server { handle_request }
use lib.compat { legacy_initialize_request, legacy_initialized_notification, is_legacy_fallback_error }

fn next_id(client) -> Int = {
    let n = cell.get(client.id_seq) + 1
    cell.set(client.id_seq, n)
    n
}

fn make_client_state(send_fn, close_fn, opts) = {
    send_fn,
    close_fn,
    id_seq: cell(0),
    version: cell(opts.protocol_version ?? MCP_VERSION_LATEST),
    session_id: cell(()),
    client_info: opts.client_info ?? #{ "name": "olang-mcp-client", "version": "0.1.0" },
    client_capabilities: opts.capabilities ?? #{},
}

share fn connect_memory(server, opts = {}) = {
    let send_fn = (msg, hdrs, sid) => {
        match handle_request(server, msg, { session_id: sid, on_notification: opts.on_notification }) {
            Ok(out) => Ok(#{ "response": out.response, "session_id": out.session_id }),
            Err(err) => Err(err),
        }
    }
    make_client_state(send_fn, () => (), opts)
}

share fn connect_stdio(argv: [String], opts = {}) = {
    let proc_res = proc.spawn(argv)
    match proc_res {
        Err(why) => Err(TransportError(why)),
        Ok(child) => {
            let send_fn = (msg, hdrs, sid) => {
                let _ = proc.write_line(child, encode_rpc(msg))
                if !map_has_key(msg, "id") => return Ok(#{ "response": (), "session_id": sid })
                match proc.read_line(child) {
                    Err(why) => Err(TransportError(why)),
                    Ok(line) => {
                        let parsed = parse_rpc_message(line)?
                        Ok(#{ "response": parsed, "session_id": sid })
                    },
                }
            }
            let close_fn = () => {
                let _ = proc.close_stdin(child)
            }
            Ok(make_client_state(send_fn, close_fn, opts))
        },
    }
}

share fn connect_http(url: String, opts = {}) = {
    let fclient = opts.http_client ?? new_client(opts.client_opts ?? {})
    let send_fn = (msg, hdrs, sid) => {
        let mut req_headers = hdrs
        req_headers = map_set(req_headers, "content-type", "application/json")
        if sid != () => { req_headers = map_set(req_headers, HEADER_SESSION_ID, sid) }
        let req = post(url) |> with_headers(req_headers) |> with_body(encode_rpc(msg))
        match send(fclient, req) {
            Err(err) => Err(TransportError(show(err))),
            Ok(resp) => {
                let next_sid = map_get(resp.headers, HEADER_SESSION_ID) ?? sid
                if !map_has_key(msg, "id") || resp.status == 202 => {
                    return Ok(#{ "response": (), "session_id": next_sid })
                }
                let parsed = parse_rpc_message(to_string(resp.body))?
                Ok(#{ "response": parsed, "session_id": next_sid })
            },
        }
    }
    make_client_state(send_fn, () => (), opts)
}

fn routing_headers(method: String, params: Map) -> Map = {
    let mut hdrs = map_set(#{}, HEADER_METHOD, method)
    let target_name = if method == "tools/call" || method == "prompts/get" => map_get(params, "name")
        else if method == "resources/read" => map_get(params, "uri")
        else => ()
    if target_name != () => { hdrs = map_set(hdrs, HEADER_NAME, to_string(target_name)) }
    hdrs
}

fn send_rpc(client, method: String, params = #{}) -> Result<Map, McpError> = {
    let id = next_id(client)
    let version = cell.get(client.version)
    let full_params = if version == MCP_VERSION_LATEST =>
        with_request_meta(params, version, client.client_info, client.client_capabilities)
    else => params
    let msg = rpc_request(id, method, full_params)
    let hdrs = routing_headers(method, params)
    let sid = cell.get(client.session_id)
    let raw = (client.send_fn)(msg, hdrs, sid)?
    if raw.session_id != () => { cell.set(client.session_id, raw.session_id) }
    let resp = raw.response
    if resp == () => return Ok(#{})
    if map_has_key(resp, "error") => return Err(rpc_to_error(map_get(resp, "error")))
    Ok(map_get(resp, "result") ?? #{})
}

share fn discover(client) -> Result<Map, McpError> = {
    let res = send_rpc(client, "server/discover", #{})
    match res {
        Ok(info) => Ok(info),
        Err(err) => {
            let rpc_err = match err {
                _ => #{ "code": match err { MethodNotFound(_) => -32601, UnsupportedProtocolVersion(_, _) => -32022, _ => -32603 } },
            }
            if !is_legacy_fallback_error(rpc_err) => return Err(err)
            // Fall back to MCP 2025-11-25 initialize handshake for legacy servers.
            let init_msg = legacy_initialize_request(next_id(client), client.client_info, client.client_capabilities)
            let raw = (client.send_fn)(init_msg, #{}, ())?
            if raw.session_id != () => { cell.set(client.session_id, raw.session_id) }
            let resp = raw.response
            if resp == () || map_has_key(resp, "error") => return Err(err)
            cell.set(client.version, MCP_VERSION_LEGACY)
            let _ = (client.send_fn)(legacy_initialized_notification(), #{}, cell.get(client.session_id))
            Ok(map_get(resp, "result") ?? #{})
        },
    }
}

share fn list_tools(client) -> Result<[Map], McpError> = {
    let res = send_rpc(client, "tools/list", #{})?
    Ok(map_get(res, "tools") ?? [])
}

share fn call_tool(client, name: String, args = #{}) -> Result<Map, McpError> =
    send_rpc(client, "tools/call", #{ "name": name, "arguments": args })

share fn list_resources(client) -> Result<[Map], McpError> = {
    let res = send_rpc(client, "resources/list", #{})?
    Ok(map_get(res, "resources") ?? [])
}

share fn list_resource_templates(client) -> Result<[Map], McpError> = {
    let res = send_rpc(client, "resources/templates/list", #{})?
    Ok(map_get(res, "resourceTemplates") ?? [])
}

share fn read_resource(client, uri: String) -> Result<Map, McpError> =
    send_rpc(client, "resources/read", #{ "uri": uri })

share fn list_prompts(client) -> Result<[Map], McpError> = {
    let res = send_rpc(client, "prompts/list", #{})?
    Ok(map_get(res, "prompts") ?? [])
}

share fn get_prompt(client, name: String, args = #{}) -> Result<Map, McpError> =
    send_rpc(client, "prompts/get", #{ "name": name, "arguments": args })

share fn listen(client, filter: Map) -> Result<Map, McpError> =
    send_rpc(client, "subscriptions/listen", filter)

share fn close_client(client) = (client.close_fn)()
