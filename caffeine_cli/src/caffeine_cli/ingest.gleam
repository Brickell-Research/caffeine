/// Implementation of `caffeine ingest` — pull Datadog SLOs that aren't
/// yet managed by Caffeine and scaffold .caffeine source for them.
///
/// Pure transformation helpers (slugify, file paths, source emission)
/// are exposed via `@internal pub` so the test suite can exercise them
/// without needing live HTTP or stdin.
import caffeine_cli/datadog_client.{
  type CaffeineIdentity, type Slo, type Threshold, CaffeineIdentity, MetricSli,
  Unsupported,
}
import filepath
import gleam/float
import gleam/int
import gleam/io
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import simplifile

// --- Public entry point ----------------------------------------------------

/// Run `caffeine ingest <measurements_dir> <expectations_dir>`.
/// `cwd` is the directory in which to look for a `.env` file when DD
/// credentials aren't in the process env — the caller passes the
/// current working dir.
pub fn run(positional: List(String), cwd: String) -> Result(Nil, String) {
  use #(meas_dir, exp_dir) <- result.try(parse_args(positional))
  use creds <- result.try(datadog_client.load_credentials(cwd))

  io.println("Fetching SLOs from Datadog (site=" <> creds.site <> ")...")
  use all_slos <- result.try(datadog_client.list_slos(creds))

  let #(managed, unmanaged) =
    list.partition(all_slos, datadog_client.is_caffeine_managed)

  let unmanaged_count = list.length(unmanaged)
  io.println(
    "Found "
    <> int.to_string(unmanaged_count)
    <> " unmanaged SLOs ("
    <> int.to_string(list.length(managed))
    <> " already managed by Caffeine).",
  )
  case list.length(all_slos) >= datadog_client.list_page_size {
    True ->
      io.println(
        "  Warning: response hit the page limit of "
        <> int.to_string(datadog_client.list_page_size)
        <> " — some SLOs may not be visible to ingest.",
      )
    False -> Nil
  }
  case unmanaged_count {
    0 -> {
      io.println("Nothing to ingest.")
      Ok(Nil)
    }
    _ -> {
      let outcome = walk(unmanaged, meas_dir, exp_dir)
      print_summary(outcome)
      Ok(Nil)
    }
  }
}

fn parse_args(positional: List(String)) -> Result(#(String, String), String) {
  case positional {
    [m, e, ..] -> Ok(#(m, e))
    _ -> Error("Usage: caffeine ingest <measurements_dir> <expectations_dir>")
  }
}

// --- Outcome tracking ------------------------------------------------------

pub type Outcome {
  Outcome(
    written: List(String),
    skipped_unsupported: List(#(String, String)),
    skipped_no_threshold: List(String),
    skipped_collision: List(String),
    skipped_user: List(String),
  )
}

fn empty_outcome() -> Outcome {
  Outcome(
    written: [],
    skipped_unsupported: [],
    skipped_no_threshold: [],
    skipped_collision: [],
    skipped_user: [],
  )
}

// --- Walk ------------------------------------------------------------------

fn walk(slos: List(Slo), meas_dir: String, exp_dir: String) -> Outcome {
  let total = list.length(slos)
  list.index_fold(slos, empty_outcome(), fn(acc, slo, idx) {
    handle(slo, idx + 1, total, meas_dir, exp_dir, acc)
  })
}

fn handle(
  slo: Slo,
  index: Int,
  total: Int,
  meas_dir: String,
  exp_dir: String,
  acc: Outcome,
) -> Outcome {
  io.println("")
  io.println(
    "["
    <> int.to_string(index)
    <> "/"
    <> int.to_string(total)
    <> "] '"
    <> slo.name
    <> "' (id: "
    <> slo.id
    <> ")",
  )
  io.println(
    "  tags: "
    <> case slo.tags {
      [] -> "(none)"
      tags -> string.join(tags, ", ")
    },
  )

  case slo.sli, slo.thresholds {
    Unsupported(kind), _ -> {
      io.println(
        "  -> skipped: only metric-based SLOs are supported in v1 (type="
        <> kind
        <> ").",
      )
      Outcome(..acc, skipped_unsupported: [
        #(slo.name, kind),
        ..acc.skipped_unsupported
      ])
    }
    _, [] -> {
      io.println("  -> skipped: SLO has no thresholds.")
      Outcome(..acc, skipped_no_threshold: [
        slo.name,
        ..acc.skipped_no_threshold
      ])
    }
    MetricSli(_, _), _ -> prompt_and_emit(slo, meas_dir, exp_dir, acc)
  }
}

fn prompt_and_emit(
  slo: Slo,
  meas_dir: String,
  exp_dir: String,
  acc: Outcome,
) -> Outcome {
  let hint = identity_hint(slo)

  let org = prompt("  org", hint.org)
  case org {
    "skip" -> {
      io.println("  -> skipped (user).")
      Outcome(..acc, skipped_user: [slo.name, ..acc.skipped_user])
    }
    "" -> {
      io.println("  -> skipped: org is required.")
      Outcome(..acc, skipped_user: [slo.name, ..acc.skipped_user])
    }
    _ -> {
      let team = prompt("  team", hint.team)
      let service = prompt("  service", hint.service)
      let expectation = prompt("  expectation", hint.expectation)
      case team, service, expectation {
        "", _, _ | _, "", _ | _, _, "" -> {
          io.println(
            "  -> skipped: team, service, and expectation are all required.",
          )
          Outcome(..acc, skipped_user: [slo.name, ..acc.skipped_user])
        }
        _, _, _ -> {
          let identity =
            CaffeineIdentity(
              org: org,
              team: team,
              service: service,
              expectation: expectation,
            )
          emit(slo, identity, meas_dir, exp_dir, acc)
        }
      }
    }
  }
}

fn emit(
  slo: Slo,
  identity: CaffeineIdentity,
  meas_dir: String,
  exp_dir: String,
  acc: Outcome,
) -> Outcome {
  let exp_path = expectation_path(exp_dir, identity)
  let meas_path = measurement_path(meas_dir)
  let meas_name = measurement_name(identity)
  let entries =
    expectations_for_thresholds(identity.expectation, slo.thresholds)

  // Read existing files to detect collisions.
  let existing_exp = read_or_empty(exp_path)
  let existing_meas = read_or_empty(meas_path)

  let exp_collision =
    list.any(entries, fn(e) {
      let #(name, _) = e
      contains_top_level_name(existing_exp, name)
    })
  let meas_collision = contains_top_level_name(existing_meas, meas_name)

  case exp_collision, meas_collision {
    True, _ -> {
      io.println(
        "  -> skipped: an expectation with that name already exists in "
        <> exp_path,
      )
      Outcome(..acc, skipped_collision: [slo.name, ..acc.skipped_collision])
    }
    _, True -> {
      io.println(
        "  -> skipped: a measurement named '"
        <> meas_name
        <> "' already exists in "
        <> meas_path,
      )
      Outcome(..acc, skipped_collision: [slo.name, ..acc.skipped_collision])
    }
    False, False -> {
      let meas_text = render_measurement(meas_name, slo.sli)
      let exp_text =
        entries
        |> list.map(fn(e) {
          let #(name, threshold) = e
          render_expectation(name, meas_name, threshold)
        })
        |> string.join("\n\n")
      case write_outputs(meas_path, meas_text, exp_path, exp_text) {
        Error(err) -> {
          io.println("  -> error writing files: " <> err)
          acc
        }
        Ok(_) -> {
          io.println("  -> " <> exp_path)
          Outcome(..acc, written: [exp_path, meas_path, ..acc.written])
        }
      }
    }
  }
}

fn write_outputs(
  meas_path: String,
  meas_text: String,
  exp_path: String,
  exp_text: String,
) -> Result(Nil, String) {
  use _ <- result.try(ensure_parent_dir(meas_path))
  use _ <- result.try(append_section(meas_path, meas_text))
  use _ <- result.try(ensure_parent_dir(exp_path))
  append_section(exp_path, exp_text)
}

fn ensure_parent_dir(path: String) -> Result(Nil, String) {
  let dir = filepath.directory_name(path)
  case dir {
    "" -> Ok(Nil)
    "." -> Ok(Nil)
    _ ->
      simplifile.create_directory_all(dir)
      |> result.map_error(fn(err) {
        "could not create " <> dir <> ": " <> simplifile.describe_error(err)
      })
  }
}

fn append_section(path: String, body: String) -> Result(Nil, String) {
  let existing = read_or_empty(path)
  let separator = case existing {
    "" -> ""
    s ->
      case string.ends_with(s, "\n\n") {
        True -> ""
        False ->
          case string.ends_with(s, "\n") {
            True -> "\n"
            False -> "\n\n"
          }
      }
  }
  let new_content = existing <> separator <> body <> "\n"
  simplifile.write(path, new_content)
  |> result.map_error(fn(err) {
    "could not write " <> path <> ": " <> simplifile.describe_error(err)
  })
}

fn read_or_empty(path: String) -> String {
  case simplifile.read(path) {
    Ok(c) -> c
    Error(_) -> ""
  }
}

// --- Pure helpers (exposed for tests) --------------------------------------

/// Suggested defaults for the four identity tags, derived from
/// existing Datadog tags and the SLO name.
pub type IdentityHint {
  IdentityHint(org: String, team: String, service: String, expectation: String)
}

@internal
pub fn identity_hint(slo: Slo) -> IdentityHint {
  IdentityHint(
    org: option.unwrap(datadog_client.tag_value(slo.tags, "org"), ""),
    team: option.unwrap(datadog_client.tag_value(slo.tags, "team"), ""),
    service: option.unwrap(datadog_client.tag_value(slo.tags, "service"), ""),
    expectation: slugify(slo.name),
  )
}

/// Normalize a free-form Datadog SLO name into a snake_case identifier
/// safe to use as a Caffeine expectation name.
@internal
pub fn slugify(name: String) -> String {
  name
  |> string.lowercase
  |> string.to_graphemes
  |> list.map(fn(c) {
    case is_alnum(c) {
      True -> c
      False -> "_"
    }
  })
  |> string.concat
  |> collapse_underscores
  |> trim_underscores
}

fn is_alnum(c: String) -> Bool {
  case c {
    "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" -> True
    "a" | "b" | "c" | "d" | "e" | "f" | "g" | "h" | "i" | "j" -> True
    "k" | "l" | "m" | "n" | "o" | "p" | "q" | "r" | "s" | "t" -> True
    "u" | "v" | "w" | "x" | "y" | "z" -> True
    _ -> False
  }
}

fn collapse_underscores(s: String) -> String {
  case string.contains(s, "__") {
    True -> collapse_underscores(string.replace(s, "__", "_"))
    False -> s
  }
}

fn trim_underscores(s: String) -> String {
  s
  |> trim_leading_char("_")
  |> trim_trailing_char("_")
}

fn trim_leading_char(s: String, char: String) -> String {
  case string.starts_with(s, char) {
    True -> trim_leading_char(string.drop_start(s, 1), char)
    False -> s
  }
}

fn trim_trailing_char(s: String, char: String) -> String {
  case string.ends_with(s, char) {
    True -> trim_trailing_char(string.drop_end(s, 1), char)
    False -> s
  }
}

/// Where each SLO's measurement entry should be written. All Datadog
/// SLOs land in a single `datadog.caffeine` measurement file (the
/// per-vendor convention used by file_discovery.gleam).
@internal
pub fn measurement_path(meas_dir: String) -> String {
  filepath.join(meas_dir, "datadog.caffeine")
}

/// Where one SLO's expectation entry should be written, given the
/// caller's chosen org/team/service: `<exp_dir>/<org>/<team>/<service>.caffeine`.
@internal
pub fn expectation_path(exp_dir: String, identity: CaffeineIdentity) -> String {
  exp_dir
  |> filepath.join(identity.org)
  |> filepath.join(identity.team)
  |> filepath.join(identity.service <> ".caffeine")
}

/// Name used for the generated measurement entry. Unique per SLO so
/// that emitted measurements never collide across orgs/teams.
@internal
pub fn measurement_name(identity: CaffeineIdentity) -> String {
  identity.org
  <> "_"
  <> identity.team
  <> "_"
  <> identity.service
  <> "_"
  <> identity.expectation
}

/// Datadog SLOs can carry multiple thresholds (e.g. both 7d and 30d on
/// the same SLO). Each becomes its own Caffeine expectation; when more
/// than one is present, the timeframe is appended to the name so the
/// expectations stay distinct.
@internal
pub fn expectations_for_thresholds(
  base_name: String,
  thresholds: List(Threshold),
) -> List(#(String, Threshold)) {
  case thresholds {
    [single] -> [#(base_name, single)]
    _ -> list.map(thresholds, fn(t) { #(base_name <> "_" <> t.timeframe, t) })
  }
}

/// Render a measurement entry for a metric-based SLO. For unsupported
/// SLI shapes returns the empty string — callers should screen those
/// out via the `Unsupported` branch before calling this.
@internal
pub fn render_measurement(name: String, sli: datadog_client.Sli) -> String {
  case sli {
    MetricSli(numerator, denominator) ->
      "\""
      <> name
      <> "\":\n"
      <> "  Requires { }\n"
      <> "  Provides {\n"
      <> "    evaluation: \"numerator / denominator\",\n"
      <> "    indicators: {\n"
      <> "      numerator: \""
      <> escape(numerator)
      <> "\",\n"
      <> "      denominator: \""
      <> escape(denominator)
      <> "\"\n"
      <> "    }\n"
      <> "  }"
    Unsupported(_) -> ""
  }
}

/// Render an expectation entry that references the given measurement.
@internal
pub fn render_expectation(
  name: String,
  measurement_name: String,
  threshold: Threshold,
) -> String {
  "\""
  <> name
  <> "\":\n"
  <> "  Guarantees "
  <> format_target(threshold.target)
  <> "% over "
  <> threshold.timeframe
  <> " window as measured by \""
  <> measurement_name
  <> "\" with: { }"
}

/// Datadog returns the target as a Float (e.g. 99.9). We want the
/// shortest exact representation that round-trips. `float.to_string`
/// emits "99.9", which matches the Caffeine fixture style.
fn format_target(target: Float) -> String {
  float.to_string(target)
}

fn escape(s: String) -> String {
  s
  |> string.replace("\\", "\\\\")
  |> string.replace("\"", "\\\"")
}

/// True when a `.caffeine` file already contains a top-level entry by
/// that name. Conservative — looks for a line that starts with the
/// quoted name followed by a colon, which matches the existing source
/// formatter's output.
@internal
pub fn contains_top_level_name(content: String, name: String) -> Bool {
  let needle = "\"" <> name <> "\":"
  content
  |> string.split("\n")
  |> list.any(fn(line) { string.trim_start(line) |> string.starts_with(needle) })
}

// --- Prompting -------------------------------------------------------------

@external(erlang, "caffeine_cli_ingest_ffi", "prompt")
fn ffi_prompt(prompt: String) -> String

fn prompt(label: String, default: String) -> String {
  let suffix = case default {
    "" -> ": "
    d -> " [" <> d <> "]: "
  }
  let raw = ffi_prompt(label <> suffix)
  let trimmed = string.trim(raw)
  case trimmed, default {
    "", d -> d
    answer, _ -> answer
  }
}

// --- Summary ---------------------------------------------------------------

fn print_summary(outcome: Outcome) -> Nil {
  io.println("")
  io.println("Done.")
  io.println(
    "  wrote "
    <> int.to_string(list.length(list.unique(outcome.written)))
    <> " file(s)",
  )

  case outcome.skipped_unsupported {
    [] -> Nil
    skips -> {
      io.println(
        "  skipped (unsupported SLO type): "
        <> int.to_string(list.length(skips)),
      )
      list.each(skips, fn(s) {
        let #(name, kind) = s
        io.println("    - " <> name <> " (type=" <> kind <> ")")
      })
    }
  }

  case outcome.skipped_no_threshold {
    [] -> Nil
    skips -> {
      io.println(
        "  skipped (no thresholds): " <> int.to_string(list.length(skips)),
      )
      list.each(skips, fn(name) { io.println("    - " <> name) })
    }
  }

  case outcome.skipped_collision {
    [] -> Nil
    skips -> {
      io.println(
        "  skipped (name collision): " <> int.to_string(list.length(skips)),
      )
      list.each(skips, fn(name) { io.println("    - " <> name) })
    }
  }

  case outcome.skipped_user {
    [] -> Nil
    skips -> {
      io.println("  skipped (user): " <> int.to_string(list.length(skips)))
      list.each(skips, fn(name) { io.println("    - " <> name) })
    }
  }

  io.println("")
  io.println(
    "Run `caffeine format <expectations_dir>` to normalize the output.",
  )
}
