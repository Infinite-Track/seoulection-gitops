# 운영 EKS 배포 순서 (seoulection-prod, us-east-1)

모든 명령은 저장소 루트에서. 🔴 매번 `kubectl config current-context` 가 `seoulection-prod` 인지 먼저 본다.

## 누가 무엇을

| 무엇 | 어디서 | 상태 |
|---|---|---|
| VPC·서브넷·NAT, EKS·노드 | infra 레포 Terraform | ✅ |
| **RDS Postgres 5대**, **Valkey 3개**, **DocumentDB 2개** | infra 레포 Terraform (`envs/prod/data`) | ✅ |
| ALB Controller 권한(IAM 역할 + Pod Identity) | infra 레포 Terraform (`envs/prod/platform`) | ✅ |
| EBS CSI Driver + gp3 StorageClass | 수동(ManagedBy=manual) + `platform/storageclass-gp3.yaml` | ✅ (지금은 쓰는 곳 없음 — DB 가 전부 관리형) |
| metrics-server (kubectl top · HPA) | 이 저장소(Helm) | 아래 2단계 |
| ArgoCD (Git → 클러스터 동기화) | 이 저장소(Helm) | 아래 3단계 |
| ALB Controller 설치 | 이 저장소(Helm) | 아래 4단계 |
| 앱 Secret, 앱 7개 | 이 저장소 | 아래 5~7단계 |

DB 는 **클러스터 안에 띄우지 않는다** — 전부 AWS 관리형이다.

| 앱 | Postgres (RDS) | Redis (Valkey) | Mongo (DocumentDB) |
|---|---|---|---|
| gateway | — | auth | — |
| identity | `seoulection-identity` / **`identity_db`** | auth | — |
| skin | `seoulection-skin` / `skin` | skin | skin (`skin-db`) |
| product | `seoulection-product` / `product` | auth | — |
| product-admin | `seoulection-product` / `product` | — | product (`seoulection`) |
| notification | `seoulection-notification` / `notification` | auth | — |
| recommendation | `seoulection-recommendation` / `recommendation` | recommendation | — |

## 1. 맥에서 EKS·AWS 접근

SSO 프로필 `seoulection` (만료되면 `aws sso login --profile seoulection`).
```bash
aws eks update-kubeconfig --name seoulection-prod --region us-east-1 --alias seoulection-prod --profile seoulection
kubectl config current-context        # seoulection-prod
kubectl get nodes                     # 3대 Ready
```

## 2. metrics-server

`kubectl top` 과 HPA 가 읽는 현재 CPU·메모리 API. 가장 작고 의존성이 없어 먼저 올린다. 설정은 `platform/metrics-server.values.yaml`.
```bash
helm upgrade --install metrics-server metrics-server/metrics-server -n kube-system --version 3.14.0 \
  -f platform/metrics-server.values.yaml
kubectl -n kube-system rollout status deploy/metrics-server
kubectl top nodes                     # 1분쯤 뒤부터 값이 나온다
```

## 3. ArgoCD

Git(이 저장소)에 적힌 대로 클러스터를 맞추는 컨트롤러. 설정은 `platform/argocd.values.yaml`. 🔴 화면은 port-forward 로만 본다 — 클러스터 전체를 바꿀 수 있는 권한이라 Ingress 로 열지 않는다.
```bash
helm repo add argo https://argoproj.github.io/argo-helm && helm repo update
helm upgrade --install argocd argo/argo-cd -n argocd --create-namespace --version 10.10.3 \
  -f platform/argocd.values.yaml
kubectl -n argocd rollout status statefulset/argocd-application-controller
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo   # admin 초기 비밀번호
kubectl -n argocd port-forward svc/argocd-server 8443:80                                                     # http://localhost:8443
```
이 저장소는 private 이라 ArgoCD 가 읽을 권한이 필요하다. 조직 정책이 Deploy Key 를 막아 두어 **GitHub App** 으로 한다(조직 owner 가 만든다).
- App 만들기: https://github.com/organizations/Infinite-Track/settings/apps/new — Webhook 끔, Repository permissions 는 Contents: Read-only 만
- App 페이지에서 App ID 적어 두고, Private keys → Generate 로 .pem 내려받기 (🔴 Git 에 넣지 않는다)
- Install App → Only select repositories → seoulection-gitops. 설치 뒤 주소 끝의 숫자가 Installation ID
- 값은 금고(Secrets Manager `seoulection/prod/argocd-github-app`, 키 `appId`·`installationId`·`privateKey`)에 넣고,
  Secret 은 `scripts/create-prod-secrets.sh` 가 만든다. 🔴 이 금고 자리는 infra Terraform 이 아니라 CLI 로 만들었다(ManagedBy=manual) — 나중에 Terraform import 대상.
```bash
mv ~/Downloads/argocd-seoulection*.pem ~/.ssh/argocd-github-app.pem && chmod 600 ~/.ssh/argocd-github-app.pem
APP_ID=123456 INST_ID=12345678            # 🔴 꺾쇠 없이 숫자만. <...> 를 그대로 치면 zsh 가 리디렉션으로 읽는다
SECRET_JSON=$(python3 -c 'import json,sys; print(json.dumps({"appId": sys.argv[1], "installationId": sys.argv[2], "privateKey": open(sys.argv[3]).read()}))' "$APP_ID" "$INST_ID" ~/.ssh/argocd-github-app.pem)
echo "${#SECRET_JSON} bytes"                 # 0 이면 위에서 실패한 것 — pem 경로·ID 확인. 비밀값은 화면에 찍지 않는다
aws secretsmanager create-secret --profile seoulection --region us-east-1 \
  --name seoulection/prod/argocd-github-app --description "appId, installationId, privateKey - ArgoCD reads gitops repo" \
  --tags Key=ManagedBy,Value=manual --secret-string "$SECRET_JSON"
unset SECRET_JSON
AWS_PROFILE=seoulection scripts/create-prod-secrets.sh      # argocd/repo-seoulection-gitops 가 만들어진다
```
http://localhost:8443/settings/repos 에 Successful 이 보이면 된다. 등록 뒤 `kubectl apply -f argocd/root.yaml` — 자세한 건 [../argocd/README.md](../argocd/README.md).

## 4. ALB Controller 설치

```bash
helm repo add eks https://aws.github.io/eks-charts && helm repo update
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller --version 3.6.0 \
  -n kube-system -f platform/aws-load-balancer-controller.values.yaml
kubectl -n kube-system rollout status deploy/aws-load-balancer-controller
```

## 5. Secret

bootstrap 비밀값(ArgoCD 저장소 인증·Grafana·kafbat-ui·Webex) — 금고에서 읽거나 없을 때만 만든다(다시 돌려도 안 바뀐다).
```bash
AWS_PROFILE=seoulection scripts/create-prod-secrets.sh
```
앱 비밀값 `seoulection/app-secrets`(키 12개)는 **External Secrets 가 만든다** — 아래 8절 "비밀값 자동 반영". 스크립트는 더 이상 만들지 않는다.
GHCR 이미지 받기용 — **사람이 직접**. GitHub 토큰(classic, `read:packages`)이 필요하다.
```bash
read -rs GHCR_TOKEN                     # 토큰을 붙여넣고 엔터 (화면·기록에 안 남는다)
kubectl -n seoulection create secret docker-registry ghcr \
  --docker-server=ghcr.io --docker-username=<GitHub 아이디> --docker-password="$GHCR_TOKEN"
unset GHCR_TOKEN
```

## 6. 앱 7개

```bash
for app in identity-app gateway skin-app product-app product-admin notification-app recommendation-app; do
  helm upgrade --install $app charts/seoulection-app -n seoulection \
    -f values/$app.yaml -f values/prod/$app.yaml
done
kubectl -n seoulection get pods -o wide -w
```
빈 RDS 에 각 앱의 Flyway·migrate 가 테이블을 만든다. 처음 몇 번 재시작은 정상(서로를 기다리지 않고 뜬다).

## 7. 확인

```bash
kubectl -n seoulection get ingress gateway         # ADDRESS 에 ALB 주소 (몇 분 걸린다)
curl -s http://<ALB 주소>/api/v1/legal/terms | head -c 300
```

## 팀원 접속 (ArgoCD · Grafana · Prometheus · kafbat-ui)

화면은 전부 port-forward 로만 본다(Ingress 없음). 그래서 "kubectl 로 클러스터에 붙을 수 있는 사람" 이어야 한다.
EKS Access Entry 에 SSO 권한 세트 `myisb_IsbUsersPS` 가 등록돼 있어, **그 권한 세트를 받은 팀원은 추가 설정 없이** 된다.
(보기 전용 권한이 필요하면 infra 레포에서 별도 권한 세트 + `AmazonEKSViewPolicy` Access Entry — 다음 일)

처음 한 번:
```bash
brew install awscli kubectl
cat >> ~/.aws/config <<'EOF'

[profile seoulection]
sso_session = seoulection
sso_account_id = 091974775936
sso_role_name = myisb_IsbUsersPS
region = us-east-1

[sso-session seoulection]
sso_start_url = https://identitycenter.amazonaws.com/ssoins-7230d1e2614e2ceb
sso_region = ap-northeast-2
sso_registration_scopes = sso:account:access
EOF
aws sso login --profile seoulection
aws eks update-kubeconfig --name seoulection-prod --region us-east-1 --alias seoulection-prod --profile seoulection
kubectl get nodes                     # 3대 Ready 면 성공
```
매번 (SSO 만료 시 `aws sso login --profile seoulection` 다시). 각 줄을 **다른 터미널 탭**에서, 탭을 닫으면 끊긴다:

| 화면 | 터널 | 주소 | 아이디 / 비밀번호 |
|---|---|---|---|
| ArgoCD | `kubectl -n argocd port-forward svc/argocd-server 8443:80` | http://localhost:8443 | admin / `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' \| base64 -d; echo` |
| Grafana | `kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80` | http://localhost:3000 | admin / `kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' \| base64 -d; echo` |
| Prometheus | `kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090` | http://localhost:9090 | 없음 |
| kafbat-ui | `kubectl -n kafka port-forward svc/kafbat-ui 8085:80` | http://localhost:8085 | admin / `kubectl -n kafka get secret kafbat-ui-auth -o jsonpath='{.data.SPRING_SECURITY_USER_PASSWORD}' \| base64 -d; echo` |

제대로 된 방법(도메인 + ALB + GitHub 조직 로그인)은 도메인·ACM 이 생긴 뒤 — "아직 없는 것" 참고.

## 8. ArgoCD 도입 뒤 추가된 부품 (helm 명령 없이 Git → ArgoCD)

새 부품은 `platform/<이름>.values.yaml` + `argocd/applications/platform/<이름>.yaml` 을 PR 로 올리고 머지한 뒤:
```bash
kubectl -n argocd patch application root --type merge -p '{"operation":{"sync":{}}}'        # 1) root Sync → 새 Application 생성
kubectl -n argocd patch application <이름> --type merge \
  -p '{"operation":{"sync":{"syncOptions":["ServerSideApply=true","CreateNamespace=true"]}}}'   # 2) 그 부품 Sync → 실제 설치
```
🔴 자식 Application 파일(`argocd/applications/**`)을 고친 뒤에도 root 를 Sync 해야 자식 정의가 바뀐다. root 는 수동 Sync 다.
🔴 `kubectl patch` 로 거는 Sync 는 Application 의 `syncPolicy.syncOptions` 를 **복사하지 않는다** — 옵션을 위처럼 직접 넣는다(화면 SYNC 버튼은 복사한다).
   빠뜨리면 큰 CRD(kube-prometheus-stack·Strimzi 류)가 "annotations too long" 으로 실패한다.
🔴 CRD 가 큰 차트를 더할수록 ArgoCD 컨트롤러 메모리가 는다(`platform/argocd.values.yaml`). 512Mi → kube-prometheus-stack 에서 OOMKilled 됐다.

### 모니터링 — kube-prometheus-stack (`platform/kube-prometheus-stack.values.yaml`)
Prometheus(15일 보관, gp3 20Gi) · Grafana · Alertmanager · node-exporter · kube-state-metrics. 접속은 port-forward 로만.
```bash
AWS_PROFILE=seoulection scripts/create-prod-secrets.sh    # monitoring/grafana-admin 이 없으면 난수로 만든다 (먼저)
# → root Sync → kube-prometheus-stack Sync (CRD 가 생긴다) → 앱 Sync (skin·product·product-admin 의 ServiceMonitor 가 생긴다)
kubectl -n monitoring get pods                             # operator·prometheus·grafana·alertmanager·kube-state-metrics·node-exporter×3
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80      # http://localhost:3000, admin / 아래 비밀번호
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090  # http://localhost:9090/targets 에서 skin-app 등이 UP 인지
```
- 앱 지표: 앱 차트의 `serviceMonitor.enabled`(management 포트 9091 이 있는 skin·product·product-admin) → `/actuator/prometheus`
- EKS 가 숨긴 컨트롤 플레인(controller-manager·scheduler·etcd·kube-proxy) 스크레이프는 끔
- Operator admission webhook 끔 — 인증서를 렌더링마다 새로 만들어 ArgoCD 와 안 맞는다(ALB 와 같은 유형). PrometheusRule 문법 검증만 잃는다
- 🔴 Grafana 에서 직접 만든 대시보드는 재시작 때 사라진다(persistence 끔). 남길 대시보드는 Git 의 ConfigMap 으로

### 분산 추적 — OpenTelemetry Collector + Tempo

애플리케이션은 OTLP/HTTP(4318)로 `otel-collector.monitoring`에 trace만 보낸다. Collector는
배치·Kubernetes 메타데이터를 붙여 Tempo에 전달하고, Tempo는 S3 `seoulection-prod-tempo`에 7일 보관한다.

S3 쓰기·폴링 주기 (`platform/tempo.values.yaml`, 2026-10-20 조정):
- 🔴 차트 3.x = Tempo 3.1. single-binary 에서는 live-store 가 자른 블록을 바로 S3 에 올린다. 기본 `max_block_duration` 30초면
  하루 2,880 블록(≈8,600 객체 PUT)과 그만큼의 compaction 이 돈다 → **5분**으로 늘렸다(1/10)
- 🔴 `max_block_duration` + `blocklist_poll`(5분) 은 15분(검색이 live-store 만 보는 최근 구간, `query_backend_after`) 보다 작아야 한다. 넘으면 그 사이 trace 가 검색에서 빠진다
- 보관 7일(`tempo.retention`). S3 수명주기 만료 10일은 infra `envs/prod/platform/tempo.tf` 의 안전망 — 항상 retention 보다 길게
- compaction 작업 목록(work.json) 덮어쓰기 1분 → 5분(`backendScheduler.backend_flush_interval`)
메트릭과 로그는 중복 전송하지 않고 기존 Prometheus·Loki 경로를 유지한다.

적용 순서:

```bash
# 1) S3와 Tempo Pod Identity부터 만든다
terraform -chdir=../seoulection-infra/envs/prod/platform apply

# 2) root Sync 후 Tempo와 Collector를 Sync한다
kubectl -n argocd patch application root --type merge -p '{"operation":{"sync":{}}}'
kubectl -n argocd patch application tempo --type merge -p '{"operation":{"sync":{}}}'
kubectl -n argocd patch application opentelemetry-collector --type merge -p '{"operation":{"sync":{}}}'

# 3) 플랫폼이 Ready인 뒤 새 Agent가 포함된 앱 이미지를 배포한다
kubectl -n monitoring rollout status statefulset/tempo
kubectl -n monitoring rollout status deployment/otel-collector
kubectl -n monitoring get pods,svc | grep -E 'tempo|otel-collector'
```

확인:

```bash
# 앱에서 Agent 시작과 Collector 전송 오류가 없는지
kubectl -n seoulection logs deploy/gateway | grep -i opentelemetry
kubectl -n seoulection exec deploy/gateway -- sh -c 'test -f /otel/opentelemetry-javaagent.jar'

# Collector가 span을 받고 Tempo로 내보내는지
kubectl -n monitoring logs deploy/otel-collector --tail=200
kubectl -n monitoring logs statefulset/tempo --tail=200

# Grafana → Explore → Tempo → TraceQL `{}`. 운영 기본 sampling은 root trace 10%다.
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
```

Java는 이미지 안의 `opentelemetry-javaagent.jar`, Python recommendation은
`opentelemetry-instrument`를 사용한다. 둘 다 W3C `traceparent`를 사용하므로 Java → Python → Java 호출이
같은 trace로 이어진다. Kafka도 지원되는 producer/consumer에서는 trace header가 이어지며, Grafana trace의
producer span과 consumer span 사이 간격으로 해당 메시지의 전달 대기 시간을 확인한다.

### 알림 — Alertmanager → Webex (2026-10-19)
warning·critical 알림을 Webex 스페이스 `seoulection-production-alerts` 로 보낸다(봇 `seoulection-alerts@webex.bot`). info 와 Watchdog 은 보내지 않는다.
```bash
AWS_PROFILE=seoulection scripts/create-prod-secrets.sh    # monitoring/alertmanager-webex(봇 토큰)가 없으면 입력받는다 (먼저)
# → kube-prometheus-stack Sync (Alertmanager 설정·우리 규칙 user-deleted-consumers 가 바뀐다)
```
- 받는 곳·규칙: `platform/kube-prometheus-stack.values.yaml` 의 `alertmanager.config` · `additionalPrometheusRulesMap`
- 🔴 Helm 은 리스트를 통째로 바꾼다 — `route.routes`·`receivers` 는 values 에 적은 것이 전부다(차트 기본 억제 규칙은 맵 키라 남는다)
- 토큰을 바꾸려면: Webex 개발자 사이트에서 Regenerate → `kubectl -n monitoring delete secret alertmanager-webex` → 스크립트 다시
- 테스트: `kubectl -n monitoring port-forward svc/kube-prometheus-stack-alertmanager 9093:9093` 뒤
  `curl -XPOST localhost:9093/api/v2/alerts -H 'Content-Type: application/json' -d '[{"labels":{"alertname":"WebexTest","severity":"warning"}}]'`

### 카프카 소비자 지표 — kafka-exporter (`platform/kafka-exporter.values.yaml`)
운영 Kafka(EC2 3대)에 붙어 소비자 그룹 lag·멤버 수를 Prometheus 로 낸다(job `kafka-exporter`, kafka 네임스페이스).
회원 탈퇴 소비자 알림 3개(`UserDeletedConsumerStuck`·`UserDeletedConsumerMissing`·`KafkaExporterDown`)의 근거.
```bash
# → root Sync → kafka-exporter Sync
kubectl -n kafka get pods -l app=prometheus-kafka-exporter
# Prometheus /targets 에서 kafka-exporter UP, 쿼리 kafka_consumergroup_members 로 그룹 4개(product-catalog·skin·notification·recommendation)
```

### 로그 — Loki + Alloy (2026-10-19)
파드 로그를 한곳에 모아 14일 보관한다(배포로 파드가 바뀌어도 지난 로그가 남는다). Grafana Explore → 데이터 소스 **Loki** 에서 검색.
- **Alloy**(`platform/alloy.values.yaml`, DaemonSet): 노드마다 `/var/log/pods` 를 읽어 라벨(namespace·pod·container·app)을 붙여 보낸다. kube-system 은 뺀다
- **Loki**(`platform/loki.values.yaml`, SingleBinary 파드 1개): gp3 20Gi(`whenDeleted: Retain` — Loki 를 지워도 디스크는 남는다), 보관 14일
```bash
# → root Sync → loki Sync → alloy Sync → kube-prometheus-stack Sync (Grafana 에 Loki 데이터 소스가 생긴다)
kubectl -n monitoring get pods -l app.kubernetes.io/name=loki      # loki-0 Running
kubectl -n monitoring get pods -l app.kubernetes.io/name=alloy     # 노드 수만큼 Running
```
검색 예(Grafana Explore, Loki):
- `{namespace="seoulection", app="skin-app"}` — skin 로그 전부
- `{namespace="seoulection"} |= "회원 탈퇴 처리 실패"` — 탈퇴 소비 실패
- `{namespace="seoulection"} |= "<요청ID>"` — 게이트웨이가 붙인 요청 ID 로 여러 서비스 로그를 잇는다
- 🔴 S3 가 아니라 디스크라 파드가 하나다 — loki-0 이 재시작되는 동안은 수집이 잠깐 멈춘다(디스크의 로그는 남는다). 많아지면 S3 + SimpleScalable 로

### 카프카 대시보드 — kafbat-ui (`platform/kafbat-ui.values.yaml`)
카프카는 클러스터 밖 EC2 3대(`seoulection-prod-kafka-1/2/3`, Docker `apache/kafka:4.3.1`, KRaft, PLAINTEXT 9092). 클러스터엔 화면만.
```bash
AWS_PROFILE=seoulection scripts/create-prod-secrets.sh    # kafka/kafbat-ui-auth 가 없으면 난수로 만든다 (먼저)
# → root Sync → kafbat-ui Sync
kubectl -n kafka port-forward svc/kafbat-ui 8085:80       # http://localhost:8085, admin / 아래 비밀번호
kubectl -n kafka get secret kafbat-ui-auth -o jsonpath='{.data.SPRING_SECURITY_USER_PASSWORD}' | base64 -d; echo
```
- 브로커 설정은 EC2 의 `/opt/kafka/config/server.properties`(compose 로 마운트). 보는 법: `aws ssm send-command --instance-ids <id> --document-name AWS-RunShellScript --parameters 'commands=["sudo grep -E \"^(listeners|advertised)\" /opt/kafka/config/server.properties"]'`
- 브로커 지표(JMX exporter 9404)는 아직 없다 — SG 는 뚫려 있으니 EC2 에 exporter 를 붙이면 Prometheus `additionalScrapeConfigs` 로 긁을 수 있다

### 비밀값 자동 반영 — External Secrets + Reloader (2026-10-27)
RDS·DocumentDB 관리자 비밀번호는 Secrets Manager 가 **7일마다 자동으로 바꾼다.** 전에는 사람이 스크립트를 다시 돌려야 했고,
2026-10-27 skin-app 새 포드가 옛 비밀번호로 `password authentication failed` → CrashLoop 에 빠졌다.
- **External Secrets**(`platform/external-secrets.values.yaml`, external-secrets 네임스페이스): `platform/secrets/` 의 요청서대로 금고를 **5분마다** 읽어 `seoulection/app-secrets` 를 맞춘다.
  권한은 infra `envs/prod/platform/external_secrets.tf`(Pod Identity, 읽기 전용) — 🔴 infra 를 먼저 apply 해야 한다
- **Reloader**(`platform/reloader.values.yaml`, reloader 네임스페이스): `app-secrets` 값이 바뀌면 그걸 쓰는 Deployment 를 롤링 재시작한다.
  대상 표시는 앱 차트 Deployment 의 `secret.reloader.stakater.com/reload` (secretEnv 가 있는 앱만)
- 바뀐 비밀번호가 앱에 닿기까지: 최대 5분(금고 조회) + 롤링 재시작. 그동안 떠 있는 파드는 이미 맺은 DB 연결로 버틴다
```bash
# 0) infra: terraform -chdir=envs/prod/platform apply  (seoulection-external-secrets 역할 + Pod Identity)
# 1) 머지 → root Sync → external-secrets Sync(ServerSideApply·CreateNamespace) → reloader Sync(CreateNamespace) → app-secrets Sync
kubectl -n external-secrets get pods                      # external-secrets · webhook · cert-controller Running
kubectl -n seoulection get externalsecret app-secrets     # STATUS SecretSynced, READY True
# 2) 스크립트가 만든 옛 app-secrets 는 External Secrets 소유가 아니라 덮어쓰지 않는다 → STATUS 가 SecretSyncedError 면 지우고 다시 맞춘다
#    (떠 있는 파드는 이미 읽은 값을 쓰므로 영향 없다. 새로 뜨는 파드만 몇 초 기다린다)
kubectl -n seoulection delete secret app-secrets
kubectl -n seoulection annotate externalsecret app-secrets force-sync="$(date +%s)" --overwrite
kubectl -n seoulection get secret app-secrets -o json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]))'   # 12
```
- 🔴 RDS 관리자 비밀번호 금고의 ARN 은 `platform/secrets/app-secrets.yaml` 에 적혀 있다 — DB 를 새로 만들면 ARN 이 바뀌니 거기도 바꾼다
- 동작 확인(선택): `aws secretsmanager rotate-secret --secret-id <rds!db-… ARN>` → 5분 안에 Secret 이 바뀌고 앱이 차례로 재시작된다

### 카프카 토픽 — seoulection-event-contracts (`argocd/applications/platform/kafka-topics.yaml`)
토픽 정의는 그 레포의 `catalog/topics.yaml`. 머지되면 ArgoCD(automated) 가 kafka 네임스페이스에 Job 을 띄워 `kafka-topics.sh` 로 반영한다(그 레포 deploy/README.md).
ArgoCD 가 그 레포를 읽는 인증은 `scripts/create-prod-secrets.sh` 의 조직 공통 repo-creds. 🔴 GitHub App(argocd-seoulection) 설치에 레포가 추가돼 있어야 한다.
```bash
AWS_PROFILE=seoulection scripts/create-prod-secrets.sh    # repo-creds Secret (먼저)
# → root Sync → kafka-topics 는 automated 라 바로 Job 이 돈다
kubectl -n kafka logs job/ensure-topics -c ensure         # 생성 로그
```

## 주의

- 🔴 **RDS 관리자 비밀번호는 기본으로 7일마다 자동으로 바뀐다.** External Secrets + Reloader 가 5분 안에 맞추고 앱을 재시작한다(8절 "비밀값 자동 반영").
  자동 반영이 멈췄으면(`kubectl -n seoulection get externalsecret app-secrets` 가 SecretSynced 가 아니면) 원인부터 본다: `kubectl -n seoulection describe externalsecret app-secrets`
- 앱이 **DB 관리자 계정**(`seoulection_admin`)으로 붙는다 — 앱 전용 계정은 infra 다음 일 C
- DocumentDB 는 **클러스터당 서버 1대** — 서버가 죽으면 새로 뜰 때까지 멈춘다. 전환 전에 2대로
- Valkey·DocumentDB 는 **전송 암호화(TLS) 꺼짐** — 앱 설정과 함께 켜야 한다

## 아직 없는 것 (실제 전환 전에)

- 도메인·ACM 인증서 → gateway Ingress 를 HTTPS(443) + ssl-redirect 로
- External Secrets, 앱 전용 DB 계정
- Alertmanager 수신처(Slack 등)·Grafana 대시보드를 Git 으로·Grafana persistence
- 카프카 브로커 지표(JMX exporter 9404) → Prometheus, Strimzi 대시보드 류
- NetworkPolicy (VPC CNI 에서 켜져 있음 — 정책만 쓰면 된다)
- 데이터 파이프라인을 EKS 안으로
- 수동으로 만든 AWS 리소스의 Terraform import: ECR 2개, EBS CSI 역할·애드온, Secrets Manager `seoulection/prod/argocd-github-app`
