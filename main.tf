terraform {
  required_providers {
    minikube = {
      source  = "scott-the-programmer/minikube"
      version = ">= 0.3.0"
    }
    kubernetes = {
      source  = "registry.terraform.io/hashicorp/kubernetes"
      version = ">= 2.25.0"
    }
    null = {
      source  = "registry.terraform.io/hashicorp/null"
      version = ">= 3.2.0"
    }
  }
}
  
variable "cluster_name" {
  default = "vbox-lab"
}

provider "minikube" {
  kubernetes_version = "v1.37.0"
}
provider "kubernetes" {
  host                   = minikube_cluster.cluster.host
  client_certificate     = minikube_cluster.cluster.client_certificate
  client_key             = minikube_cluster.cluster.client_key
  cluster_ca_certificate = minikube_cluster.cluster.cluster_ca_certificate
}

resource "minikube_cluster" "cluster" {
  cluster_name = "vbox-lab"
  vm           = true
  driver       = "virtualbox"
  cpus         = 2
  memory       = "4096mb"
  nodes        = 2 # control-plane + 1 worker; 1 — если нужен однонодовый
  cni = "calico"
  addons = [
    "dashboard",
    "default-storageclass",
    "storage-provisioner",
    "metrics-server",
    "ingress"
  ]
}

output "cluster_host" {
  value = minikube_cluster.cluster.host
}

resource "kubernetes_deployment_v1" "web" {
  depends_on = [null_resource.wait_cni]
  metadata {
    name      = "hello-web"
    namespace = "default"
  }
  spec {
    replicas = 1
    selector {
      match_labels = { app = "hello-web" }
    }
    template {
      metadata {
        labels = { app = "hello-web" }
      }
      spec {
        container {
          name  = "hello-web"
          image = "nginxdemos/hello:plain-text" # лёгкий nginx с текстовой страничкой
          port {
            container_port = 80
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "web" {
  depends_on = [null_resource.wait_cni]
  metadata {
    name      = "hello-web"
    namespace = "default"
  }
  spec {
    selector = { app = "hello-web" }
    port {
      port        = 80
      target_port = "80"
    }
    type = "ClusterIP"
  }
}

resource "kubernetes_ingress_v1" "web" {
  depends_on = [null_resource.wait_cni]
  metadata {
    name      = "hello-web"
    namespace = "default"
  }
  spec {
    ingress_class_name = "nginx"
    rule {
      http {
        path {
          path      = "/"
          path_type = "Prefix"
          backend {
            service {
              name = kubernetes_service_v1.web.metadata[0].name
              port {
                number = 80
              }
            }
          }
        }
      }
    }
  }
}

resource "null_resource" "portproxy" {
  triggers = {
    cluster_id = minikube_cluster.cluster.id # пересоздался кластер — обновился проброс
  }

  provisioner "local-exec" {
    interpreter = ["PowerShell", "-Command"]
    command = <<-EOT
      $ip = (minikube ip -p ${var.cluster_name}).Trim()
      Write-Host "Настройка portproxy на $ip"
      netsh interface portproxy delete v4tov4 listenport=80 listenaddress=0.0.0.0 2>$null
      netsh interface portproxy add v4tov4 listenport=80 listenaddress=0.0.0.0 connectport=80 connectaddress=$ip
      if (-not (Get-NetFirewallRule -DisplayName 'Minikube Ingress' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName 'Minikube Ingress' -Direction Inbound -Protocol TCP -LocalPort 80 -Action Allow -Profile Any | Out-Null
      }
      Write-Host "Готово: http://$env:COMPUTERNAME (IP ноутбука в Wi-Fi) :80"
    EOT
  }

  # при destroy чистим за собой

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["PowerShell", "-Command"]
    command     = "netsh interface portproxy delete v4tov4 listenport=80 listenaddress=0.0.0.0 2>$null; exit 0"
  }
}

resource "null_resource" "wait_cni" {
  triggers = {
    cluster_id = minikube_cluster.cluster.id # новый кластер — новая проверка готовности
  }

  provisioner "local-exec" {
    interpreter = ["PowerShell", "-Command"]
    command = <<-EOT
      Write-Host "Ждём готовности calico на всех узлах..."
      minikube kubectl -p ${var.cluster_name} -- wait --for=condition=Ready pod -n kube-system -l k8s-app=calico-node --timeout=300s
      if ($LASTEXITCODE -ne 0) { throw "calico не поднялся за отведённое время" }
      # пауза, чтобы kubelet успел подхватить актуальную CNI-конфигурацию и IPAM
      Start-Sleep -Seconds 10
      Write-Host "CNI готов"
    EOT
  }
}

resource "null_resource" "dashboard_setup" {
  triggers = {
    cluster_id = minikube_cluster.cluster.id # новый кластер — новый patch и новый токен
  }

  provisioner "local-exec" {
    interpreter = ["PowerShell", "-Command"]
    command = <<-EOT
      # 1. ждём, пока аддон создаст сервис дашборда
      $ip = (minikube ip -p ${var.cluster_name}).Trim()
      $ready = $false
      for ($i = 0; $i -lt 60; $i++) {
        minikube kubectl -p ${var.cluster_name} -- -n kubernetes-dashboard get svc kubernetes-dashboard 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $ready = $true; break }
        Start-Sleep -Seconds 5
      }
      if (-not $ready) { throw "сервис kubernetes-dashboard так и не появился" }

      # 2. ClusterIP -> NodePort на фиксированном порту (http: 80 -> 32443)
      $patchFile = Join-Path $env:TEMP "dash-nodeport.json"
      '{"spec":{"type":"NodePort","ports":[{"name":"http","port":80,"nodePort":32443}]}}' | Set-Content -Path $patchFile -Encoding ascii
      minikube kubectl -p ${var.cluster_name} -- -n kubernetes-dashboard patch svc kubernetes-dashboard --patch-file $patchFile
      if ($LASTEXITCODE -ne 0) { throw "не удалось перевести dashboard в NodePort" }


      # 3. admin-user с правами cluster-admin (только для лабы)
      minikube kubectl -p ${var.cluster_name} -- -n kubernetes-dashboard get sa admin-user 2>$null | Out-Null
      if ($LASTEXITCODE -ne 0) {
        minikube kubectl -p ${var.cluster_name} -- -n kubernetes-dashboard create sa admin-user | Out-Null
        minikube kubectl -p ${var.cluster_name} -- create clusterrolebinding dashboard-admin --clusterrole=cluster-admin --serviceaccount=kubernetes-dashboard:admin-user | Out-Null
      }

      # 4. вечный токен: секрет service-account-token без срока действия
      minikube kubectl -p ${var.cluster_name} -- -n kubernetes-dashboard get secret admin-user-token 2>$null | Out-Null
      if ($LASTEXITCODE -ne 0) {
        $manifest = @"
apiVersion: v1
kind: Secret
metadata:
  name: admin-user-token
  namespace: kubernetes-dashboard
  annotations:
    kubernetes.io/service-account.name: "admin-user"
type: kubernetes.io/service-account-token
"@
        $manifest | minikube kubectl -p ${var.cluster_name} -- apply -f - | Out-Null
      }

      # 5. ждём, пока контроллер впишет token в секрет, и сохраняем его в файл
      $tok = ""
      for ($i = 0; $i -lt 30; $i++) {
        $tok = minikube kubectl -p ${var.cluster_name} -- -n kubernetes-dashboard get secret admin-user-token -o jsonpath="{.data.token}" 2>$null
        if ($tok) { break }
        Start-Sleep -Seconds 2
      }
      if (-not $tok) { throw "токен так и не появился в секрете" }

      $tok = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($tok.Trim()))
      $tok | Out-File -FilePath "$env:USERPROFILE\.vbox-lab-dashboard-token" -Encoding ascii -NoNewline

      Write-Host "============================================="
      Write-Host "dashboard (fallback, прямой NodePort) : http://$ip`:32443"
      Write-Host "TOKEN: $tok"
      Write-Host "============================================="

      # 5.5 разрешаем snippet-аннотации
      $patchCmFile = Join-Path $env:TEMP "ingress-cm.json"
      '{"data":{"allow-snippet-annotations":"true"}}' | Set-Content -Path $patchCmFile -Encoding ascii
      minikube kubectl -p ${var.cluster_name} -- -n ingress-nginx patch cm ingress-nginx-controller --patch-file $patchCmFile
      if ($LASTEXITCODE -ne 0) { throw "не удалось разрешить snippet-аннотации в ingress-nginx" }
      Start-Sleep -Seconds 5
      minikube kubectl -p ${var.cluster_name} -- -n ingress-nginx rollout restart deployment ingress-nginx-controller
      if ($LASTEXITCODE -ne 0) { throw "не удалось перезапустить ingress-nginx" }
      minikube kubectl -p ${var.cluster_name} -- -n ingress-nginx wait --for=condition=Ready pod -l app.kubernetes.io/component=controller --timeout=180s
      if ($LASTEXITCODE -ne 0) { throw "ingress-nginx не поднялся после перезапуска" }
      Start-Sleep -Seconds 5


      # 6. логин-пароль: basic auth перед дашбордом + автоподстановка токена
      $user = "admin"
      $pass = "qwe123"
      $sha1 = [Convert]::ToBase64String(
                [System.Security.Cryptography.SHA1]::Create().ComputeHash(
                  [Text.Encoding]::UTF8.GetBytes($pass)))
      $creds = @"
apiVersion: v1
kind: Secret
metadata:
  name: dashboard-basic-auth
  namespace: kubernetes-dashboard
type: Opaque
stringData:
  auth: "$user`:{SHA}$sha1"
"@
      $creds | minikube kubectl -p ${var.cluster_name} -- apply -f - | Out-Null

      $hostName = "dash.$ip.nip.io"
      $ingress = @"
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: kubernetes-dashboard-auth
  namespace: kubernetes-dashboard
  annotations:
    nginx.ingress.kubernetes.io/auth-type: basic
    nginx.ingress.kubernetes.io/auth-secret: dashboard-basic-auth
    nginx.ingress.kubernetes.io/ssl-redirect: "false"
    nginx.ingress.kubernetes.io/configuration-snippet: |
      proxy_set_header Authorization "Bearer $tok";
spec:
  ingressClassName: nginx
  rules:
  - host: $hostName
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: kubernetes-dashboard
            port:
              number: 80
"@
      $ingress | minikube kubectl -p ${var.cluster_name} -- apply -f - 

      Write-Host "dashboard : http://$hostName"
      Write-Host "LOGIN: $user / $pass"
      $creds | minikube kubectl -p ${var.cluster_name} -- apply -f -
      if ($LASTEXITCODE -ne 0) { throw "не удалось создать secret dashboard-basic-auth" }


    EOT
  }

  # при destroy чистим локальный файл с токеном
  provisioner "local-exec" {
    when        = destroy
    interpreter = ["PowerShell", "-Command"]
    command     = "Remove-Item \"$env:USERPROFILE\\.vbox-lab-dashboard-token\" -ErrorAction SilentlyContinue"
  }
}
