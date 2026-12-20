{{- define "orbitwatch.tleRefresh.skips" -}}
checkov.io/skip1: CKV_K8S_43=Immutable SHA tags in an IMMUTABLE ECR repo; CI signs the digest, and Kyverno verifies it and pins the pod to it
checkov.io/skip2: CKV_K8S_11=No CPU limit on purpose (avoids CFS throttling); CPU request is set and memory is limited
checkov.io/skip3: CKV_K8S_38=This job writes the ConfigMap through the Kubernetes API; its Role allows get and patch on that one object
{{- end }}

{{- /* The job spec shared by the CronJob and the PostSync hook. One attempt only: retrying at
       once is what gets a client blocked by CelesTrak. */ -}}
{{- define "orbitwatch.tleRefresh.job" -}}
{{- $v := .root.Values -}}
backoffLimit: 0
# Must be longer than every timeout in app/orbitwatch/refresh.py together (15 + 10 + 90 + 15 =
# 130 s) plus the time Karpenter needs for a new node (about 60 s), or a slow run is killed
# before it can log what it was waiting for.
activeDeadlineSeconds: 300
ttlSecondsAfterFinished: 21600
template:
  metadata:
    labels: { app: orbitwatch-tle-refresh }
  spec:
    restartPolicy: Never
    nodeSelector:
      workload: apps
    serviceAccountName: orbitwatch-tle-refresh
    automountServiceAccountToken: true
    securityContext:
      runAsNonRoot: true
      runAsUser: 10001
      fsGroup: 10001
      seccompProfile: { type: RuntimeDefault }
    containers:
      - name: refresh
        image: "{{ $v.image.repository }}:{{ $v.image.tag }}"
        imagePullPolicy: Always
        {{- if $v.gameday.blockCelesTrak }}
        # The VPC CNI lets a new pod talk freely for its first seconds, until the policy reaches
        # the node. Wait for it, or the download gets out before the block is in place.
        command: ["/bin/sh", "-c", "sleep 20; exec python -m orbitwatch.refresh \"$@\"", "refresh"]
        {{- else }}
        command: ["python", "-m", "orbitwatch.refresh"]
        {{- end }}
        args: {{ .args | toJson }}
        env:
          - { name: TLE_CONFIGMAP, value: {{ $v.tle.configMap | quote }} }
          {{- if $v.gameday.blockCelesTrak }}
          - { name: MIN_AGE_SECONDS, value: "0" } # try even if the cache is fresh; nothing gets out
          {{- end }}
        resources:
          requests: { cpu: 50m, memory: 64Mi }
          limits: { memory: 128Mi }
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities: { drop: ["ALL"] }
{{- end }}
