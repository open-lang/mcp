//! `subscriptions/listen`: what a client opts in to, and the broker that delivers it.

use lib.protocol_meta { META_SUBSCRIPTION_ID }
use lib.jsonrpc { rpc_notification }

let CHANGE_KINDS = ["toolsListChanged", "promptsListChanged", "resourcesListChanged"]

/// The parts of a filter that ask for something.
share fn normalize_subscription_filter(filter: Map) -> Map = {
    let mut out = #{}
    for kind in CHANGE_KINDS {
        if map_get(filter, kind) == true => { out = map_set(out, kind, true) }
    }
    let uris = map_get(filter, "resourceSubscriptions") ?? []
    if typeof(uris) == "List" && len(uris) > 0 => map_set(out, "resourceSubscriptions", uris) else => out
}

share fn subscription_ack(subscription_id, filter: Map) -> Map =
    rpc_notification("notifications/subscriptions/acknowledged", #{
        "_meta": map_set(#{}, META_SUBSCRIPTION_ID, subscription_id),
        "notifications": filter,
    })

fn event_matches_filter(filter: Map, method: String, params: Map) -> Bool =
    if method == "notifications/tools/list_changed" => map_get(filter, "toolsListChanged") ?? false
    else if method == "notifications/prompts/list_changed" => map_get(filter, "promptsListChanged") ?? false
    else if method == "notifications/resources/list_changed" => map_get(filter, "resourcesListChanged") ?? false
    else if method == "notifications/resources/updated" =>
        contains(map_get(filter, "resourceSubscriptions") ?? [], map_get(params, "uri") ?? "")
    else => false

/// Holds who listens to what. Give it to `new_server` as `broker`, and call
/// `(broker.publish)(method, params)` from any thread when something changes.
///
/// `subscribe` answers a key for `unsubscribe`. The subscription id on the wire
/// is the client's request id, which two clients can share, so it is not the
/// key. A sink runs on the thread that publishes, so it cannot use a cell: send
/// on a channel instead.
share fn new_broker() = {
    let subs = shared.new(#{})
    {
        subscribe: (request_id, filter: Map, sink) -> String => {
            let key = crypto.random_hex(8)
            let entry = { id: request_id, filter: normalize_subscription_filter(filter), sink: sink }
            shared.swap(subs, (m) => map_set(m, key, entry))
            key
        },
        unsubscribe: (key: String) => { shared.swap(subs, (m) => map_remove(m, key)); () },
        publish: (method: String, params = #{}) -> Int => {
            let current = shared.get(subs)
            let listeners = map(map_keys(current), (k) => map_get(current, k))
                |> filter((entry) => event_matches_filter(entry.filter, method, params))
            for entry in listeners {
                let tagged = map_set(map_get(params, "_meta") ?? #{}, META_SUBSCRIPTION_ID, entry.id)
                (entry.sink)(rpc_notification(method, map_set(params, "_meta", tagged)))
            }
            len(listeners)
        },
        count: () -> Int => len(map_keys(shared.get(subs))),
    }
}
