provider "google" {
  credentials = file("${path.module}/secrets/account.json")
  project     = var.project_id
  region      = var.region
}

data "google_compute_image" "cos" {
  family  = "cos-stable"
  project = "cos-cloud"
}

locals {
  container_env = {
    GITHUB_APP_INTEGRATION_ID  = trimspace(file("${path.module}/secrets/gh_app_integration_id"))
    GITHUB_OAUTH_CLIENT_ID     = trimspace(file("${path.module}/secrets/gh_oauth_client_id"))
    GITHUB_OAUTH_CLIENT_SECRET = trimspace(file("${path.module}/secrets/gh_oauth_client_secret"))
    GITHUB_APP_WEBHOOK_SECRET  = trimspace(file("${path.module}/secrets/gh_app_webhook_secret"))
    # A docker env file holds one line per variable; cmd/main.go turns "\n" back into newlines.
    GITHUB_APP_PRIVATE_KEY = replace(trimspace(file("${path.module}/secrets/gh_private.key")), "\n", "\\n")
    LISTEN_PORT            = "80"
    CONFIG_PATHS           = ".github/cilium-actions.yml,.github/maintainers-little-helper.yaml"
    LISTEN_ADDRESS         = "0.0.0.0"
    GITHUB_V3_API_URL      = "https://api.github.com/"
  }

  user_data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
    image = var.container_image
    env   = local.container_env
  })

  # cloud-init only runs at boot, so a new user-data or image needs a new VM.
  instance_name = format("%s-%s", var.instance_name, substr(md5("${local.user_data}${data.google_compute_image.cos.self_link}"), 0, 8))
}

resource "google_compute_instance" "vm" {
  project      = var.project_id
  name         = local.instance_name
  machine_type = "g1-small"
  zone         = var.zone

  boot_disk {
    initialize_params {
      image = data.google_compute_image.cos.self_link
    }
  }

  network_interface {
    subnetwork_project = var.subnetwork_project
    subnetwork         = var.subnetwork
    # Remove access_config to avoid assigning a public IP
    # access_config {}
  }

  tags = ["http-server"]

  metadata = {
    user-data = local.user_data
  }

  service_account {
    email = format("%s@%s.iam.gserviceaccount.com", var.service_account_name, var.project_id)
    scopes = [
      "https://www.googleapis.com/auth/cloud-platform",
    ]
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Add a Google-managed SSL certificate resource
resource "google_compute_managed_ssl_certificate" "maintainers_lh_cert" {
  name = "maintainers-lh-cert"

  managed {
    domains = ["maintainers-lh.cilium.rocks"]
  }
}

# Target HTTPS proxy
resource "google_compute_target_https_proxy" "https_proxy" {
  name             = "https-proxy"
  ssl_certificates = [google_compute_managed_ssl_certificate.maintainers_lh_cert.self_link]
  url_map          = google_compute_url_map.url_map.self_link
}

# URL map to route traffic to the backend service
resource "google_compute_url_map" "url_map" {
  name            = "url-map"
  default_service = google_compute_backend_service.backend_service.self_link
}

# Backend service for the VM instance group
resource "google_compute_backend_service" "backend_service" {
  name                  = "backend-service"
  load_balancing_scheme = "EXTERNAL"
  protocol              = "HTTP"
  # Terraform removes the old VM from the group before it adds the new one, so the group stays empty while the old VM drains.
  connection_draining_timeout_sec = 10
  backend {
    group = google_compute_instance_group.instance_group.self_link
  }
  health_checks = [google_compute_health_check.http_health_check.self_link]
}

# Instance group for the VM
resource "google_compute_instance_group" "instance_group" {
  name      = "instance-group"
  instances = [google_compute_instance.vm.self_link]
  zone      = var.zone
  named_port {
    name = "http"
    port = "80"
  }

  # The instance group is zonal, so changing var.zone forces its replacement.
  # Without create_before_destroy Terraform tries to delete the old group
  # first, which fails because the global backend service still references it
  # (resourceInUseByAnotherResource). Creating the replacement first lets the
  # backend service be repointed before the old group is removed. The VM sets
  # this for the same reason.
  lifecycle {
    create_before_destroy = true
  }
}

# HTTP health check for the backend service
resource "google_compute_health_check" "http_health_check" {
  name               = "http-health-check"
  check_interval_sec = 10
  timeout_sec        = 5
  http_health_check {
    port         = 80
    request_path = "/healthz"
  }
}

# Cloud Router for NAT gateway
resource "google_compute_router" "router" {
  name    = "nat-router"
  project = var.project_id
  region  = var.region
  network = "default"
}

# Cloud NAT to allow instances without public IPs to access the internet
resource "google_compute_router_nat" "nat" {
  name                               = "nat-gateway"
  project                            = var.project_id
  router                             = google_compute_router.router.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

# Reserve a global static IP for the load balancer
resource "google_compute_global_address" "lb_ip" {
  name = "lb-ip"
}

# Update the global forwarding rule to use the reserved IP
resource "google_compute_global_forwarding_rule" "https_forwarding_rule" {
  name                  = "https-forwarding-rule"
  target                = google_compute_target_https_proxy.https_proxy.self_link
  port_range            = "443"
  ip_protocol           = "TCP"
  load_balancing_scheme = "EXTERNAL"
  ip_address            = google_compute_global_address.lb_ip.address
}
