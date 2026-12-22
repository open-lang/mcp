//! Extensions of the protocol, with Tasks and MCP Apps.

use lib.error { McpError, MethodNotFound, InvalidParams, error_to_rpc }
use lib.protocol_meta { text_content }

share let EXT_TASKS_ID = "io.modelcontextprotocol/tasks"
share let EXT_APPS_ID = "io.modelcontextprotocol/ui"

share fn define_extension(id: String, spec = {}) = {
    id: id,
    capabilities: spec.capabilities ?? #{},
    methods: spec.methods ?? #{},
}

fn is_open(status: String) -> Bool = status == "working" || status == "input_required"

/// Tasks: a tool that takes long answers `(tasks.start)(ctx)` at once, does its
/// work in a `spawn`, and ends with `complete` or `fail`. The client polls.
/// Tasks live in this process and are gone `ttl_ms` after they start.
share fn tasks_extension(opts = {}) = {
    let ttl_ms = opts.ttl_ms ?? 3600000
    let poll_ms = opts.poll_interval_ms ?? 1000
    let tasks = shared.new(#{})
    let read = (id: String) => map_get(shared.get(tasks), id)
    let expired = (task) => time.now_ms() - task.started_ms > ttl_ms
    let change = (id: String, fields: Map) => { shared.swap(tasks, (m) => {
        let task = map_get(m, id)
        // A task that has ended stays as it ended.
        if task == () || !is_open(task.wire.status) => m
        else => map_set(m, id, { ...task, wire: map_merge(map_merge(task.wire, fields), #{ "lastUpdatedAt": dates.stamp_ms() }) })
    }); () }
    // Another caller's task and a task that never was get the same answer.
    let find = (ctx, params) -> Result<Any, McpError> => {
        let id = to_string(map_get(params, "taskId") ?? "")
        let task = read(id)
        if task == () || expired(task) || task.principal != (map_get(ctx, "principal") ?? "anonymous") =>
            Err(InvalidParams(`unknown task ${id}`, ()))
        else => Ok(task)
    }
    let ext = define_extension(EXT_TASKS_ID, {
        methods: #{
            "tasks/get": (ctx, params) -> Result<Map, McpError> => Ok((find(ctx, params)?).wire),
            "tasks/update": (ctx, params) -> Result<Map, McpError> => {
                let id = (find(ctx, params)?).wire.taskId
                let given = map_get(params, "inputResponses") ?? #{}
                shared.swap(tasks, (m) => {
                    let task = map_get(m, id)
                    if task == () || task.wire.status != "input_required" => return m
                    let mut waiting = task.wire.inputRequests
                    let mut responses = task.responses
                    for key in map_keys(given) {
                        if map_has_key(waiting, key) => {
                            waiting = map_remove(waiting, key)
                            responses = map_set(responses, key, map_get(given, key))
                        }
                    }
                    let base = map_set(task.wire, "lastUpdatedAt", dates.stamp_ms())
                    let wire = if len(map_keys(waiting)) > 0 => map_set(base, "inputRequests", waiting)
                        else => map_set(map_remove(base, "inputRequests"), "status", "working")
                    map_set(m, id, { ...task, wire: wire, responses: responses })
                })
                Ok(#{})
            },
            "tasks/cancel": (ctx, params) -> Result<Map, McpError> => {
                change((find(ctx, params)?).wire.taskId, #{ "status": "cancelled" })
                Ok(#{})
            },
        },
    })
    {
        ...ext,
        start: (ctx, message = ()) -> Map => {
            let id = crypto.random_hex(16)
            let now = dates.stamp_ms()
            let mut wire = #{
                "taskId": id, "status": "working", "createdAt": now, "lastUpdatedAt": now,
                "ttlMs": ttl_ms, "pollIntervalMs": poll_ms,
            }
            if message != () => { wire = map_set(wire, "statusMessage", message) }
            let task = { wire: wire, principal: map_get(ctx, "principal") ?? "anonymous", started_ms: time.now_ms(), responses: #{} }
            shared.swap(tasks, (m) => {
                let kept = fold(map_keys(m), #{}, (acc, k) => if expired(map_get(m, k)) => acc else => map_set(acc, k, map_get(m, k)))
                map_set(kept, id, task)
            })
            map_set(wire, "resultType", "task")
        },
        complete: (id: String, result) => change(id, #{
            "status": "completed",
            "result": if typeof(result) == "String" => #{ "content": [text_content(result)] } else => result,
        }),
        fail: (id: String, err: McpError) => change(id, #{ "status": "failed", "error": error_to_rpc(err) }),
        // Each key is for one request over the life of the task.
        need_input: (id: String, requests: Map) => change(id, #{ "status": "input_required", "inputRequests": requests }),
        responses: (id: String) -> Map => {
            let task = read(id)
            if task == () => #{} else => task.responses
        },
        status: (id: String) -> String | () => {
            let task = read(id)
            if task == () => () else => task.wire.status
        },
    }
}

share let APP_MIME_TYPE = "text/html;profile=mcp-app"

/// MCP Apps: a tool names an HTML resource that shows its result.
share fn apps_extension(opts = {}) =
    define_extension(EXT_APPS_ID, { capabilities: opts.capabilities ?? #{} })

/// The `meta` of a tool that an app shows.
share fn app_ui_meta(resource_uri: String, opts = {}) -> Map = {
    let ui = #{ "resourceUri": resource_uri }
    #{ "ui": if opts.visibility != () => map_set(ui, "visibility", opts.visibility) else => ui }
}

/// The `meta` of the app's own resource.
share fn app_resource_meta(opts = {}) -> Map = {
    let mut ui = #{}
    if opts.csp != () => { ui = map_set(ui, "csp", opts.csp) }
    if opts.permissions != () => { ui = map_set(ui, "permissions", opts.permissions) }
    #{ "ui": ui }
}

share fn dispatch_extension(extensions: [Any], method: String, ctx, params: Map) -> Result<Map, McpError> = {
    for ext in extensions {
        let handler = map_get(ext.methods, method)
        if handler != () => return handler(ctx, params)
    }
    Err(MethodNotFound(method))
}
