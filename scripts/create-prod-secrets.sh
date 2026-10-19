#!/usr/bin/env bash
# 운영 EKS 의 앱 비밀값 Secret(seoulection/app-secrets)을 만든다. 화면·파일에 비밀번호를 남기지 않는다.
#
# 값을 어디서 가져오나
#   RDS 비밀번호        Secrets Manager — RDS 가 만든 관리자 비밀번호(infra Terraform, manage_master_user_password)
#   DocumentDB 비밀번호 Secrets Manager — DocumentDB 가 만든 관리자 비밀번호(위와 같은 방식)
#   그 밖의 앱 비밀값    Secrets Manager seoulection/prod/<이름> — 자리는 infra Terraform, 값은 사람이 넣는다
#     shared          JWT_SECRET · SERVICE_API_KEY
#     identity        APPLE_PRIVATE_KEY
#     skin            AILABTOOLS_API_KEY
#     recommendation  POSTHOG_PROJECT_TOKEN
#     argocd-github-app  appId · installationId · privateKey (ArgoCD 가 이 저장소를 읽는 GitHub App)
#                     🔴 이 자리는 infra Terraform 이 아니라 사람이 CLI 로 만들었다(ManagedBy=manual) — platform/README.md 3단계
#   🔴 이 값들이 금고에 없으면 멈춘다 — values 가 이 키를 가리키는데 Secret 에 없으면 포드가 뜨지 않는다
#
# 만드는 키 (12개)
#   JWT_SECRET · SERVICE_API_KEY · APPLE_PRIVATE_KEY · AILABTOOLS_API_KEY · POSTHOG_PROJECT_TOKEN
#   IDENTITY_DB_PASSWORD · SKIN_DB_PASSWORD · PRODUCT_DB_PASSWORD · NOTIFICATION_DB_PASSWORD
#   RECOMMENDATION_DATABASE_URL     비밀번호가 든 접속 URL(파이썬 앱)
#   SKIN_MONGODB_URI · ADMIN_MONGODB_URI   비밀번호가 든 DocumentDB URI
#
# 🔴 RDS 관리자 비밀번호는 기본으로 7일마다 자동으로 바뀐다. 바뀌면 이 스크립트를 다시 돌리고 앱을 재시작해야 한다
#    (kubectl -n seoulection rollout restart deploy). 근본 해결은 External Secrets(infra 의 다음 일 B).
# 🔴 GHCR 이미지 받기용 Secret(ghcr)은 만들지 않는다 — GitHub 토큰은 사람이 직접 넣는다(platform/README.md).
# ArgoCD 의 저장소 인증 Secret(argocd/repo-seoulection-gitops)도 여기서 만든다 — Git 에 둘 수 없는 bootstrap 비밀이라 금고가 출처다.
#
# 실행: AWS_PROFILE=seoulection scripts/create-prod-secrets.sh
set -euo pipefail

CONTEXT=${CONTEXT:-seoulection-prod}
export AWS_PROFILE=${AWS_PROFILE:-seoulection}
export AWS_REGION=${AWS_REGION:-us-east-1}
k() { kubectl --context "$CONTEXT" "$@"; }

[ "$(kubectl config current-context)" = "$CONTEXT" ] || { echo "현재 context 가 $CONTEXT 가 아니다. 확인 후 다시 실행."; exit 1; }

# 금고(Secrets Manager)에서 관리자 비밀번호 JSON({"username":..,"password":..})의 password 만 꺼낸다
secret_password() {
  aws secretsmanager get-secret-value --secret-id "$1" --query SecretString --output text \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["password"], end="")'
}
rds_password() {
  arn=$(aws rds describe-db-instances --db-instance-identifier "seoulection-$1" \
          --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)
  secret_password "$arn"
}
docdb_password() {
  arn=$(aws docdb describe-db-clusters --db-cluster-identifier "seoulection-$1-docdb" \
          --query 'DBClusters[0].MasterUserSecret.SecretArn' --output text)
  secret_password "$arn"
}
urlencode() { python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""), end="")' "$1"; }
# 금고의 앱 비밀값 JSON 에서 키 하나를 꺼낸다. 없거나 비어 있으면 멈춘다.
app_secret() {  # $1=금고 이름(seoulection/prod/<이름>) $2=키
  v=$(aws secretsmanager get-secret-value --secret-id "seoulection/prod/$1" --query SecretString --output text 2>/dev/null \
        | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1],""), end="")' "$2" 2>/dev/null || true)
  [ -n "$v" ] || { echo "🔴 금고 seoulection/prod/$1 에 $2 가 없다. 값을 먼저 넣을 것(platform/README.md)." >&2; exit 1; }
  printf '%s' "$v"
}

k create namespace seoulection --dry-run=client -o yaml | k apply -f - >/dev/null

echo "RDS 비밀번호 읽는 중"
PG_IDENTITY=$(rds_password identity)
PG_SKIN=$(rds_password skin)
PG_PRODUCT=$(rds_password product)
PG_NOTIFICATION=$(rds_password notification)
PG_RECOMMENDATION=$(rds_password recommendation)

echo "DocumentDB 비밀번호 읽는 중"
DOC_SKIN=$(docdb_password skin)
DOC_PRODUCT=$(docdb_password product)

echo "앱 비밀값 읽는 중 (seoulection/prod/*)"
JWT=$(app_secret shared JWT_SECRET)
SAK=$(app_secret shared SERVICE_API_KEY)
APPLE_KEY=$(app_secret identity APPLE_PRIVATE_KEY)
AILAB=$(app_secret skin AILABTOOLS_API_KEY)
POSTHOG=$(app_secret recommendation POSTHOG_PROJECT_TOKEN)

PG_HOST=cuxsegmkeyfv.us-east-1.rds.amazonaws.com
DOC_HOST=cluster-cuxsegmkeyfv.us-east-1.docdb.amazonaws.com
# DocumentDB 접속 옵션 — 🔴 retryWrites=false 필수(재시도 쓰기를 지원하지 않는다). TLS 는 지금 꺼져 있다(파라미터 묶음).
DOC_OPTS="replicaSet=rs0&readPreference=secondaryPreferred&retryWrites=false&authSource=admin"
mongo_uri() {  # $1=클러스터(skin|product) $2=비밀번호 $3=DB 이름
  echo "mongodb://seoulection_admin:$(urlencode "$2")@seoulection-$1-docdb.$DOC_HOST:27017/$3?$DOC_OPTS"
}

k -n seoulection create secret generic app-secrets \
  --from-literal=JWT_SECRET="$JWT" \
  --from-literal=SERVICE_API_KEY="$SAK" \
  --from-literal=APPLE_PRIVATE_KEY="$APPLE_KEY" \
  --from-literal=AILABTOOLS_API_KEY="$AILAB" \
  --from-literal=POSTHOG_PROJECT_TOKEN="$POSTHOG" \
  --from-literal=IDENTITY_DB_PASSWORD="$PG_IDENTITY" \
  --from-literal=SKIN_DB_PASSWORD="$PG_SKIN" \
  --from-literal=PRODUCT_DB_PASSWORD="$PG_PRODUCT" \
  --from-literal=NOTIFICATION_DB_PASSWORD="$PG_NOTIFICATION" \
  --from-literal=RECOMMENDATION_DATABASE_URL="postgresql://seoulection_admin:$(urlencode "$PG_RECOMMENDATION")@seoulection-recommendation.$PG_HOST:5432/recommendation" \
  --from-literal=SKIN_MONGODB_URI="$(mongo_uri skin "$DOC_SKIN" skin-db)" \
  --from-literal=ADMIN_MONGODB_URI="$(mongo_uri product "$DOC_PRODUCT" seoulection)" \
  --dry-run=client -o yaml | k apply -f - >/dev/null

# 키 이름만 센다(값은 읽지 않는다)
count=$(k -n seoulection get secret app-secrets -o json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]))')
echo "적용  seoulection/app-secrets (키 ${count}개 — 12개여야 한다)"

# ── ArgoCD 저장소 인증 (argocd/repo-seoulection-gitops) — ArgoCD 가 Git 을 읽기 전에 있어야 하는 bootstrap 비밀
echo "ArgoCD GitHub App 읽는 중 (seoulection/prod/argocd-github-app)"
GH_APP_ID=$(app_secret argocd-github-app appId)
GH_APP_INST=$(app_secret argocd-github-app installationId)
GH_APP_KEY=$(app_secret argocd-github-app privateKey)

k create namespace argocd --dry-run=client -o yaml | k apply -f - >/dev/null
k -n argocd create secret generic repo-seoulection-gitops \
  --from-literal=type=git \
  --from-literal=url=https://github.com/Infinite-Track/seoulection-gitops.git \
  --from-literal=githubAppID="$GH_APP_ID" \
  --from-literal=githubAppInstallationID="$GH_APP_INST" \
  --from-literal=githubAppPrivateKey="$GH_APP_KEY" \
  --dry-run=client -o yaml | k apply -f - >/dev/null
# 이 라벨이 있어야 ArgoCD 가 "저장소 인증 정보" 로 알아본다
k -n argocd label secret repo-seoulection-gitops argocd.argoproj.io/secret-type=repository --overwrite >/dev/null
echo "적용  argocd/repo-seoulection-gitops"

# 조직 공통 인증(repo-creds): URL 이 https://github.com/Infinite-Track 로 시작하는 레포는 전부 같은 App 으로 읽는다.
#   🔴 단, App 설치(argocd-seoulection → Repository access)에 그 레포가 추가돼 있어야 한다. 지금: seoulection-gitops, seoulection-event-contracts
k -n argocd create secret generic repo-creds-infinite-track \
  --from-literal=type=git \
  --from-literal=url=https://github.com/Infinite-Track \
  --from-literal=githubAppID="$GH_APP_ID" \
  --from-literal=githubAppInstallationID="$GH_APP_INST" \
  --from-literal=githubAppPrivateKey="$GH_APP_KEY" \
  --dry-run=client -o yaml | k apply -f - >/dev/null
k -n argocd label secret repo-creds-infinite-track argocd.argoproj.io/secret-type=repo-creds --overwrite >/dev/null
echo "적용  argocd/repo-creds-infinite-track (조직 공통)"

# ── Grafana admin (monitoring/grafana-admin) — 금고에 둘 만큼 중요하지 않아 없을 때만 난수로 만들고, 있으면 그대로 둔다
k create namespace monitoring --dry-run=client -o yaml | k apply -f - >/dev/null
if k -n monitoring get secret grafana-admin >/dev/null 2>&1; then
  echo "유지  monitoring/grafana-admin (이미 있음)"
else
  k -n monitoring create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$(openssl rand -base64 24)" >/dev/null
  echo "생성  monitoring/grafana-admin — 비밀번호: kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d"
fi

# ── kafbat-ui 로그인 (kafka/kafbat-ui-auth) — Grafana 와 같은 방식. 키 이름이 곧 환경변수 이름이다
k create namespace kafka --dry-run=client -o yaml | k apply -f - >/dev/null
if k -n kafka get secret kafbat-ui-auth >/dev/null 2>&1; then
  echo "유지  kafka/kafbat-ui-auth (이미 있음)"
else
  k -n kafka create secret generic kafbat-ui-auth \
    --from-literal=SPRING_SECURITY_USER_NAME=admin \
    --from-literal=SPRING_SECURITY_USER_PASSWORD="$(openssl rand -base64 24)" >/dev/null
  echo "생성  kafka/kafbat-ui-auth — 비밀번호: kubectl -n kafka get secret kafbat-ui-auth -o jsonpath='{.data.SPRING_SECURITY_USER_PASSWORD}' | base64 -d"
fi

# ── Alertmanager → Webex 봇 토큰 (monitoring/alertmanager-webex, 키 bot-token) — 2026-10-19
#   봇 seoulection-alerts@webex.bot 의 토큰은 developer.webex.com(My Webex Apps → 봇 → Regenerate Access Token)에서만 나온다.
#   금고에 없어 자동으로 못 만든다 → 없으면 화면에 안 보이게 입력받는다(터미널에서 돌릴 때만).
#   🔴 이 Secret 이 없으면 Alertmanager 가 설정의 credentials_file 을 못 읽어 알림이 전부 멈춘다.
if k -n monitoring get secret alertmanager-webex >/dev/null 2>&1; then
  echo "유지  monitoring/alertmanager-webex (이미 있음)"
elif [ -t 0 ]; then
  read -rs -p "Webex 봇 토큰 붙여넣기(화면에 안 보임, 건너뛰려면 Enter): " WEBEX_BOT_TOKEN; echo
  if [ -n "$WEBEX_BOT_TOKEN" ]; then
    k -n monitoring create secret generic alertmanager-webex --from-literal=bot-token="$WEBEX_BOT_TOKEN" >/dev/null
    unset WEBEX_BOT_TOKEN
    echo "생성  monitoring/alertmanager-webex"
  else
    echo "건너뜀 monitoring/alertmanager-webex — 🔴 없으면 알림이 안 간다"
  fi
else
  echo "없음  monitoring/alertmanager-webex — 🔴 터미널에서 다시 돌려 입력할 것(없으면 알림이 안 간다)"
fi
