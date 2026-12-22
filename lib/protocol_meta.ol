//! MCP 2026-07-28 protocol constants, _meta keys, icons, annotations, and content blocks.

share let MCP_VERSION_LATEST = "2026-07-28"
share let MCP_VERSION_LEGACY = "2025-11-25"
/// The revisions that start with `initialize`, newest first.
share let MCP_VERSIONS_LEGACY = [MCP_VERSION_LEGACY, "2025-06-18", "2025-03-26", "2024-11-05"]
share let MCP_SUPPORTED_VERSIONS = [MCP_VERSION_LATEST]

share let META_PROTOCOL_VERSION = "io.modelcontextprotocol/protocolVersion"
share let META_CLIENT_CAPABILITIES = "io.modelcontextprotocol/clientCapabilities"
share let META_CLIENT_INFO = "io.modelcontextprotocol/clientInfo"
share let META_SERVER_INFO = "io.modelcontextprotocol/serverInfo"
share let META_SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"
share let META_LOG_LEVEL = "io.modelcontextprotocol/logLevel"

share let HEADER_PROTOCOL_VERSION = "mcp-protocol-version"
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

// ---- values that travel in HTTP headers ----

let ENCODED_START = "=?base64?"
let ENCODED_END = "?="

fn is_encoded(text: String) -> Bool =
    str.starts_with(text, ENCODED_START) && str.ends_with(text, ENCODED_END)
        && str.length(text) >= str.length(ENCODED_START) + str.length(ENCODED_END)

fn is_plain_ascii(text: String) -> Bool =
    len(filter(str.chars(text), (ch) => { let code = str.char_code(ch); code < 32 || code > 126 })) == 0

/// A name, URI or argument as a header value. Text that a header cannot carry
/// as it is goes as base64 between the markers the spec names.
share fn encode_header_value(text: String) -> String =
    if is_plain_ascii(text) && str.trim(text) == text && !is_encoded(text) => text
    else => ENCODED_START + base64.encode(text) + ENCODED_END

share fn decode_header_value(raw: String) -> Result<String, String> =
    if is_encoded(raw) => base64.decode(str.substring(raw, str.length(ENCODED_START), str.length(raw) - str.length(ENCODED_END)))
    else if is_plain_ascii(raw) => Ok(raw)
    else => Err("the value has characters a header cannot carry")

/// What `Mcp-Name` repeats from the request, `()` for a method that has no name.
share fn routing_name(method: String, params: Map) -> String | () = {
    let found = if method == "tools/call" || method == "prompts/get" => map_get(params, "name")
        else if method == "resources/read" => map_get(params, "uri")
        else if contains(["tasks/get", "tasks/update", "tasks/cancel"], method) => map_get(params, "taskId")
        else => ()
    if found == () => () else => to_string(found)
}

fn is_map(value) -> Bool = contains(["Map", "Object", "JsonObject"], typeof(value))

fn mentions_param_header(node) -> Bool =
    if is_map(node) => map_has_key(node, "x-mcp-header") || len(filter(map_keys(node), (k) => mentions_param_header(map_get(node, k)))) > 0
    else if typeof(node) == "List" => len(filter(node, mentions_param_header)) > 0
    else => false

fn collect_params(node, path: [String]) -> Result<Any, String> = {
    let mut found = []
    let name = map_get(node, "x-mcp-header")
    if name != () => {
        if typeof(name) != "String" || re.is_match("^[!#$%&'*+.^_`|~0-9A-Za-z-]+$", name) != Ok(true) =>
            return Err(`x-mcp-header ${show(name)} is not a header name`)
        if len(path) == 0 || !contains(["string", "integer", "boolean"], map_get(node, "type")) =>
            return Err(`x-mcp-header ${name} is on something other than a string, integer or boolean parameter`)
        found = [{ header: "mcp-param-" + str.to_lower(name), path: path, kind: map_get(node, "type") }]
    }
    for key in map_keys(node) {
        let child = map_get(node, key)
        if key == "properties" && is_map(child) => {
            for prop in map_keys(child) {
                if is_map(map_get(child, prop)) => { found = found + collect_params(map_get(child, prop), path + [prop])? }
            }
        }
        else if mentions_param_header(child) => return Err(`x-mcp-header under ${key} cannot be read from the arguments`)
    }
    Ok(found)
}

/// The parameters a tool's schema asks clients to repeat as `Mcp-Param-*`
/// headers: `{ header, path, kind }` each. `Err` when the schema breaks the rules.
share fn param_header_specs(input_schema) -> Result<Any, String> = {
    if !is_map(input_schema) => return Ok([])
    let found = collect_params(input_schema, [])?
    let names = fold(found, #{}, (acc, f) => map_set(acc, f.header, true))
    if len(map_keys(names)) != len(found) => Err("two parameters have the same x-mcp-header")
    else => Ok(found)
}

/// The text a parameter has in its header, `()` when the arguments leave it out.
share fn param_header_value(spec, args) -> String | () = {
    let mut at = args
    for key in spec.path {
        if !is_map(at) => return ()
        at = map_get(at, key)
    }
    if at == () => () else => to_string(at)
}

/// The server's name and version, from a `discover` result of either era.
share fn server_info_of(info: Map) -> Map =
    map_get(map_get(info, "_meta") ?? #{}, META_SERVER_INFO) ?? map_get(info, "serverInfo") ?? #{}
