output "container_image" {
  description = "The container image the VM runs"
  value       = var.container_image
}

output "instance_name" {
  description = "The deployed instance name"
  value       = local.instance_name
}
