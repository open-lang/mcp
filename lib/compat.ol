//! Dual-era compatibility helpers for MCP 2025-11-25 clients and servers.

use lib.protocol_meta { MCP_VERSION_LEGACY, MCP_VERSION_LATEST, META_PROTOCOL_VERSION }
use lib.jsonrpc { rpc_request, rpc_notification }
use lib.server { with_compat }

share fn enable_legacy_compat(server) = {
    let cur = server.compat ?? []
    let next = if contains(cur, MCP_VERSION_LEGACY) => cur else => cur + [MCP_VERSION_LEGACY]
    with_compat(server, next)
}

share fn legacy_initialize_request(id, client_info, client_caps = #{}) -> Map =
    rpc_request(id, "initialize", #{
        "protocolVersion": MCP_VERSION_LEGACY,
        "capabilities": client_caps,
        "clientInfo": client_info,
    })

share fn legacy_initialized_notification() -> Map =
    rpc_notification("notifications/initialized", #{})

share fn is_legacy_fallback_error(rpc_err) -> Bool = {
    let code = map_get(rpc_err, "code") ?? 0
    code == -32601 || code == -32022
}

share fn request_protocol_version(msg: Map) -> String = {
    let params = map_get(msg, "params") ?? #{}
    let req_meta = map_get(params, "_meta") ?? #{}
    to_string(map_get(req_meta, META_PROTOCOL_VERSION) ?? MCP_VERSION_LATEST)
}
