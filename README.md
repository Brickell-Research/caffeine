# caffeine

<div align="center">

[![GitHub Release](https://img.shields.io/github/v/release/Brickell-Research/caffeine?style=for-the-badge&logo=github)](https://github.com/Brickell-Research/caffeine/releases)
[![Homebrew](https://img.shields.io/badge/homebrew-caffeine__lang-FBB040?style=for-the-badge&logo=homebrew&logoColor=white)](https://github.com/brickell-research/homebrew-caffeine)
[![CI](https://img.shields.io/github/actions/workflow/status/Brickell-Research/caffeine/test.yml?style=for-the-badge&logo=github&label=tests)](https://github.com/Brickell-Research/caffeine/actions/workflows/test.yml)

CLI and Language Server for the [Caffeine](https://caffeine-lang.run) DSL — generates reliability SLOs from service expectation definitions.

</div>

***

## Installation

### Homebrew (macOS / Linux)

```bash
brew tap brickell-research/caffeine
brew install caffeine_lang
```

### GitHub Releases

Download pre-built binaries for Linux (x64/ARM64), macOS (x64/ARM64), and Windows (x64) from [Releases](https://github.com/Brickell-Research/caffeine/releases).

## Usage

```bash
caffeine compile <measurements_dir> <expectations_dir> [output_path]
caffeine format <path> [--check]
caffeine types [--quiet]  # Show type system reference
```

`compile` always writes the Terraform output (and the dependency graph
when relations exist). When any measurement uses `from <source> where ...`
external-signal indicators, it additionally writes a relay routing table
at `build/relay/signals.json`, a bundled Gleam relay project at
`build/relay/relay/`, and a GHA workflow at
`.github/workflows/caffeine-relay.yml` — all relative to the current
working directory, so run `caffeine compile` from your repo root.

## Development

```bash
make build    # Build all packages
make test     # Run tests (Erlang target)
make test-js  # Run tests (JavaScript target)
make test-e2e # Run LSP end-to-end tests
make ci       # lint + build + test
```

### Working with a local caffeine_lang

```bash
make dev-link                    # Switch to local ../caffeine_lang
make dev-link CAFFEINE_LANG_PATH=../../caffeine_lang  # Custom path
make dev-unlink                  # Restore Hex dependency
```

## Learn more

- [Website](https://caffeine-lang.run)
- [Compiler core repo](https://github.com/Brickell-Research/caffeine_lang)
- [Hex package](https://hex.pm/packages/caffeine_lang)

## Releasing

After publishing a new `caffeine_lang` to Hex, bump the version everywhere
it appears (`package.json`, both `gleam.toml`s) yourself, then:

```bash
make release             # refreshes manifest checksums, commits, tags vX.Y.Z
git push --follow-tags   # triggers the Release workflow
```

`make release` reads the new version from `caffeine_cli/gleam.toml`, runs
`gleam deps update caffeine_lang` in both packages so the `outer_checksum`
in each `manifest.toml` matches what's on Hex, and prints the diff for you
to confirm before committing.
