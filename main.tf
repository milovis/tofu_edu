terraform {
  required_providers {
    minikube = {
      source  = "scott-the-programmer/minikube"
      version = ">= 0.3.0"
    }
  }
}

provider "minikube" {
  kubernetes_version = "v1.30.0"
}

resource "minikube_cluster" "cluster" {
  cluster_name = "vbox-lab"
  vm           = true
  driver       = "virtualbox"
  cpus         = 2
  memory       = "4096mb"
  nodes        = 2 # control-plane + 1 worker; 1 — если нужен однонодовый
  addons = [
    "dashboard",
    "default-storageclass",
    "storage-provisioner",
    "metrics-server"
  ]
}

output "kubeconfig_path" {
  value = minikube_cluster.cluster.kubeconfig_path
}
