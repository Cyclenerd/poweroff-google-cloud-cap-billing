# Copyright 2022-2026 Nils Knieling
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

###############################################################################
# MAIN
###############################################################################

# Provider for lifecycle management of GCP resources
# https://registry.terraform.io/providers/hashicorp/google/latest
provider "google" {
  region                = var.region
  user_project_override = true
  project               = var.project_id
  billing_project       = var.project_id
}

###############################################################################
# ENABLE APIs and SERVICES
###############################################################################

# Enable bootstrap APIs first because enabling other services (such as Eventarc
# and Billing Budgets) requires Cloud Resource Manager API to be active first.
# APIs are NOT disabled on `terraform destroy` (disable_on_destroy = false).
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/google_project_service
resource "google_project_service" "my-cap-billing-bootstrap-services" {
  for_each = toset([
    # Service Usage API
    "serviceusage.googleapis.com",
    # Cloud Resource Manager API
    "cloudresourcemanager.googleapis.com",
  ])

  project = var.project_id
  service = each.value

  # Do not disable the API when the resource is destroyed
  disable_on_destroy = false
  # Do not disable dependent services when this service is disabled
  disable_dependent_services = false
}

# Wait for bootstrap APIs to propagate before enabling remaining services.
# https://registry.terraform.io/providers/hashicorp/time/latest/docs/resources/sleep
resource "time_sleep" "wait-for-bootstrap-services" {
  create_duration = "30s"
  depends_on      = [google_project_service.my-cap-billing-bootstrap-services]
}

# Enable remaining required Google Cloud APIs and services.
# APIs are NOT disabled on `terraform destroy` (disable_on_destroy = false).
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/google_project_service
resource "google_project_service" "my-cap-billing-services" {
  for_each = toset([
    # Identity and Access Management (IAM) API
    "iam.googleapis.com",
    # Cloud Billing API
    "cloudbilling.googleapis.com",
    # Cloud Billing Budget API
    "billingbudgets.googleapis.com",
    # Cloud Pub/Sub API
    "pubsub.googleapis.com",
    # Cloud Storage API
    "storage.googleapis.com",
    # Cloud Logging API
    "logging.googleapis.com",
    # Artifact Registry API
    "artifactregistry.googleapis.com",
    # Cloud Build API
    "cloudbuild.googleapis.com",
    # Eventarc API
    "eventarc.googleapis.com",
    # Cloud Run Admin API
    "run.googleapis.com",
    # Cloud Functions API
    "cloudfunctions.googleapis.com",
  ])

  project = var.project_id
  service = each.value

  # Do not disable the API when the resource is destroyed
  disable_on_destroy = false
  # Do not disable dependent services when this service is disabled
  disable_dependent_services = false

  depends_on = [time_sleep.wait-for-bootstrap-services]
}

# Wait for the APIs to be fully enabled before creating resources.
# Enabling an API is eventually consistent, so we wait to be on the safe side.
# https://registry.terraform.io/providers/hashicorp/time/latest/docs/resources/sleep
resource "time_sleep" "wait-for-services" {
  create_duration = "60s"
  depends_on      = [google_project_service.my-cap-billing-services]
}

###############################################################################
# GET DATA
###############################################################################

# Project
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/data-sources/project
data "google_project" "my-project" {
  project_id = var.project_id
  depends_on = [time_sleep.wait-for-services]
}

# Billing account
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/data-sources/billing_account
data "google_billing_account" "my-billing-account" {
  billing_account = data.google_project.my-project.billing_account
  depends_on      = [data.google_project.my-project]
}

###############################################################################
# SERVICE ACCOUNTS for Cloud Run Function (runtime + build)
###############################################################################

# Create runtime & trigger service account
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/google_service_account
resource "google_service_account" "my-cap-billing-service-account" {
  project      = data.google_project.my-project.project_id
  account_id   = "sa-cap-billing"
  display_name = "Cap Billing"
  description  = "Service Account to unlink project from billing account"
}

# Create dedicated Cloud Build service account for deploying the function
# https://docs.cloud.google.com/functions/docs/building#provide_a_service_account_for_building_functions
resource "google_service_account" "my-cap-billing-build-service-account" {
  project      = data.google_project.my-project.project_id
  account_id   = "sa-cap-billing-build"
  display_name = "Cap Billing Build"
  description  = "Service Account to build the Cap Billing Cloud Run function"
}

# Wait for service accounts to propagate before binding IAM roles
resource "time_sleep" "wait-for-sa" {
  create_duration = "30s"
  depends_on = [
    google_service_account.my-cap-billing-service-account,
    google_service_account.my-cap-billing-build-service-account,
  ]
}

# Create custom role
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/google_project_iam_custom_role
# https://docs.cloud.google.com/billing/docs/how-to/modify-project#disable_billing_for_a_project
resource "google_project_iam_custom_role" "my-cap-billing-role" {
  project = data.google_project.my-project.project_id
  # Camel case role id to use for this role. Cannot contain - character.
  role_id     = "myCapBilling"
  title       = "Cap Billing Custom Role"
  description = "Custom role to unlink project from billing account"
  stage       = "GA"
  permissions = [
    "resourcemanager.projects.deleteBillingAssignment"
  ]
}

# Grant custom role to runtime service account. Other members for the project are preserved.
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/google_project_iam
resource "google_project_iam_member" "my-cap-billing-role-binding" {
  project    = data.google_project.my-project.project_id
  role       = google_project_iam_custom_role.my-cap-billing-role.name # roles/billing.projectManager
  member     = "serviceAccount:${google_service_account.my-cap-billing-service-account.email}"
  depends_on = [time_sleep.wait-for-sa]
}

# Grant required Cloud Build roles to the build service account
resource "google_project_iam_member" "my-cap-billing-build-roles" {
  for_each = toset([
    "roles/logging.logWriter",
    "roles/artifactregistry.writer",
    "roles/storage.objectViewer",
  ])

  project    = data.google_project.my-project.project_id
  role       = each.value
  member     = "serviceAccount:${google_service_account.my-cap-billing-build-service-account.email}"
  depends_on = [time_sleep.wait-for-sa]
}

###############################################################################
# PUB/SUB TOPIC for BUDGET ALERT
###############################################################################

# Create Pub/Sub topic
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/pubsub_topic
resource "google_pubsub_topic" "my-cap-billing-pubsub" {
  project = data.google_project.my-project.project_id
  name    = var.pubsub_topic
  message_storage_policy {
    allowed_persistence_regions = [var.region]
  }
}

# Create Pub/Sub subscription to have the possibility to read (pull) the messages via the console (dashboard)
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/pubsub_subscription
resource "google_pubsub_subscription" "my-cap-billing-pubsub-pull" {
  project = data.google_project.my-project.project_id
  name    = "${var.pubsub_topic}-pull"
  topic   = google_pubsub_topic.my-cap-billing-pubsub.name
}

###############################################################################
# BUDGET ALERT for BILLING ACCOUNT
###############################################################################

# Create budget alert
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/billing_budget
resource "google_billing_budget" "my-cap-billing-budget" {
  billing_account = data.google_billing_account.my-billing-account.id
  display_name    = "Unlink ${data.google_project.my-project.project_id} from billing account"

  amount {
    specified_amount {
      units = var.target_amount
    }
  }

  threshold_rules {
    spend_basis       = "CURRENT_SPEND"
    threshold_percent = 1.0
  }

  budget_filter {
    projects               = ["projects/${data.google_project.my-project.number}"]
    credit_types_treatment = "INCLUDE_ALL_CREDITS"
  }

  all_updates_rule {
    # Budget alert acts as 'billing-budget-alert@system.gserviceaccount.com' and is automatically added to pub/sub topic
    pubsub_topic = google_pubsub_topic.my-cap-billing-pubsub.id
    # Must be false, otherwise it does not work
    disable_default_iam_recipients = false
  }
}

###############################################################################
# BUCKET and SOURCE CODE for CLOUD RUN FUNCTION
###############################################################################

# Generate random UUID for bucket
resource "random_uuid" "my-cap-billing-bucket" {
}

# Create bucket for Cloud Run function source code
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/storage_bucket
resource "google_storage_bucket" "my-cap-billing-bucket" {
  name                        = random_uuid.my-cap-billing-bucket.id
  project                     = data.google_project.my-project.project_id
  location                    = var.region
  force_destroy               = true
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
}

# Create ZIP with source code for the function
# https://registry.terraform.io/providers/hashicorp/archive/latest/docs/data-sources/archive_file
data "archive_file" "my-cap-billing-source" {
  type = "zip"
  source {
    content  = file("${path.module}/function-source/main.py")
    filename = "main.py"
  }
  source {
    content  = file("${path.module}/function-source/requirements.txt")
    filename = "requirements.txt"
  }
  output_path = "${path.module}/function-source.zip"
}

# Copy source code as ZIP into bucket
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/storage_bucket_object
resource "google_storage_bucket_object" "my-cap-billing-archive" {
  name   = "function-source-${data.archive_file.my-cap-billing-source.output_md5}.zip"
  bucket = google_storage_bucket.my-cap-billing-bucket.name
  source = data.archive_file.my-cap-billing-source.output_path
}

###############################################################################
# CLOUD RUN FUNCTION (2nd gen)
###############################################################################

# Wait for source archive and build IAM permissions to stabilize
resource "time_sleep" "wait-for-archive" {
  create_duration = "60s"
  depends_on = [
    google_storage_bucket_object.my-cap-billing-archive,
    google_project_iam_member.my-cap-billing-build-roles,
    google_project_iam_member.my-cap-billing-role-binding,
  ]
}

# Generate random id for function name
resource "random_id" "my-cap-billing-function" {
  byte_length = 8
}

# Create Cloud Run function (2nd gen) with Eventarc Pub/Sub trigger
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/cloudfunctions2_function
resource "google_cloudfunctions2_function" "my-cap-billing-function" {
  name        = "cap-billing-${random_id.my-cap-billing-function.hex}"
  description = "Function to unlink project from billing account"
  project     = data.google_project.my-project.project_id
  location    = var.region

  build_config {
    # Runtime ID
    # https://docs.cloud.google.com/functions/docs/runtime-support#python
    runtime         = "python314"
    entry_point     = "stop_billing"
    service_account = google_service_account.my-cap-billing-build-service-account.id
    source {
      storage_source {
        bucket = google_storage_bucket.my-cap-billing-bucket.name
        object = google_storage_bucket_object.my-cap-billing-archive.name
      }
    }
    automatic_update_policy {}
  }

  service_config {
    available_memory               = "256M"
    timeout_seconds                = 120
    min_instance_count             = 0
    max_instance_count             = 1
    ingress_settings               = "ALLOW_INTERNAL_ONLY"
    all_traffic_on_latest_revision = true
    service_account_email          = google_service_account.my-cap-billing-service-account.email
    environment_variables = {
      GOOGLE_CLOUD_PROJECT = data.google_project.my-project.project_id
      MY_BUDGET_ALERT_ID   = google_billing_budget.my-cap-billing-budget.id
    }
  }

  event_trigger {
    trigger_region        = var.region
    event_type            = "google.cloud.pubsub.topic.v1.messagePublished"
    pubsub_topic          = google_pubsub_topic.my-cap-billing-pubsub.id
    service_account_email = google_service_account.my-cap-billing-service-account.email
    retry_policy          = "RETRY_POLICY_DO_NOT_RETRY"
  }

  depends_on = [time_sleep.wait-for-archive]
}

# Allow Eventarc trigger service account to invoke the underlying Cloud Run service
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/cloud_run_v2_service_iam
resource "google_cloud_run_v2_service_iam_member" "my-cap-billing-invoker" {
  project  = google_cloudfunctions2_function.my-cap-billing-function.project
  location = google_cloudfunctions2_function.my-cap-billing-function.location
  name     = google_cloudfunctions2_function.my-cap-billing-function.name
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.my-cap-billing-service-account.email}"
}