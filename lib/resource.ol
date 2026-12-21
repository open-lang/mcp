//! Static resources and RFC 6570 URI templates with icons and metadata.

use lib.error { McpError, ResourceNotFound, ProtocolError, RPC_INTERNAL_ERROR }

share fn define_resource(spec) = {
    uri: spec.uri,
    name: spec.name ?? spec.uri,
    title: spec.title ?? (),
    description: spec.description ?? "",
    mimeType: spec.mimeType ?? "text/plain",
    icons: spec.icons ?? [],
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
    out
}

share fn define_resource_template(template_uri: String, spec) = {
    uriTemplate: template_uri,
    name: spec.name ?? template_uri,
    title: spec.title ?? (),
    description: spec.description ?? "",
    mimeType: spec.mimeType ?? "text/plain",
    icons: spec.icons ?? [],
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

share fn read_resource_entry(resources: [Any], templates: [Any], ctx, uri: String) -> Result<Map, McpError> = {
    for r in resources {
        if r.uri == uri => {
            let read_res = match attempt(() => (r.read)(ctx, uri)) {
                Ok(inner) => inner,
                Err(raised) => return Err(ProtocolError(RPC_INTERNAL_ERROR, to_string(raised))),
            }
            let content = read_res?
            let item = if typeof(content) == "String" => #{
                "uri": uri,
                "mimeType": r.mimeType,
                "text": content,
            } else => content
            return Ok(#{ "contents": [item] })
        }
    }
    for tmpl in templates {
        let matched = match_uri_template(tmpl.uriTemplate, uri)
        if matched != () => {
            let read_res = match attempt(() => (tmpl.read)(ctx, uri, matched)) {
                Ok(inner) => inner,
                Err(raised) => return Err(ProtocolError(RPC_INTERNAL_ERROR, to_string(raised))),
            }
            let content = read_res?
            let item = if typeof(content) == "String" => #{
                "uri": uri,
                "mimeType": tmpl.mimeType,
                "text": content,
            } else => content
            return Ok(#{ "contents": [item] })
        }
    }
    Err(ResourceNotFound(uri))
}
