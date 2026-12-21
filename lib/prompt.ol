//! Prompt descriptors and message builders.

use lib.protocol_meta { text_content }

share fn define_prompt(spec) = {
    name: spec.name,
    title: spec.title ?? (),
    description: spec.description ?? "",
    arguments: spec.arguments ?? [],
    icons: spec.icons ?? [],
    get: spec.get,
}

share fn prompt_descriptor(p) -> Map = {
    let mut out = #{
        "name": p.name,
        "arguments": p.arguments,
    }
    if p.title != () => { out = map_set(out, "title", p.title) }
    if p.description != "" => { out = map_set(out, "description", p.description) }
    if len(p.icons) > 0 => { out = map_set(out, "icons", p.icons) }
    out
}

share fn prompt_message(role: String, text: String) -> Map =
    #{ "role": role, "content": text_content(text) }
