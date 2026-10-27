#!/usr/bin/env bash
# 운영 EKS 의 bootstrap 비밀값 Secret 을 만든다. 화면·파일에 비밀번호를 남기지 않는다.
#
# 🔴 앱 비밀값 Secret(seoulection/app-secrets, 키 12개)은 2026-10-27 부터 External Secrets 가 만든다
#    (platform/secrets/app-secrets.yaml). 금고(RDS·DocumentDB 관리자 비밀번호 포함)가 바뀌면 5분 안에 맞추고,
#    Reloader 가 앱을 롤링 재시작한다. 예전처럼 여기서 만들면 External Secrets 소유 Secret 과 싸우므로 만들지 않는다.
#
# 여기서 만드는 것 — External Secrets 보다 먼저 있어야 하거나 금고에 없는 것
#   argocd/repo-seoulection-gitops · argocd/repo-creds-infinite-track
#       금고 seoulection/prod/argocd-github-app (appId · installationId · privateKey). ArgoCD 가 Git 을 읽기 전에 있어야 한다
#       🔴 이 자리는 infra Terraform 이 아니라 사람이 CLI 로 만들었다(ManagedBy=manual) — platform/README.md 3단계
#   monitoring/grafana-admin · kafka/kafbat-ui-auth   없을 때만 난수로
#   monitoring/alertmanager-webex                      없을 때만 입력받는다
# 🔴 GHCR 이미지 받기용 Secret(ghcr)은 만들지 않는다 — GitHub 토큰은 사람이 직접 넣는다(platform/README.md).
#
# 실행: AWS_PROFILE=seoulection scripts/create-prod-secrets.sh
set -euo pipefail

CONTEXT=${CONTEXT:-seoulection-prod}
export AWS_PROFILE=${AWS_PROFILE:-seoulection}
export AWS_REGION=${AWS_REGION:-us-east-1}
k() { kubectl --context "$CONTEXT" "$@"; }

[ "$(kubectl config current-context)" = "$CONTEXT" ] || { echo "현재 context 가 $CONTEXT 가 아니다. 확인 후 다시 실행."; exit 1; }

# 금고의 앱 비밀값 JSON 에서 키 하나를 꺼낸다. 없거나 비어 있으면 멈춘다.
app_secret() {  # $1=금고 이름(seoulection/prod/<이름>) $2=키
  v=$(aws secretsmanager get-secret-value --secret-id "seoulection/prod/$1" --query SecretString --output text 2>/dev/null \
        | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1],""), end="")' "$2" 2>/dev/null || true)
  [ -n "$v" ] || { echo "🔴 금고 seoulection/prod/$1 에 $2 가 없다. 값을 먼저 넣을 것(platform/README.md)." >&2; exit 1; }
  printf '%s' "$v"
}

echo "앱 비밀값(seoulection/app-secrets)은 External Secrets 가 만든다 — platform/secrets/app-secrets.yaml (건너뜀)"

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
