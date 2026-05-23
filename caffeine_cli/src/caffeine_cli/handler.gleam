import caffeine_cli/args
import caffeine_cli/color
import caffeine_cli/compile_presenter.{
  type LogLevel, type Presentation, Presentation,
}
import caffeine_cli/display
import caffeine_cli/distance
import caffeine_cli/error_presenter
import caffeine_cli/explanations
import caffeine_cli/file_discovery
import caffeine_cli/theme
import caffeine_cli/tty
import caffeine_lang/compiler.{type CompilationOutput}
import caffeine_lang/constants
import caffeine_lang/errors
import caffeine_lang/frontend/formatter
import caffeine_lang/source_file.{SourceFile, VendorMeasurementSource}
import caffeine_lang/types
import filepath
import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string
import simplifile

// --- Version ---

/// Returns the version string for `--version` output.
pub fn version_string() -> String {
  "caffeine " <> constants.version <> " (Brickell Research)"
}

// --- Command functions ---

/// Run the compile command.
@internal
pub fn run_compile(
  quiet: Bool,
  target: String,
  no_theme: Bool,
  positional: List(String),
) -> Result(Nil, String) {
  use #(measurements_dir, expectations_dir, output_path) <- result.try(
    case positional {
      [m, e, o, ..] -> Ok(#(m, e, option.Some(o)))
      [m, e] -> Ok(#(m, e, option.None))
      _ -> Error(args.usage_for("compile"))
    },
  )

  use target <- result.try(validate_target(target))
  let pres = presentation(quiet, no_theme)
  compile(measurements_dir, expectations_dir, output_path, target, pres)
}

fn presentation(quiet: Bool, no_theme: Bool) -> Presentation {
  let caps = tty.detect(tty.Auto)
  Presentation(
    log_level: log_level_from_quiet(quiet),
    color: color.from_capabilities(caps),
    theme: theme.resolve(no_theme),
    unicode: caps.unicode,
  )
}

/// Run the format command.
@internal
pub fn run_format(
  quiet: Bool,
  check_only: Bool,
  positional: List(String),
) -> Result(Nil, String) {
  use path <- result.try(case positional {
    [p, ..] -> Ok(p)
    _ -> Error(args.usage_for("format"))
  })

  let log_level = log_level_from_quiet(quiet)
  format_command(path, check_only, log_level)
}

/// Run the types command.
@internal
pub fn run_types(quiet: Bool) -> Result(Nil, String) {
  types_catalog(log_level_from_quiet(quiet), color.detect_color_mode())
}

/// Run the explain command: look up prose for an error code and render it.
@internal
pub fn run_explain(positional: List(String)) -> Result(Nil, String) {
  use raw_code <- result.try(case positional {
    [code, ..] -> Ok(code)
    [] -> Error(explain_usage_message())
  })
  let mode = color.detect_color_mode()
  case explanations.lookup(raw_code) {
    Ok(explanation) -> {
      compile_presenter.log(
        compile_presenter.Verbose,
        explanations.render(explanation, mode),
      )
      Ok(Nil)
    }
    Error(_) -> Error(unknown_code_message(raw_code, mode))
  }
}

fn explain_usage_message() -> String {
  args.usage_for("explain")
  <> "\n\n"
  <> "Examples:\n"
  <> "  caffeine explain E100\n"
  <> "  caffeine explain e303"
}

fn unknown_code_message(code: String, mode: color.ColorMode) -> String {
  let upper = string.uppercase(code)
  let prefix =
    color.bold(color.red("error", mode), mode)
    <> ": no explanation registered for `"
    <> upper
    <> "`"
  let suggestion = case suggest_code(upper) {
    option.Some(near) ->
      "\n\n  "
      <> color.bold(color.cyan("help", mode), mode)
      <> ": did you mean "
      <> color.green(near, mode)
      <> "?"
    option.None ->
      "\n\n  "
      <> color.dim(
        "known codes: " <> string.join(explanations.known_codes(), ", "),
        mode,
      )
  }
  prefix <> suggestion
}

fn suggest_code(code: String) -> option.Option(String) {
  distance.nearest(code, explanations.known_codes(), max_distance: 2)
}

// --- Private functions ---

fn log_level_from_quiet(quiet: Bool) -> LogLevel {
  use <- bool.guard(quiet, compile_presenter.Minimal)
  compile_presenter.Verbose
}

fn validate_target(target: String) -> Result(String, String) {
  case target {
    "terraform" | "opentofu" -> Ok(target)
    _ ->
      Error(
        "Invalid target: " <> target <> ". Must be one of: terraform, opentofu",
      )
  }
}

fn compile(
  measurements_dir: String,
  expectations_dir: String,
  output_path: Option(String),
  target: String,
  pres: Presentation,
) -> Result(Nil, String) {
  use output <- result.try(load_and_compile(
    measurements_dir,
    expectations_dir,
    target,
    pres,
  ))
  let log_level = pres.log_level

  case output_path {
    option.None -> {
      compile_presenter.log(log_level, output.terraform)
      case output.dependency_graph {
        option.Some(graph) -> {
          compile_presenter.log(log_level, "")
          compile_presenter.log(log_level, "--- Dependency Graph (Mermaid) ---")
          compile_presenter.log(log_level, graph)
        }
        option.None -> Nil
      }
      Ok(Nil)
    }
    option.Some(path) -> {
      let #(output_file, output_dir) = case simplifile.is_directory(path) {
        Ok(True) -> #(filepath.join(path, "main.tf"), path)
        _ -> #(path, filepath.directory_name(path))
      }
      use _ <- result.try(
        simplifile.write(output_file, output.terraform)
        |> result.map_error(fn(err) {
          "Error writing output file: " <> string.inspect(err)
        }),
      )
      compile_presenter.log(
        log_level,
        "Successfully compiled " <> target <> " to " <> output_file,
      )

      // Write dependency graph if present
      case output.dependency_graph {
        option.Some(graph) -> {
          let graph_file = filepath.join(output_dir, "dependency_graph.mmd")
          case simplifile.write(graph_file, graph) {
            Ok(_) ->
              compile_presenter.log(
                log_level,
                "Dependency graph written to " <> graph_file,
              )
            Error(err) ->
              compile_presenter.log(
                log_level,
                "Warning: could not write dependency graph: "
                  <> string.inspect(err),
              )
          }
        }
        option.None -> Nil
      }

      // Relay artifacts (when the spec uses external-signal indicators).
      // Hardcoded to CWD-relative paths so the generated GHA workflow's
      // `.github/workflows/` and `build/relay/` references resolve correctly.
      // Users running `caffeine compile` from somewhere other than their
      // repo root will need to move them, but that's the same constraint
      // most repo-anchored tooling makes.
      write_relay_artifacts(output, log_level)
      Ok(Nil)
    }
  }
}

const relay_signals_path = "build/relay/signals.json"

const relay_workflow_path = ".github/workflows/caffeine-relay.yml"

const relay_bundle_dir = "build/relay/relay"

/// Write the three relay artifacts (signals.json, GHA workflow, bundled
/// Gleam project) to fixed paths under the caller's CWD. No-op when
/// `CompilationOutput.relay_signals` is None — caffeine_lang gates all
/// three on the same condition (any expectation uses an external-signal
/// indicator), so we follow that gate here too.
///
/// Each write is independent: a failure on one logs a warning and the
/// rest still attempt. That's friendlier than aborting halfway through.
fn write_relay_artifacts(
  output: CompilationOutput,
  log_level: LogLevel,
) -> Nil {
  case output.relay_signals {
    option.None -> Nil
    option.Some(signals) -> {
      write_one_relay_artifact(
        log_level,
        relay_signals_path,
        signals,
        "Relay routing table",
      )
      case output.relay_workflow {
        option.Some(workflow) ->
          write_one_relay_artifact(
            log_level,
            relay_workflow_path,
            workflow,
            "Relay GHA workflow",
          )
        option.None -> Nil
      }
      case output.relay_bundle {
        option.Some(bundle) -> write_relay_bundle(log_level, bundle)
        option.None -> Nil
      }
    }
  }
}

fn write_one_relay_artifact(
  log_level: LogLevel,
  path: String,
  content: String,
  description: String,
) -> Nil {
  case ensure_parent_dir(path) {
    Error(err) ->
      compile_presenter.log(
        log_level,
        "Warning: could not create directory for "
          <> path
          <> ": "
          <> string.inspect(err),
      )
    Ok(_) ->
      case simplifile.write(path, content) {
        Ok(_) ->
          compile_presenter.log(
            log_level,
            description <> " written to " <> path,
          )
        Error(err) ->
          compile_presenter.log(
            log_level,
            "Warning: could not write " <> path <> ": " <> string.inspect(err),
          )
      }
  }
}

/// Write every file in the relay bundle (path -> contents map) to disk
/// under `relay_bundle_dir`. Bundle keys are relative paths within the
/// project (e.g. "gleam.toml", "src/caffeine_relay.gleam"). Files in
/// nested directories get their parent dirs auto-created.
fn write_relay_bundle(
  log_level: LogLevel,
  bundle: dict.Dict(String, String),
) -> Nil {
  bundle
  |> dict.to_list
  |> list.each(fn(pair) {
    let #(relative_path, content) = pair
    let abs_path = filepath.join(relay_bundle_dir, relative_path)
    write_one_relay_artifact(
      log_level,
      abs_path,
      content,
      "Relay bundle file",
    )
  })
}

/// Ensure the parent directory of `path` exists. Idempotent: returns Ok
/// even if it was already there. Used as a guard before every
/// `simplifile.write` so we don't fail just because the user hasn't
/// pre-created `build/relay/relay/src/`.
fn ensure_parent_dir(path: String) -> Result(Nil, simplifile.FileError) {
  let parent = filepath.directory_name(path)
  case parent {
    "" | "." -> Ok(Nil)
    dir -> simplifile.create_directory_all(dir)
  }
}

/// Discovers, reads, and compiles measurement and expectation files.
fn load_and_compile(
  measurements_dir: String,
  expectations_dir: String,
  target: String,
  pres: Presentation,
) -> Result(CompilationOutput, String) {
  // Discover expectation files
  use expectation_paths <- result.try(
    file_discovery.get_caffeine_files(expectations_dir)
    |> result.map_error(fn(err) { format_compilation_error(err, pres) }),
  )

  // Discover and read measurement sources
  use measurement_entries <- result.try(
    file_discovery.get_measurement_files(measurements_dir)
    |> result.map_error(fn(err) { format_compilation_error(err, pres) }),
  )
  use measurements <- result.try(
    measurement_entries
    |> list.map(fn(entry) {
      let #(path, v) = entry
      simplifile.read(path)
      |> result.map(fn(content) {
        VendorMeasurementSource(
          source: SourceFile(path: path, content: content),
          vendor: v,
        )
      })
      |> result.map_error(fn(err) {
        "Error reading measurement file: "
        <> simplifile.describe_error(err)
        <> " ("
        <> path
        <> ")"
      })
    })
    |> result.all(),
  )

  // Read all expectation sources
  use expectations <- result.try(
    expectation_paths
    |> list.map(fn(path) {
      simplifile.read(path)
      |> result.map(fn(content) { SourceFile(path: path, content: content) })
      |> result.map_error(fn(err) {
        "Error reading expectation file: "
        <> simplifile.describe_error(err)
        <> " ("
        <> path
        <> ")"
      })
    })
    |> result.all(),
  )

  // Compile with presentation output
  compile_presenter.compile_with_output(
    measurements,
    expectations,
    target,
    pres,
  )
  |> result.map_error(fn(err) { format_compilation_error(err, pres) })
}

fn format_command(
  path: String,
  check_only: Bool,
  log_level: LogLevel,
) -> Result(Nil, String) {
  use file_paths <- result.try(
    file_discovery.discover(path)
    |> result.map_error(fn(err) { "Format error: " <> err }),
  )

  use has_unformatted <- result.try(
    list.try_fold(file_paths, False, fn(acc, file_path) {
      use changed <- result.try(format_single_file(
        file_path,
        check_only,
        log_level,
      ))
      Ok(acc || changed)
    }),
  )

  case check_only && has_unformatted {
    True -> Error("Some files are not formatted")
    False -> Ok(Nil)
  }
}

fn format_single_file(
  file_path: String,
  check_only: Bool,
  log_level: LogLevel,
) -> Result(Bool, String) {
  use content <- result.try(read_file(file_path))
  use formatted <- result.try(
    formatter.format(content)
    |> result.map_error(fn(err) {
      "Error formatting " <> file_path <> ": " <> err
    }),
  )

  case formatted == content {
    True -> Ok(False)
    False if check_only -> {
      compile_presenter.log(log_level, file_path)
      Ok(True)
    }
    False -> {
      use _ <- result.try(write_file(file_path, formatted))
      compile_presenter.log(log_level, "Formatted " <> file_path)
      Ok(False)
    }
  }
}

fn read_file(path: String) -> Result(String, String) {
  simplifile.read(path)
  |> result.map_error(fn(err) {
    "Error reading file: "
    <> simplifile.describe_error(err)
    <> " ("
    <> path
    <> ")"
  })
}

fn write_file(path: String, content: String) -> Result(Nil, String) {
  simplifile.write(path, content)
  |> result.map_error(fn(err) {
    "Error writing file: "
    <> simplifile.describe_error(err)
    <> " ("
    <> path
    <> ")"
  })
}

fn types_catalog(
  log_level: LogLevel,
  mode: color.ColorMode,
) -> Result(Nil, String) {
  compile_presenter.log(log_level, "Type System Reference")
  compile_presenter.log(log_level, string.repeat("=", 21))
  compile_presenter.log(log_level, "")

  [
    display.pretty_print_category(
      "PrimitiveTypes",
      "Base value types for simple data",
      types.primitive_all_type_metas(),
      mode,
    ),
    display.pretty_print_category(
      "CollectionTypes",
      "Container types for grouping values",
      types.collection_all_type_metas(),
      mode,
    ),
    display.pretty_print_category(
      "StructuredTypes",
      "Named fields with typed values",
      types.structured_all_type_metas(),
      mode,
    ),
    display.pretty_print_category(
      "ModifierTypes",
      "Wrappers that change how values are handled",
      types.modifier_all_type_metas(),
      mode,
    ),
    display.pretty_print_category(
      "RefinementTypes",
      "Constraints that restrict allowed values",
      types.refinement_all_type_metas(),
      mode,
    ),
  ]
  |> string.join("\n\n")
  |> compile_presenter.log(log_level, _)

  compile_presenter.log(log_level, "")
  Ok(Nil)
}

fn format_compilation_error(
  err: errors.CompilationError,
  pres: Presentation,
) -> String {
  let errs = errors.to_list(err)
  error_presenter.render_all(errs, pres.color, pres.unicode)
}
