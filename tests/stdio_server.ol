//! The server that the stdio test starts.

use index { define_tool, new_server, add_tool, new_broker, serve_stdio }

let broker = new_broker()
let touch = define_tool({
    name: "touch",
    run: (ctx, args) => Ok(`${(broker.publish)("notifications/tools/list_changed")} heard`),
})
serve_stdio(new_server({ name: "stdio-test", broker: broker }) |> add_tool(touch))
