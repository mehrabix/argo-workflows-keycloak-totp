# Argo Workflows + Keycloak SSO with mandatory Google Authenticator (TOTP)

Standalone repository for **Argo Workflows v4.1.7** (`argo/argo-workflows` Helm
chart **2.0.22**) protected by **Keycloak 26.8.3** OIDC single sign-on and
**mandatory TOTP two-factor authentication** (Google Authenticator compatible).

On a user's **first login**, Keycloak shows a QR code enrollment page. After
enrollment, **every later login requires the current 6-digit TOTP code** —
missing or wrong codes are rejected. A test user (`argo`) is created at deploy
time; its generated password and TOTP enrollment live only in the cluster.

This repository is separate from
[`argo-workflows-client-auth`](https://github.com/mehrabix/argo-workflows-client-auth)
(Argo Workflows client access-token auth), `airflow-totp-k8s`, `airflow-totp`,
[`airflow-horizon`](https://github.com/mehrabix/airflow-horizon) (Airflow
Horizon workflows), and
[`argo-horizon-workflows`](https://github.com/mehrabix/argo-horizon-workflows)
(VMware Horizon Argo workflow templates). **No passwords, client secrets,
tokens, or TOTP secrets are stored in this repository.**

## Repository layout

```text
.
├── helm/
│   └── values.yaml               # Official argo/argo-workflows chart values (SSO + RBAC)
├── k8s/
│   ├── horizon/
│   │   └── sync.yaml             # git-sync + kubectl applier for Horizon WorkflowTemplates
│   └── keycloak/
│       ├── namespace.yaml        # keycloak namespace
│       ├── postgres.yaml         # PostgreSQL 17 Service + StatefulSet (2Gi PVC)
│       ├── keycloak.yaml         # Keycloak 26.8.3 Deployment + NodePort Service (30080)
│       └── realm.json            # Keycloak realm/client/TOTP template (secret placeholder)
├── scripts/
│   ├── deploy.sh                 # Generates secrets, deploys Keycloak + Argo, configures realm
│   ├── deploy-horizon.sh         # Deploys Horizon WorkflowTemplate git sync; optional credentials
│   ├── setup-keycloak.sh         # kcadm.sh setup: TOTP policy, CONFIGURE_TOTP, test user
│   ├── verify-totp.sh            # Runs verify_totp.py with creds from Kubernetes Secret
│   ├── verify_totp.py            # Live OIDC/TOTP login tests and Argo API checks
│   ├── reset-test-user.sh        # Deletes test user's OTP credential to retest QR enrollment
│   ├── smoke-test.sh             # Runs workflows/smoke-test.yaml and prints logs
│   └── cleanup.sh                # Removes release, namespaces, optional CRDs
├── workflows/
│   └── smoke-test.yaml           # Two-step workflow using the argo-workflow SA
└── README.md
```

## What gets deployed

- **Keycloak** (`quay.io/keycloak/keycloak:26.8.3`) in namespace `keycloak`,
  backed by **PostgreSQL 17** (`postgres:17-alpine`) with a 2Gi PVC:
  - Realm `argo`, OIDC confidential client `argo-workflows` (redirect URI
    `http://localhost:2746/oauth2/callback`), `sslRequired: none` for local HTTP.
  - Issuer / public URL: `http://keycloak.localhost:30080/realms/argo`.
  - TOTP policy: `totp`, `HmacSHA1`, 6 digits, 30 second period, look-ahead
    window 1, non-reusable codes.
  - Required action `CONFIGURE_TOTP` enabled and default for new users.
  - NodePort Service `keycloak` on port `30080` (container port `8080`).
  - Keycloak runs `start-dev --import-realm` and imports the rendered realm
    ConfigMap from `/opt/keycloak/data/import/realm.json`.
- **Test user** (generated at deploy time):
  - Username `argo`, email `argo@example.local`, password stored only in
    Kubernetes Secret `argo/argo-user-credentials` (keys: `username`,
    `password`, `email`, `first-name`, `last-name`).
  - Created with `requiredActions: ["CONFIGURE_TOTP"]`, so first login must show
    the QR enrollment page.
  - Read credentials from the cluster with:

    ```bash
    kubectl -n argo get secret argo-user-credentials \
      -o go-template='{{range $k,$v := .data}}{{$k}}={{$v | base64decode}}{{"\n"}}{{end}}'
    ```

- **Generated Secrets** (created once by `scripts/deploy.sh`, reused on
  re-runs; values never written to git):
  - `keycloak/keycloak-db` — PostgreSQL database, user, password.
  - `keycloak/keycloak-bootstrap-admin` — Keycloak admin username/password.
  - `argo/argo-server-sso` — OIDC `client-id` and `client-secret`.
  - `argo/argo-user-credentials` — test user credentials.
- **Argo Workflows** from the official `argo/argo-workflows` chart `2.0.22`
  (app `v4.1.7`) in namespace `argo`, release `argo-workflows`:
  - `singleNamespace: true`, `crds.install: true`, `crds.full: true`.
  - `server.authModes: [sso]` (SSO only), HTTP on `2746`,
    `server.sso.issuer: http://keycloak.localhost:30080/realms/argo`,
    client ID/secret from Secret `argo-server-sso`, redirect URL
    `http://localhost:2746/oauth2/callback`, `server.sso.rbac.enabled: true`.
  - `scripts/deploy.sh` resolves the node InternalIP and passes a generated
    `server.hostAliases` value mapping `keycloak.localhost` to it, so the Argo
    server pod can reach Keycloak's NodePort. This IP is environment-specific
    and is not committed.
  - SSO RBAC (`extraObjects` in `helm/values.yaml`):
    - ServiceAccount `argo-sso-user` annotated with
      `workflows.argoproj.io/rbac-rule: "true"` and
      `workflows.argoproj.io/rbac-rule-precedence: "0"` (default rule for
      authenticated Keycloak users).
    - Secret `argo-sso-user.service-account-token` annotated with
      `kubernetes.io/service-account.name: argo-sso-user` (Kubernetes 1.24+
      requires manual token Secrets for SSO RBAC).
    - RoleBinding `argo-sso-user` binding it to the chart-managed namespaced
      Role `argo-workflows-server`.
    - ClusterRole/ClusterRoleBinding `argo-sso-user-full` granting full access
      to all `argoproj.io` resources cluster-wide (including
      `ClusterWorkflowTemplates`, so every Argo UI/API view works).
    - RoleBinding `argo-sso-user-admin` granting the built-in `admin`
      ClusterRole in namespace `argo` for pods, logs, events, secrets, and
      other namespaced resources used by the Argo UI/API.
  - `workflow.serviceAccount.create: true` creates `argo-workflow` with
    `workflow.rbac.create: true`; server and controller RBAC are chart-managed.
- **Smoke workflow** in `workflows/smoke-test.yaml` running under
  `argo-workflow` and validating container execution plus the Airflow/DagSmith/
  TOTP image packages.
- **Horizon WorkflowTemplate sync** (`k8s/horizon/sync.yaml`) in namespace
  `argo`, release-independent Deployment `horizon-template-sync`:
  - git-sync sidecar (`docker.io/willdockerhub/git-sync:v3.5.0`) polls
    `https://github.com/mehrabix/argo-horizon-workflows` (`main`) every 30s
    into a shared `emptyDir`.
  - applier container (`docker.io/alpine/k8s:1.30.0`) runs `kubectl apply` on
    `workflowtemplates/*.yaml` and prunes removed templates labelled
    `app.kubernetes.io/managed-by=horizon-git-sync`.
  - The separate workflows repository contains 141 individual
    `WorkflowTemplate` manifests (`horizon-<task>`), each a multi-step DAG
    (`validate-params`, optional `check-credentials`, and `run-task`), plus
    the shared runner and Horizon helper package. Horizon API credentials, if
    needed, are read from Secret `argo/horizon-credentials`; none are stored
    in git.

## Prerequisites

- Kubernetes cluster with `kubectl`, Helm 3/4, and local `python3` + `base64`.
- Ability to pull/run:
  - `quay.io/keycloak/keycloak:26.8.3`
  - `postgres:17-alpine`
  - `quay.io/argoproj/workflow-controller:v4.1.7`
  - `quay.io/argoproj/argocli:v4.1.7`
  - `quay.io/argoproj/argoexec:v4.1.7`
  - `quay.io/argoproj/argo-workflows-crdinstaller:v4.1.7`
  - `busybox:1.36`
  - `ghcr.io/mehrabix/airflow-totp:3.4.1-dagsmith` (smoke test only)
  - `docker.io/willdockerhub/git-sync:v3.5.0` (Horizon template sync)
  - `docker.io/alpine/k8s:1.30.0` (Horizon template sync applier)
  - `docker.io/alpine/git:2.45.2` and `docker.io/library/python:3.12-slim`
    (Horizon workflow pods; `requests` is installed at workflow start)
- Local ports `30080` (Keycloak) and `2746` (Argo Server) free for
  port-forwards.

## Deploy

From the repository root:

```bash
./scripts/deploy.sh
```

The script performs these steps:

1. Creates namespaces `keycloak` and `argo` and generates any missing Secrets.
2. Renders `k8s/keycloak/realm.json` with the generated OIDC client secret and
   applies the `keycloak/keycloak-realm` ConfigMap.
3. Deploys PostgreSQL and Keycloak and waits for both rollouts.
4. Runs `scripts/setup-keycloak.sh` (kcadm.sh inside the Keycloak pod) to set
   the TOTP policy, enable `CONFIGURE_TOTP`, create test user `argo` with the
   generated password and required action, and verify enrollment is required.
5. Resolves the node InternalIP and renders `server.hostAliases` for
   `keycloak.localhost`.
6. Installs/upgrades the official `argo/argo-workflows` chart with
   `helm/values.yaml` and the hostAliases override, then waits for the Argo
   server/controller and the `argo-sso-user` token Secret.
7. Deploys the Horizon WorkflowTemplate git sync (`scripts/deploy-horizon.sh`)
   and waits for all 141 `horizon-*` WorkflowTemplates to be applied. Set
   `DEPLOY_HORIZON=0` to skip this step.

To configure Horizon REST credentials at deploy time, export
`HORIZON_URL`, `HORIZON_USERNAME`, `HORIZON_PASSWORD` (and optionally
`HORIZON_DOMAIN`, `HORIZON_VERIFY_SSL`) before running `deploy.sh` or
`scripts/deploy-horizon.sh`. They are written to Secret
`argo/horizon-credentials` and never printed or committed.

### Start port-forwards

The Argo server pod reaches Keycloak through the node's NodePort, while the
host uses port-forwards:

```bash
kubectl -n keycloak port-forward --address 127.0.0.1 svc/keycloak 30080:8080
kubectl -n argo port-forward --address 127.0.0.1 svc/argo-workflows-server 2746:2746
```

Keep both running in separate terminals (or background them).

> `keycloak.localhost` resolves to loopback on this environment (IPv6 `::1`
> first on some systems). If a browser cannot reach `keycloak.localhost:30080`
> while using an IPv4-only `--address 127.0.0.1` forward, also bind IPv6
> loopback for Keycloak:
> `kubectl -n keycloak port-forward --address ::1 svc/keycloak 30080:8080`.

## Login flow: Google Authenticator TOTP

1. Open <http://localhost:2746> and click **Login with SSO** (the link targets
   <http://localhost:2746/oauth2/redirect?redirect=/workflows>).
2. Keycloak shows its login page. Sign in with username `argo` and the
   generated password from Secret `argo/argo-user-credentials`.
3. **First login only:** Keycloak shows the **Configure OTP / QR enrollment**
   page. Scan the QR code with Google Authenticator (or add the displayed key
   manually) and enter the current **6-digit code** to finish login.
4. **Later logins:** after username/password, Keycloak requires the current
   6-digit Google Authenticator code. A missing or wrong code is rejected and
   the challenge page is shown again.
5. After successful login, Keycloak redirects back to Argo at
   `http://localhost:2746/oauth2/callback`; Argo issues its encrypted SSO
   session cookie and maps the user to ServiceAccount `argo-sso-user`.

The Argo login page also renders a client-authentication token box because it
is part of Argo's upstream UI. This deployment is SSO-only, so use the **Login**
button in the **single sign-on** section.

### Automated live TOTP verification

With both port-forwards running and the deployment from `scripts/deploy.sh`:

```bash
./scripts/verify-totp.sh
```

`verify-totp.sh` reads the test user credentials from the Kubernetes Secret
and runs `scripts/verify_totp.py`, which:

- Performs a fresh first login, asserts the QR enrollment page appears, parses
  the enrollment secret, generates the current 6-digit code, completes
  enrollment, and verifies the Argo OAuth2 callback and SSO cookie.
- Calls `/api/v1/userinfo` and `/api/v1/workflows/argo` with both
  `Authorization: Bearer v2:...` and the `authorization` cookie, and confirms an
  unauthenticated API request gets `401`.
- Performs fresh later logins and verifies that a missing code and a wrong code
  are rejected while a valid current code succeeds and reaches the Argo API.

The test script does not print the password, TOTP secret, or tokens. Keycloak 26.8.3 marks cookies `Secure` for `*.localhost` even over HTTP; browsers accept
this for localhost, and `verify_totp.py` handles it explicitly for local HTTP
testing. Because TOTP codes are non-reusable, the script waits for the next
30-second code window before the final valid later-login check if the
enrollment code is still current.

## Horizon workflows (git-based, separate repository)

VMware Horizon workflows are maintained as 141 individual Argo
`WorkflowTemplate` resources in the separate public repository
[`mehrabix/argo-horizon-workflows`](https://github.com/mehrabix/argo-horizon-workflows)
(each Horizon task gets its own template `horizon-<task>` with a generated
parameter form; shared runner and helper package live in that repo). The
Airflow equivalent lives in
[`mehrabix/airflow-horizon`](https://github.com/mehrabix/airflow-horizon).

The sync is applied automatically by `scripts/deploy.sh` (or directly):

```bash
./scripts/deploy-horizon.sh
```

Check the live sync and list templates:

```bash
kubectl -n argo logs deployment/horizon-template-sync --all-containers --tail=20
kubectl -n argo get workflowtemplates -l app.kubernetes.io/part-of=horizon
```

To change workflows, commit and push to `mehrabix/argo-horizon-workflows`
(`workflowtemplates/`, `horizon_tasks/`, `runner/`, `param_schema.json`).
Git-sync picks up the new `main` revision within about 30 seconds; workflow
pods clone that same branch on each run.

For tasks that call the Horizon REST API, create the credentials Secret in the
cluster (values are never stored in git):

```bash
kubectl -n argo create secret generic horizon-credentials   --from-literal=url=https://horizon-cs01.example.com   --from-literal=username=service-account   --from-literal=password='...'   --from-literal=domain=CORP   --from-literal=verify_ssl=true
```

Tasks that do not call Horizon (such as `horizon-rows-to-csv`) run without
this Secret. In the Argo UI, open **Templates**, select a `horizon-*`
template, fill its generated parameter form, and submit.

## Smoke workflow

```bash
./scripts/smoke-test.sh
```

or manually:

```bash
kubectl -n argo create -f workflows/smoke-test.yaml
WF=$(kubectl -n argo get workflows \
  --sort-by=.metadata.creationTimestamp \
  -o jsonpath='{.items[-1].metadata.name}')
kubectl -n argo wait --for=jsonpath='{.status.phase}'=Succeeded \
  workflow/"$WF" --timeout=240s
kubectl -n argo logs -l "workflows.argoproj.io/workflow=$WF" -c main --tail=-1
kubectl -n argo delete workflow "$WF"
```

The workflow runs as ServiceAccount `argo-workflow` (created by the chart) and
its second step verifies the pinned image contents:

```text
apache-airflow==3.4.1
airflow-dagsmith==0.2.0
pyotp==2.12.5
segno==1.6.6
TOTP auth manager modules present
```

## API / CLI access

This deployment uses `authModes: [sso]` only; the separate
`argo-workflows-client-auth` repository documents ServiceAccount access-token
client authentication. Argo SSO issues an encrypted session token with prefix
`Bearer v2:`. After browser login, the `authorization` cookie holds that value;
API calls can use either the cookie or the `Authorization` header:

```bash
curl -i http://localhost:2746/api/v1/userinfo \
  -H "Authorization: Bearer v2:<argo-sso-token>"
```

No token or TOTP secret is stored in this repository.

## Reset the test user's TOTP enrollment

After the test user has enrolled, later logins only show the 6-digit TOTP
challenge. To test the QR enrollment page again, remove the saved OTP credential
and restore the required action:

```bash
./scripts/reset-test-user.sh
./scripts/verify-totp.sh
```

The script uses the Keycloak admin credentials from Secret
`keycloak/keycloak-bootstrap-admin` and leaves the test user's password
unchanged. The admin and test user values exist only in Kubernetes Secrets.

## Security notes

This is a local development setup: Keycloak (`start-dev`) and Argo Server use
plain HTTP, `sslRequired: none`, and port-forwards on `localhost` /
`keycloak.localhost`. For production, put TLS in front of both services, use
`start` mode with a hostname and HTTPS, set `server.secure: true`, restrict
NodePort exposure, and manage generated secrets with your secret manager.
No secret values are committed to git.

## Cleanup

```bash
./scripts/cleanup.sh
```

This uninstalls the `argo-workflows` Helm release and deletes namespaces
`keycloak` and `argo`. Set `DELETE_CRDS=1 ./scripts/cleanup.sh` to also delete
the Argo Workflows CRDs (this deletes all Workflow resources in the cluster).

## Related projects

- [`argo-workflows-client-auth`](https://github.com/mehrabix/argo-workflows-client-auth) — Argo Workflows client access-token auth repo.
- [`argo-horizon-workflows`](https://github.com/mehrabix/argo-horizon-workflows) — 141 VMware Horizon Argo WorkflowTemplates with generated parameter forms.
- [`airflow-horizon`](https://github.com/mehrabix/airflow-horizon) — 141 VMware Horizon Airflow/DagSmith DAGs with generated parameter forms.
- [`airflow-totp-k8s`](https://github.com/mehrabix/airflow-totp-k8s) — Kubernetes Airflow with official Helm chart, TOTP, DagSmith, git-synced Horizon DAGs.
- [`airflow-totp`](https://github.com/mehrabix/airflow-totp) — Docker Compose Airflow with TOTP + DagSmith.
