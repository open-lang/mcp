//! The server that the HTTP test starts. Its argument is the port.

use index { define_tool, new_server, add_tool, add_extension, new_broker, tasks_extension, serve_http }

let tasks = tasks_extension()
let slow = define_tool({
    name: "slow",
    run: (ctx, args) => {
        let started = (tasks.start)(ctx)
        let _work = spawn {
            time.sleep(50)
            (tasks.complete)(started.taskId, "done")
        }
        Ok(started)
    },
})
let server = new_server({ name: "http-test", broker: new_broker() }) |> add_tool(slow) |> add_extension(tasks)
println("ready")
let _ = os.flush()
unwrap(serve_http(server, { port: unwrap(str.parse_int(last(os.args()))) }))
