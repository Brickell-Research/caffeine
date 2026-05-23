import caffeine_cli/datadog_client.{
  CaffeineIdentity, MetricSli, Slo, Threshold, Unsupported,
}
import caffeine_cli/ingest
import gleam/list
import gleam/string
import gleeunit/should

// --- slugify ---------------------------------------------------------------

pub fn slugify_lowercases_and_underscores_test() {
  ingest.slugify("Checkout API Availability")
  |> should.equal("checkout_api_availability")
}

pub fn slugify_collapses_runs_of_non_alnum_test() {
  ingest.slugify("p99 latency -- prod!!!")
  |> should.equal("p99_latency_prod")
}

pub fn slugify_drops_leading_and_trailing_separators_test() {
  ingest.slugify("  ---foo--- ")
  |> should.equal("foo")
}

pub fn slugify_preserves_digits_test() {
  ingest.slugify("API 500 errors")
  |> should.equal("api_500_errors")
}

// --- identity_hint ---------------------------------------------------------

pub fn hint_uses_tag_defaults_test() {
  let slo =
    Slo(
      id: "i",
      name: "Checkout API",
      description: "",
      tags: ["team:payments", "service:checkout-api", "env:prod"],
      thresholds: [],
      sli: MetricSli("a", "b"),
    )
  let h = ingest.identity_hint(slo)
  h.team |> should.equal("payments")
  h.service |> should.equal("checkout-api")
  h.expectation |> should.equal("checkout_api")
  // No org tag → empty string, user must provide.
  h.org |> should.equal("")
}

// --- expectations_for_thresholds ------------------------------------------

pub fn single_threshold_uses_base_name_test() {
  let entries =
    ingest.expectations_for_thresholds("checkout_availability", [
      Threshold("30d", 99.9),
    ])
  let assert [#(name, _)] = entries
  name |> should.equal("checkout_availability")
}

pub fn multi_threshold_appends_timeframe_test() {
  let entries =
    ingest.expectations_for_thresholds("checkout_availability", [
      Threshold("7d", 99.5),
      Threshold("30d", 99.9),
    ])
  let names = list.map(entries, fn(e) { e.0 })
  names
  |> should.equal([
    "checkout_availability_7d",
    "checkout_availability_30d",
  ])
}

// --- File path construction -----------------------------------------------

pub fn expectation_path_nests_by_identity_test() {
  ingest.expectation_path(
    "expectations",
    CaffeineIdentity("acme", "payments", "checkout", "availability"),
  )
  |> should.equal("expectations/acme/payments/checkout.caffeine")
}

pub fn measurement_path_lives_under_vendor_filename_test() {
  ingest.measurement_path("measurements")
  |> should.equal("measurements/datadog.caffeine")
}

pub fn measurement_name_is_globally_unique_test() {
  ingest.measurement_name(CaffeineIdentity(
    "acme",
    "payments",
    "checkout",
    "avail",
  ))
  |> should.equal("acme_payments_checkout_avail")
}

// --- Rendering ------------------------------------------------------------

pub fn render_measurement_emits_expected_shape_test() {
  let text =
    ingest.render_measurement(
      "acme_payments_checkout_availability",
      MetricSli(
        numerator: "sum:http.requests{service:checkout,!status:5xx}",
        denominator: "sum:http.requests{service:checkout}",
      ),
    )
  // Spot-check the structural pieces; the formatter normalizes
  // whitespace, so we don't pin the exact string.
  string.contains(text, "\"acme_payments_checkout_availability\":")
  |> should.be_true
  string.contains(text, "Requires { }")
  |> should.be_true
  string.contains(text, "evaluation: \"numerator / denominator\"")
  |> should.be_true
  string.contains(text, "sum:http.requests{service:checkout,!status:5xx}")
  |> should.be_true
}

pub fn render_measurement_unsupported_returns_empty_test() {
  ingest.render_measurement("foo", Unsupported(kind: "monitor"))
  |> should.equal("")
}

pub fn render_measurement_escapes_quotes_test() {
  let text =
    ingest.render_measurement(
      "x",
      MetricSli(numerator: "a\"b", denominator: "c"),
    )
  string.contains(text, "a\\\"b") |> should.be_true
}

pub fn render_expectation_references_measurement_test() {
  let text =
    ingest.render_expectation(
      "checkout_availability",
      "acme_payments_checkout_availability",
      Threshold(timeframe: "30d", target: 99.9),
    )
  string.contains(text, "\"checkout_availability\":") |> should.be_true
  string.contains(text, "Guarantees 99.9% over 30d window") |> should.be_true
  string.contains(
    text,
    "as measured by \"acme_payments_checkout_availability\"",
  )
  |> should.be_true
  string.contains(text, "with: { }") |> should.be_true
}

// --- Collision detection --------------------------------------------------

pub fn collision_finds_exact_top_level_name_test() {
  let existing =
    "\"checkout_availability\":
  Guarantees 99% over 30d window as measured by \"m\" with: { }"
  ingest.contains_top_level_name(existing, "checkout_availability")
  |> should.be_true
}

pub fn collision_ignores_indented_or_substring_matches_test() {
  // Substring inside another quoted name shouldn't trigger.
  let existing =
    "\"checkout_availability_total\":
  Guarantees 99% over 30d window as measured by \"m\" with: { }"
  ingest.contains_top_level_name(existing, "checkout_availability")
  |> should.be_false
}

pub fn collision_handles_leading_whitespace_test() {
  // Top-level names sit at column 0, but tolerate leading whitespace
  // to be robust to formatter quirks.
  let existing = "  \"foo\":\n    Guarantees 99% over 30d window"
  ingest.contains_top_level_name(existing, "foo")
  |> should.be_true
}
