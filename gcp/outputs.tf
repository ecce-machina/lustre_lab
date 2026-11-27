output "image_family" {
  value = var.image_family
}

output "mds_private_ip" {
  value = google_compute_instance.mds.network_interface[0].network_ip
}

output "oss_private_ips" {
  value = google_compute_instance.oss[*].network_interface[0].network_ip
}

output "client_private_ips" {
  value = google_compute_instance.client[*].network_interface[0].network_ip
}

output "client_names" {
  value = google_compute_instance.client[*].name
}

output "oss_names" {
  value = google_compute_instance.oss[*].name
}

output "cluster_inventory" {
  description = "Provider-independent Lustre cluster inventory"

  value = {
    fsname = var.fsname

    nodes = concat(
      [
        {
          name       = google_compute_instance.mds.name
          role       = "mds"
          private_ip = google_compute_instance.mds.network_interface[0].network_ip
          ssh_ip     = google_compute_instance.mds.network_interface[0].access_config[0].nat_ip
          device     = "/dev/disk/by-id/google-mdt0"
          index      = 0
        }
      ],
      [
        for i, node in google_compute_instance.oss : {
          name       = node.name
          role       = "oss"
          private_ip = node.network_interface[0].network_ip
          ssh_ip     = node.network_interface[0].access_config[0].nat_ip
          device     = "/dev/disk/by-id/google-ost${i}"
          index      = i
        }
      ],
      [
        for i, node in google_compute_instance.client : {
          name       = node.name
          role       = "client"
          private_ip = node.network_interface[0].network_ip
          ssh_ip     = node.network_interface[0].access_config[0].nat_ip
          device     = null
          index      = i
        }
      ]
    )
  }
}
