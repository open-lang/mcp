//! Tool descriptors, codec-backed JSON Schema validation, and structuredContent packing.

use codec { t_record, decode_value, encode_value, to_json_schema, format_codec_error }
use lib.error { McpError, ToolFailed, format_mcp_error }
use lib.protocol_meta { text_content }

// A codec as it is, or a record of fields made into one, as `@tool` takes.
fn codec_from(tool_name, key, value) = {
    let is_codec = (v) => (typeof(v) == "Object" || typeof(v) == "Map") && typeof(map_get_or(v, "kind", ())) == "String"
    if value == () || is_codec(value) => value
    else if (typeof(value) == "Object" || typeof(value) == "Map") && all(map_values(value), is_codec) =>
        t_record(value, { strict: true })
    else => raise(`define_tool: \`${key}\` of ${tool_name} must be a codec or a record of codecs. A JSON Schema goes in \`${key}Schema\``)
}

/// A tool from `{ name, description, input, output, run }`. `input` and
/// `output` are each a codec or a record of fields, and `input_codec` and
/// `output_codec` are other names for them. `inputSchema` and `outputSchema`
/// take a JSON Schema that is sent to clients and not checked here.
share fn define_tool(spec) = {
    let input_codec = spec.input_codec ?? codec_from(spec.name, "input", spec.input)
    let output_codec = spec.output_codec ?? codec_from(spec.name, "output", spec.output)
    let input_schema = if input_codec != () => to_json_schema(input_codec)
        else => (spec.inputSchema ?? #{ "type": "object", "properties": #{} })
    let output_schema = if output_codec != () => to_json_schema(output_codec)
        else => (spec.outputSchema ?? ())
    {
        name: spec.name,
        title: spec.title ?? (),
        description: spec.description ?? "",
        icons: spec.icons ?? [],
        annotations: spec.annotations ?? #{},
        input_codec: input_codec,
        output_codec: output_codec,
        inputSchema: input_schema,
        outputSchema: output_schema,
        meta: spec.meta ?? (),
        run: spec.run,
    }
}

share fn tool_descriptor(tool) -> Map = {
    let mut out = #{
        "name": tool.name,
        "description": tool.description,
        "inputSchema": tool.inputSchema,
    }
    if tool.title != () => { out = map_set(out, "title", tool.title) }
    if len(tool.icons) > 0 => { out = map_set(out, "icons", tool.icons) }
    if len(map_keys(tool.annotations)) > 0 => { out = map_set(out, "annotations", tool.annotations) }
    if tool.outputSchema != () => { out = map_set(out, "outputSchema", tool.outputSchema) }
    if tool.meta != () => { out = map_set(out, "_meta", tool.meta) }
    out
}

fn to_plain_map(value) -> Map = {
    let ty = typeof(value)
    if ty == "Map" => value
    else if ty == "Object" || ty == "JsonObject" => fold(map_keys(value), #{}, (acc, k) => map_set(acc, k, map_get(value, k)))
    else => #{ "value": value }
}

fn validate_and_encode_output(tool, raw_out) -> Result<Map, String> = {
    if tool.output_codec == () => return Ok(to_plain_map(raw_out))
    let encoded = encode_value(tool.output_codec, raw_out)
    match decode_value(tool.output_codec, encoded) {
        Ok(_) => Ok(if typeof(encoded) == "Map" => encoded else => to_plain_map(encoded)),
        Err(err) => Err(format_codec_error(err)),
    }
}

fn pack_tool_output(tool, outcome) -> Map = {
    let ty = typeof(outcome)
    let is_obj = ty == "Object" || ty == "Map" || ty == "JsonObject"
    // A result that says what it is (input_required, task) goes out as it is.
    if is_obj && (map_has_key(outcome, "resultType") || map_has_key(outcome, "content")) => to_plain_map(outcome)
    else if is_obj && map_has_key(outcome, "structured") => {
        match validate_and_encode_output(tool, outcome.structured) {
            Err(why) => #{ "content": [text_content(`tool output validation failed: ${why}`)], "isError": true },
            Ok(structured) => {
                let extra_links = outcome.links ?? []
                let primary_text = outcome.text ?? unwrap(json.stringify(structured))
                #{
                    "content": [text_content(primary_text)] + extra_links,
                    "structuredContent": structured,
                }
            },
        }
    }
    else if ty == "String" => #{ "content": [text_content(outcome)] }
    else => {
        match validate_and_encode_output(tool, outcome) {
            Err(why) => #{ "content": [text_content(`tool output validation failed: ${why}`)], "isError": true },
            Ok(structured) => #{
                "content": [text_content(unwrap(json.stringify(structured)))],
                "structuredContent": structured,
            },
        }
    }
}

share fn invoke_tool(tool, ctx, raw_args) -> Result<Map, McpError> = {
    let args_val = if tool.input_codec != () => {
        match decode_value(tool.input_codec, raw_args ?? #{}) {
            Ok(decoded) => decoded,
            Err(err) => return Ok(#{
                // In the result, where the model can read it and try again.
                "content": [text_content(`invalid arguments: ${format_codec_error(err)}`)],
                "isError": true,
            }),
        }
    } else => (raw_args ?? #{})

    let res = attempt(() => (tool.run)(ctx, args_val))
    match res {
        Err(raised) => Ok(#{ "content": [text_content(to_string(raised))], "isError": true }),
        Ok(inner) => {
            if typeof(inner) == "Result" => match inner {
                Ok(val) => Ok(pack_tool_output(tool, val)),
                Err(err) => {
                    let msg = if typeof(err) == "McpError" => format_mcp_error(err) else => to_string(err)
                    Ok(#{ "content": [text_content(msg)], "isError": true })
                },
            }
            else => Ok(pack_tool_output(tool, inner))
        },
    }
}

share fn fail_tool(message: String) -> Result<Any, McpError> =
    Err(ToolFailed(message))
