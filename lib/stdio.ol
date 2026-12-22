//! The stdio transport: one JSON-RPC message per line. Standard output carries
//! the protocol only, so a tool that logs has to write to standard error.

use lib.jsonrpc { parse_rpc_message, rpc_error, encode_rpc }
use lib.server { handle_request }

fn read_lines(events) = {
    loop {
        match os.read_line() {
            Ok(line) => { let _ = chan.send(events, { kind: "line", line: line }) },
            Err(_) => break,
        }
    }
    let _ = chan.send(events, { kind: "end" })
}

fn write_line(msg) = {
    println(encode_rpc(msg))
    let _ = os.flush()
}

// Runs on a thread of its own. Everything it has to say goes to the main loop.
fn answer(server, msg, token, events, key: String) = {
    let say = (out) => { let _ = chan.send(events, { kind: "say", token: token, out: out }) }
    let subscription = match attempt(() => handle_request(server, msg, { cancel: token, on_notification: say, keep_open: true })) {
        Ok(Ok(out)) => {
            if out.response != () => say(out.response)
            out.subscription
        },
        Ok(Err(err)) => { say(rpc_error(map_get(msg, "id"), err)); () },
        Err(why) => { eprintln(`mcp: ${why}`); () },
    }
    let _ = chan.send(events, { kind: "done", key: key, subscription: subscription })
}

/// Answers standard input until it closes. Each request runs on its own thread,
/// and this one alone writes and knows what is running.
share fn serve_stdio(server) = {
    let events = chan.new()
    let _reader = spawn read_lines(events)
    // By request id: its cancel token, and the broker's key once it listens.
    let mut active = #{}
    let mut running = 0
    let mut ended = false
    while !ended || running > 0 {
        let event = unwrap(chan.recv(events))
        if event.kind == "end" => { ended = true }
        // Nothing more goes out for a request once it is cancelled.
        else if event.kind == "say" => { if !cancel.is_set(event.token) => write_line(event.out) }
        else if event.kind == "done" => {
            running = running - 1
            let entry = map_get(active, event.key)
            let cancelled = entry == () || cancel.is_set(entry.token)
            if event.subscription != () && cancelled => (server.broker.unsubscribe)(event.subscription)
            active = if event.subscription == () || cancelled => map_remove(active, event.key)
                else => map_set(active, event.key, { ...entry, subscription: event.subscription })
        }
        else if str.trim(event.line) != "" => match parse_rpc_message(event.line) {
            Err(err) => write_line(rpc_error((), err)),
            Ok(msg) => {
                if map_get(msg, "method") == "notifications/cancelled" => {
                    // `show` keeps the ids 1 and "1" apart.
                    let key = show(map_get(map_get(msg, "params") ?? #{}, "requestId"))
                    let entry = map_get(active, key)
                    if entry != () => {
                        cancel.set(entry.token)
                        if entry.subscription != () => {
                            (server.broker.unsubscribe)(entry.subscription)
                            active = map_remove(active, key)
                        }
                    }
                }
                else if map_has_key(msg, "method") && map_has_key(msg, "id") => {
                    let key = show(map_get(msg, "id"))
                    let token = cancel.token()
                    active = map_set(active, key, { token: token, subscription: () })
                    running = running + 1
                    let _t = spawn answer(server, msg, token, events, key)
                }
            },
        }
    }
}
