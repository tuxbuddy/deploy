{{/* 展开名前缀：release 名含 chart 名（manage）时直接用 release 名；否则 release-chart。
     例：helm install manage ./k8s/manage → 前缀 manage（资源 manage-service / manage-frontend）*/}}
{{- define "manage.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "manage.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* manage-service 容器用的密钥 Secret 名 */}}
{{- define "manage.secretName" -}}
{{- if .Values.existingSecret -}}
{{- .Values.existingSecret -}}
{{- else -}}
{{- include "manage.fullname" . -}}-secrets
{{- end -}}
{{- end -}}

{{/* 公共标签 */}}
{{- define "manage.labels" -}}
app.kubernetes.io/name: {{ include "manage.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: manage
{{- end -}}

{{/* 关系库是否已外置（cluster 模式多副本的前提）。
     命中其一即算：mysql.enabled=true（chart 内建）或 extraEnv.DB_DRIVER 指向
     外部 MySQL/PostgreSQL。clickhouse 只是指标库，不能替代关系库。*/}}
{{- define "manage.externalDbEnabled" -}}
{{- $extDriver := "" -}}
{{- if .Values.service.extraEnv -}}
{{- $extDriver = get .Values.service.extraEnv "DB_DRIVER" | default "" | toString -}}
{{- end -}}
{{- if or .Values.mysql.enabled (and (ne $extDriver "") (ne $extDriver "sqlite")) -}}
true
{{- else -}}
false
{{- end -}}
{{- end -}}
