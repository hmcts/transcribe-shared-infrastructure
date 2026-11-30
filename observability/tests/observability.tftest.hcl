# The root's observability-*.tf: workbooks always, alerts off by default, complete when on,
# and refusing to be created without a receiver. Runs offline with a mocked provider and
# tests/harness/ in place of observability.tf:
#   observability/tests/run-terraform-tests.sh

mock_provider "azurerm" {}

variables {
  application_insights_id              = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Insights/components/ai"
  resource_group_name                  = "rg"
  location                             = "uksouth"
  product                              = "transcribe"
  env                                  = "aat"
  observability_availability_test_urls = { web = "https://example.invalid/health" }
}

run "workbooks_and_tests_without_alerts" {
  command = plan

  assert {
    condition     = toset(keys(azurerm_application_insights_workbook.observability)) == toset(["overview", "service-health", "dictation", "recording", "workload", "ai-usage"])
    error_message = "One workbook per view."
  }

  assert {
    condition     = length(azurerm_application_insights_standard_web_test.observability) == 1
    error_message = "One availability test per URL."
  }

  assert {
    condition     = length(azurerm_monitor_scheduled_query_rules_alert_v2.observability) == 0 && length(azurerm_monitor_metric_alert.availability_test) == 0 && length(azurerm_monitor_action_group.observability) == 0
    error_message = "No alert rule or action group while alerts_enabled is false."
  }
}

# DIAAT-205: the Jurisdiction parameter filters the panels about work, and only those.
run "jurisdiction_filter" {
  command = plan

  assert {
    condition     = alltrue([for view in values(local.obs_workbook_json) : contains([for parameter in view.items[1].content.parameters : parameter.name], "Jurisdiction")])
    error_message = "Every workbook has the Jurisdiction parameter."
  }

  assert {
    condition     = startswith([for item in local.obs_workbook_json["dictation"].items : item.content.query if item.name == "submissions"][0], local.obs_jurisdiction_filter)
    error_message = "A panel on events (dictation submissions) follows the Jurisdiction filter."
  }

  assert {
    condition = alltrue([
      for panel in [["service-health", "dependency-up"], ["service-health", "dependency-health-changes"], ["ai-usage", "llm-errors"]] :
      [for item in local.obs_workbook_json[panel[0]].items : !strcontains(item.content.query, "{Jurisdiction}") && endswith(item.content.title, " (all jurisdictions)") if item.name == panel[1]][0]
    ])
    error_message = "Panels on metrics (including \"hmcts.ai.requests\", a name, not the requests table) and panels marked all_jurisdictions ignore the filter and say so."
  }
}

# DIAAT-205: the Overview shows other views' panels as they are on their own view.
run "overview_shows_the_views_panels" {
  command = plan

  assert {
    condition = alltrue(flatten([
      for group in local.obs_overview_panels : [
        for panel in group.panels : [
          for item in local.obs_workbook_json["overview"].items : alltrue([
            item.customWidth == "50",
            item.content == one([for source in local.obs_workbook_json[group.view].items : source.content if source.name == panel]),
          ]) if item.name == "${group.view}-${panel}"
        ]
      ]
    ]))
    error_message = "Each Overview panel has its view's query, title (and Jurisdiction behaviour) and chart, at half width."
  }

  assert {
    condition     = length([for item in local.obs_workbook_json["overview"].items : item if item.type == 3]) == length(flatten([for group in local.obs_overview_panels : group.panels]))
    error_message = "Every listed panel is on the Overview."
  }

  assert {
    condition     = alltrue([for view in values(local.obs_workbook_json) : strcontains(view.items[0].content.json, "[Overview](")])
    error_message = "Every view links to the Overview."
  }
}

# Every alert query file has a rule, and every rule a query file and a runbook section.
run "every_alert_query_has_a_rule" {
  command = plan

  assert {
    condition     = toset([for alert in local.obs_alerts : "${alert.query}.kql"]) == fileset("${path.module}/observability/kql", "alert_*.kql")
    error_message = "Each kql/alert_*.kql file is used by exactly the rules in local.obs_alerts, and no rule names a missing file."
  }

  assert {
    condition     = alltrue([for key in keys(local.obs_alerts) : strcontains(file("${path.module}/observability/ALERTS.md"), "### ${key}\n")])
    error_message = "Every alert has its response section in ALERTS.md."
  }
}

run "on_with_receivers" {
  command = plan

  variables {
    observability_alerts_enabled        = true
    observability_service_alert_emails  = ["service-team@example.invalid"]
    observability_security_alert_emails = ["security-team@example.invalid"]
  }

  assert {
    condition     = length(azurerm_monitor_scheduled_query_rules_alert_v2.observability) == length(local.obs_alerts) && length(azurerm_monitor_metric_alert.availability_test) == 1
    error_message = "Every alert in local.obs_alerts, and one per availability test."
  }

  assert {
    condition     = toset(keys(azurerm_monitor_action_group.observability)) == toset(["service", "security"])
    error_message = "One action group per receiving team."
  }

  assert {
    condition     = alltrue([for key in ["service-unavailable", "dependency-down", "ownership-violation", "poller-stalled"] : azurerm_monitor_scheduled_query_rules_alert_v2.observability[key].severity == 1])
    error_message = "The critical alerts are severity 1."
  }

  assert {
    condition     = alltrue([for key, rule in azurerm_monitor_scheduled_query_rules_alert_v2.observability : strcontains(rule.description, "ALERTS.md#${key}") && strcontains(rule.description, "Owner: ")])
    error_message = "Every alert names its owner and links to its response section."
  }

  assert {
    condition     = startswith(azurerm_monitor_scheduled_query_rules_alert_v2.observability["service-unavailable"].criteria[0].query, "let min_requests = 20;\n// ALERT")
    error_message = "Parameters are prepended as let statements."
  }

  assert {
    condition     = endswith(azurerm_monitor_scheduled_query_rules_alert_v2.observability["autosave-stalled"].criteria[0].query, "| project jurisdiction, failed_pct, failures, sessions\n| where sessions >= 5")
    error_message = "The autosave alert counts only with enough active sessions."
  }

  assert {
    condition     = azurerm_monitor_scheduled_query_rules_alert_v2.observability["ai-usage-spike"].window_duration == "P2D" && azurerm_monitor_scheduled_query_rules_alert_v2.observability["ai-token-spike"].window_duration == "P2D"
    error_message = "A log alert reads at most 2 days: the spike baseline is the day before."
  }

  assert {
    condition     = alltrue([for key, alert in local.obs_alerts : alert.owner == (startswith(key, "ownership-violation") ? "security" : "service")])
    error_message = "The ownership-violation alerts go to Security, every other alert to the service team."
  }
}

run "controlled_test_override" {
  command = plan

  variables {
    observability_alerts_enabled            = true
    observability_service_alert_emails      = ["service-team@example.invalid"]
    observability_security_alert_emails     = ["security-team@example.invalid"]
    observability_alert_threshold_overrides = { "dependency-down" = 2, "availability-test" = 1 }
  }

  assert {
    condition     = azurerm_monitor_scheduled_query_rules_alert_v2.observability["dependency-down"].criteria[0].threshold == 2 && azurerm_monitor_scheduled_query_rules_alert_v2.observability["service-unavailable"].criteria[0].threshold == 90
    error_message = "An override changes only its own rule."
  }

  assert {
    condition     = azurerm_monitor_metric_alert.availability_test["web"].application_insights_web_test_location_availability_criteria[0].failed_location_count == 1
    error_message = "The availability-test alert can be overridden too."
  }
}

run "override_of_an_unknown_alert_fails" {
  command = plan

  variables {
    observability_alert_threshold_overrides = { "no-such-alert" = 1 }
  }

  expect_failures = [var.observability_alert_threshold_overrides]
}

run "on_without_receivers_fails" {
  command = plan

  variables {
    observability_alerts_enabled = true
  }

  expect_failures = [azurerm_monitor_action_group.observability]
}

run "availability_test_has_no_hidden_link_tag" {
  command = plan

  variables {
    tags = { environment = "aat" }
  }

  # azurerm 4.x adds the hidden-link tag itself and removes it from state on read:
  # declaring it would show a diff on every plan.
  assert {
    condition     = alltrue([for test in azurerm_application_insights_standard_web_test.observability : test.tags["environment"] == "aat" && !anytrue([for key in keys(test.tags) : startswith(key, "hidden-link")])])
    error_message = "Availability tests carry var.tags only, with no hidden-link tag."
  }
}

# OBS-5: no billing table is queried until the export exists.
run "cost_panels_need_the_billing_export" {
  command = plan

  assert {
    condition = alltrue([
      length(split("requires the billing export", azurerm_application_insights_workbook.observability["ai-usage"].data_json)) == 3,
      !strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "AZURE_BILLING_EXPORT"),
      !strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "BILLING_EXPORT_TABLE"),
    ])
    error_message = "While billing_export_configured is false, both cost panels are a note and no billing table is queried."
  }
}

run "cost_panels_with_the_billing_export" {
  command = plan

  variables {
    observability_billing_export_configured   = true
    observability_azure_billing_export_source = "workspace(\"/subscriptions/0/resourceGroups/rg/providers/Microsoft.OperationalInsights/workspaces/ws\").AzureCostExport_CL"
    billing_resource_ids                      = ["/subscriptions/0/resourceGroups/rg/providers/Microsoft.CognitiveServices/accounts/Speech"]
    speech_resource_id                        = "/subscriptions/0/resourceGroups/rg/providers/Microsoft.CognitiveServices/accounts/Speech"
  }

  assert {
    condition = alltrue([
      strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "let azure_billing = workspace("),
      strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "let cost_export = workspace("),
      strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "microsoft.cognitiveservices/accounts/speech"),
      strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "let usage_share = () {\\n"),
      !strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "requires the billing export"),
      !strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "dynamic(BILLING_RESOURCE_IDS)"),
      !strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "let cost_export = BILLING_EXPORT_TABLE"),
      !strcontains(azurerm_application_insights_workbook.observability["ai-usage"].data_json, "SPEECH_RESOURCE_ID\\\""),
    ])
    error_message = "With the export configured, both cost panels query it, for the listed resources only."
  }

  assert {
    condition = alltrue([
      for item in local.obs_workbook_json["ai-usage"].items :
      !strcontains(item.content.query, "{Jurisdiction}") && endswith(item.content.title, " (all jurisdictions)")
      if contains(["cost-allocation", "cost-by-hearing"], item.name)
    ])
    error_message = "The cost panels split a shared bill by usage: they ignore the Jurisdiction filter (filtering only the usage would give one jurisdiction the whole bill)."
  }
}

run "billing_export_needs_its_source" {
  command = plan

  variables {
    observability_billing_export_configured = true
  }

  expect_failures = [var.observability_azure_billing_export_source]
}

run "workbooks_can_be_switched_off" {
  command = plan

  variables {
    observability_workbooks_enabled = false
  }

  assert {
    condition     = length(azurerm_application_insights_workbook.observability) == 0
    error_message = "No workbook where the resource type is not allowed."
  }
}

run "dependency_down_window_must_be_allowed" {
  command = plan

  variables {
    observability_alert_thresholds = { dependency_down_minutes = 20 }
  }

  expect_failures = [var.observability_alert_thresholds]
}

run "availability_alert_window_follows_the_test_frequency" {
  command = plan

  variables {
    observability_alerts_enabled              = true
    observability_service_alert_emails        = ["service-team@example.invalid"]
    observability_security_alert_emails       = ["security-team@example.invalid"]
    observability_availability_test_frequency = 900
  }

  assert {
    condition     = azurerm_monitor_metric_alert.availability_test["web"].window_size == "PT15M"
    error_message = "The window holds a run from every location."
  }
}

run "availability_override_above_the_locations_fails" {
  command = plan

  variables {
    observability_alerts_enabled            = true
    observability_service_alert_emails      = ["service-team@example.invalid"]
    observability_security_alert_emails     = ["security-team@example.invalid"]
    observability_alert_threshold_overrides = { "availability-test" = 6 }
  }

  expect_failures = [azurerm_monitor_metric_alert.availability_test]
}
