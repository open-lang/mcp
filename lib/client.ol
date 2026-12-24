//! The client, over memory, a subprocess or HTTP. `discover` finds out which era
//! the server is of, and the other calls then speak that one.

use fetch { new_client, post, with_headers, with_body, send }
use lib.error {
    McpError, TransportError, HttpError, AuthError, HeaderMismatch, UnsupportedProtocolVersion, InvalidRequest, rpc_to_error,
}
use lib.protocol_meta {
    MCP_VERSION_LATEST, MCP_VERSION_LEGACY,
    HEADER_PROTOCOL_VERSION, HEADER_METHOD, HEADER_NAME, HEADER_SESSION_ID, META_SUBSCRIPTION_ID,
    with_request_meta, encode_header_value, routing_name, param_header_specs, param_header_value,
}
use lib.jsonrpc { rpc_request, encode_rpc, parse_rpc_message }
use lib.server { handle_request }
use lib.compat { legacy_initialize_request, legacy_initialized_notification, is_legacy_fallback_error }

fn next_id(client) -> Int = shared.swap(client.id_seq, (n) => n + 1)

fn make_client_state(send_fn, close_fn, opts, uses_headers = false) = {
    send_fn: send_fn,
    close_fn: close_fn,
    id_seq: shared.new(0),
    version: shared.new(opts.protocol_version ?? MCP_VERSION_LATEST),
    session_id: shared.new(()),
    uses_headers: uses_headers,
    // By tool name: the arguments its schema wants in headers. `()` until a list.
    param_specs: shared.new(()),
    client_info: opts.client_info ?? #{ "name": "olang-mcp-client", "version": "0.1.1" },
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

fn is_ack(msg) -> Bool = map_get(msg, "method") == "notifications/subscriptions/acknowledged"

share fn connect_memory(server, opts = {}) = {
    let send_fn = (msg, hdrs, sid) => {
        let req_opts = {
            session_id: sid,
            on_notification: opts.on_notification,
            principal: opts.principal ?? "anonymous",
            scopes: opts.scopes ?? [],
            keep_open: true,
        }
        match handle_request(server, msg, req_opts) {
            Ok(out) => {
                let acks = filter(out.notifications, is_ack)
                Ok(#{ "response": out.response, "session_id": out.session_id, "ack": if len(acks) > 0 => acks[0] else => () })
            },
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
                                } else => {
                                    if opts.on_notification != () => { (opts.on_notification)(parsed) }
                                    // A subscription that stays open has no other answer.
                                    if is_ack(parsed) && map_get(map_get(parsed.params, "_meta") ?? #{}, META_SUBSCRIPTION_ID) == expected_id => {
                                        break Ok(#{ "response": (), "session_id": sid, "ack": parsed })
                                    }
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
                        Err(_) => return Err(HttpError(resp.status, body_text)),
                    }
                }
                if !map_has_key(msg, "id") || resp.status == 202 => {
                    return Ok(#{ "response": (), "session_id": next_sid })
                }
                let ct = str.to_lower(to_string(map_get(resp.headers, "content-type") ?? ""))
                if str.contains(ct, "text/event-stream") => {
                    let ack = cell(())
                    let parsed = parse_sse_body(body_text, map_get(msg, "id"), (n) => {
                        if is_ack(n) => { cell.set(ack, n) }
                        if opts.on_notification != () => { (opts.on_notification)(n) }
                    })?
                    return Ok(#{ "response": parsed, "session_id": next_sid, "ack": cell.get(ack) })
                }
                let parsed = parse_rpc_message(body_text)?
                Ok(#{ "response": parsed, "session_id": next_sid })
            },
        }
    }
    make_client_state(send_fn, () => (), opts, true)
}

fn request_headers(client, method: String, params: Map) -> Map = {
    let mut hdrs = map_set(map_set(#{}, HEADER_METHOD, method), HEADER_PROTOCOL_VERSION, shared.get(client.version))
    let name = routing_name(method, params)
    if name != () => { hdrs = map_set(hdrs, HEADER_NAME, encode_header_value(name)) }
    if method == "tools/call" => {
        for spec in map_get(shared.get(client.param_specs) ?? #{}, name ?? "") ?? [] {
            let value = param_header_value(spec, map_get(params, "arguments") ?? #{})
            if value != () => { hdrs = map_set(hdrs, spec.header, encode_header_value(value)) }
        }
    }
    hdrs
}

fn exchange(client, method: String, params: Map) -> Result<Map, McpError> = {
    let id = next_id(client)
    let version = shared.get(client.version)
    let full_params = if version == MCP_VERSION_LATEST =>
        with_request_meta(params, version, client.client_info, client.client_capabilities)
    else => params
    let raw = (client.send_fn)(rpc_request(id, method, full_params), request_headers(client, method, params), shared.get(client.session_id))?
    if raw.session_id != () => { shared.set(client.session_id, raw.session_id) }
    let resp = raw.response
    if resp != () && map_has_key(resp, "error") => return Err(rpc_to_error(map_get(resp, "error")))
    Ok(raw)
}

/// Any request, for the methods that have no function of their own here.
share fn send_rpc(client, method: String, params = #{}) -> Result<Map, McpError> = {
    let resp = (exchange(client, method, params)?).response
    if resp == () => Ok(#{}) else => Ok(map_get(resp, "result") ?? #{})
}

fn initialize_legacy(client) -> Result<Map, McpError> = {
    let init_msg = legacy_initialize_request(next_id(client), client.client_info, client.client_capabilities)
    let raw = (client.send_fn)(init_msg, #{}, ())?
    let resp = raw.response
    if resp == () => return Err(InvalidRequest("the server did not answer initialize"))
    if map_has_key(resp, "error") => return Err(rpc_to_error(map_get(resp, "error")))
    let info = map_get(resp, "result") ?? #{}
    let version = to_string(map_get(info, "protocolVersion") ?? "")
    if version != MCP_VERSION_LEGACY => return Err(UnsupportedProtocolVersion(version, [MCP_VERSION_LATEST, MCP_VERSION_LEGACY]))
    if raw.session_id != () => { shared.set(client.session_id, raw.session_id) }
    shared.set(client.version, MCP_VERSION_LEGACY)
    let version_header = map_set(#{}, HEADER_PROTOCOL_VERSION, MCP_VERSION_LEGACY)
    let _ = (client.send_fn)(legacy_initialized_notification(), version_header, shared.get(client.session_id))
    Ok(info)
}

/// What the server is and can do. `server_info_of` reads its name from the
/// answer of either era. Call it first: it chooses the era.
share fn discover(client) -> Result<Map, McpError> =
    match send_rpc(client, "server/discover", #{}) {
        Ok(info) => {
            let versions = map_get(info, "supportedVersions") ?? [MCP_VERSION_LATEST]
            if contains(versions, MCP_VERSION_LATEST) => Ok(info)
            else if contains(versions, MCP_VERSION_LEGACY) => initialize_legacy(client)
            else => Err(UnsupportedProtocolVersion(MCP_VERSION_LATEST, versions))
        },
        Err(err) => if is_legacy_fallback_error(err) => initialize_legacy(client) else => Err(err),
    }

let MAX_PAGES = 1000

fn list_all(client, method: String, key: String) -> Result<[Map], McpError> = {
    let mut items = []
    let mut params = #{}
    for _page in range(0, MAX_PAGES) {
        let res = send_rpc(client, method, params)?
        items = items + (map_get(res, key) ?? [])
        let cursor = map_get(res, "nextCursor")
        if cursor == () => return Ok(items)
        params = #{ "cursor": cursor }
    }
    Err(InvalidRequest(`${method} has more than ${MAX_PAGES} pages`))
}

/// Every page of the tools. Over HTTP it leaves out a tool whose
/// `x-mcp-header` breaks the rules, as the spec asks.
share fn list_tools(client) -> Result<[Map], McpError> = {
    let tools = list_all(client, "tools/list", "tools")?
    if !client.uses_headers => return Ok(tools)
    let mut specs = #{}
    let mut usable = []
    for t in tools {
        match param_header_specs(map_get(t, "inputSchema") ?? #{}) {
            Ok(found) => {
                specs = map_set(specs, to_string(map_get(t, "name")), found)
                usable = usable + [t]
            },
            Err(_) => {},
        }
    }
    shared.set(client.param_specs, specs)
    Ok(usable)
}

/// `more` goes in the request beside the arguments: `inputResponses` and
/// `requestState` for the second try after an `input_required` result.
share fn call_tool(client, name: String, args = #{}, more = #{}) -> Result<Map, McpError> = {
    let params = map_merge(more, #{ "name": name, "arguments": args })
    match send_rpc(client, "tools/call", params) {
        // The schema may want arguments in headers that this client has not seen.
        Err(HeaderMismatch(why)) => if client.uses_headers => {
            let _ = list_tools(client)?
            send_rpc(client, "tools/call", params)
        } else => Err(HeaderMismatch(why)),
        other => other,
    }
}

share fn get_task(client, task_id: String) -> Result<Map, McpError> =
    send_rpc(client, "tasks/get", #{ "taskId": task_id })

share fn update_task(client, task_id: String, input_responses: Map) -> Result<Map, McpError> =
    send_rpc(client, "tasks/update", #{ "taskId": task_id, "inputResponses": input_responses })

share fn cancel_task(client, task_id: String) -> Result<Map, McpError> =
    send_rpc(client, "tasks/cancel", #{ "taskId": task_id })

share fn list_resources(client) -> Result<[Map], McpError> =
    list_all(client, "resources/list", "resources")

share fn list_resource_templates(client) -> Result<[Map], McpError> =
    list_all(client, "resources/templates/list", "resourceTemplates")

share fn read_resource(client, uri: String) -> Result<Map, McpError> =
    send_rpc(client, "resources/read", #{ "uri": uri })

share fn list_prompts(client) -> Result<[Map], McpError> =
    list_all(client, "prompts/list", "prompts")

share fn get_prompt(client, name: String, args = #{}) -> Result<Map, McpError> =
    send_rpc(client, "prompts/get", #{ "name": name, "arguments": args })

/// Asks for change notifications and answers `{ subscriptionId, notifications }`:
/// what the server agreed to send. They reach `on_notification`. A stdio client
/// reads them while it waits for a later answer; over HTTP this client reads a
/// response when it is whole, so it hears what came before the stream closed.
share fn listen(client, filter: Map) -> Result<Map, McpError> = {
    let raw = exchange(client, "subscriptions/listen", #{ "notifications": filter })?
    let ack = map_get(raw, "ack")
    if ack == () => return Err(InvalidRequest("the server did not acknowledge the subscription"))
    let params = map_get(ack, "params") ?? #{}
    Ok(#{
        "subscriptionId": map_get(map_get(params, "_meta") ?? #{}, META_SUBSCRIPTION_ID),
        "notifications": map_get(params, "notifications") ?? #{},
    })
}

share fn close_client(client) = (client.close_fn)()
