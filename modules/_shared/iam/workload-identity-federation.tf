locals {
  upwind_aws_account = var.is_dev ? "437279811180" : "627244208106"
  timestamp          = formatdate("YYYYMMDD-hhmm", timestamp())

  # Automatically determine if we should create a domain based on oci_domain_id presence
  # If oci_domain_id is provided, use existing domain; otherwise create a new one
  should_create_domain = var.oci_domain_id == ""

  # Determine the identity domain name prefix for policy statements
  # If creating a domain, use its display_name; otherwise use the provided name
  identity_domain_name_prefix = local.should_create_domain ? (
    try(oci_identity_domain.upwind_identity_domain[0].display_name, "") != "" ?
    "'${oci_identity_domain.upwind_identity_domain[0].display_name}'/" :
    ""
    ) : (
    var.identity_domain_name != "" ? "'${var.identity_domain_name}'/" : ""
  )

  # Set public key endpoint based on dev or prod
  public_key_endpoint = var.is_dev ? "https://get.upwind.dev" : "https://get.upwind.io"

  # The domain's IDCS endpoint, which every resource inside the domain is keyed on. For a domain this
  # module creates it comes from the resource, not the data source: a data source that reads a
  # resource with pending changes is deferred to apply, so any in-place update to the domain (such as
  # OCI's tag defaults adding Oracle-Tags after create) made the endpoint unknown and replaced the
  # OAuth app, users, groups and trust on every re-apply, rotating the client credentials.
  identity_domain_url_raw = local.should_create_domain ? one(oci_identity_domain.upwind_identity_domain[*].url) : one(data.oci_identity_domain.upwind_identity_domain[*].url)

  # OCI returns the domain URL with ":443". Since December 2026 the Identity Domains API answers 401
  # to calls on that URL and 200 without the port, so the resources inside the domain use it without
  # the port. The provider reads and updates them on the endpoint in state, not in config, and
  # changing the endpoint replaces them. So each ignores idcs_endpoint changes: an existing install
  # is never replaced. An install whose state still holds ":443" needs
  # scripts/strip-idcs-endpoint-port.sh run once.
  identity_domain_url = trimsuffix(local.identity_domain_url_raw, ":443")
}



### Workload Identity Federation for AWS to OCI Authentication
### See: https://docs.oracle.com/en-us/iaas/Content/Identity/domains/overview.htm

# Only read for a customer-supplied domain. A domain this module creates is read from the resource,
# see local.identity_domain_url.
data "oci_identity_domain" "upwind_identity_domain" {
  count     = local.should_create_domain ? 0 : 1
  domain_id = var.oci_domain_id
}

# The domain the resources inside it belong to. They ignore idcs_endpoint changes, see
# local.identity_domain_url. Replacing this when the domain changes replaces them, so they still
# move to a new domain.
resource "terraform_data" "identity_domain" {
  triggers_replace = local.should_create_domain ? one(oci_identity_domain.upwind_identity_domain[*].id) : var.oci_domain_id
}

# Create Identity Domain for workload identity federation
# NOTE: OCI Identity Domains cannot be deleted once in CREATED status.
resource "oci_identity_domain" "upwind_identity_domain" {
  count          = local.should_create_domain ? 1 : 0
  compartment_id = var.root_level_compartment_id
  display_name   = var.identity_domain_display_name != "" ? var.identity_domain_display_name : format("upwind-identity-domain-%s", local.resource_suffix_hyphen)
  description    = var.identity_domain_description
  license_type   = var.identity_domain_license_type
  home_region    = var.oci_region
  freeform_tags  = local.validated_tags
  defined_tags   = local.validated_defined_tags

  timeouts {
    create = var.create_timeout
  }

  lifecycle {
    precondition {
      condition     = var.identity_domain_display_name != "" || local.resource_suffix_hyphen != ""
      error_message = "Either identity_domain_display_name must be provided or resource_suffix must be set when creating an identity domain."
    }
    # Ignore changes to description as it's not critical and may be updated externally
    # OCI's tag defaults add these after create; without this every plan would strip them.
    ignore_changes = [description, defined_tags["Oracle-Tags.CreatedBy"], defined_tags["Oracle-Tags.CreatedOn"]]
  }
}

# Replicate Identity Domain to all subscribed regions (excluding home region)
# NOTE: Replication can only be initiated when the domain is ACTIVE
resource "oci_identity_domain_replication_to_region" "upwind_identity_domain_replication" {
  for_each = local.should_create_domain ? {
    for rs in data.oci_identity_region_subscriptions.tenancy_regions.region_subscriptions :
    rs.region_name => rs.region_name
    if rs.region_name != var.oci_region && !rs.is_home_region
  } : {}

  domain_id      = oci_identity_domain.upwind_identity_domain[0].id
  replica_region = each.value

  timeouts {
    create = var.create_timeout
  }

  depends_on = [
    oci_identity_domain.upwind_identity_domain
  ]
}

resource "oci_identity_domains_app" "upwind_identity_domain_oidc_client" {
  idcs_endpoint = local.identity_domain_url
  display_name  = "upwind-identity-domain-oidc-client-${local.resource_suffix_hyphen}"
  active        = true
  schemas = [
    "urn:ietf:params:scim:schemas:oracle:idcs:App",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:OCITags",
  ]
  is_oauth_client = true
  client_type     = "confidential"
  allowed_grants  = ["client_credentials"]
  based_on_template {
    value = "CustomWebAppTemplateId"
  }

  urnietfparamsscimschemasoracleidcsextension_oci_tags {
    dynamic "freeform_tags" {
      for_each = local.validated_tags
      content {
        key   = freeform_tags.key
        value = freeform_tags.value
      }
    }

    dynamic "defined_tags" {
      for_each = local.validated_defined_tags
      content {
        namespace = split(".", defined_tags.key)[0]
        key       = split(".", defined_tags.key)[1]
        value     = defined_tags.value
      }
    }
  }

  depends_on = [oci_identity_domain.upwind_identity_domain]

  # See local.identity_domain_url.
  lifecycle {
    ignore_changes       = [idcs_endpoint]
    replace_triggered_by = [terraform_data.identity_domain]
  }
}

# Create Identity Domain user for management operations
# This user corresponds to the OCI IAM user and is used for token exchange
resource "oci_identity_domains_user" "upwind_management_user" {
  idcs_endpoint = local.identity_domain_url
  user_name     = oci_identity_user.upwind_management_user.email
  description   = "deployment"

  urnietfparamsscimschemasoracleidcsextensionuser_user {
    service_user = true
  }

  schemas = [
    "urn:ietf:params:scim:schemas:core:2.0:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:userState:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:OCITags",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:capabilities:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:user:User",
  ]

  urnietfparamsscimschemasoracleidcsextension_oci_tags {
    dynamic "freeform_tags" {
      for_each = local.validated_tags
      content {
        key   = freeform_tags.key
        value = freeform_tags.value
      }
    }

    dynamic "defined_tags" {
      for_each = local.validated_defined_tags
      content {
        namespace = split(".", defined_tags.key)[0]
        key       = split(".", defined_tags.key)[1]
        value     = defined_tags.value
      }
    }
  }

  depends_on = [
    oci_identity_user.upwind_management_user,
    oci_identity_domain.upwind_identity_domain
  ]

  # See local.identity_domain_url.
  lifecycle {
    ignore_changes       = [idcs_endpoint]
    replace_triggered_by = [terraform_data.identity_domain]
  }
}

resource "oci_identity_domains_user" "upwind_ro_user" {
  idcs_endpoint = local.identity_domain_url
  user_name     = oci_identity_user.upwind_ro_user.email
  description   = "reader"

  urnietfparamsscimschemasoracleidcsextensionuser_user {
    service_user = true
  }

  schemas = [
    "urn:ietf:params:scim:schemas:core:2.0:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:userState:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:OCITags",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:capabilities:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:user:User",
  ]

  urnietfparamsscimschemasoracleidcsextension_oci_tags {
    dynamic "freeform_tags" {
      for_each = local.validated_tags
      content {
        key   = freeform_tags.key
        value = freeform_tags.value
      }
    }

    dynamic "defined_tags" {
      for_each = local.validated_defined_tags
      content {
        namespace = split(".", defined_tags.key)[0]
        key       = split(".", defined_tags.key)[1]
        value     = defined_tags.value
      }
    }
  }

  depends_on = [
    oci_identity_user.upwind_ro_user,
    oci_identity_domain.upwind_identity_domain
  ]

  # See local.identity_domain_url.
  lifecycle {
    ignore_changes       = [idcs_endpoint]
    replace_triggered_by = [terraform_data.identity_domain]
  }
}

resource "oci_identity_domains_user" "cloudscanner_user" {
  count         = var.enable_cloudscanners ? 1 : 0
  idcs_endpoint = local.identity_domain_url
  user_name     = oci_identity_user.cloudscanner_user[0].email
  description   = "cloudscanner"

  urnietfparamsscimschemasoracleidcsextensionuser_user {
    service_user = true
  }

  schemas = [
    "urn:ietf:params:scim:schemas:core:2.0:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:userState:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:OCITags",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:capabilities:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:user:User",
  ]

  urnietfparamsscimschemasoracleidcsextension_oci_tags {
    dynamic "freeform_tags" {
      for_each = local.validated_tags
      content {
        key   = freeform_tags.key
        value = freeform_tags.value
      }
    }

    dynamic "defined_tags" {
      for_each = local.validated_defined_tags
      content {
        namespace = split(".", defined_tags.key)[0]
        key       = split(".", defined_tags.key)[1]
        value     = defined_tags.value
      }
    }
  }

  depends_on = [
    oci_identity_user.cloudscanner_user,
    oci_identity_domain.upwind_identity_domain
  ]

  # See local.identity_domain_url.
  lifecycle {
    ignore_changes       = [idcs_endpoint]
    replace_triggered_by = [terraform_data.identity_domain]
  }
}

# Audit-logs user: no classic oci_identity_user counterpart, since nothing signs in as one.
# The trust maps role "cloudlogs" (its description) to it; terraform-oci-cloudlogs grants its group access.
resource "oci_identity_domains_user" "cloudlogs_user" {
  count         = var.enable_cloudlogs ? 1 : 0
  idcs_endpoint = local.identity_domain_url
  user_name     = format("upwind-cloudlogs-%s@noreply.upwind.io", local.resource_suffix_hyphen)
  description   = "cloudlogs"

  urnietfparamsscimschemasoracleidcsextensionuser_user {
    service_user = true
  }

  schemas = [
    "urn:ietf:params:scim:schemas:core:2.0:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:userState:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:OCITags",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:capabilities:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:user:User",
  ]

  urnietfparamsscimschemasoracleidcsextension_oci_tags {
    dynamic "freeform_tags" {
      for_each = local.validated_tags
      content {
        key   = freeform_tags.key
        value = freeform_tags.value
      }
    }

    dynamic "defined_tags" {
      for_each = local.validated_defined_tags
      content {
        namespace = split(".", defined_tags.key)[0]
        key       = split(".", defined_tags.key)[1]
        value     = defined_tags.value
      }
    }
  }

  depends_on = [
    oci_identity_domain.upwind_identity_domain
  ]

  # See local.identity_domain_url.
  lifecycle {
    ignore_changes       = [idcs_endpoint]
    replace_triggered_by = [terraform_data.identity_domain]
  }
}

resource "oci_identity_domains_identity_propagation_trust" "upwind_identity_domain_token_exchange_trust" {
  idcs_endpoint       = local.identity_domain_url
  issuer              = var.is_dev ? "upwind.dev" : "upwind.io"
  name                = "upwind-identity-domain-token-exchange-trust-${local.resource_suffix_hyphen}"
  schemas             = ["urn:ietf:params:scim:schemas:oracle:idcs:IdentityPropagationTrust"]
  type                = "JWT"
  active              = true
  allow_impersonation = true
  oauth_clients       = [oci_identity_domains_app.upwind_identity_domain_oidc_client.name]
  public_key_endpoint = "${local.public_key_endpoint}/auth/oracle/jwks-${var.upwind_region}.json"
  subject_type        = "User"
  description         = "Created by Terraform"

  dynamic "impersonation_service_users" {
    for_each = {
      # cloudscanner_user and cloudlogs_user are count-based, so each is an empty
      # list when disabled. Concatenating keeps null out of the list.
      for u in concat(
        [
          oci_identity_domains_user.upwind_management_user,
          oci_identity_domains_user.upwind_ro_user,
        ],
        oci_identity_domains_user.cloudscanner_user,
        oci_identity_domains_user.cloudlogs_user,
      ) :
      u.user_name => u
    }
    content {
      rule  = "role eq ${impersonation_service_users.value.description}"
      value = impersonation_service_users.value.id
    }
  }

  depends_on = [
    oci_identity_user.upwind_management_user,
    oci_identity_user.upwind_ro_user,
    oci_identity_domains_user.upwind_management_user,
    oci_identity_domains_user.upwind_ro_user,
    oci_identity_domains_app.upwind_identity_domain_oidc_client
  ]

  # See local.identity_domain_url.
  lifecycle {
    ignore_changes       = [idcs_endpoint]
    replace_triggered_by = [terraform_data.identity_domain]
  }
}


output "trust_id" {
  value = oci_identity_domains_identity_propagation_trust.upwind_identity_domain_token_exchange_trust.id
}

