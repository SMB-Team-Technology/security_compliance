/*
 * Copyright (c) 2026 Probo Inc <hello@probo.com>.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

locals {
  apis = [
    "sqladmin.googleapis.com",
    "storage.googleapis.com",
    "secretmanager.googleapis.com",
    "servicenetworking.googleapis.com",
    "compute.googleapis.com",
    "container.googleapis.com",
  ]
}

resource "google_project_service" "this" {
  for_each = toset(local.apis)

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

data "google_compute_network" "vpc" {
  name = var.network
}

# Cloud SQL's private-IP path requires a reserved peering range and a
# service-networking connection onto the same VPC the GKE cluster uses.
resource "google_compute_global_address" "private_ip_range" {
  name          = "probo-db-private-ip"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = data.google_compute_network.vpc.id

  depends_on = [google_project_service.this]
}

resource "google_service_networking_connection" "private_vpc_connection" {
  network                 = data.google_compute_network.vpc.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_ip_range.name]
}

resource "random_password" "db" {
  length  = 32
  special = false
}

resource "google_sql_database_instance" "probo" {
  name             = var.sql_instance_name
  project          = var.project_id
  region           = var.region
  database_version = "POSTGRES_16"

  depends_on = [google_service_networking_connection.private_vpc_connection]

  settings {
    tier = var.sql_tier
    # A project whose Cloud SQL default edition is ENTERPRISE_PLUS rejects
    # custom db-custom-* tiers outright ("Invalid Tier ... for
    # ENTERPRISE_PLUS Edition") and only accepts predefined
    # db-perf-optimized-N-* tiers. Force ENTERPRISE explicitly so
    # var.sql_tier's custom tier is always valid, regardless of the
    # project's default.
    edition = "ENTERPRISE"

    ip_configuration {
      ipv4_enabled    = false
      private_network = data.google_compute_network.vpc.id
    }

    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = true
    }

    # Sunday 05:00 UTC, as set on the instance on Dec 4 2026. Without this
    # block Terraform would clear the window and let Google pick any time.
    maintenance_window {
      day  = 7
      hour = 5
    }
  }

  # A safety net, not a substitute for a backup/restore drill: this only
  # stops `terraform destroy` from taking the instance out from under you.
  deletion_protection = true
}

resource "google_sql_database" "probod" {
  name     = var.database_name
  project  = var.project_id
  instance = google_sql_database_instance.probo.name
}

resource "google_sql_user" "probod" {
  name     = var.database_user
  project  = var.project_id
  instance = google_sql_database_instance.probo.name
  password = random_password.db.result
}

resource "google_storage_bucket" "files" {
  name                        = var.bucket_name
  project                     = var.project_id
  location                    = var.region
  uniform_bucket_level_access = true
  force_destroy               = false

  versioning {
    enabled = true
  }
}

# HMAC keys are only issued for service accounts, which is why probod talks
# to GCS through a dedicated one rather than the workload's own identity.
resource "google_service_account" "storage" {
  account_id   = var.storage_service_account_id
  project      = var.project_id
  display_name = "probod S3-compatible access to ${var.bucket_name}"
}

resource "google_storage_bucket_iam_member" "storage_access" {
  bucket = google_storage_bucket.files.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.storage.email}"
}

resource "google_storage_hmac_key" "probo" {
  service_account_email = google_service_account.storage.email
  project                = var.project_id
}

resource "google_secret_manager_secret" "db_password" {
  secret_id = "probo-db-password"
  project   = var.project_id

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "db_password" {
  secret      = google_secret_manager_secret.db_password.id
  secret_data = random_password.db.result
}

resource "google_secret_manager_secret" "s3_hmac_secret" {
  secret_id = "probo-s3-hmac-secret"
  project   = var.project_id

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "s3_hmac_secret" {
  secret      = google_secret_manager_secret.s3_hmac_secret.id
  secret_data = google_storage_hmac_key.probo.secret
}

# Lets deploy-gcp.yaml read both secrets with the same service account it
# already authenticates as, instead of a manual copy-paste into GitHub Secrets.
resource "google_secret_manager_secret_iam_member" "deploy_reads_db_password" {
  secret_id = google_secret_manager_secret.db_password.id
  project   = var.project_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${var.deploy_service_account_email}"
}

resource "google_secret_manager_secret_iam_member" "deploy_reads_s3_hmac_secret" {
  secret_id = google_secret_manager_secret.s3_hmac_secret.id
  project   = var.project_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${var.deploy_service_account_email}"
}

# Standard (non-Autopilot) cluster with pd-standard node disks, deliberately:
# Autopilot's default pd-balanced node disks draw from the same regional
# SSD_TOTAL_GB quota as Cloud SQL, and probod doesn't need fast local disk
# since its state lives in Postgres/GCS, not on the node.
resource "google_container_cluster" "probo" {
  name     = var.gke_cluster_name
  project  = var.project_id
  location = var.region

  network = data.google_compute_network.vpc.id

  # Managed separately below so its machine type / disk / count can change
  # without recreating the cluster.
  remove_default_node_pool = true
  initial_node_count       = 1

  # TEMPORARY: false to let this apply replace a stale cluster left behind
  # in a different region by an earlier failed run (the provider defaults
  # this to true, which blocked exactly that). Flip back to true once a
  # healthy cluster exists — see the follow-up commit.
  deletion_protection = false

  depends_on = [google_project_service.this]
}

resource "google_container_node_pool" "default" {
  name     = "default-pool"
  project  = var.project_id
  location = var.region
  cluster  = google_container_cluster.probo.name

  node_count = var.gke_node_count

  node_config {
    machine_type = var.gke_node_machine_type
    disk_type    = "pd-standard"
    disk_size_gb = var.gke_node_disk_size_gb

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform",
    ]
  }
}

resource "google_project_iam_member" "deploy_gke_developer" {
  project = var.project_id
  role    = "roles/container.developer"
  member  = "serviceAccount:${var.deploy_service_account_email}"
}

resource "google_project_iam_member" "deploy_cloudsql_viewer" {
  project = var.project_id
  role    = "roles/cloudsql.viewer"
  member  = "serviceAccount:${var.deploy_service_account_email}"
}

# Needed to list the HMAC key's accessId at deploy time (gcloud storage hmac
# keys list); narrower than roles/storage.admin.
resource "google_project_iam_member" "deploy_hmac_key_viewer" {
  project = var.project_id
  role    = "roles/storage.hmacKeyAdmin"
  member  = "serviceAccount:${var.deploy_service_account_email}"
}

# Fixed public IP for the GKE Ingress (Google external HTTP(S) load
# balancer). Referenced by name from the Ingress annotation
# kubernetes.io/ingress.global-static-ip-name, so the DNS A record for
# PROBO_DOMAIN never has to change across redeploys.
resource "google_compute_global_address" "ingress" {
  name    = "probo-ingress-ip"
  project = var.project_id

  depends_on = [google_project_service.this]
}
