//! mcp: Model Context Protocol servers and clients, for the 2026-07-28 revision
//! of the protocol and, when asked, the four before it.

use lib.macro
share use lib.macro { tool }

share use lib.error {
    RPC_PARSE_ERROR, RPC_INVALID_REQUEST, RPC_METHOD_NOT_FOUND, RPC_INVALID_PARAMS,
    RPC_INTERNAL_ERROR, RPC_HEADER_MISMATCH, RPC_MISSING_CLIENT_CAPABILITY, RPC_UNSUPPORTED_PROTOCOL_VERSION,
    McpError,
    ParseError, InvalidRequest, MethodNotFound, InvalidParams, UnsupportedProtocolVersion,
    HeaderMismatch, MissingClientCapability, HttpError,
    ToolNotFound, ResourceNotFound, ToolFailed, Cancelled, TransportError, AuthError, ProtocolError,
    format_mcp_error, error_to_rpc, rpc_to_error,
}
share use lib.protocol_meta {
    MCP_VERSION_LATEST, MCP_VERSION_LEGACY, MCP_VERSIONS_LEGACY, MCP_SUPPORTED_VERSIONS,
    META_PROTOCOL_VERSION, META_CLIENT_CAPABILITIES, META_CLIENT_INFO,
    META_SERVER_INFO, META_SUBSCRIPTION_ID, META_LOG_LEVEL,
    HEADER_PROTOCOL_VERSION, HEADER_METHOD, HEADER_NAME, HEADER_SESSION_ID,
    icon, tool_annotations, text_content, image_content, resource_link, embedded_resource,
    with_request_meta, encode_header_value, decode_header_value, server_info_of,
}
share use lib.jsonrpc {
    JSONRPC_VERSION, deep_to_map, parse_rpc_message, rpc_request, rpc_notification, rpc_result, rpc_error, encode_rpc,
}
share use lib.handle { mint_handle, verify_handle }
share use lib.tool { define_tool, tool_descriptor, invoke_tool, fail_tool }
share use lib.resource {
    define_resource, resource_descriptor, define_resource_template, template_descriptor,
    match_uri_template, read_resource_entry,
}
share use lib.prompt { define_prompt, prompt_descriptor, prompt_message }
share use lib.elicit { elicit_form_request, elicit_url_request, input_required, decode_elicitation_result }
share use lib.subscribe { normalize_subscription_filter, subscription_ack, new_broker }
share use lib.extension {
    EXT_TASKS_ID, EXT_APPS_ID, APP_MIME_TYPE,
    define_extension, tasks_extension, apps_extension, app_ui_meta, app_resource_meta, dispatch_extension,
}
share use lib.auth { protected_resource_metadata, www_authenticate_header, verify_bearer_request }
share use lib.server {
    new_server, add_tool, add_resource, add_resource_template, add_prompt, add_extension,
    use_tool_middleware, with_compat, server_info, server_capabilities, handle_discover,
    with_tool_logging, with_tool_policy, handle_request,
}
share use lib.compat {
    enable_legacy_compat, legacy_initialize_request, legacy_initialized_notification,
    is_legacy_fallback_error, request_protocol_version,
}
share use lib.stdio { serve_stdio }
share use lib.http_transport { http_handler, serve_http }
share use lib.client {
    connect_memory, connect_stdio, connect_http,
    discover, send_rpc, list_tools, call_tool, get_task, update_task, cancel_task, list_resources, list_resource_templates,
    read_resource, list_prompts, get_prompt, listen, close_client,
}
