//! Compile-time @tool decorator deriving Input/Output structs and codec validators.

meta fn strip_share(src) = {
    let trimmed = str.trim_start(src)
    if str.starts_with(trimmed, "share ") => (true, str.trim_start(str.substring(trimmed, 6, str.length(trimmed))))
    else => (false, trimmed)
}

meta fn pascal_name(name) = {
    let cleaned = str.to_lower(name)
        |> str.replace("-", "_")
        |> str.replace(".", "_")
        |> str.replace("/", "_")
        |> str.replace(":", "_")
        |> str.replace(" ", "_")
    let parts = str.split(cleaned, "_")
    parts
        |> filter((p) => str.length(p) > 0)
        |> map((p) => str.to_upper(str.substring(p, 0, 1)) + str.substring(p, 1, str.length(p)))
        |> join("")
}

meta fn find_field(fields, key) = {
    let hits = filter(fields, (f) => f.name == key)
    if len(hits) == 0 => () else => hits[0].value
}

meta fn unwrap_pipe_root(node) = {
    if node == () => ()
    else if node.kind == "pipeline" || node.kind == "pipe" || (node.kind == "binary" && node.op == "|>") => unwrap_pipe_root(node.left)
    else => node
}

meta fn infer_field_type(expr) = {
    let root = unwrap_pipe_root(expr)
    if root == () || root.kind != "call" => "Any"
    else => {
        let t = root.target
        if t == "t_int" => "Int"
        else if t == "t_float" => "Float"
        else if t == "t_string" => "String"
        else if t == "t_enum" => {
            if len(root.args) > 0 && root.args[0].kind == "list" && len(root.args[0].items) > 0 => {
                let items = root.args[0].items
                let first_k = items[0].kind
                let all_same = len(filter(items, (it) => it.kind == first_k)) == len(items)
                if all_same && first_k == "str" => "String"
                else if all_same && first_k == "int" => "Int"
                else if all_same && first_k == "bool" => "Bool"
                else => "Any"
            } else => "Any"
        }
        else if t == "t_bool" => "Bool"
        else if t == "t_bytes" => "Bytes"
        else if t == "t_optional" => {
            if len(root.args) > 0 => {
                let inner_t = infer_field_type(root.args[0])
                if inner_t == "Any" => "Any" else => `${inner_t} | ()`
            } else => "Any"
        }
        else if t == "t_default" => {
            if len(root.args) > 0 => infer_field_type(root.args[0]) else => "Any"
        }
        else if t == "t_list" => {
            if len(root.args) > 0 => `[${infer_field_type(root.args[0])}]` else => "[Any]"
        }
        else => "Any"
    }
}

meta fn emit_struct_and_codec(prefix, model_name, obj_node, body_src) = {
    let mut struct_fields = []
    let mut ctor_fields = []
    let mut enc_fields = []
    for f in obj_node.fields {
        let fname = f.name
        let ftype = infer_field_type(f.value)
        struct_fields = struct_fields + [`${fname}: ${ftype}`]
        ctor_fields = ctor_fields + [`${fname}: map_get(m, ${meta.lit(fname)})`]
        enc_fields = enc_fields + [`${meta.lit(fname)}: rec.${fname}`]
    }
    let raw_obj = str.substring(body_src, obj_node.start, obj_node.end)
    let decl_src = `${prefix}type ${model_name} = struct { ${join(struct_fields, ", ")} }`
    let codec_src = `t_record(${raw_obj}, { strict: true, construct: (m) => ${model_name} { ${join(ctor_fields, ", ")} } })`
    let enc_src = `(rec) => #{ ${join(enc_fields, ", ")} }`
    [decl_src, codec_src, enc_src]
}

meta fn tool(decl) = {
    let (is_shared, body_src) = strip_share(decl)
    let parsed = meta.parse(body_src)
    let node = match parsed {
        Ok(nodes) => if len(nodes) > 0 => nodes[0] else => raise("@tool: expected a let declaration"),
        Err(err) => raise("@tool: " + err),
    }
    if node.kind != "let" => raise("@tool: must decorate a `let` declaration")
    if node.value == () || node.value.kind != "object" =>
        raise("@tool: value must be a record literal `{ name, description, input, run }`")
    let top_fields = node.value.fields
    let name_node = find_field(top_fields, "name")
    if name_node == () || name_node.kind != "str" => raise("@tool: missing string field `name`")
    let run_node = find_field(top_fields, "run")
    if run_node == () => raise("@tool: missing field `run`")

    let prefix = if is_shared => "share " else => ""
    let var_name = node.name
    let base_model = pascal_name(name_node.value)
    let raw_spec_src = str.substring(body_src, node.value.start, node.value.end)

    let mut extra_decls = []
    let mut in_codec_expr = "()"
    let mut out_codec_expr = "()"

    let input_node = find_field(top_fields, "input")
    if input_node != () && input_node.kind == "object" => {
        let parts = emit_struct_and_codec(prefix, `${base_model}Input`, input_node, body_src)
        extra_decls = extra_decls + [parts[0]]
        in_codec_expr = parts[1]
    }
    let output_node = find_field(top_fields, "output")
    if output_node != () && output_node.kind == "object" => {
        let parts = emit_struct_and_codec(prefix, `${base_model}Output`, output_node, body_src)
        extra_decls = extra_decls + [parts[0]]
        out_codec_expr = `map_set(${parts[1]}, "encode", ${parts[2]})`
    }

    let decls_src = join(extra_decls, "\n")
    let def_line = `${prefix}let ${var_name} = define_tool({ ...${raw_spec_src}, input_codec: ${in_codec_expr}, output_codec: ${out_codec_expr} })`
    if str.length(decls_src) == 0 => def_line else => decls_src + "\n" + def_line
}
