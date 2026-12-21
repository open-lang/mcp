//! Asking the person for something: the requests a tool can put in its answer,
//! and the reader for what comes back.

use codec { decode_value, to_json_schema, format_codec_error, issues_of }
use lib.error { McpError, InvalidParams }

share fn elicit_form_request(message: String, form_codec) -> Map =
    #{
        "method": "elicitation/create",
        "params": #{ "mode": "form", "message": message, "requestedSchema": to_json_schema(form_codec) },
    }

share fn elicit_url_request(message: String, url: String) -> Map =
    #{
        "method": "elicitation/create",
        "params": #{ "mode": "url", "message": message, "url": url },
    }

/// A tool's, prompt's or resource's answer when it needs input first. The client
/// calls again with one response per key of `requests`, in `ctx.input_responses`,
/// and with `state` unchanged, in `ctx.request_state`.
share fn input_required(requests: Map, state: String | () = ()) -> Map = {
    let mut out = #{ "resultType": "input_required" }
    if len(map_keys(requests)) > 0 => { out = map_set(out, "inputRequests", requests) }
    if state != () => { out = map_set(out, "requestState", state) }
    out
}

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
