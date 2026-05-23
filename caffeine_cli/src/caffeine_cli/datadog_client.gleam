/// Minimal Datadog API client used by `caffeine ingest`.
///
/// Scope is deliberately narrow: list every SLO once, in one page, with
/// enough fields to (a) recognize SLOs Caffeine already manages and (b)
/// scaffold .caffeine source for the rest. Live SLI / history fetching
/// is the LSP's job — see `lsp/vendors/datadog_client.ts`.
import envoy
import gleam/dynamic/decode
import gleam/http/request
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

/// Datadog API credentials, loaded from env or `.env` in the cwd.
pub type Credentials {
  Credentials(api_key: String, app_key: String, site: String)
}

/// One SLO threshold: a target % against a rolling window (e.g. 99.9 over 30d).
pub type Threshold {
  Threshold(timeframe: String, target: Float)
}

/// The SLI body of a metric-based SLO. Other Datadog SLO types
/// (monitor, time_slice) decode as `Unsupported(kind)`; the ingest
/// command lists them at the end of its run.
pub type Sli {
  MetricSli(numerator: String, denominator: String)
  Unsupported(kind: String)
}

/// A Datadog SLO, decoded into the fields ingest cares about.
pub type Slo {
  Slo(
    id: String,
    name: String,
    description: String,
    tags: List(String),
    thresholds: List(Threshold),
    sli: Sli,
  )
}

// --- Credentials -----------------------------------------------------------

/// Read DD_API_KEY / DD_APP_KEY / DD_SITE from the process env, falling back
/// to a `.env` file in the given directory. Mirrors `loadEnvFile` /
/// `getDatadogCredentials` in `lsp/vendors/types.ts`.
pub fn load_credentials(cwd: String) -> Result(Credentials, String) {
  case read_from_env() {
    Some(c) -> Ok(c)
    None -> {
      load_dotenv(cwd)
      case read_from_env() {
        Some(c) -> Ok(c)
        None ->
          Error(
            "Datadog credentials not found. Set DD_API_KEY and DD_APP_KEY"
            <> " (and optionally DD_SITE) in the environment or a .env file.",
          )
      }
    }
  }
}

fn read_from_env() -> Option(Credentials) {
  case nonempty("DD_API_KEY"), nonempty("DD_APP_KEY") {
    Some(api), Some(app) -> {
      let site = nonempty("DD_SITE") |> option.unwrap("datadoghq.com")
      Some(Credentials(api_key: api, app_key: app, site: site))
    }
    _, _ -> None
  }
}

fn nonempty(name: String) -> Option(String) {
  case envoy.get(name) {
    Ok(v) ->
      case string.trim(v) {
        "" -> None
        _ -> Some(v)
      }
    Error(_) -> None
  }
}

/// Parse `KEY=value` lines from `<dir>/.env` and stash them in the process env.
/// Silently no-ops if the file is missing.
@internal
pub fn load_dotenv(dir: String) -> Nil {
  let path = case string.ends_with(dir, "/") {
    True -> dir <> ".env"
    False -> dir <> "/.env"
  }
  case simplifile.read(path) {
    Error(_) -> Nil
    Ok(contents) ->
      contents
      |> string.split("\n")
      |> list.each(apply_env_line)
  }
}

fn apply_env_line(line: String) -> Nil {
  let trimmed = string.trim(line)
  case trimmed == "" || string.starts_with(trimmed, "#") {
    True -> Nil
    False ->
      case string.split_once(trimmed, "=") {
        Error(_) -> Nil
        Ok(#(key, raw_value)) -> {
          let key = string.trim(key)
          let value = strip_quotes(string.trim(raw_value))
          envoy.set(key, value)
          Nil
        }
      }
  }
}

fn strip_quotes(value: String) -> String {
  case
    string.starts_with(value, "\"")
    && string.ends_with(value, "\"")
    || string.starts_with(value, "'")
    && string.ends_with(value, "'")
  {
    True -> string.slice(value, 1, string.length(value) - 2)
    False -> value
  }
}

// --- List SLOs -------------------------------------------------------------

/// Page size for the Datadog list endpoint. The LSP client uses the same
/// cap and warns when results hit it; we mirror that behavior.
pub const list_page_size: Int = 1000

/// Fetch SLOs from Datadog. Returns the raw decoded list — the caller
/// (ingest) filters out already-managed entries and walks the rest.
pub fn list_slos(creds: Credentials) -> Result(List(Slo), String) {
  let url =
    "https://api."
    <> creds.site
    <> "/api/v1/slo?limit="
    <> int.to_string(list_page_size)

  use req <- result.try(
    request.to(url) |> result.replace_error("invalid Datadog API url: " <> url),
  )
  let req =
    req
    |> request.set_header("DD-API-KEY", creds.api_key)
    |> request.set_header("DD-APPLICATION-KEY", creds.app_key)
    |> request.set_header("Content-Type", "application/json")

  use resp <- result.try(
    httpc.send(req)
    |> result.map_error(fn(err) {
      "Datadog request failed: " <> string.inspect(err)
    }),
  )

  case resp.status {
    200 -> decode_list_body(resp.body)
    code ->
      Error(
        "Datadog list returned HTTP "
        <> int.to_string(code)
        <> ": "
        <> truncate(resp.body, 200),
      )
  }
}

fn truncate(s: String, n: Int) -> String {
  case string.length(s) > n {
    True -> string.slice(s, 0, n) <> "..."
    False -> s
  }
}

// --- Decoding --------------------------------------------------------------

@internal
pub fn decode_list_body(body: String) -> Result(List(Slo), String) {
  json.parse(body, list_decoder())
  |> result.map_error(fn(err) {
    "Could not decode Datadog response: " <> string.inspect(err)
  })
}

fn list_decoder() -> decode.Decoder(List(Slo)) {
  use slos <- decode.field("data", decode.list(slo_decoder()))
  decode.success(slos)
}

fn slo_decoder() -> decode.Decoder(Slo) {
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  use description <- decode.optional_field("description", "", decode.string)
  use tags <- decode.optional_field("tags", [], decode.list(decode.string))
  use thresholds <- decode.optional_field(
    "thresholds",
    [],
    decode.list(threshold_decoder()),
  )
  use kind <- decode.optional_field("type", "unknown", decode.string)
  use sli_from_query <- decode.optional_field(
    "query",
    Unsupported(kind: "no_query"),
    sli_decoder(),
  )
  let sli = case kind, sli_from_query {
    "metric", MetricSli(..) -> sli_from_query
    "metric", _ -> Unsupported(kind: "metric_without_query")
    _, _ -> Unsupported(kind: kind)
  }
  decode.success(Slo(
    id: id,
    name: name,
    description: description,
    tags: tags,
    thresholds: thresholds,
    sli: sli,
  ))
}

fn threshold_decoder() -> decode.Decoder(Threshold) {
  use timeframe <- decode.field("timeframe", decode.string)
  use target <- decode.field("target", float_or_int())
  decode.success(Threshold(timeframe: timeframe, target: target))
}

/// Datadog returns `target` as a number; permit Int or Float on the wire.
fn float_or_int() -> decode.Decoder(Float) {
  decode.one_of(decode.float, or: [decode.int |> decode.map(int.to_float)])
}

fn sli_decoder() -> decode.Decoder(Sli) {
  let metric = {
    use n <- decode.field("numerator", decode.string)
    use d <- decode.field("denominator", decode.string)
    decode.success(MetricSli(numerator: n, denominator: d))
  }
  decode.one_of(metric, or: [decode.success(Unsupported(kind: "non_metric"))])
}

// --- Identity tags ---------------------------------------------------------

/// Caffeine identity, reconstructed from a Datadog SLO's tags. Mirrors
/// `parseCaffeineIdentity` in `lsp/vendors/datadog_client.ts`. Only present
/// when all four tags (org, team, service, expectation) are set — partial
/// matches are treated as "not yet managed by Caffeine".
pub type CaffeineIdentity {
  CaffeineIdentity(
    org: String,
    team: String,
    service: String,
    expectation: String,
  )
}

/// Parse the four caffeine identity tags from a tag list. Returns `None`
/// when any of them is missing.
pub fn parse_caffeine_identity(tags: List(String)) -> Option(CaffeineIdentity) {
  case
    tag_value(tags, "org"),
    tag_value(tags, "team"),
    tag_value(tags, "service"),
    tag_value(tags, "expectation")
  {
    Some(o), Some(t), Some(s), Some(e) ->
      Some(CaffeineIdentity(org: o, team: t, service: s, expectation: e))
    _, _, _, _ -> None
  }
}

/// True when an SLO is already managed by Caffeine — either tagged
/// `managed_by:caffeine` directly, or carrying the four identity tags
/// that the codegen pipeline emits.
pub fn is_caffeine_managed(slo: Slo) -> Bool {
  list.contains(slo.tags, "managed_by:caffeine")
  || option.is_some(parse_caffeine_identity(slo.tags))
}

/// Find the value of the first `key:value` tag with the given key.
pub fn tag_value(tags: List(String), key: String) -> Option(String) {
  let prefix = key <> ":"
  case list.find(tags, fn(t) { string.starts_with(t, prefix) }) {
    Ok(tag) -> Some(string.drop_start(tag, string.length(prefix)))
    Error(_) -> None
  }
}
