//! Formal MCP 2026-07-28 Extensions registry plus Tasks and MCP Apps extensions.

use lib.error { McpError, MethodNotFound, InvalidParams }

share let EXT_TASKS_ID = "io.modelcontextprotocol/tasks"
share let EXT_APPS_ID = "io.modelcontextprotocol/apps"

share fn define_extension(id: String, spec = {}) = {
    id,
    capabilities: spec.capabilities ?? #{},
    methods: spec.methods ?? #{},
}

share fn tasks_extension() = {
    let seq = cell(0)
    let tasks = cell(#{})
    let create_task = (ctx, params) -> Result<Map, McpError> => {
        let n = cell.get(seq) + 1
        cell.set(seq, n)
        let tid = `task_${n}`
        let principal = map_get(ctx, "principal") ?? "anonymous"
        let record = #{
            "taskId": tid,
            "status": "working",
            "principal": principal,
            "result": (),
        }
        cell.update(tasks, (m) => map_set(m, tid, record))
        Ok(#{ "taskId": tid, "status": "working" })
    }
    let get_task = (ctx, params) -> Result<Map, McpError> => {
        let tid = to_string(map_get(params, "taskId") ?? "")
        let found = map_get(cell.get(tasks), tid)
        if found == () => return Err(InvalidParams(`unknown task '${tid}'`, ()))
        let caller = map_get(ctx, "principal") ?? "anonymous"
        if found.principal != caller => return Err(InvalidParams(`task '${tid}' belongs to another principal`, ()))
        Ok(#{ "taskId": found.taskId, "status": found.status, "result": found.result })
    }
    let cancel_task = (ctx, params) -> Result<Map, McpError> => {
        let tid = to_string(map_get(params, "taskId") ?? "")
        let found = map_get(cell.get(tasks), tid)
        if found == () => return Err(InvalidParams(`unknown task '${tid}'`, ()))
        let caller = map_get(ctx, "principal") ?? "anonymous"
        if found.principal != caller => return Err(InvalidParams(`task '${tid}' belongs to another principal`, ()))
        let updated = map_set(found, "status", "cancelled")
        cell.update(tasks, (m) => map_set(m, tid, updated))
        Ok(#{ "taskId": tid, "status": "cancelled" })
    }
    let ext = define_extension(EXT_TASKS_ID, {
        capabilities: #{ "supported": true },
        methods: #{
            "tasks/create": create_task,
            "tasks/get": get_task,
            "tasks/cancel": cancel_task,
        },
    })
    {
        ...ext,
        complete: (tid: String, result) => {
            let found = map_get(cell.get(tasks), tid)
            if found != () => {
                let updated = found |> map_set("status", "completed") |> map_set("result", result)
                cell.update(tasks, (m) => map_set(m, tid, updated))
            }
        },
    }
}

share fn apps_extension(opts = {}) =
    define_extension(EXT_APPS_ID, {
        capabilities: #{ "mimeTypes": opts.mimeTypes ?? ["text/html+mcp"] },
        methods: #{},
    })

share fn app_ui_meta(resource_uri: String, opts = {}) -> Map = {
    let mut ui = #{ "resourceUri": resource_uri }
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
