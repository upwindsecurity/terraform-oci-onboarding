# Every resource inside the identity domain (the OAuth app, its users, groups and token-exchange
# trust) is keyed on the domain's IDCS endpoint, and changing it replaces them. The endpoint used to
# come from a data source that reads the domain resource, so any in-place update to the domain
# deferred that read to apply, made the endpoint unknown, and replaced all of them. OCI's tag
# defaults add Oracle-Tags to the domain after create, so every re-apply rotated the OAuth client
# credentials and broke the Upwind connection. These tests pin the endpoint as known through an
# in-place domain update.
#
# OCI returns the domain URL with ":443", which the Identity Domains API now answers with 401. The
# resources inside the domain use the URL without the port, while the OIDC issuer output keeps it.

mock_provider "oci" {
  # The default oci_region (us-ashburn-1) is the tenancy's home region.
  mock_data "oci_identity_region_subscriptions" {
    defaults = {
      region_subscriptions = [
        { region_name = "us-ashburn-1", is_home_region = true, region_key = "IAD", state = "READY" },
        { region_name = "us-phoenix-1", is_home_region = false, region_key = "PHX", state = "READY" },
      ]
    }
  }

  mock_resource "oci_identity_domain" {
    defaults = {
      id  = "ocid1.domain.oc1..upwindtest"
      url = "https://idcs-upwindtest.identity.oraclecloud.com:443"
    }
  }

  mock_data "oci_identity_domain" {
    defaults = {
      id  = "ocid1.domain.oc1..customer"
      url = "https://idcs-customer.identity.oraclecloud.com:443"
    }
  }
}

variables {
  upwind_client_id                   = "test-client-id"
  upwind_client_secret               = "test-client-secret"
  scanner_client_id                  = "test-scanner-id"
  scanner_client_secret              = "test-scanner-secret"
  upwind_organization_id             = "org_test123"
  oci_tenancy_id                     = "ocid1.tenancy.oc1..testtenancy"
  upwind_orchestrator_compartment_id = "ocid1.compartment.oc1..orchestrator"
  root_level_compartment_id          = "ocid1.compartment.oc1..orchestrator"
  resource_suffix                    = "test"
  enable_cloudscanners               = true
  vault_endpoint_wait                = "0s"
}

run "create_the_onboarding" {
  assert {
    condition     = oci_identity_domains_app.upwind_identity_domain_oidc_client.idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com"
    error_message = "The resources inside the domain must use its URL without the port."
  }

  assert {
    condition     = output.identity_domain_federation_info.oidc_issuer_url == "https://idcs-upwindtest.identity.oraclecloud.com:443"
    error_message = "The OIDC issuer must stay the domain URL as OCI returns it, or the federation trusted on the Upwind side stops matching."
  }
}

run "enabling_cloudlogs_creates_its_user_and_group_without_the_port" {
  command = plan

  variables {
    enable_cloudlogs = true
  }

  assert {
    condition = alltrue([
      oci_identity_domains_user.cloudlogs_user[0].idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com",
      oci_identity_domains_group.upwind_federated_cloudlogs_group[0].idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com",
    ])
    error_message = "The audit-logs user and group must be created on the domain URL without the port."
  }
}

run "an_in_place_domain_update_keeps_the_domain_resources" {
  command = plan

  # Any in-place change to the domain, standing in for the Oracle-Tags OCI adds after create.
  variables {
    defined_tags = { "Upwind.Owner" = "security" }
  }

  assert {
    condition     = oci_identity_domains_app.upwind_identity_domain_oidc_client.idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com"
    error_message = "The OAuth app's endpoint must stay known when the domain is updated in place, or the app is replaced and its client credentials rotate."
  }

  assert {
    condition = alltrue([
      oci_identity_domains_user.upwind_management_user.idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com",
      oci_identity_domains_user.upwind_ro_user.idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com",
      oci_identity_domains_user.cloudscanner_user[0].idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com",
      oci_identity_domains_group.upwind_federated_mgmt_group.idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com",
      oci_identity_domains_group.upwind_federated_reader_group.idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com",
      oci_identity_domains_identity_propagation_trust.upwind_identity_domain_token_exchange_trust.idcs_endpoint == "https://idcs-upwindtest.identity.oraclecloud.com",
    ])
    error_message = "Every resource inside the domain must keep a known endpoint through an in-place domain update, or it is replaced."
  }
}

run "a_customer_supplied_domain_is_read_from_the_data_source" {
  command = plan

  variables {
    oci_domain_id        = "ocid1.domain.oc1..customer"
    identity_domain_name = "Default"
  }

  assert {
    condition     = length(oci_identity_domain.upwind_identity_domain) == 0
    error_message = "The module must not create a domain when oci_domain_id is supplied."
  }

  assert {
    condition     = oci_identity_domains_app.upwind_identity_domain_oidc_client.idcs_endpoint == "https://idcs-customer.identity.oraclecloud.com"
    error_message = "Moving to a customer-supplied domain must move the resources to that domain, even though they ignore endpoint changes."
  }
}

# An install from before v1.13.4 has ":443" in state while the config now has no port. These two
# runs build that state and check that plan keeps the stored endpoint instead of replacing the
# resources. They use a customer-supplied domain because its data source is read on every plan,
# so the first run can return the URL with the port doubled and leave ":443" in state after
# trimsuffix. Their own state_key keeps them apart from the runs above.
run "an_install_from_before_the_fix_has_the_port_in_state" {
  state_key = "upgrade"

  variables {
    oci_domain_id        = "ocid1.domain.oc1..customer"
    identity_domain_name = "Default"
  }

  override_data {
    target = data.oci_identity_domain.upwind_identity_domain
    values = { url = "https://idcs-customer.identity.oraclecloud.com:443:443" }
  }

  assert {
    condition     = oci_identity_domains_app.upwind_identity_domain_oidc_client.idcs_endpoint == "https://idcs-customer.identity.oraclecloud.com:443"
    error_message = "This run must leave the endpoint with the port in state, as an install from before v1.13.4 has it."
  }
}

run "upgrading_keeps_the_endpoint_in_state_and_replaces_nothing" {
  state_key = "upgrade"
  command   = plan

  variables {
    oci_domain_id        = "ocid1.domain.oc1..customer"
    identity_domain_name = "Default"
  }

  assert {
    condition     = local.identity_domain_url == "https://idcs-customer.identity.oraclecloud.com"
    error_message = "The config must now use the domain URL without the port."
  }

  assert {
    condition = alltrue([
      oci_identity_domains_app.upwind_identity_domain_oidc_client.idcs_endpoint == "https://idcs-customer.identity.oraclecloud.com:443",
      oci_identity_domains_user.upwind_management_user.idcs_endpoint == "https://idcs-customer.identity.oraclecloud.com:443",
      oci_identity_domains_user.upwind_ro_user.idcs_endpoint == "https://idcs-customer.identity.oraclecloud.com:443",
      oci_identity_domains_user.cloudscanner_user[0].idcs_endpoint == "https://idcs-customer.identity.oraclecloud.com:443",
      oci_identity_domains_group.upwind_federated_mgmt_group.idcs_endpoint == "https://idcs-customer.identity.oraclecloud.com:443",
      oci_identity_domains_group.upwind_federated_reader_group.idcs_endpoint == "https://idcs-customer.identity.oraclecloud.com:443",
      oci_identity_domains_identity_propagation_trust.upwind_identity_domain_token_exchange_trust.idcs_endpoint == "https://idcs-customer.identity.oraclecloud.com:443",
    ])
    error_message = "Every resource inside the domain must keep the endpoint in state on upgrade. A new endpoint replaces it and rotates the OAuth client credentials."
  }
}
