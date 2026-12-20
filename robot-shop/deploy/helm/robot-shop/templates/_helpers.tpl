{{/* Common labels. Call with (dict "name" <component> "root" $). */}}
{{- define "robot-shop.labels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/part-of: robot-shop
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/version: {{ .root.Values.image.tag | default "unset" | quote }}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version }}
{{- end }}

{{/* Selector labels: must never change for an existing Deployment. */}}
{{- define "robot-shop.selectorLabels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/part-of: robot-shop
{{- end }}

{{/*
Image reference for a service: image.tags.<name> if CI set one, else image.tag.
*/}}
{{- define "robot-shop.image" -}}
{{- $img := .root.Values.image -}}
{{- $tag := index ($img.tags | default dict) .name | default $img.tag -}}
{{- printf "%s/%s/%s:%s"
      (required "image.registry is required (ECR registry URL)" $img.registry)
      $img.repositoryPrefix .name
      (required (printf "no image tag for %s: set image.tags.%s or image.tag" .name .name) $tag) -}}
{{- end }}

{{/*
Node pool placement plus spreading. Two replicas of a service should land in
different AZs where possible (zone failure) and never on the same node unless
there is no alternative (node failure). ScheduleAnyway keeps pods schedulable
when a zone is short of capacity: degraded spread beats Pending pods.
Call with (dict "tier" <tier> "name" <component> "root" $).
*/}}
{{- define "robot-shop.scheduling" -}}
{{- $tier := required (printf "unknown tier %q" .tier) (index .root.Values.tiers .tier) -}}
nodeSelector:
  {{- toYaml $tier.nodeSelector | nindent 2 }}
tolerations:
  {{- toYaml $tier.tolerations | nindent 2 }}
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: topology.kubernetes.io/zone
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        {{- include "robot-shop.selectorLabels" . | nindent 8 }}
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        {{- include "robot-shop.selectorLabels" . | nindent 8 }}
{{- end }}

{{/* Restricted-profile container security context. */}}
{{- define "robot-shop.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: [ALL]
{{- end }}

{{/* Redis headless Service domain and the Sentinel address list clients use. */}}
{{- define "robot-shop.redisDomain" -}}
{{- printf "redis-headless.%s.svc.cluster.local" .Release.Namespace -}}
{{- end }}

{{- define "robot-shop.redisSentinels" -}}
{{- $domain := include "robot-shop.redisDomain" . -}}
{{- $list := list -}}
{{- range $i := until (int .Values.redis.replicas) -}}
{{- $list = append $list (printf "redis-%d.%s:26379" $i $domain) -}}
{{- end -}}
{{- join "," $list -}}
{{- end }}

{{/*
Which autoscaler owns a service's replica count: "keda", "hpa" or "" (fixed).
Call with (dict "svc" $svc "root" $).
*/}}
{{- define "robot-shop.scaler" -}}
{{- if and .svc.queueScaling .root.Values.keda.enabled -}}keda
{{- else if and .svc.autoscaling .root.Values.autoscaling.enabled -}}hpa
{{- end -}}
{{- end }}

{{/* The fewest pods a service ever runs: its autoscaler's minimum, or the fixed count. */}}
{{- define "robot-shop.minReplicas" -}}
{{- $scaler := include "robot-shop.scaler" . -}}
{{- if eq $scaler "keda" -}}{{ .svc.queueScaling.minReplicas }}
{{- else if eq $scaler "hpa" -}}{{ .svc.autoscaling.minReplicas }}
{{- else -}}{{ .svc.replicas | default .root.Values.defaults.replicas }}
{{- end -}}
{{- end }}
