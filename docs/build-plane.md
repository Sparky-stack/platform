# Build plane: OpenChoreo workflow plane + Harbor

In-cluster builds are the **primary, CI-provider-agnostic build path**. A Component names a ClusterWorkflow; a
WorkflowRun (Backstage "Build", `occ`, or the platform's auto-build trigger on every push) runs it on the OpenChoreo
workflow plane on mgmt; the image lands in Harbor signed and scanned; the new image ref is **committed to the app repo**
and Argo CD deploys it. GitHub Actions ([`ci/`](../ci/) reusable workflows) stay an optional path that runs the same
scripts; teams choose per Component.

| Task | How |
|---|---|
| Build now | Backstage → component → **Build**, `occ`, or a `WorkflowRun` (example in [demo.md](demo.md) step 4) |
| Watch auto-builds | `kubectl -n default get workflowrun -l platform.koorikla.io/trigger=auto-build`; [Operate](#auto-build-poll-or-webhook) |
| Change a step script | two PRs: scripts, then the toolbox pin ([Step scripts](#step-scripts-ciscriptsworkflow)) |
| Checkout fails `no GitHub token for <repo>` | install the GitHub App on that repo ([Git credentials](#git-credentials)) |
| Verify an image | `cosign verify --key cosign.pub --insecure-ignore-tlog=true <image>@sha256:…` ([Signing](#signing)) |
| Trust Harbor's CA in a browser / docker | `kubectl -n harbor get secret harbor-ca-bundle -o jsonpath='{.data.ca\.crt}' \| base64 -d` |

```
WorkflowRun (Backstage / occ / auto-build)         mgmt
  └ ClusterWorkflow <stack> (control plane) ──► Argo Workflow in workflows-<org ns> (workflow plane, via cluster-agent)
       checkout ─┬ check (toolchain image + ci/scripts/<stack>/check.sh) ─┐
                 └ scan-fs (scan-fs.sh) ────────────────────────────────────────────┴ build (rootless BuildKit,
       multi-arch, push by digest, SLSA provenance) ─┬ scan-image (scan-image.sh) ─┬ sign (sign-image.sh + SBOM attest,
                                                     └ sbom (sbom.sh) ─────────────┘  platform cosign key) ─ gitops
  gitops: commit image <repo>:<sha>@sha256:… into deploy/openchoreo/workload.yaml ──► Argo CD syncs ──► autoDeploy
          → ComponentRelease → ReleaseBinding development → data plane (unchanged delivery path, docs/openchoreo.md)
```

No step writes a Workload into the cluster; it changes only by commit. Steps retry at most twice with backoff when
their pod was killed (a k3s/node restart ends containers with exit 255 "Unknown") or Argo errored; a step failing on its
own exit code fails the run (`retryStrategy` in `koorikla-build` / `koorikla-helm-chart`) and never reaches `gitops`, so
nothing deployed changes.

## What runs where

| Where | Addon | Namespace | What |
|---|---|---|---|
| mgmt | `openchoreo-workflow-plane` | openchoreo-workflow-plane | Argo Workflows v4.0.8 controller (no UI), cluster-agent (in-cluster to the cluster-gateway), `ClusterWorkflowPlane default`, Argo `ClusterWorkflowTemplate`s `koorikla-build`, `koorikla-helm-chart` |
| mgmt | `openchoreo-platform` | default | `ClusterWorkflow`s `go`, `nextjs`, `elixir`, `ruby`, `dockerfile` (component) and `helm-chart` (generic); every ClusterComponentType's `allowedWorkflows` |
| mgmt | `harbor` | harbor | Harbor 2.15.4 behind Gateway `harbor` (kgateway, HTTPS 9443), Trivy, desired-state Job; `ClusterSecretStore mgmt-harbor` |
| mgmt | (OpenChoreo) | workflows-default | one Argo Workflow + pods per WorkflowRun, per-run ExternalSecrets; ServiceAccount `workflow-sa` and Role created by the WorkflowRun controller; namespace + default-deny NetworkPolicy from addon openchoreo-workflow-plane |
| workload | `charts/cluster` + ClusterClass | node OS | k3s `registries.yaml`: Harbor proxy-cache mirrors (local: host pull-through caches for the upstreams they cover, [dev-environment.md](dev-environment.md#bootstrap-time-and-registry-caches)), robot auth, registry CA; CAPD `/etc/hosts` alias |

## Build ClusterWorkflows

One ClusterWorkflow per stack (`addons/openchoreo-platform/values.yaml` `buildWorkflows.stacks`), all running
`koorikla-build` with the [`ci/`](../ci/) toolbox `ghcr.io/sparky-stack/platform/ci-toolbox:ci-v1.2.2@sha256:2952…d194`
(multi-arch, cosign-signed) for checkout, scans, SBOM, signing and the GitOps commit, and the official toolchain image
for the checks:

| ClusterWorkflow | Checks (ci/scripts) | Toolchain image (default, override per Component) |
|---|---|---|
| `go` | `go/check.sh`: vet, golangci-lint if present, `go test -race`, govulncheck | `golang:1.27.4-trixie` |
| `nextjs` | `nextjs/check.sh`: install, lint, typecheck, test, `next build`, audit | `node:24.22.3-trixie-slim` |
| `elixir` | `elixir/check.sh` (+ optional ephemeral PostgreSQL) | `elixir:1.19.7-otp-28` |
| `ruby` | `bundle install` + `ruby/check.sh` (+ optional PostgreSQL) | `ruby:3.4.12-trixie` |
| `dockerfile` | none (lockfile scan, image scan, SBOM, signing only) | - |
| `helm-chart` (generic) | `helm/check.sh` + `helm/package-push.sh` → `<registry>/charts/<chart>` (OCI), signed | toolbox |

All images are pinned by digest. Every step after `checkout` gates the next: a CRITICAL finding (Trivy, lockfiles or
image, `ignore-unfixed` by default) stops the run before anything is signed or committed, so an unsigned image never
reaches a Workload.

### Step scripts (ci/scripts/workflow)

`koorikla-build` and `koorikla-helm-chart` hold only data: DAG, parameters, env, volumes, security context, resources.
Each step runs one versioned script from [`ci/scripts/workflow/`](../ci/scripts/workflow) (header: purpose, env in,
outputs), shipped in the toolbox image at `/opt/koorikla-ci/scripts`:

| Step | Script | Image |
|---|---|---|
| `checkout` (both templates) | `checkout.sh` (sources `guards.sh`) | toolbox |
| `check`, `check-with-postgres` | init container `check-init.sh` copies the scripts to `/ci`, then `check.sh` runs from that copy | toolbox, then the stack toolchain |
| `scan-fs`, `scan-image`, `sbom` | `scan-fs.sh`, `scan-image.sh`, `sbom.sh` (wrappers around `ci/scripts/common/`) | toolbox |
| `build` | `build.sh` (POSIX sh) from `/ci`, copied there by a toolbox init container that mounts only `/ci` | BuildKit |
| `sign` (both templates) | `sign.sh`. Env: `VULN_PREDICATE` + `SBOM_PREDICATE` (koorikla-build), `RECURSIVE=false` (helm chart) | toolbox |
| `gitops` | `gitops.sh` (sources `guards.sh`) | toolbox |
| `package` (helm chart) | `helm-package.sh` | toolbox |

- **The toolbox pin decides which scripts run** (`images.TOOLBOX_IMAGE`, addon openchoreo-workflow-plane). A change
  under `ci/scripts/` takes two PRs: the first merges the scripts and `ci-toolbox.yaml` publishes
  `ci-toolbox:<sha7>@sha256:…` from main; the second bumps the pin. Rollback: revert the pin bump.
- **Tests run the scripts directly.** `hack/tests/test_build_guards.sh` covers the guards, `gitops.sh` and `sign.sh`, and
  checks that the rendered templates contain no `eval`, no inline `args` script and no env var holding code.
  `hack/tests/test_workflow_scripts.sh` covers the checkout loop guard, check-env, build-args and the wrappers.
- **Logs:** each step prints `>> ...` lines (Backstage run logs, `argo logs`).
- **build-args:** every `docker.buildArgs` entry reaches BuildKit as `--opt build-arg:NAME=VALUE`, the last one
  included (#393).
- Rejected: Argo's native `git` input artifact for checkout (ESO creates the run's token Secret after the pod starts,
  artifacts load before that, and Argo has no per-prefix credential fence). `guards.sh` is a deliberate second line
  behind the ClusterWorkflow schema, holding also when the template is reached without the ClusterWorkflow.

### Using it from a Component (app repo)

```yaml
# deploy/openchoreo/component.yaml
spec:
  autoDeploy: true
  workflow:
    kind: ClusterWorkflow
    name: go                         # go | nextjs | elixir | ruby | dockerfile
    parameters:
      repository:
        url: https://github.com/Sparky-stack/hello-world.git
        revision: { branch: main }
        appPath: "."
      docker: { context: ".", filePath: Dockerfile }
      # platforms: linux/amd64        # default linux/amd64,linux/arm64
      # checks: { image: docker.io/library/golang:1.27.4-trixie@sha256:…, env: { RUN_LINT: "false" } }  # by digest only
      # scan: { failSeverities: "CRITICAL,HIGH", ignoreFile: .trivyignore.yaml }
      # gitops: { workloadPath: deploy/openchoreo/workload.yaml }
```

Loop guard: OpenChoreo's matcher treats appPath `.` as "every change", so `checkout` skips commits that only touch the
GitOps directory, auto-build starts no run for them, and the hand-off commit carries `[skip ci]` for GitHub Actions. Sparky-stack/hello-world builds only here; its GitHub Actions run PR checks (`app-go.yaml`
with `build_container: false`). Building and signing on GitHub Actions stays available to any app through the
app-<stack>.yaml workflows (templates/ use it).

### Auto-build (poll or webhook)

`spec.autoBuild: true` (OpenChoreo's own flag) builds every new commit of the Component's build branch. OpenChoreo 1.3.3
has only a webhook into openchoreo-api (`POST /api/v1alpha1/autobuild`, secret
`openchoreo-control-plane/git-webhook-secrets`), whose runs get random names (a redelivered push builds twice), and a
local k3d stack cannot receive webhooks. So the platform owns the trigger, per installation in `installation.yaml`
`openchoreo.workflowPlane.autoBuild`:

| Trigger | Installations | Push → build |
|---|---|---|
| `poll` | local | CronWorkflow `auto-build-poll`, every minute (`concurrencyPolicy: Forbid`); nothing exposed |
| `webhook` | aws-example, gcp-example, hetzner-example | GitHub App webhook → `https://events.<host>/github` (control-plane Gateway, TLS listener) → Argo Events EventSource `github` (checks `X-Hub-Signature-256` with store key `github-webhook`, never calls GitHub) → Sensor `auto-build` → a Workflow for the pushed repository; the CronWorkflow still runs every 30 min to catch missed deliveries |
| `none` | - | Backstage / `occ` / `kubectl` only |

Both run Argo WorkflowTemplate `auto-build` in `workflows-<org ns>` (addon openchoreo-platform,
`files/auto-build/auto_build.py`). One pass:

1. Lists Components with `autoBuild: true` and reads repository URL, branch and commit parameter paths from their
   ClusterWorkflow schema's `x-openchoreo-component-parameter-repository-*` markers (the ones OpenChoreo's webhook
   matcher uses). Only github.com repositories under `buildWorkflows.git.allowedRepositoryPrefixes`.
2. Reads the branch head (`GET /repos/<owner>/<repo>/commits/<branch>`), conditionally with the cached ETag.
3. Stops if WorkflowRun `<component>-<sha[:12]>` exists, or while an earlier auto-build run of the component is still
   running (no out-of-order image bumps; a run unfinished after 2 h no longer blocks).
4. Reads `spec.source.commit` and `spec.container.image` from the Workload file at the head: when every change since
   that commit is inside the GitOps directory (the hand-off commit itself, promotion merges), there is nothing to build,
   as long as the image still exists (step 5).
5. Registry check (`registry.type: harbor`, platform registry images only): `HEAD /v2/<repo>/manifests/<digest>` of
   the pinned image. On 404 (clean bootstrap: git pins the previous stack's digest; or a garbage-collected artifact) it
   rebuilds the Workload's own `spec.source.commit`, never the GitOps-only head, as WorkflowRun
   `<component>-<sha[:12]>-<digest[:8]>`; development rolls out again about 6 minutes after the first pass. Any other
   answer (Harbor starting) never rebuilds; the next pass asks again. A failed rebuild retries as `<...>-r2`, then `-r3`,
   5 minutes apart; after the third the pass logs `rebuild ... FAILED 3 times`, exits non-zero once per head
   (`kubectl -n workflows-default logs -l workflows.argoproj.io/cron-workflow=auto-build-poll`) and records
   `rebuild-failed` in `auto-build-state`. Development keeps its last pinned image meanwhile.
6. Otherwise creates WorkflowRun `<component>-<sha[:12]>` (labels `openchoreo.dev/component`, `openchoreo.dev/project`,
   `platform.koorikla.io/trigger: auto-build`; annotation `platform.koorikla.io/commit`) from the Component's workflow
   with `repository.revision.commit` set to the head. From there it is an ordinary build.

| | |
|---|---|
| Idempotent per commit | run names derive from the SHA (+ missing digest for rebuilds), so a second create is `AlreadyExists`. "Already built" comes from git (step 4) and the registry (step 5), never from cluster state; ConfigMap `auto-build-state` (ETags, last handled head per Component) is only a cache, so restarts, garbage-collected runs (`ttlAfterCompletion`) and replayed webhooks never build a commit twice. A webhook payload only selects the repository (the head comes from GitHub): a forged push causes at most one extra reconcile |
| Credentials | ESO's `GithubAccessToken` generator mints an installation token of the platform's GitHub App (store key `autoBuild.github.key`, default `promotion-gate-github`, through the scoped store `workflows`) with `contents: read`, re-minted every 30 min (GitHub expires it after 1 h). The pass mounts only that token; the App key stays in a Secret only ESO reads. No PAT |
| PR heads | with `installation.yaml` `previews.enabled` the pass also builds the head of every open pull request of an opted-in Component (WorkflowRun `<component>-pr<n>-<sha[:12]>`, label `platform.koorikla.io/trigger: preview`, `gitops.enabled: false`): [preview-environments.md](preview-environments.md) |
| Resource pins | every pass (Kubernetes API only, also when GitHub paused it) moves `spec.resourceRelease` of each ResourceReleaseBinding annotated `platform.koorikla.io/resource-release: latest` to its Resource's latest release, except in gated environments: [promotion.md](promotion.md#resources-no-hand-computed-release) |
| Least privilege | ServiceAccount `auto-build`: `list` Components, `get` (Cluster)Workflows, `get`/`list`/`create` WorkflowRuns in the org namespace; in the run namespace `create` ConfigMaps, `get`/`update` only `auto-build-state`, and Argo's task results. Registry: the pull-only robot `robot$nodes` (`autoBuild.registry`, the nodes' and Kyverno's) and the registry CA (store `mgmt-harbor`, name-scoped), never the builder robot. Network: the run namespace's default-deny policy (DNS, API server, the Harbor Gateway proxy, public 443), no ingress. Webhook mode: the Sensor may only create Workflows in the run namespace, and ValidatingAdmissionPolicy `argo-events-auto-build-workflows` pins them to WorkflowTemplate `auto-build` with only the `repository` argument |
| Rate limits | per pass one conditional request per repository and branch (a 304 does not count against GitHub's limit), two more (Workload file, compare) only when the head moved, plus one manifest `HEAD` to Harbor per up-to-date Component; a pass pauses when fewer than `minRateRemaining` requests are left and creates at most `maxRunsPerPass` runs. Values: addon openchoreo-platform `autoBuild`, addon argo-events `autoBuildWebhook` |

Operate:

```bash
kubectl -n workflows-default get cronworkflow auto-build-poll
kubectl -n workflows-default get workflows -l workflows.argoproj.io/cron-workflow=auto-build-poll
kubectl -n workflows-default get cm auto-build-state -o jsonpath='{.data.state\.json}'
kubectl -n default get workflowrun -l platform.koorikla.io/trigger=auto-build
```

Opt out per Component with `autoBuild: false`, per installation with `none`. Webhook setup (cloud): GitHub App settings
→ Webhook active, URL `https://events.<openchoreo.controlPlane.host>/github`, secret = store key `github-webhook`
property `secret`, subscribe to Push. The webhook path renders and is tested offline; live verification:
[#166](https://github.com/Sparky-stack/platform/issues/166).

### GitOps hand-off

`gitops` clones the source repo at the built branch, sets `spec.container.image` (`<repo>:<short sha>@sha256:<digest>`)
and `spec.source.commit` in `deploy/openchoreo/workload.yaml` with yq, and commits the file through the GitHub contents
API (`PUT /repos/<owner>/<repo>/contents/<path>` with the blob `sha` as compare-and-swap; a 409 re-reads the branch and
retries). GitHub authors, commits and signs it as the App's bot (`<app-slug>[bot]`, Verified). Only an OpenChoreo
`Workload` at `deploy/openchoreo/<name>.yaml` is ever rewritten (schema pattern on `gitops.workloadPath`, plus a check in
`gitops.sh`: no symlink on the path, `kind: Workload`). A protected build branch needs the App on the branch-protection
or ruleset bypass list (hello-world's `main` is unprotected). Argo CD (Application `<project>-<app>`) syncs;
`autoDeploy` cuts the ComponentRelease and binds development; staging/production stay promotion-by-PR
(docs/openchoreo.md "How GitOps promotion works").

### Git credentials

No long-lived token. Every WorkflowRun renders an ESO `GithubAccessToken` generator `<run>-git` in `workflows-<org ns>`
that mints a platform GitHub App installation token (store key `buildWorkflows.github.key`, default
`promotion-gate-github`) for exactly one repository, the name of the run's `repository.url` (OpenChoreo CEL, `.git`
removed), with `contents: write` (`contents: read` for runs with `gitops.enabled: false`, e.g. PR previews, and for
helm-chart builds). ExternalSecret `<run>-git` turns it into the basic-auth Secret the checkout and gitops pods mount
(`x-access-token`), re-minted every `tokenRefreshInterval` (30 min; GitHub expires tokens after 1 h); both are deleted
with the WorkflowRun. A build can neither read nor push another repository, even one the App is installed on.

The App's private key reaches only ESO: ExternalSecret `build-github-app` (template `build-github.yaml`) reads it
through the scoped store `workflows`; no pod mounts it. The workflow-plane agent applies the per-run generators, so it
gets a Role for `githubaccesstokens` in the run namespace only.

**Troubleshooting:** the App needs Contents: Read and write and must be installed on the repository. If it is not,
GitHub refuses the token, the Secret never appears, and checkout fails with `no GitHub token for <repo>: Secret
<run>-git was not created ...`. The ExternalSecret only says `could not get secret data from provider`; GitHub's answer
(`422 ... not accessible to the parent installation`) is in the ESO controller log
(`kubectl -n external-secrets logs deploy/external-secrets | grep <run>-git`). Fix: GitHub → Settings → Applications →
the App → Configure → Repository access → add the repository.

### Multi-arch

`platforms` defaults to `linux/amd64,linux/arm64`. Dockerfiles that cross-compile (`FROM --platform=$BUILDPLATFORM`,
like hello-world's Go build) need no emulation. `RUN` steps of a foreign architecture need QEMU binfmt handlers on the
build node's kernel (present on the dev host: an arm64 `RUN uname -m` printed `aarch64` in rootless BuildKit on the
amd64 mgmt node). Install them with `tonistiigi/binfmt` where missing; it changes the host kernel, so the platform does
not. Narrow `platforms` per Component to build only the node's architecture.

### Security posture of build pods

- **Repository allowlist.** Builds clone from and push to only the allowed prefixes
  (`buildWorkflows.git.allowedRepositoryPrefixes`, default `installation.githubOrg` + `/`, each
  `https://<host>/<owner>/`), in three layers: the ClusterWorkflow schema `pattern` on `repository.url` (one repo name
  after a prefix); `ci/scripts/workflow/guards.sh`, sourced by `checkout.sh` and `gitops.sh` (same check, git config only
  from the environment, `protocol.allow=never` except https); and git's credential helper registered per prefix
  (`credential.<prefix>.helper`, no global `GIT_ASKPASS`), so the token never answers a 401 from another host or owner,
  redirects included. The token itself only works for the run's repository ([Git credentials](#git-credentials)).
  Branch, commit and path parameters have patterns against option injection (`--upload-pack=…`) and traversal; the
  build step refuses a context or Dockerfile outside the checkout. `hack/tests/test_build_guards.sh` exercises it with
  real `git credential fill`. Residual: a build may use any repo under an allowed owner (e.g. rebuild another tenant's
  repo at an old commit), [#34](https://github.com/Sparky-stack/platform/issues/34).
- **Pod Security `restricted`** for every step (non-root 65532, RuntimeDefault seccomp, no privilege escalation, all
  capabilities dropped, read-only root where the tool allows) **except `build`**. Rootless BuildKit runs as uid 1000
  with no effective capabilities, but needs `seccompProfile`/`appArmorProfile: Unconfined` to create user namespaces
  (rootlesskit) and privilege escalation with `SETUID`/`SETGID` kept in the bounding set (all others dropped):
  rootlesskit maps the user namespace with `newuidmap`/`newgidmap`, which gain those two caps from file capabilities.
  Its toolbox init container (`scripts`, mounts only `/ci`) keeps the restricted container settings. BuildKit reads the run volume through
  `supplementalGroups: [65532]`, not `fsGroup` (which would chown BuildKit's state emptyDir to a gid the user namespace
  does not map). Snapshotter `overlayfs` (rootless overlay mounts, Linux >= 5.11): `auto` picked the copying `native`
  snapshotter on the k3d node and a hello-world build took over 15 minutes. No privileged container, Docker daemon or
  DinD. Kyverno's Pod Security policies (Audit) report that pod.
- **Digest-pinned images only** in `workflows-*` (addon kyverno-policies, ValidatingPolicy
  `platform-workflow-image-digests`, Deny, fail closed, mgmt; [#36](https://github.com/Sparky-stack/platform/issues/36)):
  every container of a run pod (init and ephemeral included) must be `image@sha256:<digest>`, since run pods sit next to
  the push credentials and the signing key. No exceptions are needed (toolbox, BuildKit, PostgreSQL, check images and
  Argo's executor are pinned). A tag `checks.image` is rejected by the ClusterWorkflow schema before the run starts.
- **Cluster-agent RBAC** (addon openchoreo-workflow-plane `clusterAgentRBAC`,
  [#33](https://github.com/Sparky-stack/platform/issues/33)): the agent replays the control plane's API calls with its own
  ServiceAccount, so its RBAC is OpenChoreo's reach into mgmt. The upstream ClusterRole (`*` on secrets, namespaces,
  roles/rolebindings, ClusterSecretStores, workloads, cluster-wide) is off (`clusterAgent.rbac.create: false`). What
  OpenChoreo 1.3.3 sends to a workflow plane, and the grant:

  | Caller | Requests | Grant |
  | --- | --- | --- |
  | WorkflowRun controller, before each run | CREATE Namespace `workflows-<org ns>`, ServiceAccount `workflow-sa`, Role `workflow-sa-role` (workflowtaskresults create/patch) + RoleBinding | ClusterRole: namespaces get/create, names limited to `workflows-*` by ValidatingAdmissionPolicy `cluster-agent-workflowplane-namespaces`; Role in the run namespace: serviceaccounts, roles, rolebindings get/create, workflowtaskresults create/patch (held, so no `escalate`/`bind`) |
  | WorkflowRun controller, run | GET then CREATE/UPDATE of the Argo Workflow and the ClusterWorkflow `resources` (ExternalSecrets, GithubAccessToken generators), GET for status, DELETE on finalize | Role in the run namespace: workflows, externalsecrets; githubaccesstokens: Role `build-github-tokens` (addon openchoreo-platform) |
  | openchoreo-api (Backstage run view) | GET Workflow, LIST Pods, `pods/log` | Role in the run namespace: pods, pods/log, events get/list/watch |

  Not granted: Secrets, SecretStores, ClusterSecretStores, PushSecrets, anything outside `workflows-<org ns>`. OpenChoreo
  features that write Secrets through the agent (openchoreo-api git secrets, secret management on a workflow plane) get
  Forbidden; builds use ESO and per-run GitHub App tokens. `hack/tests/test_cluster_agent_rbac.sh` fails on any
  wildcard, escalation verb, store access, cluster-wide Secret grant or grant outside `workflows-*`.
- **No ServiceAccount token in run containers.** Both ClusterWorkflowTemplates (and the ClusterWorkflows' run
  templates) set `automountServiceAccountToken: false` + `executor.serviceAccountName: workflow-sa`: only Argo's
  init/wait containers can write `workflowtaskresults`, so tenant check code cannot rewrite another run's outputs (e.g.
  the digest `sign` signs). The executor token comes from Secret `workflow-sa.service-account-token`, rendered by addon
  openchoreo-workflow-plane (`runExecutorToken`; neither Kubernetes nor OpenChoreo creates it); without it run pods hang
  in `Init` (`FailedMount`).
- **Default-deny network** for `workflows-<org ns>` (addon openchoreo-workflow-plane `runNetworkPolicy`; the addon also
  renders the namespace so the policy exists before the first run): no ingress; egress only to DNS, the Harbor Gateway
  proxy pods (9443), the API server (Argo's executor) and TCP 80/443 outside private ranges. Tenant check and `RUN` code
  cannot reach argocd-repo-server, harbor-core over HTTP, webhooks or other mgmt Services. Platform workflows that must
  call OpenChoreo (the `promotion-gate` ClusterWorkflow, docs/promotion.md) opt in through pod label
  `runNetworkPolicy.platformWorkflows.podLabels`: NetworkPolicy `platform-workflows-openchoreo` adds egress to the
  control-plane Gateway (8080: API, Thunder) and the observability Gateway (`httpPort`). Build runs never carry it.
- **Clean tool state.** Supply-chain steps (`scan-fs`, `scan-image`, `sbom`, `sign`) run with `HOME=/tmp` and
  `TRIVY_CACHE_DIR=/tmp/trivy` (per-pod emptyDir), not on the run volume the tenant `check` step writes, so tenant code
  cannot plant tool config (`~/.docker`, `~/.sigstore`, Trivy DB). Cost: each scan step downloads the Trivy DB.
- **Per-run Secrets** are ExternalSecrets the ClusterWorkflow renders into `workflows-<ns>` per run (owned by the run,
  deleted with it): git credentials, registry push credentials and the cosign key via `ClusterSecretStore/workflows`
  (scoped to `workflows-*` and `workflowStore.keys`, never the full `platform` store), plus the registry CA (public, via
  `ClusterSecretStore/mgmt-harbor`).

### Signing

In-cluster builds sign with a **static platform key**, a deliberate deviation from the keyless rule of
[conventions.md](conventions.md#current-practice-only): public Fulcio issues certificates only for OIDC issuers it
trusts, and a local k3d (or private EKS/Hetzner) workload identity is not one. The GitHub Actions path stays keyless.

- Key pair `cosign-platform` (private key encrypted with `cosign.password`; only in the secret backend and the signing
  pod; `task secrets` generates it once). Cloud installations should use a KMS key through workload identity instead,
  so no key material sits in the secret backend ([#37](https://github.com/Sparky-stack/platform/issues/37)).
- **No public transparency log by default**: `buildWorkflows.signing.transparencyLog: false` makes the sign steps use a
  cosign v3 signing config without Rekor/TSA (a shim adds `--signing-config` to `cosign sign|attest`; ci/scripts
  `sign-image.sh` has no switch yet, [#37](https://github.com/Sparky-stack/platform/issues/37)), so private repo names and
  digests never reach public Rekor and signing needs no egress to Sigstore. Set it `true` per installation
  (`installations/<inst>/addons/openchoreo-platform/values.yaml`) to upload to public Rekor.
- Verify: `cosign verify --key cosign.pub --insecure-ignore-tlog=true <image>@sha256:…` (and `verify-attestation --type
  vuln` / `--type https://spdx.dev/Document/v2.3`: the SBOM uses the predicate type of the ci/ GitHub path, so admission
  checks one SBOM type for both). `cosign.pub`:
  `kubectl -n platform-secrets get secret cosign-platform -o jsonpath='{.data.cosign\.pub}' | base64 -d`.
- Admission: addon kyverno-policies trusts `<registry.host>/<registry.appsProject>/` (prefix from installation.yaml)
  only with this `cosign.pub` (tlog ignored, `rekor: false`) and the signed SBOM + vuln attestations, inline
  (`imageVerification.platformKey.publicKey`) or, with Harbor, delivered from mgmt to each workload cluster's Kyverno
  with the Harbor CA and a pull-only robot (local default): [supply-chain.md](supply-chain.md#wiring-the-key).

## Registry: Harbor

```yaml
# installation.yaml
registry:
  type: harbor                                # harbor | external
  host: harbor.openchoreo.localhost:9443
  appsProject: apps
  proxyCache: [{ upstream: docker.io, project: dockerhub }, ...]   # + ghcr.io, quay.io, registry.k8s.io, cr.openchoreo.dev, gcr.io
  mirror: { enabled: true }                   # node mirrors
  nodeHostAlias: k3d-platform-mgmt-serverlb   # local only
  external: { repository: ghcr.io/koorikla, credentialsKey: platform-ghcr }   # type external
```

`type: external` (aws/hetzner examples): builds push to `<external.repository>/<component>` with that key's
credentials, nodes pull upstream, and the `harbor` addon is disabled for mgmt.

### Endpoint

One name everywhere, `https://harbor.openchoreo.localhost:9443` (Harbor's token realm is its externalURL, so every
client must resolve that name itself):

| Client | Path |
|---|---|
| browser / `docker login` on the host | 127.0.0.1:9443 → k3d serverlb → mgmt node → klipper hostPort of Gateway Service `harbor` |
| mgmt pods (builds) | coredns-local rewrites the name to `harbor.harbor.svc.cluster.local` (Service port 9443) |
| workload pods | coredns-local generic rule → serverlb |
| CAPD nodes (containerd) | `/etc/hosts`: name → IP of `k3d-platform-mgmt-serverlb` on network `kind` (ClusterClass `registryHostAlias`, written before k3s starts) |

### Ports and DNS (local)

| Port (127.0.0.1) | k3d config | What |
|---|---|---|
| 9443 | `bootstrap/k3d-mgmt.yaml` | Harbor (Gateway `harbor`, TLS); CAPD nodes use the same port on the serverlb |

Name: `harbor.openchoreo.localhost`, resolved as in the table above (browser: loopback). Trust the CA in a browser or
docker: `kubectl -n harbor get secret harbor-ca-bundle -o jsonpath='{.data.ca\.crt}' | base64 -d`.

### TLS and the registry CA

TLS terminates at the Gateway with `harbor-tls` (SAN: the registry host only), issued by the **namespaced** `Issuer
harbor/harbor-ca` (no `ClusterIssuer`, so `Certificate` creators elsewhere on mgmt cannot mint a cert nodes trust; the
CA key stays in ns `harbor`). ESO copies only the public certificate (`SecretStore harbor-ca-source`, may `get` only
Secret `harbor-ca`, property `tls.crt`) into `harbor/harbor-ca-bundle` (just `ca.crt`), published through
`ClusterSecretStore mgmt-harbor` (may `get` exactly that Secret; usable only from `fleet` and `workflows-*`). Nodes get
it as `/etc/rancher/k3s/registry-ca.crt` (`registries.yaml` `tls.ca_file`), build pods as `<run>-registry-ca`.

### Pod Security

Harbor is **not** a Kyverno-excluded platform namespace: its 2.15 workloads meet Pod Security baseline (no privileged
container, host namespaces, hostPath, hostPort or added capabilities), so the Audit `ValidatingPolicies` report on
`harbor` like on any workload, with no `PolicyException` (`hack/tests/test_gitops_contracts.sh` check 9 fails if a Harbor
bump changes that).

### Declarative configuration

Harbor's projects, proxy caches, replication and robot accounts are Kubernetes objects: managed resources of the
crossplane-contrib Harbor provider (`provider-upjet-harbor`, upjet over goharbor/terraform-provider-harbor), rendered by
`addons/harbor/templates/config.yaml` from `addons/harbor/values.yaml` `config` into ns `harbor`. Addon crossplane
installs the provider on mgmt ([crossplane.md](crossplane.md#crossplane-on-mgmt)); the namespaced `ProviderConfig
harbor` signs in as `admin` with key `provider-credentials` of `harbor-platform` (built from store key `harbor`). Each
object reports drift and Harbor API errors in its own conditions:

```bash
kubectl --context k3d-platform-mgmt -n harbor get managed      # SYNCED / READY per registry, project, replication, robot
```

| Object (kind) | Desired state |
|---|---|
| `Project` | `apps` (builds; scan on push), `apps-ghcr` (replication target), proxy-cache projects `dockerhub`, `ghcr`, `quay`, `k8s`, `openchoreo`, `gcr`; all private, all reuse the system CVE allowlist |
| `Registry` | one endpoint per upstream; `ghcr.io` anonymous by default, or with the token in `secrets.ghcrKey` (e.g. `platform-ghcr`) and user `secrets.ghcrUsername`, needed for private packages and replication |
| `Replication` | `ghcr-koorikla`: pull `koorikla/**` from GHCR into `apps-ghcr` every 6h (disabled without GHCR credentials) |
| `Account` (robot) | `robot$builder` (push/pull `apps`, pull the rest), `robot$nodes` (pull all); secret from the store (`secretSecretRef` to `harbor-platform`), never generated by Harbor |
| `Security` | system CVE allowlist: rendered only when `config.cveAllowlist` is non-empty (a fresh Harbor starts empty) |

Projects and registries carry `managementPolicies` without `Delete`: removing one from values (or deleting the object)
leaves it in Harbor with its images; delete it in the Harbor UI if intended. Replication rules and robots are deleted
with their entry. Day-2 steps (add a proxy cache, a robot, rotate a secret):
[runbooks/harbor.md](runbooks/harbor.md).

Content trust (`enable_content_trust_cosign` on `apps`) is **off** until it is confirmed that Harbor 2.15 counts cosign
v3 Sigstore-bundle referrers as signatures; enabling it blocks every pull without one
([#39](https://github.com/Sparky-stack/platform/issues/39)). Every chart secret (core, jobservice, registry, CSRF,
secretKey, htpasswd, DB password, admin password) comes from key `harbor`: the chart's own generated values would
re-roll on every Argo CD render (`helm template` has no `lookup`).

### Node pulls: mirrors with fallback

`charts/cluster` renders `fleet/<name>-registries` (ESO) with `registries.yaml`:

```yaml
mirrors:
  docker.io:
    endpoint: ["https://harbor.openchoreo.localhost:9443"]
    rewrite: { "^(.*)$": "dockerhub/$1" }     # same for ghcr.io, quay.io, registry.k8s.io, cr.openchoreo.dev, gcr.io
configs:
  ghcr.io: { auth: … }                         # platform-ghcr (fallback path)
  harbor.openchoreo.localhost:9443:
    auth: { username: robot$nodes, password: … }
    tls: { ca_file: /etc/rancher/k3s/registry-ca.crt }
```

containerd tries Harbor first and falls back to upstream, so a Harbor outage slows pulls instead of breaking them.
Bootstrap data is rendered once per Machine: changes reach new machines only, and a change to the ClusterClass patches
rolls every machine of the class ([providers.md](providers.md#template-changes-roll-clusters)). Patch order matters:
`cni-flannel` replaces the control plane's whole `files` list, so it runs before every patch that appends files
(`registries.yaml`, the registry CA).

### Build pulls: BuildKit mirrors

Dockerfile `FROM` images (and `# syntax=` frontends) are pulled by BuildKit inside the `build` step, not by containerd,
so node mirrors do not cover them. Addon openchoreo-workflow-plane renders ConfigMap `buildkitd-config` in
`workflows-<org ns>` from the same `registry.proxyCache` list (`buildkitMirrors`, registry type `harbor` only):

```toml
[registry."docker.io"]
  mirrors = ["harbor.openchoreo.localhost:9443/dockerhub"]   # same for ghcr.io, quay.io, registry.k8s.io, cr.openchoreo.dev, gcr.io
[registry."harbor.openchoreo.localhost:9443"]
  ca = ["/registry-ca/ca.crt"]                               # the run's <run>-registry-ca
```

The `build` step mounts it (optional) as `buildkitd.toml`. A mirror with a path maps `docker.io/library/golang` to
`<host>/dockerhub/library/golang`, so `FROM` lines keep their upstream names and digests (a digest-pinned base resolves
to the same digest through the proxy). The run's registry credentials (`robot$builder`, pull on every proxy-cache
project) authenticate the mirror; BuildKit falls back to upstream like containerd. Cold and warm build timings:
[#38](https://github.com/Sparky-stack/platform/issues/38).

### Images and architectures

Harbor 2.15 publishes linux/amd64 images only (arm64 arrives as separate `-arm64` tags in 2.16, not as a manifest list).
This is a **deliberate, expiring exception** to the multi-arch rule: the 8 Harbor images (`goharbor/harbor-core`,
`harbor-db`, `harbor-jobservice`, `harbor-portal`, `harbor-registryctl`, `registry-photon`, `trivy-adapter-photon`,
`valkey-photon`, tag prefix `v2.15.`) are listed in `hack/image-audit.sh` `ARCH_EXCEPTIONS` with an expiry
(2027-03-31), so `task images:audit` reports them as `EXCEPTION` and stays green. A Harbor bump or the expiry date drops
the exception and the audit fails again; the list goes away with Harbor 2.16
([#27](https://github.com/Sparky-stack/platform/issues/27)). `hack/tests/test_image_audit.sh` pins the list to exactly those
images. On arm64 hosts use `registry.type: external`. Everything else here (BuildKit, toolbox, Argo Workflows,
cluster-agent, toolchains, Python, PostgreSQL) is multi-arch and pinned by digest.

**Digest pinning (every addon, not only the build plane).** Each image an addon renders is
`<registry host>/<path>:<tag>@sha256:<multi-arch index digest>`, set in the addon's `values.yaml` (`tag: <v>@sha256:…`,
or the chart's own `digest` / `sha` field where `tag@digest` would break a label or a semver parse); likewise the CAPD
node image (`charts/cluster` (scope fleet) `docker.kindImage`) and the k3d mgmt node (`bootstrap/k3d-mgmt.yaml`).
`hack/tests/test_image_pins.sh` renders every installation with opt-in addons (`hack/image-audit.sh --list --rendered
--opt-in`) and fails on any image without a registry host or digest, and on a tag@digest leaking into a label. Its
`PIN_EXCEPTIONS` (exact image or glob, commented, failing once unused) holds what a chart cannot render: the
falcosidekick `helm test` pod, falco-talon 0.5.0 and Strimzi's per-Kafka-version broker map (pin brokers per Kafka CR,
[data-services.md](data-services.md#kafka-strimzi)). Resolve a digest with `crane digest <image>:<tag>` (the index
digest of a multi-arch image); a chart bump updates tag and digest together. Images created at runtime from upstream
manifests (k3s system images, CAPI provider controllers, k3d helpers, the CAPD load balancer, the kgateway envoy proxy)
are audited for architectures by `task images:audit` but not digest-pinned.

## Secrets (ClusterSecretStore `platform`)

| Key | Properties | Used by |
|---|---|---|
| `harbor` | `admin-password`, `secret-key` (16), `core-secret`, `csrf-key` (32), `jobservice-secret`, `registry-http-secret`, `registry-password`, `database-password`, `builder-secret`, `nodes-secret` | addon harbor; builds (`builder-secret`); nodes (`nodes-secret`) |
| `cosign-platform` | `cosign.key` (encrypted), `cosign.pub`, `cosign.password` | build signing; admission policies trust `cosign.pub` |
| `promotion-gate-github` | `githubAppID`, `githubAppInstallationID`, `githubAppPrivateKey` | the platform GitHub App: per-run build tokens for one repository ([Git credentials](#git-credentials)), auto-build, promotion gate |
| `platform-ghcr` | `username`, `token` | Harbor GHCR proxy cache + replication; external registry type |
| `github-webhook` | `secret` | auto-build trigger `webhook` only: HMAC secret of the GitHub App webhook (addon argo-events) |

`task secrets` seeds `harbor` (random, policy-conformant), generates `cosign-platform` once with cosign from the toolbox
image (Docker, no host install; password only through the environment, key files removed on any exit), and seeds
`promotion-gate-github` from `GITHUB_GATE_APP_*` ([forking.md](forking.md#3-credentials) (c2)). Builds hold no git
token of their own. Build and promotion-gate runs in `workflows-*` read their keys through
`ClusterSecretStore/workflows` (`ClusterWorkflowPlane default` `secretStoreRef`), whose ServiceAccount `eso-workflows`
has a name-scoped `get` Role in `platform-secrets` for `workflowStore.keys` only (`cosign-platform`, `harbor` or
`registry.external.credentialsKey`, `promotion-gate`, `promotion-gate-github`); `workflows-*` cannot use
`ClusterSecretStore/platform`.

## Resource budget (requests, mgmt)

| Component | CPU | Memory |
|---|---|---|
| Harbor core / jobservice / registry+ctl / portal | 50m / 20m / 30m / 10m | 128Mi / 64Mi / 96Mi / 32Mi |
| Harbor PostgreSQL / Valkey / Trivy | 25m / 10m / 50m | 128Mi / 32Mi / 192Mi |
| Harbor Gateway proxy (kgateway Envoy) | kgateway default | ~55Mi (measured after builds) |
| Argo Workflows controller / cluster-agent | 25m / 10m | 64Mi / 64Mi |
| Auto-build pass (`poll`: one pod a minute, a few seconds) | 10m | 32Mi (limit 96Mi) |
| **Steady state total** | **~240m** | **~0.85 GiB** (budget: 1.5 GiB) |
| Per build (peak, sequential steps) | 500m (BuildKit) | 768Mi BuildKit; checks 512Mi; scans 384Mi |

Storage (local-path): Harbor registry 20Gi (not enforced by local-path), DB 2Gi, Trivy 2Gi, job logs 1Gi, Redis 1Gi;
per run a 5Gi workspace PVC (deleted with the workflow).

## Open work

Before builds run untrusted code on a shared cloud mgmt cluster: dedicated build nodes
([#32](https://github.com/Sparky-stack/platform/issues/32)), per-repository git credentials and branch protection for the
hand-off ([#34](https://github.com/Sparky-stack/platform/issues/34)), per-project Harbor robots
([#35](https://github.com/Sparky-stack/platform/issues/35)). Values not yet confirmed live:
[#40](https://github.com/Sparky-stack/platform/issues/40).
