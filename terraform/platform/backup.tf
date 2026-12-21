###############################################################################
# Phase 7: Velero (docs/dr/README.md). Backs up the orbitwatch namespace to the data stack's
# Object Lock bucket (terraform/data/backup.tf), daily and before every drill.
#   - Resources: everything in the namespace except Secrets (External Secrets copies them from
#     Secrets Manager again) and Events.
#   - Volumes: only the ones a pod opts in to with backup.velero.io/backup-volumes (MLflow's
#     SQLite database, an emptyDir), copied by the node-agent with kopia, encrypted with the key
#     in Secrets Manager before they leave the node.
#   - No volume snapshots: nothing here uses a PersistentVolume.
# The role can write and delete objects, never versions, retention or bucket settings: what the
# cluster can do to its backups ends at a delete marker (DR3).
###############################################################################

locals {
  # Also the image of the init container Velero adds to a restored pod to wait for its files.
  # Kyverno must let exactly this one into the orbitwatch namespace: keep in step with
  # deploy/policies/restrict-image-sources.yaml (scripts/render-chart.sh checks it)
  velero_image = "docker.io/velero/velero:${var.velero_version}@${var.velero_image_digest}"
}

module "velero_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 1.12"

  name                 = "${var.name}-velero"
  attach_custom_policy = true

  policy_statements = [
    {
      sid       = "FindTheBucket"
      actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
      resources = [data.aws_s3_bucket.backup.arn]
    },
    {
      # DeleteObject without a version ID only adds a delete marker. Not granted:
      # s3:DeleteObjectVersion, s3:BypassGovernanceRetention, s3:PutObjectRetention, s3:Put*Configuration
      sid       = "WriteBackups"
      actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
      resources = ["${data.aws_s3_bucket.backup.arn}/*"]
    },
    {
      sid       = "UseTheBackupKey"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [data.aws_kms_alias.backup.target_key_arn]
      condition = [{
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["s3.${var.region}.amazonaws.com"]
      }]
    },
  ]

  # The server, the node-agent DaemonSet and the repository maintenance Jobs all run as this one
  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "velero"
      service_account = "velero-server"
    }
  }
}

resource "helm_release" "velero" {
  name             = "velero" # the restore helper looks the image up on deployment/velero
  namespace        = "velero"
  create_namespace = true
  repository       = "https://vmware-tanzu.github.io/helm-charts"
  chart            = "velero"
  version          = var.velero_chart_version
  timeout          = 600

  values = [yamlencode({
    image = {
      repository = "docker.io/velero/velero"
      tag        = var.velero_version
      digest     = var.velero_image_digest
    }
    initContainers = [{
      name            = "velero-plugin-for-aws"
      image           = var.velero_aws_plugin_image
      imagePullPolicy = "IfNotPresent"
      volumeMounts    = [{ mountPath = "/target", name = "plugins" }]
      resources       = { requests = { cpu = "10m", memory = "32Mi" }, limits = { memory = "128Mi" } }
      securityContext = { allowPrivilegeEscalation = false, capabilities = { drop = ["ALL"] } }
    }]
    kubectl = { image = { tag = var.kubectl_image_tag } } # the CRD upgrade hook

    nodeSelector             = local.system_nodes
    resources                = { requests = { cpu = "50m", memory = "128Mi" }, limits = { memory = "512Mi" } }
    podSecurityContext       = { seccompProfile = { type = "RuntimeDefault" } }
    containerSecurityContext = { allowPrivilegeEscalation = false, capabilities = { drop = ["ALL"] } }

    serviceAccount = { server = { name = "velero-server" } }
    credentials    = { useSecret = false } # EKS Pod Identity; no key in the cluster

    configuration = {
      backupStorageLocation = [{
        name     = "default"
        provider = "aws"
        bucket   = data.aws_s3_bucket.backup.bucket
        prefix   = "velero"
        default  = true
        config   = { region = var.region } # SSE-KMS: the bucket's default key, for kopia's writes too
      }]
      uploaderType             = "kopia"
      defaultVolumesToFsBackup = false # opt-in, per pod: backup.velero.io/backup-volumes
      defaultBackupTTL         = "168h"
      logFormat                = "json"
    }
    snapshotsEnabled = false # no PersistentVolumes, nothing to snapshot

    deployNodeAgent = true
    nodeAgent = {
      # On every node, the app's included: it reads pod volumes from /var/lib/kubelet/pods
      resources = { requests = { cpu = "25m", memory = "64Mi" }, limits = { memory = "1Gi" } }
    }

    schedules = {
      "orbitwatch-daily" = {
        schedule                   = "0 3 * * *" # 03:00 UTC; RPO 24 h
        useOwnerReferencesInBackup = false       # deleting the schedule must not delete its backups
        template = {
          ttl                = "168h" # 7 restore points
          storageLocation    = "default"
          includedNamespaces = ["orbitwatch"]
          # Secrets: External Secrets copies them again. The rest is derived state its controller
          # rebuilds, and a stale copy would fight it: a TargetGroupBinding names a target group
          # that went with the old load balancer, and that field can't be changed
          excludedNamespaceScopedResources = [
            "secrets", "events", "events.events.k8s.io",
            "targetgroupbindings.elbv2.k8s.aws", "endpoints", "endpointslices.discovery.k8s.io",
            "policyreports.wgpolicyk8s.io", "ephemeralreports.reports.kyverno.io",
            "verticalpodautoscalercheckpoints.autoscaling.k8s.io",
          ]
          snapshotVolumes          = false
          defaultVolumesToFsBackup = false
        }
      }
    }

    # The init container Velero adds to each restored pod with a file-system backup. In the
    # orbitwatch namespace it must pass Pod Security "restricted" and Kyverno (pinned image,
    # requests and a memory limit), or the restored MLflow pod would be refused
    configMaps = {
      "fs-restore-action-config" = {
        labels = { "velero.io/plugin-config" = "", "velero.io/pod-volume-restore" = "RestoreItemAction" }
        data = {
          image      = local.velero_image
          cpuRequest = "10m"
          memRequest = "32Mi"
          cpuLimit   = "100m"
          memLimit   = "64Mi"
          secCtx = yamlencode({
            allowPrivilegeEscalation = false
            readOnlyRootFilesystem   = true
            runAsNonRoot             = true
            capabilities             = { drop = ["ALL"] }
            seccompProfile           = { type = "RuntimeDefault" }
          })
        }
      }
    }

    metrics = { serviceMonitor = { enabled = true } } # Prometheus picks up every ServiceMonitor

    # kopia's repository password, from Secrets Manager (terraform/data/backup.tf). Velero
    # writes a fixed default one at its first start if the Secret isn't there yet; scripts/p7.sh
    # connect checks that this one won the race, before the first file-system backup
    extraObjects = [
      {
        apiVersion = "external-secrets.io/v1"
        kind       = "SecretStore"
        metadata   = { name = "aws-secrets-manager", namespace = "velero" }
        spec       = { provider = { aws = { service = "SecretsManager", region = var.region } } }
      },
      {
        apiVersion = "external-secrets.io/v1"
        kind       = "ExternalSecret"
        metadata   = { name = "velero-repo-credentials", namespace = "velero" }
        spec = {
          refreshInterval = "1h"
          secretStoreRef  = { kind = "SecretStore", name = "aws-secrets-manager" }
          target          = { name = "velero-repo-credentials", creationPolicy = "Owner", deletionPolicy = "Retain" }
          data            = [{ secretKey = "repository-password", remoteRef = { key = data.aws_secretsmanager_secret.kopia.name } }]
        }
      },
    ]
  })]

  depends_on = [module.eks, module.velero_pod_identity, helm_release.external_secrets, helm_release.kube_prometheus_stack]
}
