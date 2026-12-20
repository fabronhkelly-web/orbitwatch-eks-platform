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
activeDeadlineSeconds: 180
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
        command: ["python", "-m", "orbitwatch.refresh"]
        args: {{ .args | toJson }}
        env:
          - { name: TLE_CONFIGMAP, value: {{ $v.tle.configMap | quote }} }
        resources:
          requests: { cpu: 50m, memory: 64Mi }
          limits: { memory: 128Mi }
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities: { drop: ["ALL"] }
{{- end }}
