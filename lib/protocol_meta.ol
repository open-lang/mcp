//! MCP 2026-07-28 protocol constants, _meta keys, icons, annotations, and content blocks.

share let MCP_VERSION_LATEST = "2026-07-28"
share let MCP_VERSION_LEGACY = "2025-11-25"
share let MCP_SUPPORTED_VERSIONS = [MCP_VERSION_LATEST]

share let META_PROTOCOL_VERSION = "io.modelcontextprotocol/protocolVersion"
share let META_CLIENT_CAPABILITIES = "io.modelcontextprotocol/clientCapabilities"
share let META_CLIENT_INFO = "io.modelcontextprotocol/clientInfo"
share let META_SERVER_INFO = "io.modelcontextprotocol/serverInfo"
share let META_SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"
share let META_LOG_LEVEL = "io.modelcontextprotocol/logLevel"

share let HEADER_METHOD = "mcp-method"
share let HEADER_NAME = "mcp-name"
share let HEADER_SESSION_ID = "mcp-session-id"

share fn icon(src: String, opts = {}) -> Map = {
    let mut out = #{ "src": src }
    if opts.mimeType != () => { out = map_set(out, "mimeType", opts.mimeType) }
    if opts.sizes != () => { out = map_set(out, "sizes", opts.sizes) }
    if opts.theme != () => { out = map_set(out, "theme", opts.theme) }
    out
}

share fn tool_annotations(opts = {}) -> Map = {
    let mut out = #{}
    if opts.title != () => { out = map_set(out, "title", opts.title) }
    if opts.readOnlyHint != () => { out = map_set(out, "readOnlyHint", opts.readOnlyHint) }
    if opts.destructiveHint != () => { out = map_set(out, "destructiveHint", opts.destructiveHint) }
    if opts.idempotentHint != () => { out = map_set(out, "idempotentHint", opts.idempotentHint) }
    if opts.openWorldHint != () => { out = map_set(out, "openWorldHint", opts.openWorldHint) }
    out
}

share fn text_content(text: String) -> Map =
    #{ "type": "text", "text": text }

share fn image_content(data: String, mime_type: String) -> Map =
    #{ "type": "image", "data": data, "mimeType": mime_type }

share fn resource_link(uri: String, name: String, mime_type: String = "text/plain", opts = {}) -> Map = {
    let mut out = #{
        "type": "resource_link",
        "uri": uri,
        "name": name,
        "mimeType": mime_type,
    }
    if opts.title != () => { out = map_set(out, "title", opts.title) }
    if opts.description != () => { out = map_set(out, "description", opts.description) }
    if opts.icons != () => { out = map_set(out, "icons", opts.icons) }
    out
}

share fn embedded_resource(uri: String, text: String, mime_type: String = "text/plain") -> Map =
    #{
        "type": "resource",
        "resource": #{
            "uri": uri,
            "mimeType": mime_type,
            "text": text,
        },
    }

share fn with_request_meta(params: Map, version: String, client_info, client_caps, extra = #{}) -> Map = {
    let existing = map_get(params, "_meta") ?? #{}
    let mut meta_obj = map_merge(existing, extra)
    meta_obj = map_set(meta_obj, META_PROTOCOL_VERSION, version)
    if client_info != () => { meta_obj = map_set(meta_obj, META_CLIENT_INFO, client_info) }
    if client_caps != () => { meta_obj = map_set(meta_obj, META_CLIENT_CAPABILITIES, client_caps) }
    map_set(params, "_meta", meta_obj)
}
