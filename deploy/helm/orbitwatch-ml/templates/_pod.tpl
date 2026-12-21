{{- define "orbitwatch-ml.skips" -}}
checkov.io/skip1: CKV_K8S_43=Immutable SHA tags in an IMMUTABLE ECR repo; CI signs the digest, and Kyverno verifies it and pins the pod to it
checkov.io/skip2: CKV_K8S_11=No CPU limit on purpose (avoids CFS throttling); CPU request is set and memory is limited
{{- end }}

{{- /* Pod settings every ML pod shares: Pod Security "restricted", read-only root, /tmp only */ -}}
{{- define "orbitwatch-ml.securityContext" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
  fsGroup: 10001
  seccompProfile: { type: RuntimeDefault }
{{- end }}

{{- define "orbitwatch-ml.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: { drop: ["ALL"] }
{{- end }}

{{- define "orbitwatch-ml.image" -}}
image: "{{ .Values.image.repository }}:{{ .Values.image.tag }}"
imagePullPolicy: Always
{{- end }}

{{- define "orbitwatch-ml.env" -}}
- { name: ML_BUCKET, value: {{ required "bucket is set by scripts/p6.sh" .Values.bucket | quote }} }
- { name: AWS_REGION, value: {{ .Values.region | quote }} }
- { name: AWS_DEFAULT_REGION, value: {{ .Values.region | quote }} }
- { name: IMAGE_TAG, value: {{ .Values.image.tag | quote }} }
- { name: GIT_PYTHON_REFRESH, value: quiet } # MLflow looks for a git binary the image doesn't have
{{- end }}

{{- /* Training and restore: MLflow clients, on Spot, one retry, gone 6 hours after they end */ -}}
{{- define "orbitwatch-ml.trainJob" -}}
{{- $v := .root.Values -}}
backoffLimit: 1
activeDeadlineSeconds: {{ $v.train.activeDeadlineSeconds }}
ttlSecondsAfterFinished: {{ $v.train.ttlSecondsAfterFinished }}
template:
  metadata:
    labels: { app: {{ .app }}, mlflow-client: "true" }
  spec:
    restartPolicy: Never
    serviceAccountName: {{ .sa }}
    automountServiceAccountToken: false
    nodeSelector:
      workload: apps
      karpenter.sh/capacity-type: spot # a training run can be repeated; Spot is ~70% cheaper
    {{- include "orbitwatch-ml.securityContext" .root | nindent 4 }}
    containers:
      - name: {{ .app | trimPrefix "orbitwatch-ml-" }}
        {{- include "orbitwatch-ml.image" .root | nindent 8 }}
        command: {{ .command | toJson }}
        env:
          {{- include "orbitwatch-ml.env" .root | nindent 10 }}
          - { name: MLFLOW_TRACKING_URI, value: "http://mlflow:{{ $v.mlflow.port }}" }
          - { name: MLFLOW_HTTP_REQUEST_TIMEOUT, value: "60" }
          - { name: MLFLOW_HTTP_REQUEST_MAX_RETRIES, value: "3" }
          - { name: TRAIN_CORRUPT, value: "" }
          - { name: CHAMPION_VERSION, value: "" }
        resources:
          {{- toYaml $v.train.resources | nindent 10 }}
        {{- include "orbitwatch-ml.containerSecurity" .root | nindent 8 }}
        volumeMounts:
          - { name: tmp, mountPath: /tmp }
    volumes:
      - name: tmp
        emptyDir: { sizeLimit: 1Gi }
{{- end }}
