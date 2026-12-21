//! Stateless HMAC-signed handles (SEP-2567) for cross-call state without sessions.

use lib.error { McpError, InvalidParams }
use lib.jsonrpc { deep_to_map }

fn constant_time_equal(left: String, right: String) -> Bool = {
    if str.length(left) != str.length(right) => return false
    let lc = str.chars(left)
    let rc = str.chars(right)
    let mut diff = 0
    for i in range(0, len(lc)) {
        if lc[i] != rc[i] => { diff = diff + 1 }
    }
    diff == 0
}

share fn mint_handle(secret: String, kind: String, payload, opts = {}) -> String = {
    let exp_ms = if opts.ttl_ms != () => (opts.now_ms ?? time.now_ms()) + opts.ttl_ms else => ()
    let envelope = #{
        "kind": kind,
        "payload": payload,
        "exp": exp_ms,
    }
    let body = base64.encode(unwrap(json.stringify(envelope)))
    let sig = crypto.hmac_sha256(secret, body)
    `${body}.${sig}`
}

share fn verify_handle(secret: String, expected_kind: String, token: String, opts = {}) -> Result<Any, McpError> = {
    let dot = str.index_of(token, ".")
    if dot == () || dot <= 0 => return Err(InvalidParams("malformed state handle", ()))
    let body = str.substring(token, 0, dot)
    let sig = str.substring(token, dot + 1, str.length(token))
    let expected_sig = crypto.hmac_sha256(secret, body)
    if !constant_time_equal(sig, expected_sig) => {
        return Err(InvalidParams("invalid state handle signature", ()))
    }
    let raw_json = match base64.decode(body) {
        Ok(text) => text,
        Err(why) => return Err(InvalidParams(`invalid handle encoding: ${why}`, ())),
    }
    let envelope = match json.parse(raw_json) {
        Ok(v) => v,
        Err(why) => return Err(InvalidParams(`invalid handle payload: ${why}`, ())),
    }
    if map_get(envelope, "kind") != expected_kind => {
        return Err(InvalidParams(`expected handle kind '${expected_kind}'`, ()))
    }
    let exp_ms = map_get(envelope, "exp")
    if exp_ms != () => {
        let now_ms = opts.now_ms ?? time.now_ms()
        if now_ms > exp_ms => return Err(InvalidParams("state handle expired", ()))
    }
    Ok(deep_to_map(map_get(envelope, "payload")))
}
