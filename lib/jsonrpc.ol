//! Single-message JSON-RPC 2.0 codecs (batch arrays rejected per MCP 2025-06-18+ / 2026-07-28).

use lib.error { McpError, ParseError, InvalidRequest, error_to_rpc }

share let JSONRPC_VERSION = "2.0"

share fn deep_to_map(value) = {
    let ty = typeof(value)
    if ty == "Map" || ty == "Object" || ty == "JsonObject" =>
        fold(map_keys(value), #{}, (acc, k) => map_set(acc, k, deep_to_map(map_get(value, k))))
    else if ty == "List" => map(value, deep_to_map)
    else => value
}

fn as_map(value) -> Map | () = {
    let ty = typeof(value)
    if ty == "Map" || ty == "Object" || ty == "JsonObject" => deep_to_map(value)
    else => ()
}

share fn parse_rpc_message(text: String) -> Result<Map, McpError> = {
    let parsed = match json.parse(text) {
        Ok(v) => v,
        Err(why) => return Err(ParseError(why)),
    }
    if typeof(parsed) == "List" => {
        return Err(InvalidRequest("JSON-RPC batching is not supported by MCP 2026-07-28"))
    }
    let obj = as_map(parsed)
    if obj == () => return Err(InvalidRequest("JSON-RPC message must be an object"))
    if map_get(obj, "jsonrpc") != JSONRPC_VERSION => {
        return Err(InvalidRequest("jsonrpc must be '2.0'"))
    }
    let has_method = map_has_key(obj, "method")
    let has_result = map_has_key(obj, "result")
    let has_error = map_has_key(obj, "error")
    if !has_method && !has_result && !has_error => {
        return Err(InvalidRequest("message must include method, result, or error"))
    }
    if has_result && has_error => {
        return Err(InvalidRequest("JSON-RPC response must not include both result and error"))
    }
    if has_method => {
        let m = map_get(obj, "method")
        if typeof(m) != "String" || m == "" => {
            return Err(InvalidRequest("JSON-RPC method must be a non-empty string"))
        }
    }
    if map_has_key(obj, "params") => {
        let p = map_get(obj, "params")
        if p != () && typeof(p) != "Map" && typeof(p) != "List" => {
            return Err(InvalidRequest("JSON-RPC params must be an object or array"))
        }
    }
    if map_has_key(obj, "id") => {
        let id_val = map_get(obj, "id")
        if id_val != () && typeof(id_val) != "String" && typeof(id_val) != "Int" && typeof(id_val) != "Float" => {
            return Err(InvalidRequest("JSON-RPC id must be a string, number, or null"))
        }
    }
    Ok(obj)
}

share fn rpc_request(id, method: String, params = #{}) -> Map =
    #{
        "jsonrpc": JSONRPC_VERSION,
        "id": id,
        "method": method,
        "params": params,
    }

share fn rpc_notification(method: String, params = #{}) -> Map =
    #{
        "jsonrpc": JSONRPC_VERSION,
        "method": method,
        "params": params,
    }

share fn rpc_result(id, result: Map) -> Map =
    #{
        "jsonrpc": JSONRPC_VERSION,
        "id": id,
        "result": result,
    }

share fn rpc_error(id, err: McpError) -> Map =
    #{
        "jsonrpc": JSONRPC_VERSION,
        "id": id,
        "error": error_to_rpc(err),
    }

share fn encode_rpc(msg: Map) -> String =
    unwrap(json.stringify(msg))
