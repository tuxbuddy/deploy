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

{{/* Explicit existing claims are referenced only. Preserve the default for an old values file. */}}
{{- define "manage.dataClaim" -}}
{{- $claim := get .Values.service.storage "restoreClaim" -}}
{{- if not (kindIs "string" $claim) -}}
{{- fail "service.storage.restoreClaim must be a PVC name" -}}
{{- else if eq $claim "" -}}
{{- printf "%s-data" (include "manage.fullname" .) -}}
{{- else if eq $claim (printf "%s-data" (include "manage.fullname" .)) -}}
{{- fail "service.storage.restoreClaim must be different from the original PVC" -}}
{{- else if or (gt (len $claim) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" $claim)) -}}
{{- fail "service.storage.restoreClaim must be a valid PVC name" -}}
{{- else -}}
{{- $claim -}}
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

{{/* 运行模式（issue #8）：显式 .Values.mode 优先；留空按 replicas 推断——
     >1 → cluster，否则 standalone（与引入 mode 字段前的行为一致）。
     edge 只能显式声明（values-edge.yaml / --set mode=edge），不存在推断出 edge。*/}}
{{- define "manage.mode" -}}
{{- if .Values.mode -}}
{{- .Values.mode -}}
{{- else if gt (int .Values.service.replicas) 1 -}}
cluster
{{- else -}}
standalone
{{- end -}}
{{- end -}}

{{/* 模式组合合法性，渲染期校验（与 standalone/cluster 的 SQLite 多副本校验同一套
     风格，见 service-deployment.yaml 顶部）。非法组合 helm template 直接报错：
       - 未知 mode 取值
       - edge + replicas > 1        （Edge 单副本单写者，多副本属 cluster）
       - edge + clickhouse.enabled  （Edge 资源/带宽预算不含指标落库）*/}}
{{- define "manage.validateMode" -}}
{{- $mode := include "manage.mode" . -}}
{{- if and (ne $mode "standalone") (ne $mode "cluster") (ne $mode "edge") -}}
{{- fail (printf "未知 mode %q：只支持 standalone / cluster / edge（留空按 replicas 推断 standalone/cluster，edge 需显式声明，见 k8s/manage/values-edge.yaml）" $mode) -}}
{{- end -}}
{{- if and (eq $mode "edge") (gt (int .Values.service.replicas) 1) -}}
{{- fail "mode=edge 只支持单副本（Edge 模式单写者 + 资源预算，replicas>1 属 cluster 模式；多副本请去掉 mode=edge 并按 docs/deploy-k8s.md 第 9 节配置外置关系库）" -}}
{{- end -}}
{{- if and (eq $mode "edge") .Values.clickhouse.enabled -}}
{{- fail "mode=edge 不含 ClickHouse 指标库（Edge 资源/带宽预算排除指标落库；指标仅上行转发或不落库，见 docs/deploy-edge.md）" -}}
{{- end -}}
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
