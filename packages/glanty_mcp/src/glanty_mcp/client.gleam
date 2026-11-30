//// Holding a connection open: initialize, list the tools, call one.
////
//// This is the only module in the package that keeps state, and it keeps the
//// least it can: the next request id, and the session id an HTTP server
//// assigned. The transport is a function the caller supplies, so a connection
//// over stdio and one over HTTP are the same type here.
////
//// The transport is a plain function rather than a `Want` state machine on
//// purpose. `glanty/runtime` is a machine because one loop has to serve three
//// drivers; a tool call happens inside a driver that has already been chosen,
//// so a machine here would have exactly one driver and only the cost.

import glanty/core
import glanty_mcp.{type ToolSpec}
import gleam/list
import gleam/result

/// Move one frame and bring back what the server answered.
///
/// `Error` means the bytes did not make it: the process died, the connection
/// dropped, or it timed out. An answer the server actually sent comes back as
/// `Ok`, even when it is a JSON-RPC error, because that is a frame the client
/// can read.
pub type Transport =
  fn(String) -> Result(String, String)

/// A connection that has completed `initialize`.
pub opaque type Client {
  Client(
    server: String,
    transport: Transport,
    info: glanty_mcp.ServerInfo,
    next_id: Int,
  )
}

/// Open a connection: `initialize`, then the `initialized` notification.
///
/// `server` is the name the server was configured under. It namespaces the
/// tools and routes calls back, so it is carried here rather than taken from
/// what the server says about itself.
pub fn connect(
  server: String,
  transport: Transport,
  client: glanty_mcp.ClientInfo,
) -> Result(Client, glanty_mcp.Error) {
  let call = glanty_mcp.initialize(1, client)
  use frame <- result.try(
    transport(call.body) |> result.map_error(glanty_mcp.TransportFailed),
  )
  use info <- result.try(glanty_mcp.server_info(frame))
  // The notification has no reply, so a transport that reports one is not an
  // error — there is simply nothing to read.
  let _acknowledged = result.is_ok(transport(glanty_mcp.initialized().body))
  Ok(Client(server: server, transport: transport, info: info, next_id: 2))
}

/// What the server said about itself.
pub fn info(client: Client) -> glanty_mcp.ServerInfo {
  client.info
}

/// The name the server was configured under.
pub fn server(client: Client) -> String {
  client.server
}

/// The tools this server offers.
pub fn tools(
  client: Client,
) -> #(Client, Result(List(ToolSpec), glanty_mcp.Error)) {
  let #(client, id) = next(client)
  let call = glanty_mcp.list_tools(id)
  case client.transport(call.body) {
    Error(reason) -> #(client, Error(glanty_mcp.TransportFailed(reason)))
    Ok(frame) -> #(client, glanty_mcp.tool_specs(client.server, frame))
  }
}

/// Invoke one tool.
///
/// Every failure is a `core.ToolFailure`, so a dead server cannot end a run:
/// the failure reaches the model as a failed `ToolResultMessage` and it can try
/// something else.
pub fn call(
  client: Client,
  name: String,
  arguments: String,
) -> #(Client, Result(String, core.ToolFailure)) {
  call_keeping(client, name, arguments, glanty_mcp.described)
}

/// Invoke one tool, letting `keep` decide what an image or other attachment in
/// the reply becomes. See `glanty_mcp.tool_result_keeping`.
pub fn call_keeping(
  client: Client,
  name: String,
  arguments: String,
  keep: fn(glanty_mcp.Attachment) -> String,
) -> #(Client, Result(String, core.ToolFailure)) {
  let #(client, id) = next(client)
  case glanty_mcp.call_tool(id, name, arguments) {
    // Refused before anything was sent: the model wrote arguments that are not
    // a JSON object.
    Error(failure) -> #(client, Error(failure))
    Ok(call) ->
      case client.transport(call.body) {
        Error(reason) -> #(
          client,
          Error(core.ToolFailed("mcp transport failed: " <> reason)),
        )
        Ok(frame) -> #(client, glanty_mcp.tool_result_keeping(frame, keep))
      }
  }
}

/// A request id no earlier request used. JSON-RPC requires them to be distinct
/// within a connection.
fn next(client: Client) -> #(Client, Int) {
  #(Client(..client, next_id: client.next_id + 1), client.next_id)
}

// --- Connecting to several servers -------------------------------------------

/// One connected server, or why it could not be reached.
pub type Attempt {
  Connected(client: Client, specs: List(ToolSpec))
  Unreachable(server: String, reason: String)
}

/// Connect to one server and list its tools in one step.
///
/// A server that cannot be reached is reported rather than raised: the agent
/// starts without that server's tools, which is the whole point — MCP being
/// down should not keep the agent from running.
pub fn open(
  server: String,
  transport: Transport,
  info: glanty_mcp.ClientInfo,
) -> Attempt {
  case connect(server, transport, info) {
    Error(error) ->
      Unreachable(server: server, reason: glanty_mcp.error_to_string(error))
    Ok(client) ->
      case tools(client) {
        #(_, Error(error)) ->
          Unreachable(server: server, reason: glanty_mcp.error_to_string(error))
        #(client, Ok(specs)) -> Connected(client: client, specs: specs)
      }
  }
}

/// The specs of every server that was reached.
pub fn specs(attempts: List(Attempt)) -> List(ToolSpec) {
  list.flat_map(attempts, fn(attempt) {
    case attempt {
      Connected(specs:, ..) -> specs
      Unreachable(..) -> []
    }
  })
}

/// The clients that were reached.
pub fn clients(attempts: List(Attempt)) -> List(Client) {
  list.filter_map(attempts, fn(attempt) {
    case attempt {
      Connected(client:, ..) -> Ok(client)
      Unreachable(..) -> Error(Nil)
    }
  })
}

/// One line per server that could not be reached, for a caller to warn with.
pub fn warnings(attempts: List(Attempt)) -> List(String) {
  list.filter_map(attempts, fn(attempt) {
    case attempt {
      Unreachable(server:, reason:) ->
        Ok("mcp server " <> server <> " is unavailable: " <> reason)
      Connected(..) -> Error(Nil)
    }
  })
}

/// Find the client a spec's calls go to.
pub fn route(clients: List(Client), spec: ToolSpec) -> Result(Client, Nil) {
  list.find(clients, fn(client) { client.server == spec.server })
}

/// A one line rendering of a connection, for traces and logs.
pub fn describe(client: Client) -> String {
  client.server
  <> " ("
  <> client.info.name
  <> " "
  <> client.info.version
  <> ", mcp "
  <> client.info.protocol_version
  <> ")"
}
