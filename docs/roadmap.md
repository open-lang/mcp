# Roadmap

mcp has servers and clients for the Model Context Protocol. The current version is 0.1.0, and the [changelog](../CHANGELOG.md) says what it has.

## Releases

| Release | Theme | Needs olang | Done when |
|---|---|---|---|
| 0.2, 28 February 2027 | Works with other implementations | 1.1.3 | it passes against an official SDK in both directions |
| 0.3, 15 August 2027 | Open connections over HTTP | 1.4.0 | an HTTP subscription stays open and carries events |

## 0.2

| Item | Evidence | Done when |
|---|---|---|
| Test against another implementation | the tests run this library's client against its own server | the server passes with an official SDK's client, and the client with an official SDK's server | <!-- MCP-2 -->
| Older revisions for legacy clients | `with_compat` serves 2025-11-25 only | a server can name the older revisions it takes | <!-- MCP-3 -->
| Pages for long lists on the server | the server answers the whole list | `new_server` takes a page size | <!-- MCP-4 -->
| `completion/complete` | a client cannot ask for suggested values | a prompt argument and a template parameter can name a function that suggests values | <!-- MCP-5 -->

## 0.3

| Item | Evidence | Done when |
|---|---|---|
| Open subscriptions and progress over HTTP | olang's `http.serve` sends whole responses | an HTTP subscription stays open and carries events | <!-- MCP-6 -->
| Task notifications in subscriptions | a client polls `tasks/get` | `subscriptions/listen` takes `taskIds` and sends `notifications/tasks` | <!-- MCP-7 -->
