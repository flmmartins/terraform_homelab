locals {
  immich_app_name = "immich-photos"
  immich_url      = "photos.${var.domain}"
  immich_app_labels = {
    "part-of" = "photos"
  }
  immich_service_account = "immich-photos-server"
}

resource "kubernetes_namespace_v1" "immich" {
  count = var.photos_nfs_share != null ? 1 : 0
  metadata {
    name   = local.immich_app_name
    labels = local.immich_app_labels
  }
}

resource "kubernetes_persistent_volume_v1" "immich_data" {
  count = var.photos_nfs_share != null ? 1 : 0

  metadata {
    name = "photos"
  }

  spec {
    capacity = {
      storage = var.photos_nfs_share.size
    }

    access_modes = [var.photos_nfs_share.access_mode]

    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = kubernetes_storage_class_v1.manual.metadata[0].name

    persistent_volume_source {
      csi {
        driver        = "nfs.csi.k8s.io"
        volume_handle = "photos"
        volume_attributes = {
          server           = var.photos_nfs_share.server
          share            = var.photos_nfs_share.path
          mountPermissions = "0" # This was added bc despite OnRootMismatch immich was changing permissions every restart
        }
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "immich_data" {
  count = var.photos_nfs_share != null ? 1 : 0
  metadata {
    name      = "${local.immich_app_name}-data"
    namespace = kubernetes_namespace_v1.immich[0].metadata[0].name
    labels = merge(local.immich_app_labels, {
      component = "data"
    })
  }

  spec {
    access_modes = [var.photos_nfs_share.access_mode]
    resources {
      requests = {
        storage = var.photos_nfs_share.size
      }
    }
    volume_name        = kubernetes_persistent_volume_v1.immich_data[0].metadata[0].name
    storage_class_name = kubernetes_storage_class_v1.manual.metadata[0].name
  }
}

# Immich config inside photos share - pre-creation of folder is necessary
resource "kubernetes_persistent_volume_v1" "immich_config" {
  count = var.photos_nfs_share != null ? 1 : 0
  metadata {
    name = "immich-config"
  }
  spec {
    capacity                         = { storage = "300Gi" }
    access_modes                     = [var.photos_nfs_share.access_mode]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = kubernetes_storage_class_v1.manual.metadata[0].name
    persistent_volume_source {
      csi {
        driver        = "nfs.csi.k8s.io"
        volume_handle = "immich-config"
        volume_attributes = {
          server           = var.photos_nfs_share.server
          share            = format("%s/immich-config", var.photos_nfs_share.path)
          mountPermissions = "0" # This was added bc despite OnRootMismatch immich was changing permissions every restart
        }
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim_v1" "immich_config" {
  count = var.photos_nfs_share != null ? 1 : 0
  metadata {
    name      = "${local.immich_app_name}-config"
    namespace = kubernetes_namespace_v1.immich[0].metadata[0].name
    labels = merge(local.immich_app_labels, {
      component = "config"
    })
  }
  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = kubernetes_storage_class_v1.manual.metadata[0].name
    volume_name        = kubernetes_persistent_volume_v1.immich_config[0].metadata[0].name
    resources {
      requests = {
        storage = "300Gi"
      }
    }
  }
}

resource "helm_release" "immich" {
  count = var.photos_nfs_share != null ? 1 : 0

  name        = local.immich_app_name
  namespace   = kubernetes_namespace_v1.immich[0].metadata[0].name
  repository  = "oci://ghcr.io/immich-app/immich-charts"
  chart       = "immich"
  version     = var.immich_chart_version
  max_history = 10
  values = [
    <<-EOF
    defaultPodOptions:
      securityContext:
        runAsUser: ${var.photos_nfs_share.user_id}
        runAsGroup: ${var.photos_nfs_share.group_id}
        fsGroup: ${var.photos_nfs_share.group_id}
        runAsNonRoot: true
        fsGroupChangePolicy: OnRootMismatch
        seccompProfile:
          type: RuntimeDefault
    controllers:
      main:
        containers:
          main:
            env:
              REDIS_HOSTNAME: '{{ printf "%s-valkey" .Release.Name }}'
              IMMICH_MACHINE_LEARNING_URL: '{{ printf "http://%s-machine-learning:3003" .Release.Name }}'
              DB_HOSTNAME: ${var.immich_database.server}
              DB_DATABASE_NAME: ${var.immich_database.database_name}
              DB_USERNAME:
                valueFrom:
                  secretKeyRef:
                    name: ${var.immich_database.credentials_secret_name}
                    key: username
              DB_PASSWORD:
                valueFrom:
                  secretKeyRef:
                    name: ${var.immich_database.credentials_secret_name}
                    key: password
    server:
      controllers:
        main:
          replicas: 1
          strategy: Recreate
          containers:
            main:
              env:
                NODE_OPTIONS: "--max-old-space-size=1333"   # ~65-70% of limit
              resources:
                requests:
                  memory: 256Mi
                  cpu: 100m
                limits:
                  memory: 2Gi 
                  cpu: 700m
              probes:
                # Loose the probes when running high intensive tasks which leaves server unhealthy
                liveness:
                  spec:
                    timeoutSeconds: 15
                    periodSeconds: 30
                    failureThreshold: 10
                readiness:
                  spec:
                    timeoutSeconds: 15
                    periodSeconds: 15
                    failureThreshold: 10
                startup:
                  enabled: true
                  spec:
                    timeoutSeconds: 15
                    periodSeconds: 10
                    failureThreshold: 60
              securityContext:
                allowPrivilegeEscalation: false
                capabilities:
                  drop:
                    - ALL
                runAsNonRoot: true
      persistence:
        photos:
          enabled: true
          type: persistentVolumeClaim
          existingClaim: ${kubernetes_persistent_volume_claim_v1.immich_data[0].metadata[0].name}
          globalMounts:
            - path: /photos
    valkey:
      enabled: true
      controllers:
        main:
          containers:
            main:
              resources:
                requests:
                  cpu: 100m
                  memory: 128Mi
                limits:
                  cpu: 500m
                  memory: 256Mi
              securityContext:
                allowPrivilegeEscalation: false
                capabilities:
                  drop:
                    - ALL
                runAsNonRoot: true
      persistence:
        cache:
          enabled: true
          size: 1Gi
          type: persistentVolumeClaim
          accessMode: ReadWriteMany
          storageClass: default
    machine-learning:
      controllers:
        main:
          strategy: Recreate
          containers:
            main:
              env:
                MACHINE_LEARNING_WORKERS: "1"
                MACHINE_LEARNING_WORKER_TIMEOUT: "120"
                MACHINE_LEARNING_MODEL_TTL: "30"             # unload models after 30s idle (default 300)
                MACHINE_LEARNING_REQUEST_THREADS: "1"
                MACHINE_LEARNING_MODEL_INTRA_OP_THREADS: "1"
                MACHINE_LEARNING_MODEL_INTER_OP_THREADS: "1"
              resources:
                requests:
                  memory: 256Mi
                  cpu: 100m
                limits:
                  memory: 2Gi 
                  cpu: 500m
              securityContext:
                allowPrivilegeEscalation: false
                capabilities:
                  drop:
                    - ALL
                runAsNonRoot: true
      persistence:
        cache:
          enabled: true
          size: 10Gi
          type: persistentVolumeClaim
          accessMode: ReadWriteMany
          storageClass: default
    immich:
      metrics:
        enabled: ${var.enable_metrics}
      persistence:
        library:
          existingClaim: ${kubernetes_persistent_volume_claim_v1.immich_config[0].metadata[0].name}
  EOF
  ]
}

resource "kubernetes_manifest" "httproute_immich" {
  count      = var.photos_nfs_share != null ? 1 : 0
  depends_on = [helm_release.immich]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = local.immich_app_name
      namespace = kubernetes_namespace_v1.immich[0].metadata[0].name
      labels = merge(local.immich_app_labels, {
        component = "httproute"
      })
    }
    spec = {
      parentRefs = [
        {
          name      = var.gateway.name
          namespace = var.gateway.namespace
        }
      ]

      hostnames = [
        local.immich_url
      ]

      rules = [
        {
          matches = [
            {
              path = {
                type  = "PathPrefix"
                value = "/"
              }
            }
          ]
          backendRefs = [
            {
              name = "immich-photos-server"
              port = 2283
            }
          ]
        }
      ]
    }
  }
}

# Agent needs CA on the namespace of the application so here we do a copy
data "kubernetes_config_map_v1" "vault_ca" {
  count = var.photos_nfs_share != null && var.immich_api_key_vault != null ? 1 : 0

  metadata {
    name      = var.immich_api_key_vault.vault_ca_configmap_name
    namespace = var.immich_api_key_vault.vault_ca_configmap_namespace
  }
}

resource "kubernetes_secret_v1" "vault_ca" {
  count = var.photos_nfs_share != null && var.immich_api_key_vault != null ? 1 : 0

  metadata {
    name      = "vault-ca"
    namespace = kubernetes_namespace_v1.immich[0].metadata[0].name
    labels = merge(local.immich_app_labels, {
      component = "vault-ca"
    })
  }

  data_wo = {
    "ca.crt" = data.kubernetes_config_map_v1.vault_ca[0].data["ca.crt"]
  }

  data_wo_revision = 1
}

resource "vault_policy" "immich" {
  count = var.photos_nfs_share != null && var.immich_api_key_vault != null ? 1 : 0

  name   = local.immich_app_name
  policy = <<-EOT
    path "${var.immich_api_key_vault.secret_path}" { capabilities = ["read"] }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "immich" {
  count = var.photos_nfs_share != null && var.immich_api_key_vault != null ? 1 : 0

  role_name                        = local.immich_app_name
  bound_service_account_names      = [local.immich_service_account]
  bound_service_account_namespaces = [kubernetes_namespace_v1.immich[0].metadata[0].name]
  token_max_ttl                    = 1440
  token_policies                   = [vault_policy.immich[0].name]
}
