//! Closed McpError enum and JSON-RPC 2.0 / MCP 2026-07-28 error code mapping.

share let RPC_PARSE_ERROR = -32700
share let RPC_INVALID_REQUEST = -32600
share let RPC_METHOD_NOT_FOUND = -32601
share let RPC_INVALID_PARAMS = -32602
share let RPC_INTERNAL_ERROR = -32603
share let RPC_UNSUPPORTED_PROTOCOL_VERSION = -32022

share type McpError = enum {
    ParseError(String),
    InvalidRequest(String),
    MethodNotFound(String),
    InvalidParams(String, Any),
    UnsupportedProtocolVersion(String, [String]),
    ToolNotFound(String),
    ResourceNotFound(String),
    ToolFailed(String),
    Cancelled(Any),
    TransportError(String),
    AuthError(Int, String),
    ProtocolError(Int, String),
}

share fn format_mcp_error(error: McpError) -> String = match error {
    ParseError(detail) => `parse error: ${detail}`,
    InvalidRequest(detail) => `invalid request: ${detail}`,
    MethodNotFound(method) => `method not found: ${method}`,
    InvalidParams(detail, _) => `invalid params: ${detail}`,
    UnsupportedProtocolVersion(got_v, supported) =>
        `unsupported protocol version '${got_v}' (supported: ${join(supported, ", ")})`,
    ToolNotFound(name) => `tool not found: ${name}`,
    ResourceNotFound(uri) => `resource not found: ${uri}`,
    ToolFailed(detail) => `tool failed: ${detail}`,
    Cancelled(reason) => `cancelled: ${show(reason)}`,
    TransportError(detail) => `transport error: ${detail}`,
    AuthError(status, detail) => `auth error (${status}): ${detail}`,
    ProtocolError(code, detail) => `protocol error ${code}: ${detail}`,
}

share fn error_to_rpc(error: McpError) -> Map = match error {
    ParseError(detail) => #{ "code": RPC_PARSE_ERROR, "message": detail },
    InvalidRequest(detail) => #{ "code": RPC_INVALID_REQUEST, "message": detail },
    MethodNotFound(method) => #{ "code": RPC_METHOD_NOT_FOUND, "message": `Method not found: ${method}` },
    InvalidParams(detail, data) => {
        let base = #{ "code": RPC_INVALID_PARAMS, "message": detail }
        if data == () => base else => map_set(base, "data", data)
    },
    UnsupportedProtocolVersion(got_v, supported) => #{
        "code": RPC_UNSUPPORTED_PROTOCOL_VERSION,
        "message": `Unsupported protocol version: ${got_v}`,
        "data": #{ "supportedVersions": supported, "requestedVersion": got_v },
    },
    ToolNotFound(name) => #{ "code": RPC_INVALID_PARAMS, "message": `Unknown tool: ${name}` },
    // MCP 2026-07-28 uses standard -32602 for missing resources (replacing -32002).
    ResourceNotFound(uri) => #{ "code": RPC_INVALID_PARAMS, "message": `Resource not found: ${uri}`, "data": #{ "uri": uri } },
    ToolFailed(detail) => #{ "code": RPC_INTERNAL_ERROR, "message": detail },
    Cancelled(reason) => #{ "code": RPC_INTERNAL_ERROR, "message": "Request cancelled", "data": #{ "reason": reason } },
    TransportError(detail) => #{ "code": RPC_INTERNAL_ERROR, "message": detail },
    AuthError(status, detail) => #{ "code": RPC_INTERNAL_ERROR, "message": detail, "data": #{ "status": status } },
    ProtocolError(code, detail) => #{ "code": code, "message": detail },
}

share fn rpc_to_error(rpc_err) -> McpError = {
    let code = map_get(rpc_err, "code") ?? RPC_INTERNAL_ERROR
    let msg = to_string(map_get(rpc_err, "message") ?? "unknown error")
    let data = map_get(rpc_err, "data")
    if code == RPC_PARSE_ERROR => ParseError(msg)
    else if code == RPC_INVALID_REQUEST => InvalidRequest(msg)
    else if code == RPC_METHOD_NOT_FOUND => MethodNotFound(msg)
    else if code == RPC_INVALID_PARAMS => InvalidParams(msg, data)
    else if code == RPC_UNSUPPORTED_PROTOCOL_VERSION => {
        let supported = if data != () => (map_get(data, "supportedVersions") ?? []) else => []
        let requested = if data != () => to_string(map_get(data, "requestedVersion") ?? msg) else => msg
        UnsupportedProtocolVersion(requested, supported)
    }
    else => ProtocolError(code, msg)
}
