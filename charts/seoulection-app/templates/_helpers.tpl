{{- /*
  _ 로 시작하는 파일은 YAML 로 출력되지 않는다. 여러 템플릿이 같이 쓰는 조각만 둔다.
*/}}

{{- /* 리소스 이름 = helm install 할 때 붙인 릴리스 이름 (gateway, identity-app ...) */}}
{{- define "seoulection-app.name" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end }}

{{- /*
  셀렉터용 레이블. 🔴 Deployment 의 selector 는 만든 뒤 바꿀 수 없다 → 절대 안 바뀌는 값만 넣는다.
*/}}
{{- define "seoulection-app.selectorLabels" -}}
app.kubernetes.io/name: {{ include "seoulection-app.name" . }}
{{- end }}

{{- /* 분류용 레이블 — 사람과 도구(kubectl -l, Prometheus)가 고를 때 쓴다 */}}
{{- define "seoulection-app.labels" -}}
{{ include "seoulection-app.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.image.tag | quote }}
app.kubernetes.io/part-of: seoulection
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end }}

{{- /* probe 의 검사 방법 한 덩어리. dict "probe" .Values.probe "path" <경로> 로 부른다 */}}
{{- define "seoulection-app.probeHandler" -}}
{{- if eq .probe.type "http" }}
httpGet:
  path: {{ .path }}
  port: {{ .probe.port }}
{{- else }}
tcpSocket:
  port: {{ .probe.port }}
{{- end }}
{{- end }}
