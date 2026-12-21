{{/* 渲染辅助：名称与必填密钥校验 */}}
{{- define "ai.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "ai.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "ai.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "ai.renderIntegrationDiaglite" -}}
{{- $v := .Values.integration.diagliteBaseUrl -}}
{{- if contains "{{" $v -}}{{ tpl $v . }}{{- else -}}{{ $v }}{{- end -}}
{{- end -}}

{{- define "ai.requireSecrets" -}}
{{- if not .Values.existingSecret -}}
{{- if not .Values.secrets.authJwtSecret -}}
{{- fail "secrets.authJwtSecret 未设置：release 模式下空 JWT 密钥拒绝启动。--set secrets.authJwtSecret=$(openssl rand -hex 32) 或改用 existingSecret。" -}}
{{- end -}}
{{- if not .Values.secrets.llmApiKey -}}
{{- fail "secrets.llmApiKey 未设置：LLM 调用必需。--set secrets.llmApiKey=sk-xxx 或改用 existingSecret。" -}}
{{- end -}}
{{- if not .Values.secrets.diagliteApiToken -}}
{{- fail "secrets.diagliteApiToken 未设置：diaglite 任务网关鉴权必需。--set secrets.diagliteApiToken=$(openssl rand -hex 16) 或改用 existingSecret。" -}}
{{- end -}}
{{- end -}}
{{- end -}}
