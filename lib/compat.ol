//! Clients and servers of the older revisions, which start with `initialize`.

use lib.error {
    McpError, UnsupportedProtocolVersion, HeaderMismatch, MissingClientCapability,
    AuthError, TransportError, HttpError,
}
use lib.protocol_meta { MCP_VERSIONS_LEGACY, MCP_VERSION_LEGACY, MCP_VERSION_LATEST, META_PROTOCOL_VERSION }
use lib.jsonrpc { rpc_request, rpc_notification }
use lib.server { with_compat }

/// Also answers clients of the older revisions, from 2024-11-05 on. For only
/// some of them, name those with `with_compat`.
share fn enable_legacy_compat(server) = with_compat(server, MCP_VERSIONS_LEGACY)

share fn legacy_initialize_request(id, client_info, client_caps = #{}) -> Map =
    rpc_request(id, "initialize", #{
        "protocolVersion": MCP_VERSION_LEGACY,
        "capabilities": client_caps,
        "clientInfo": client_info,
    })

share fn legacy_initialized_notification() -> Map =
    rpc_notification("notifications/initialized", #{})

/// Whether an error to `server/discover` means the server is of the older era.
/// Only the errors that a modern server alone can give say that it is not, and
/// a refusal or a dead connection says nothing about the era.
share fn is_legacy_fallback_error(err: McpError) -> Bool = match err {
    UnsupportedProtocolVersion(_, supported) => !contains(supported, MCP_VERSION_LATEST) && contains(supported, MCP_VERSION_LEGACY),
    HeaderMismatch(_) => false,
    MissingClientCapability(_) => false,
    AuthError(_, _) => false,
    TransportError(_) => false,
    HttpError(status, _) => contains([400, 404, 405], status),
    _ => true,
}

share fn request_protocol_version(msg: Map) -> String = {
    let params = map_get(msg, "params") ?? #{}
    let req_meta = map_get(params, "_meta") ?? #{}
    to_string(map_get(req_meta, META_PROTOCOL_VERSION) ?? MCP_VERSION_LATEST)
}
