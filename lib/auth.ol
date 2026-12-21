//! OAuth 2.1 Resource Server helpers (RFC 9728 metadata, RFC 8707, incremental scope challenges).

use lib.error { McpError, AuthError }

share fn protected_resource_metadata(cfg) -> Map = {
    let mut out = #{
        "resource": cfg.resource,
        "authorization_servers": cfg.authorization_servers ?? [],
        "bearer_methods_supported": cfg.bearer_methods_supported ?? ["header"],
    }
    if cfg.scopes_supported != () => { out = map_set(out, "scopes_supported", cfg.scopes_supported) }
    if cfg.resource_documentation != () => { out = map_set(out, "resource_documentation", cfg.resource_documentation) }
    out
}

share fn www_authenticate_header(resource_meta_url: String, required_scopes: [String] = [], error_code: String = "") -> String = {
    let mut parts = []
    if resource_meta_url != "" => {
        parts = parts + [`resource_metadata="${resource_meta_url}"`]
    }
    if len(required_scopes) > 0 => {
        parts = parts + [`scope="${join(required_scopes, " ")}"`]
    }
    if error_code != "" => {
        parts = parts + [`error="${error_code}"`]
    }
    if len(parts) == 0 => "Bearer" else => "Bearer " + join(parts, ", ")
}

share fn verify_bearer_request(headers: Map, verifier_fn, required_scopes: [String] = []) -> Result<Map, McpError> = {
    let raw_auth = to_string(map_get(headers, "authorization") ?? "")
    if !str.starts_with(str.to_lower(raw_auth), "bearer ") => {
        return Err(AuthError(401, "missing bearer token"))
    }
    let token = str.trim(str.substring(raw_auth, 7, str.length(raw_auth)))
    if token == "" => return Err(AuthError(401, "empty bearer token"))
    let info = verifier_fn(token)?
    let granted = map_get(info, "scopes") ?? []
    for needed in required_scopes {
        if !contains(granted, needed) => {
            return Err(AuthError(403, `insufficient scope: requires '${needed}'`))
        }
    }
    Ok(info)
}
