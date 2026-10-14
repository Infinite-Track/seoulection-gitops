# seoulection-gitops

seoulection V2 를 쿠버네티스(로컬 k3d · 운영 EKS)에 올리는 매니페스트와 Helm 차트.
앱 코드는 [seoulection-server-V2](https://github.com/Infinite-Track/seoulection-server-V2) 에 있고, 이 저장소는 **무엇을 어떻게 띄울지**만 갖는다.

🔴 관리 경계: **AWS 리소스(노드 그룹·애드온·IAM·Pod Identity·ECR)는 Terraform, 클러스터 안은 이 저장소(Helm → 나중에 ArgoCD).**

## 구조

```
seoulection-gitops/
├── charts/
│   └── seoulection-app/              앱 7개가 같이 쓰는 공용 차트 (틀)
│       ├── Chart.yaml
│       ├── values.yaml               모든 앱·모든 환경 공통 기본값
│       └── templates/
│           ├── _helpers.tpl          이름·레이블·probe 조각
│           ├── deployment.yaml
│           ├── service.yaml
│           ├── pdb.yaml              replicas ≥ 2 일 때만
│           ├── serviceaccount.yaml   serviceAccount.create 일 때만 (Pod Identity)
│           └── ingress.yaml          ingress.enabled 일 때만 (gateway)
│           └── servicemonitor.yaml   serviceMonitor.enabled + management 포트일 때만 (Prometheus 가 긁는다)
├── values/
│   ├── <앱>.yaml                     앱 구조: 포트·probe·인증 모드·다른 앱 주소·필요한 Secret 키
│   ├── local/<앱>.yaml               로컬 k3d: 이미지·DB/Redis 주소·Ingress(traefik)
│   └── prod/<앱>.yaml                운영 EKS: GHCR 이미지·RDS·Valkey·DocumentDB 주소·ALB Ingress
├── argocd/                           ArgoCD 가 읽는 Application 들 — 무엇을 관리하는지는 argocd/README.md
│   ├── root.yaml                     app-of-apps. 사람이 apply 하는 건 이것 하나
│   └── applications/{platform,apps}/ 파일 하나 = helm 릴리스 하나
├── platform/                         클러스터 공용 리소스·운영 배포 순서(README.md)
│   ├── metrics-server.values.yaml        kubectl top · HPA 용 현재 CPU·메모리 API
│   ├── argocd.values.yaml                Git → 클러스터 동기화 컨트롤러 (화면은 port-forward 로만)
│   ├── kube-prometheus-stack.values.yaml Prometheus·Grafana·Alertmanager (화면은 port-forward 로만)
│   ├── kafbat-ui.values.yaml             Kafka 대시보드 — 카프카 자체는 EC2 3대 (화면은 port-forward 로만)
│   ├── aws-load-balancer-controller.values.yaml
│   └── storageclass-gp3.yaml         운영 EKS 기본 StorageClass (EBS CSI 필요)
├── scripts/create-prod-secrets.sh    운영 앱 Secret (Secrets Manager 에서 읽음)
├── local/
│   └── database.yaml                 🔴 로컬 전용 Postgres·Mongo·Redis (database 네임스페이스)
└── study/                            쿠버네티스 처음 배우는 실습 (Pod → … → Helm). study/README.md
```

values 는 뒤에 오는 파일이 이긴다: `차트 values.yaml` < `values/<앱>.yaml` < `values/<환경>/<앱>.yaml` < `--set`

| 앱 | 포트 | probe | Secret 키 |
|---|---|---|---|
| gateway | 8080 | tcp (actuator 없음) | JWT_SECRET |
| identity-app | 8080 | tcp | JWT_SECRET, SERVICE_API_KEY |
| skin-app | 8080 + 관리 9091 | http `/actuator/health/*` | JWT_SECRET, SERVICE_API_KEY |
| product-app | 8080 + 관리 9091 | http | JWT_SECRET, SERVICE_API_KEY |
| product-admin | 8080 + 관리 9091 | http | SERVICE_API_KEY |
| notification-app | 8080 | tcp | JWT_SECRET, SERVICE_API_KEY |
| recommendation-app | 8000 | http `/health` | SERVICE_API_KEY |

네임스페이스: 앱은 `seoulection`, DB 는 `database` (운영 설계와 같다). 그래서 앱의 DB 주소가 `postgres.database` 다.

## 로컬 k3d 에 올리기

모든 명령은 **이 저장소 루트에서**. 서버 저장소 파일(`.env`, `local-db-init/`, compose)은 `$SERVER` 로 가리킨다.

```bash
SERVER=../seoulection-server-V2       # 서버 저장소 경로 (다르면 바꿀 것)
```

🔴 먼저 context 를 확인한다 — `seoulection-prod` 면 운영으로 간다.

```bash
kubectl config use-context k3d-study
kubectl config current-context        # k3d-study
```

```bash
# 0. 클러스터 (맥 8080 → traefik)
k3d cluster create study -p "8080:80@loadbalancer" -p "3300:3300@loadbalancer" -p "31000:31000@server:0"

# 1. 이미지 빌드 (한 번에 하나씩 — 동시에 돌리면 Gradle 여러 개가 Docker 메모리를 다 쓴다)
for s in identity-app gateway skin-app product-app product-admin notification-app recommendation-app; do
  docker compose -f $SERVER/docker-compose-local.yml build $s || break
done
k3d image import -c study seoulection-server-v2-{identity-app,gateway,skin-app,product-app,product-admin,notification-app,recommendation-app}

# 2. DB (로컬 전용)
kubectl create namespace database
kubectl -n database create configmap pg-init --from-file=$SERVER/local-db-init/create-service-databases.sh
kubectl apply -f local/database.yaml
kubectl -n database get pods -w       # 3개 Running 1/1

# 3. 앱 네임스페이스 + Secret (🔴 .env 를 통째로 넣지 말 것 — AWS 키까지 들어간다)
kubectl create namespace seoulection
kubectl -n seoulection create secret generic app-secrets \
  --from-literal=JWT_SECRET="$(grep '^JWT_SECRET=' $SERVER/.env | cut -d= -f2-)" \
  --from-literal=SERVICE_API_KEY="$(grep '^SERVICE_API_KEY=' $SERVER/.env | cut -d= -f2-)"

# 4. 앱 7개
for app in identity-app gateway skin-app product-app product-admin notification-app recommendation-app; do
  helm upgrade --install $app charts/seoulection-app -n seoulection \
    -f values/$app.yaml -f values/local/$app.yaml
done
kubectl -n seoulection get pods -w    # 처음 몇 번 재시작은 정상 — depends_on 이 없어 의존 대상보다 먼저 뜬 것

# 5. 확인 — 맥 8080 → traefik → gateway → identity → postgres
curl -s http://api.127.0.0.1.sslip.io:8080/api/v1/legal/terms | head -c 300
```

`helm upgrade --install` = 없으면 install, 있으면 upgrade. 같은 명령을 몇 번 돌려도 된다.

## 운영 EKS (seoulection-prod, us-east-1)

배포 순서는 **[platform/README.md](platform/README.md)**.

- DB 는 클러스터 안에 띄우지 않는다 — **RDS Postgres 5대 · Valkey 3개 · DocumentDB 2개**(infra 레포 Terraform)
- 앱 설정은 `values/prod/<앱>.yaml`, 비밀값은 `scripts/create-prod-secrets.sh`(Secrets Manager 에서 읽는다)
- 이미지는 CD 가 GHCR 에 올린 것(`sha-<커밋>`), 받기용 Secret `ghcr` 는 사람이 만든다
- 외부 접속은 ALB(AWS Load Balancer Controller — 권한은 Terraform, 설치는 이 저장소)

## 막힐 때

| 증상 | 원인 | 확인 |
|---|---|---|
| `ErrImagePull` | import 안 함 / 이미지 이름 오타 | `docker images \| grep seoulection-server-v2` |
| 계속 `CrashLoopBackOff` | env·DB 이름 오류 | `kubectl -n seoulection logs deploy/<앱> --previous` |
| `Running 0/1` 에서 안 바뀜 | readinessProbe 실패 | `kubectl -n seoulection describe pod -l app.kubernetes.io/name=<앱>` 의 Events |
| `OOMKilled` | 메모리 limit 초과 | values 의 `resources.limits.memory` |
| `Pending` | 노드 메모리 부족 (requests 합계) / PVC 대기 | `kubectl describe pod` 의 Events |
| product-admin 이 한동안 재시작 | product-app 의 Flyway 가 끝나기 전에 떴다 | 기다리면 된다 |

## 아직 없는 것

- DB 비밀번호를 Secret 으로 (로컬은 trust 인증)
- product 시드(`product-db-seed`) — 필요하면 Job 으로
- admin-server(seoulection-admin)
- Firebase 키(알림 fcm 모드)
