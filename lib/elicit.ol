//! Form-mode (codec JSON Schema) and URL-mode elicitation helpers.

use codec { decode_value, to_json_schema, format_codec_error, issues_of }
use lib.error { McpError, InvalidParams }
use lib.jsonrpc { rpc_request }

share fn elicit_form_request(id, message: String, form_codec) -> Map =
    rpc_request(id, "elicitation/create", #{
        "mode": "form",
        "message": message,
        "requestedSchema": to_json_schema(form_codec),
    })

share fn elicit_url_request(id, message: String, url: String, elicitation_id: String) -> Map =
    rpc_request(id, "elicitation/create", #{
        "mode": "url",
        "message": message,
        "url": url,
        "elicitationId": elicitation_id,
    })

share fn decode_elicitation_result(result: Map, form_codec = ()) -> Result<Map, McpError> = {
    let action = map_get(result, "action") ?? "cancel"
    if action == "decline" => return Ok(#{ "action": "decline", "content": () })
    if action == "cancel" => return Ok(#{ "action": "cancel", "content": () })
    if action != "accept" => return Err(InvalidParams(`unknown elicitation action '${action}'`, ()))
    let raw_content = map_get(result, "content") ?? #{}
    if form_codec == () => Ok(#{ "action": "accept", "content": raw_content })
    else => match decode_value(form_codec, raw_content) {
        Ok(decoded) => Ok(#{ "action": "accept", "content": decoded }),
        Err(err) => Err(InvalidParams(format_codec_error(err), #{ "issues": issues_of(err) })),
    }
}
