# Changelog

## 0.2.0

- Needs olang 1.2.2 or newer.
- The README says where `@tool` works in a packaged program: in the main file. It said it never does.

## 0.1.1

- `define_tool` reads `input` and `output`, as `@tool` does: a codec, or a record of fields. It used to ignore them, so the arguments were not checked and clients saw an empty schema. Anything else there is an error.
- Needs olang 1.2.0 or newer.
- A server with `enable_legacy_compat` answers clients of 2025-06-18, 2025-03-26 and 2024-11-05 as well as 2025-11-25, each in the revision it asks for. `with_compat` names only some of them.

## 0.1.0

The first release.

- Servers and clients for the 2026-07-28 revision of the protocol, over stdio, HTTP and in memory.
- Tools with checked arguments and results. `@tool` writes a struct for each.
- Resources, resource templates and prompts.
- Input from the person in the middle of a call.
- The tasks and apps extensions.
- Subscriptions to changed lists and resources.
- Bearer tokens with protected resource metadata, and signed handles.
- Clients of the 2025-11-25 revision, when a server allows them, and fallback to it in the client.
