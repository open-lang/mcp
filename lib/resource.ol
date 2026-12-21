//! Resources, and templates whose `{name}` stands for one path segment.

use lib.error { McpError, ResourceNotFound, ProtocolError, RPC_INTERNAL_ERROR }
use lib.jsonrpc { deep_to_map }

share fn define_resource(spec) = {
    uri: spec.uri,
    name: spec.name ?? spec.uri,
    title: spec.title ?? (),
    description: spec.description ?? "",
    mimeType: spec.mimeType ?? "text/plain",
    icons: spec.icons ?? [],
    meta: spec.meta ?? (),
    read: spec.read,
}

share fn resource_descriptor(res) -> Map = {
    let mut out = #{
        "uri": res.uri,
        "name": res.name,
        "mimeType": res.mimeType,
    }
    if res.title != () => { out = map_set(out, "title", res.title) }
    if res.description != "" => { out = map_set(out, "description", res.description) }
    if len(res.icons) > 0 => { out = map_set(out, "icons", res.icons) }
    if res.meta != () => { out = map_set(out, "_meta", res.meta) }
    out
}

share fn define_resource_template(template_uri: String, spec) = {
    uriTemplate: template_uri,
    name: spec.name ?? template_uri,
    title: spec.title ?? (),
    description: spec.description ?? "",
    mimeType: spec.mimeType ?? "text/plain",
    icons: spec.icons ?? [],
    meta: spec.meta ?? (),
    read: spec.read,
}

share fn template_descriptor(tmpl) -> Map = {
    let mut out = #{
        "uriTemplate": tmpl.uriTemplate,
        "name": tmpl.name,
        "mimeType": tmpl.mimeType,
    }
    if tmpl.title != () => { out = map_set(out, "title", tmpl.title) }
    if tmpl.description != "" => { out = map_set(out, "description", tmpl.description) }
    if len(tmpl.icons) > 0 => { out = map_set(out, "icons", tmpl.icons) }
    if tmpl.meta != () => { out = map_set(out, "_meta", tmpl.meta) }
    out
}

share fn match_uri_template(template_uri: String, candidate_uri: String) -> Map | () = {
    let t_parts = str.split(template_uri, "/")
    let c_parts = str.split(candidate_uri, "/")
    if len(t_parts) != len(c_parts) => return ()
    let mut params = #{}
    for i in range(0, len(t_parts)) {
        let tp = t_parts[i]
        let cp = c_parts[i]
        let open_idx = str.index_of(tp, "{")
        let close_idx = str.index_of(tp, "}")
        if open_idx != () && close_idx != () && close_idx > open_idx + 1 => {
            let prefix = str.substring(tp, 0, open_idx)
            let suffix = str.substring(tp, close_idx + 1, str.length(tp))
            if !str.starts_with(cp, prefix) || !str.ends_with(cp, suffix) => return ()
            let cp_len = str.length(cp)
            let p_len = str.length(prefix)
            let s_len = str.length(suffix)
            if cp_len <= p_len + s_len => return ()
            let key = str.substring(tp, open_idx + 1, close_idx)
            let val = str.substring(cp, p_len, cp_len - s_len)
            params = map_set(params, key, val)
        } else if tp != cp => {
            return ()
        }
    }
    params
}

// Text becomes one text item, bytes one base64 item, and a map or a list of
// maps goes out as written, unless it says it is another kind of result.
fn pack_contents(entry, uri: String, content) -> Map = {
    if contains(["Map", "Object", "JsonObject"], typeof(content)) && map_has_key(content, "resultType") => return deep_to_map(content)
    if typeof(content) == "List" => return #{ "contents": content }
    let base = #{ "uri": uri, "mimeType": entry.mimeType }
    let item = if typeof(content) == "String" => map_set(base, "text", content)
        else if typeof(content) == "Bytes" => map_set(base, "blob", base64.encode(content))
        else => content
    #{ "contents": [if entry.meta != () && !map_has_key(item, "_meta") => map_set(deep_to_map(item), "_meta", entry.meta) else => item] }
}

fn read_with(entry, uri: String, read_fn) -> Result<Map, McpError> =
    match attempt(read_fn) {
        Ok(Ok(content)) => Ok(pack_contents(entry, uri, content)),
        Ok(Err(err)) => Err(if typeof(err) == "McpError" => err else => ProtocolError(RPC_INTERNAL_ERROR, to_string(err))),
        Ok(other) => Ok(pack_contents(entry, uri, other)),
        Err(raised) => Err(ProtocolError(RPC_INTERNAL_ERROR, to_string(raised))),
    }

share fn read_resource_entry(resources: [Any], templates: [Any], ctx, uri: String) -> Result<Map, McpError> = {
    for r in resources {
        if r.uri == uri => return read_with(r, uri, () => (r.read)(ctx, uri))
    }
    for tmpl in templates {
        let matched = match_uri_template(tmpl.uriTemplate, uri)
        if matched != () => return read_with(tmpl, uri, () => (tmpl.read)(ctx, uri, matched))
    }
    Err(ResourceNotFound(uri))
}
