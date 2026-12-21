//! MCP 2026-07-28 client with memory, stdio, and fetch-backed HTTP transports + 2025-11-25 fallback.

use fetch { new_client, post, with_headers, with_body, send }
use lib.error { McpError, TransportError, AuthError, rpc_to_error }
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

fn parse_sse_body(body: String, expected_id, on_notification) -> Result<Any, McpError> = {
    let normalized = str.replace(body, "\r\n", "\n")
    let lines = str.split(normalized, "\n")
    let mut data_lines = []
    let matched_resp = cell(())
    let last_resp = cell(())
    let flush_event = (d_lines) => {
        if len(d_lines) == 0 => return Ok(())
        let payload = join(d_lines, "\n")
        if str.trim(payload) == "" => return Ok(())
        let parsed = parse_rpc_message(payload)?
        if map_has_key(parsed, "id") => {
            cell.set(last_resp, parsed)
            if map_get(parsed, "id") == expected_id => { cell.set(matched_resp, parsed) }
        } else if on_notification != () => {
            on_notification(parsed)
        }
        Ok(())
    }
    for line in lines {
        if str.trim(line) == "" => {
            let _ = flush_event(data_lines)?
            data_lines = []
        } else if str.starts_with(line, "data:") => {
            let raw = str.substring(line, 5, str.length(line))
            let val = if str.starts_with(raw, " ") => str.substring(raw, 1, str.length(raw)) else => raw
            data_lines = data_lines + [val]
        }
    }
    let _ = flush_event(data_lines)?
    Ok(if cell.get(matched_resp) != () => cell.get(matched_resp) else => cell.get(last_resp))
}

share fn connect_memory(server, opts = {}) = {
    let send_fn = (msg, hdrs, sid) => {
        let req_opts = {
            session_id: sid,
            on_notification: opts.on_notification,
            principal: opts.principal ?? "anonymous",
            scopes: opts.scopes ?? [],
        }
        match handle_request(server, msg, req_opts) {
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
                match proc.write_line(child, encode_rpc(msg)) {
                    Err(why) => return Err(TransportError(why)),
                    Ok(_) => {},
                }
                if !map_has_key(msg, "id") => return Ok(#{ "response": (), "session_id": sid })
                let expected_id = map_get(msg, "id")
                loop {
                    match proc.read_line(child) {
                        Err(why) => break Err(TransportError(why)),
                        Ok(line) => {
                            let trimmed = str.trim(line)
                            if trimmed != "" => {
                                let parsed = parse_rpc_message(trimmed)?
                                if map_has_key(parsed, "id") => {
                                    if map_get(parsed, "id") == expected_id => {
                                        break Ok(#{ "response": parsed, "session_id": sid })
                                    }
                                } else if opts.on_notification != () => {
                                    (opts.on_notification)(parsed)
                                }
                            }
                        },
                    }
                }
            }
            let close_fn = () => {
                let _ = proc.close_stdin(child)
                let _ = proc.wait(child)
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
        req_headers = map_set(req_headers, "accept", "application/json, text/event-stream")
        if sid != () => { req_headers = map_set(req_headers, HEADER_SESSION_ID, sid) }
        let req = post(url) |> with_headers(req_headers) |> with_body(encode_rpc(msg))
        match send(fclient, req) {
            Err(err) => Err(TransportError(show(err))),
            Ok(resp) => {
                let next_sid = map_get(resp.headers, HEADER_SESSION_ID) ?? sid
                let body_text = to_string(resp.body)
                if resp.status == 401 || resp.status == 403 => {
                    match parse_rpc_message(body_text) {
                        Ok(parsed) => return Ok(#{ "response": parsed, "session_id": next_sid }),
                        Err(_) => return Err(AuthError(resp.status, body_text)),
                    }
                }
                if resp.status >= 400 => {
                    match parse_rpc_message(body_text) {
                        Ok(parsed) => return Ok(#{ "response": parsed, "session_id": next_sid }),
                        Err(_) => return Err(TransportError(`HTTP ${resp.status}: ${body_text}`)),
                    }
                }
                if !map_has_key(msg, "id") || resp.status == 202 => {
                    return Ok(#{ "response": (), "session_id": next_sid })
                }
                let ct = str.to_lower(to_string(map_get(resp.headers, "content-type") ?? ""))
                if str.contains(ct, "text/event-stream") => {
                    let parsed = parse_sse_body(body_text, map_get(msg, "id"), opts.on_notification)?
                    return Ok(#{ "response": parsed, "session_id": next_sid })
                }
                let parsed = parse_rpc_message(body_text)?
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
