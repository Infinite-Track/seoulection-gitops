# 쿠버네티스 로컬 실습 (k3d)

「초보를 위한 쿠버네티스 안내서」 실습 순서(Pod → ReplicaSet → Deployment → Service → Ingress → Volume)를
seoulection-server-V2 의 redis·postgres·identity-app·gateway 로 따라 한다.

🔴 모든 명령은 **이 저장소(seoulection-gitops) 루트에서** 실행한다. 서버 저장소의 파일(`local-db-init/`, `.env`, compose)은 `$SERVER` 로 가리킨다:

```bash
SERVER=../seoulection-server-V2   # 서버 저장소 경로 (다르면 바꿀 것)
```

## 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `01-redis-pod.yaml` | 2 | Pod |
| `02-redis-rs.yaml` | 3 | ReplicaSet |
| `03-redis-step4.yaml` | 4 | Deployment (redis:7 로 시작) |
| `03-redis.yaml` | 5~ | Deployment (redis:8) + Service |
| `04-postgres-step5.yaml` | 5 | Postgres + Service (디스크 없음) |
| `04-postgres.yaml` | 9~ | Postgres + Service + PVC |
| `05-identity-app.yaml` | 6 | identity Deployment + Service |
| `06-gateway.yaml` | 7 | gateway Deployment + NodePort + LoadBalancer |
| `07-ingress.yaml` | 8 | gateway ClusterIP Service + Ingress |
| `helm/spring-app/` | 10 | 05·06·07 을 대신하는 공용 Helm 차트 |
| `helm/values/*.yaml` | 10 | 앱별 값 (identity-app, gateway) |

## 1단계. 클러스터

```bash
k3d cluster create study -p "8080:80@loadbalancer" -p "3300:3300@loadbalancer" -p "31000:31000@server:0"
kubectl get nodes
kubectl get pods -A
```
✅ 노드 `Ready`, kube-system 에 coredns·traefik·local-path-provisioner 가 `Running`.
(Mac 의 3000 은 Node 개발 서버가 쓰고 있어서 LoadBalancer 실습은 3300 을 쓴다.)

## 2단계. Pod

```bash
kubectl apply -f study/01-redis-pod.yaml
kubectl get pod -o wide
kubectl exec redis -- redis-cli ping
kubectl delete pod redis
kubectl get pod
```
✅ `PONG` → 지운 뒤 `No resources found` (다시 생기지 않는다).

## 3단계. ReplicaSet

```bash
kubectl apply -f study/02-redis-rs.yaml
kubectl get pod --show-labels
kubectl label pod/<Pod이름> app-        # 라벨 떼기
kubectl get pod --show-labels            # ✅ 2개가 됨
kubectl label pod/<Pod이름> app=redis   # 라벨 다시 붙이기
kubectl get pod --show-labels            # ✅ 1개로 줄어듦
kubectl delete rs redis-rs
```

## 4단계. Deployment

```bash
kubectl apply -f study/03-redis-step4.yaml
kubectl get deploy,rs,pod

kubectl set image deploy/redis redis=redis:8
kubectl get rs                                   # ✅ ReplicaSet 2개 (새 것 1, 옛 것 0)
kubectl exec deploy/redis -- redis-server --version   # ✅ v=8.x

kubectl rollout history deploy/redis
kubectl rollout undo deploy/redis
kubectl exec deploy/redis -- redis-server --version   # ✅ v=7.x
```
undo 때 경고가 뜬다 — 파일(redis:7)과 실제 상태를 명령으로 어긋나게 만들었기 때문. 실무에서는 파일을 고쳐 apply 한다.

## 5단계. Service · ConfigMap

```bash
kubectl apply -f study/03-redis.yaml          # redis:8 로 맞추고 Service 추가
kubectl run tmp --rm -it --image=redis:8 -- redis-cli -h redis ping      # ✅ PONG

kubectl create configmap pg-init --from-file=$SERVER/local-db-init/create-service-databases.sh
kubectl apply -f study/04-postgres-step5.yaml
kubectl run tmp --rm -it --image=postgres:17 -- psql -h postgres -U postgres -l
```
✅ 목록에 identity-db · product-db · skin-db · recommendation-db · notification-db.

## 6단계. Secret · identity-app

```bash
docker compose -f $SERVER/docker-compose-local.yml build identity-app gateway
k3d image import -c study seoulection-server-v2-identity-app seoulection-server-v2-gateway

kubectl create secret generic app-secrets \
  --from-literal=JWT_SECRET="$(grep '^JWT_SECRET=' $SERVER/.env | cut -d= -f2-)" \
  --from-literal=SERVICE_API_KEY="$(grep '^SERVICE_API_KEY=' $SERVER/.env | cut -d= -f2-)"

kubectl apply -f study/05-identity-app.yaml
kubectl logs -f deploy/identity-app     # ✅ Flyway 로그 뒤 "Started ..." (Ctrl+C 로 빠져나옴)
```
⚠️ `.env` 를 통째로(`--from-env-file`) 넣지 말 것 — AWS 키 같은 운영 자격증명까지 들어간다.
⚠️ 빌드는 지금 작업 트리(커밋 안 한 변경 포함) 그대로 들어간다.

## 7단계. NodePort · LoadBalancer

```bash
kubectl apply -f study/06-gateway.yaml
kubectl get svc
curl localhost:31000/api/v1/legal/terms     # NodePort
curl localhost:3300/api/v1/legal/terms      # LoadBalancer
```
✅ 둘 다 이용약관 JSON. `gateway-lb` 의 EXTERNAL-IP 가 바로 채워진다(k3s 내장 LoadBalancer — MetalLB 불필요).
skin·product 경로는 아직 그 앱을 안 올렸으니 502 가 정상이다.

## 8단계. Ingress

```bash
kubectl apply -f study/07-ingress.yaml
kubectl delete svc gateway-np gateway-lb
curl http://api.127.0.0.1.sslip.io:8080/api/v1/legal/terms
```
✅ 31000·3300 을 닫아도 Ingress 로 들어온다.

## 9단계. PVC

먼저 데이터가 사라지는 걸 본다.
```bash
kubectl run tmp --rm -it --image=postgres:17 -- psql -h postgres -U postgres -d identity-db -c '\dt'   # 테이블 있음
kubectl delete pod -l app=postgres
kubectl run tmp --rm -it --image=postgres:17 -- psql -h postgres -U postgres -d identity-db -c '\dt'   # ✅ 테이블 없음
```

PVC 를 붙인다.
```bash
kubectl apply -f study/04-postgres.yaml
kubectl get pvc                                   # ✅ pgdata Bound
kubectl rollout restart deploy/identity-app       # 빈 디스크에 Flyway 로 테이블을 다시 만든다
kubectl rollout status deploy/identity-app

kubectl delete pod -l app=postgres
kubectl run tmp --rm -it --image=postgres:17 -- psql -h postgres -U postgres -d identity-db -c '\dt'   # ✅ 테이블이 남아 있음
```

## 10단계. Helm 으로 같은 걸 다시 올리기

05·06·07 을 손으로 쓴 대신, 공용 템플릿(`helm/spring-app/`) + 앱별 값(`helm/values/`)으로 같은 결과를 만든다.

```
helm/
├── spring-app/                 ← 템플릿 한 벌
│   ├── Chart.yaml
│   ├── values.yaml             모든 앱 공통 기본값
│   └── templates/
│       ├── deployment.yaml
│       ├── service.yaml
│       └── ingress.yaml        ingress.enabled 인 앱만 생성
└── values/                     ← 앱마다 다른 값만
    ├── identity-app.yaml
    └── gateway.yaml
```

먼저 적용하지 않고 결과 YAML 만 본다 — 05·06·07 과 같은 내용이 나온다.
```bash
helm template identity-app study/helm/spring-app -f study/helm/values/identity-app.yaml
helm template gateway study/helm/spring-app -f study/helm/values/gateway.yaml
```

kubectl 로 만든 것을 지운다. 🔴 지우지 않으면 Helm 이 "이미 있는 리소스"라며 설치를 거부한다.
```bash
kubectl delete -f study/05-identity-app.yaml -f study/06-gateway.yaml -f study/07-ingress.yaml --ignore-not-found
```

설치한다. `identity-app`, `gateway` 가 릴리스 이름이자 Deployment·Service 이름이 된다.
```bash
helm install identity-app study/helm/spring-app -f study/helm/values/identity-app.yaml
helm install gateway study/helm/spring-app -f study/helm/values/gateway.yaml
helm list
kubectl rollout status deploy/identity-app
curl http://api.127.0.0.1.sslip.io:8080/api/v1/legal/terms
```
✅ 8단계와 같은 응답.

업그레이드와 롤백 — 릴리스 단위로 이력이 쌓인다.
```bash
helm upgrade gateway study/helm/spring-app -f study/helm/values/gateway.yaml --set replicas=2
kubectl get pod -l app=gateway          # ✅ 2개
helm history gateway                    # ✅ REVISION 1, 2
helm rollback gateway 1
kubectl get pod -l app=gateway          # ✅ 다시 1개
```
`kubectl rollout undo` 는 Deployment 만 되돌리지만 `helm rollback` 은 그 릴리스의 Service·Ingress 까지 함께 되돌린다.

공통값 한 줄로 모든 앱 바꾸기 — `helm/spring-app/values.yaml` 의 `limits.memory` 를 `768Mi` 로 고친 뒤:
```bash
helm upgrade identity-app study/helm/spring-app -f study/helm/values/identity-app.yaml
helm upgrade gateway study/helm/spring-app -f study/helm/values/gateway.yaml
kubectl get deploy identity-app gateway -o jsonpath='{range .items[*]}{.metadata.name}: {.spec.template.spec.containers[0].resources.limits.memory}{"\n"}{end}'
```
✅ 둘 다 768Mi. 손으로 쓴 파일이었다면 05·06 을 각각 고쳐야 했다.

지우기:
```bash
helm uninstall gateway identity-app
```

## 정리

```bash
kubectl get all
k3d cluster delete study
```

클러스터를 새로 만들어 최종 상태만 바로 올리려면(5단계 이후):
```bash
kubectl create configmap pg-init --from-file=$SERVER/local-db-init/create-service-databases.sh
kubectl create secret generic app-secrets --from-literal=JWT_SECRET="..." --from-literal=SERVICE_API_KEY="..."
kubectl apply -f study/03-redis.yaml -f study/04-postgres.yaml -f study/05-identity-app.yaml -f study/06-gateway.yaml -f study/07-ingress.yaml
```

## 막힐 때

| 증상 | 원인 | 해결 |
|---|---|---|
| `ErrImagePull` / `ImagePullBackOff` | 이미지 import 안 함, 또는 `imagePullPolicy` 빠짐 | 6단계 import 다시 |
| 처음 몇 번 `CrashLoopBackOff` 후 정상 | 쿠버네티스엔 `depends_on` 이 없다 — DB 보다 먼저 떠서 죽었다 재시작 | 1~2분 기다리기 |
| 계속 `CrashLoopBackOff` | 환경변수·DB 이름 오류 | `kubectl logs deploy/<이름>` |
| `OOMKilled` | 메모리 limit 초과 | limits 올리기 |
| `Pending` | 노드 메모리 부족 | `kubectl describe pod <이름>` 의 Events 확인 |
