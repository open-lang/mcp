//! MCP 2026-07-28 subscriptions/listen filter model and change notification broker.

use lib.protocol_meta { META_SUBSCRIPTION_ID }
use lib.jsonrpc { rpc_notification }

share fn normalize_subscription_filter(params: Map) -> Map = #{
    "toolsListChanged": map_get(params, "toolsListChanged") ?? false,
    "promptsListChanged": map_get(params, "promptsListChanged") ?? false,
    "resourcesListChanged": map_get(params, "resourcesListChanged") ?? false,
    "resourceSubscriptions": map_get(params, "resourceSubscriptions") ?? [],
}

share fn subscription_ack(subscription_id: String, filter: Map) -> Map =
    rpc_notification("notifications/subscriptions/acknowledged", #{
        "_meta": map_set(#{}, META_SUBSCRIPTION_ID, subscription_id),
        "filter": filter,
    })

fn event_matches_filter(filter: Map, method: String, params: Map) -> Bool = {
    if method == "notifications/tools/list_changed" => filter.toolsListChanged ?? false
    else if method == "notifications/prompts/list_changed" => filter.promptsListChanged ?? false
    else if method == "notifications/resources/list_changed" => filter.resourcesListChanged ?? false
    else if method == "notifications/resources/updated" => {
        let uri = map_get(params, "uri") ?? ""
        contains(filter.resourceSubscriptions ?? [], uri)
    }
    else => false
}

share fn new_broker() = {
    let seq = cell(0)
    let subs = cell(#{})
    {
        subscribe: (filter: Map, sink, ack_sink = ()) -> String => {
            let n = cell.get(seq) + 1
            cell.set(seq, n)
            let sub_id = `sub_${n}`
            let norm = normalize_subscription_filter(filter)
            cell.update(subs, (m) => map_set(m, sub_id, { filter: norm, sink }))
            let target_ack = if ack_sink != () => ack_sink else => sink
            target_ack(subscription_ack(sub_id, norm))
            sub_id
        },
        unsubscribe: (sub_id: String) => {
            cell.update(subs, (m) => {
                let mut next = #{}
                for k in map_keys(m) {
                    if k != sub_id => { next = map_set(next, k, map_get(m, k)) }
                }
                next
            })
        },
        publish: (method: String, params = #{}) -> Int => {
            let current = cell.get(subs)
            let mut delivered = 0
            for sub_id in map_keys(current) {
                let entry = map_get(current, sub_id)
                if event_matches_filter(entry.filter, method, params) => {
                    let existing_meta = map_get(params, "_meta") ?? #{}
                    let tagged_params = map_set(params, "_meta", map_set(existing_meta, META_SUBSCRIPTION_ID, sub_id))
                    (entry.sink)(rpc_notification(method, tagged_params))
                    delivered = delivered + 1
                }
            }
            delivered
        },
        count: () -> Int => len(map_keys(cell.get(subs))),
    }
}
