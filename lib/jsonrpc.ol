//! Single-message JSON-RPC 2.0 codecs (batch arrays rejected per MCP 2025-06-18+ / 2026-07-28).

use lib.error { McpError, ParseError, InvalidRequest, error_to_rpc }

share let JSONRPC_VERSION = "2.0"

fn as_map(value) -> Map | () = {
    let ty = typeof(value)
    if ty == "Map" => value
    else if ty == "Object" || ty == "JsonObject" => fold(map_keys(value), #{}, (acc, k) => map_set(acc, k, map_get(value, k)))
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
