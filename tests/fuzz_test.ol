use index {
    parse_rpc_message, rpc_request, encode_rpc,
    match_uri_template, mint_handle, verify_handle,
}

fn next_rand(seed: Int) -> Int =
    (seed * 1103515245 + 12345) % 2147483648

test "fuzz JSON-RPC round-trips, URI templates, and signed handle integrity" {
    let mut seed = 17
    for i in range(0, 40) {
        seed = next_rand(seed)
        let msg = rpc_request(i, "tools/call", #{ "name": `tool_${i}`, "arguments": #{ "n": seed % 100 } })
        let decoded = unwrap(parse_rpc_message(encode_rpc(msg)))
        assert_eq(decoded.id, i)
        assert_eq(decoded.params.name, `tool_${i}`)

        let uri = `notes://dir${i % 5}/item${seed % 50}`
        let matched = match_uri_template("notes://{dir}/{slug}", uri)
        assert_eq(matched.dir, `dir${i % 5}`)
        assert_eq(matched.slug, `item${seed % 50}`)

        let tok = mint_handle("k", "cursor", #{ "offset": i * 10 }, { now_ms: 1000, ttl_ms: 5000 })
        assert_eq(unwrap(verify_handle("k", "cursor", tok, { now_ms: 2000 })).offset, i * 10)
        assert_true(is_err(verify_handle("k", "cursor", tok + "x", { now_ms: 2000 })))
    }
}
