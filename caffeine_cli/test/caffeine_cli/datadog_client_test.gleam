import caffeine_cli/datadog_client.{
  type Slo, CaffeineIdentity, MetricSli, Slo, Threshold, Unsupported,
}
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should

// --- tag_value --------------------------------------------------------------

pub fn tag_value_returns_first_match_test() {
  datadog_client.tag_value(
    ["env:prod", "team:payments", "service:checkout"],
    "team",
  )
  |> should.equal(Some("payments"))
}

pub fn tag_value_returns_none_for_missing_test() {
  datadog_client.tag_value(["env:prod"], "team")
  |> should.equal(None)
}

pub fn tag_value_ignores_colonless_tags_test() {
  datadog_client.tag_value(["managed_by", "team:eng"], "team")
  |> should.equal(Some("eng"))
}

// --- parse_caffeine_identity ------------------------------------------------

pub fn identity_requires_all_four_tags_test() {
  datadog_client.parse_caffeine_identity([
    "org:acme", "team:payments", "service:checkout",
  ])
  |> should.equal(None)
}

pub fn identity_when_all_present_test() {
  let id =
    datadog_client.parse_caffeine_identity([
      "org:acme",
      "team:payments",
      "service:checkout",
      "expectation:checkout_availability",
      "env:prod",
    ])
  case id {
    Some(CaffeineIdentity(org, team, service, expectation)) -> {
      org |> should.equal("acme")
      team |> should.equal("payments")
      service |> should.equal("checkout")
      expectation |> should.equal("checkout_availability")
    }
    None -> panic as "expected identity to parse"
  }
}

// --- is_caffeine_managed ---------------------------------------------------

pub fn managed_via_managed_by_tag_test() {
  let slo =
    fake_slo(
      tags: ["managed_by:caffeine", "env:prod"],
      sli: MetricSli("a", "b"),
    )
  datadog_client.is_caffeine_managed(slo)
  |> should.be_true
}

pub fn managed_via_identity_tags_test() {
  let slo =
    fake_slo(
      tags: [
        "org:acme",
        "team:payments",
        "service:checkout",
        "expectation:availability",
      ],
      sli: MetricSli("a", "b"),
    )
  datadog_client.is_caffeine_managed(slo)
  |> should.be_true
}

pub fn unmanaged_when_neither_signal_present_test() {
  let slo =
    fake_slo(tags: ["env:prod", "team:payments"], sli: MetricSli("a", "b"))
  datadog_client.is_caffeine_managed(slo)
  |> should.be_false
}

// --- decode_list_body ------------------------------------------------------

pub fn decode_extracts_metric_slos_test() {
  let body =
    "{
       \"data\": [
         {
           \"id\": \"abc\",
           \"name\": \"Checkout Availability\",
           \"type\": \"metric\",
           \"tags\": [\"env:prod\", \"team:payments\"],
           \"query\": {
             \"numerator\": \"sum:http.requests{!status:5xx}\",
             \"denominator\": \"sum:http.requests{}\"
           },
           \"thresholds\": [{\"timeframe\": \"30d\", \"target\": 99.9}]
         }
       ]
     }"

  let assert Ok(slos) = datadog_client.decode_list_body(body)
  list.length(slos) |> should.equal(1)
  let assert [slo] = slos
  slo.id |> should.equal("abc")
  slo.name |> should.equal("Checkout Availability")
  case slo.sli {
    MetricSli(n, d) -> {
      n |> should.equal("sum:http.requests{!status:5xx}")
      d |> should.equal("sum:http.requests{}")
    }
    Unsupported(_) -> panic as "expected metric SLI"
  }
}

pub fn decode_marks_monitor_slos_as_unsupported_test() {
  let body =
    "{
       \"data\": [
         {
           \"id\": \"mon1\",
           \"name\": \"Monitor SLO\",
           \"type\": \"monitor\",
           \"tags\": [],
           \"thresholds\": [{\"timeframe\": \"7d\", \"target\": 99}]
         }
       ]
     }"

  let assert Ok([slo]) = datadog_client.decode_list_body(body)
  case slo.sli {
    Unsupported(kind) -> kind |> should.equal("monitor")
    MetricSli(_, _) -> panic as "expected Unsupported for monitor SLOs"
  }
}

pub fn decode_handles_int_thresholds_test() {
  // Datadog can return target as an integer (e.g. 99) — not just float.
  let body =
    "{
       \"data\": [
         {
           \"id\": \"x\",
           \"name\": \"N\",
           \"type\": \"metric\",
           \"query\": {\"numerator\": \"a\", \"denominator\": \"b\"},
           \"thresholds\": [{\"timeframe\": \"7d\", \"target\": 99}]
         }
       ]
     }"

  let assert Ok([slo]) = datadog_client.decode_list_body(body)
  let assert [t] = slo.thresholds
  t.timeframe |> should.equal("7d")
}

// --- Helpers ---------------------------------------------------------------

fn fake_slo(tags tags: List(String), sli sli: datadog_client.Sli) -> Slo {
  Slo(
    id: "id",
    name: "Some SLO",
    description: "",
    tags: tags,
    thresholds: [Threshold(timeframe: "30d", target: 99.9)],
    sli: sli,
  )
}
