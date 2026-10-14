# argocd/ — ArgoCD 가 무엇을 관리하는지

```
argocd/
├── root.yaml                      app-of-apps. 이것 하나만 사람이 kubectl apply 한다
└── applications/                  root 가 읽는다 (recurse). 파일 하나 = Application 하나 = helm 릴리스 하나
    ├── platform/                  외부 Helm 차트 + platform/*.values.yaml (sync-wave 0)
    └── apps/                      charts/seoulection-app + values/<앱>.yaml + values/prod/<앱>.yaml (sync-wave 1)
```

values 가 차트 디렉터리 밖에 있어서 **multi-source** 를 쓴다: 첫 소스(`ref: values`)가 이 저장소를 가리키고,
차트 소스의 `valueFiles` 가 `$values/...` 로 그 파일을 집는다.

## 처음 한 번 (ArgoCD 설치·GitHub App 등록 뒤 — platform/README.md 3단계)

```bash
kubectl apply -f argocd/root.yaml
kubectl -n argocd get applications          # root + 플랫폼 + 앱 7. 처음엔 전부 OutOfSync 가 정상
```
Sync 는 화면 SYNC 버튼이나 아래 명령. 🔴 `kubectl patch` 는 Application 의 syncOptions 를 복사하지 않으니 직접 넣는다.
```bash
kubectl -n argocd patch application <이름> --type merge -p '{"operation":{"sync":{"syncOptions":["ServerSideApply=true","CreateNamespace=true"]}}}'
```

이미 `helm upgrade --install` 로 떠 있는 것들은 **같은 releaseName·namespace** 라 ArgoCD 가 그대로 인수한다.
화면에서 Diff 를 보고(라벨 몇 개 차이가 보통) Sync. 인수가 끝나면 helm CLI 의 릴리스 기록은 의미가 없으니 지운다:

```bash
kubectl -n seoulection delete secret -l owner=helm
kubectl -n kube-system delete secret -l owner=helm
kubectl -n argocd delete secret -l owner=helm
```

이후 `helm list` 는 비어 있는 게 정상이고, 상태는 ArgoCD 화면이나 `kubectl -n argocd get applications` 로 본다.

## 바꾸는 법

- 앱 이미지 올리기: `values/prod/<앱>.yaml` 의 `image.tag` 를 바꿔 PR → 머지 → **앱 7개는 자동 Sync**(3분 안에 적용, prune·selfHeal). 플랫폼은 수동 Sync
- 🔴 앱 차트(`charts/seoulection-app`)를 고치면 머지 즉시 앱 7개에 다 적용된다 — 파드 템플릿이 바뀌는 변경이면 전부 순차 재시작
- 차트 버전 올리기: `applications/platform/<이름>.yaml` 의 `targetRevision`
- 새 부품 추가: `platform/<이름>.values.yaml` + `applications/platform/<이름>.yaml` → 머지 → 🔴 **root 를 Sync** 해야 Application 이 생긴다(root 는 수동) → 그 부품 Sync
- `applications/**` 파일을 고쳤을 때도 root Sync 가 먼저다 — 자식 정의는 root 가 적용한다
- 🔴 `kubectl edit`·`helm upgrade` 로 직접 바꾸지 않는다. ArgoCD 가 OutOfSync 로 잡고, Git 과 다르면 Git 이 이긴다
