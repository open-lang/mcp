//! Line-delimited JSON-RPC 2.0 stdio transport (logs strictly to stderr).

use lib.jsonrpc { parse_rpc_message, rpc_error, encode_rpc }
use lib.server { handle_request }

share fn serve_stdio(server) = {
    let active_cancels = cell(#{})
    let inflight = cell(0)
    let done_ch = chan.new(1)
    let write_lock = chan.new(1)
    let emit_line = (msg) => {
        let encoded = encode_rpc(msg)
        let _ = chan.send(write_lock, 1)
        let _ = attempt(() => {
            println(encoded)
            let _ = os.flush()
        })
        let _ = chan.recv(write_lock)
    }

    loop {
        match os.read_line() {
            Err(_) => break,
            Ok(line) => {
                let trimmed = str.trim(line)
                if trimmed != "" => {
                    match parse_rpc_message(trimmed) {
                        Err(err) => emit_line(rpc_error((), err)),
                        Ok(msg) => {
                            let req_id = map_get(msg, "id")
                            let method = map_get(msg, "method") ?? ""
                            if method == "notifications/cancelled" => {
                                let target = to_string(map_get(map_get(msg, "params") ?? #{}, "requestId") ?? "")
                                let tok = map_get(cell.get(active_cancels), target)
                                if tok != () => { cancel.set(tok) }
                            } else => {
                                let tok = cancel.token()
                                if req_id != () => {
                                    cell.update(active_cancels, (m) => map_set(m, to_string(req_id), tok))
                                }
                                cell.update(inflight, (n) => n + 1)
                                let _t = spawn {
                                    let _ = attempt(() => {
                                        match handle_request(server, msg, { cancel: tok, on_notification: emit_line }) {
                                            Ok(out) => if out.response != () => { emit_line(out.response) },
                                            Err(err) => if req_id != () => { emit_line(rpc_error(req_id, err)) },
                                        }
                                    })
                                    if req_id != () => {
                                        cell.update(active_cancels, (m) => {
                                            let mut next = #{}
                                            for k in map_keys(m) {
                                                if k != to_string(req_id) => { next = map_set(next, k, map_get(m, k)) }
                                            }
                                            next
                                        })
                                    }
                                    cell.update(inflight, (n) => n - 1)
                                    let _ = chan.send(done_ch, 1)
                                }
                            }
                        },
                    }
                }
            },
        }
    }

    while cell.get(inflight) > 0 {
        let _ = chan.recv(done_ch)
    }
}
