# IAM resources can only be written in the tenancy's home region, so the module must stop at plan
# time when oci_region names any other region.

mock_provider "oci" {
  mock_data "oci_identity_region_subscriptions" {
    defaults = {
      region_subscriptions = [
        { region_name = "us-ashburn-1", is_home_region = true, region_key = "IAD", state = "READY" },
        { region_name = "us-phoenix-1", is_home_region = false, region_key = "PHX", state = "READY" },
      ]
    }
  }

  mock_data "oci_identity_domain" {
    defaults = {
      id  = "ocid1.domain.oc1..upwindtest"
      url = "https://idcs-upwindtest.identity.oraclecloud.com:443"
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
  root_level_compartment_id          = "ocid1.tenancy.oc1..testtenancy"
  resource_suffix                    = "test"
  vault_endpoint_wait                = "0s"
}

run "home_region_is_accepted" {
  command = plan

  variables {
    oci_region = "us-ashburn-1"
  }
}

run "non_home_region_is_rejected" {
  command = plan

  variables {
    oci_region = "us-phoenix-1"
  }

  expect_failures = [terraform_data.validate_home_region]
}
