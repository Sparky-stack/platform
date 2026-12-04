# Crossplane: platform APIs as Configuration packages

Crossplane v2 runs on each workload cluster that opts in (`addons: { crossplane: true }`, addon
[`addons/crossplane`](../addons/crossplane/README.md)); the XR lives next to the app, uses that cluster's workload
identity and needs no cross-cluster Secret delivery (owner decision in #91). Platform APIs (XRD + Composition) ship as
signed **Configuration packages** built from `packages/<name>/`; per-cluster facts reach them through an
**EnvironmentConfig**. PostgreSQL (`packages/postgresql`, [data-services.md](data-services.md#postgresql-as-a-service))
is the first; APIs that are not data services follow the same pattern.
Crossplane also runs on mgmt, for platform-level resources only ([Crossplane on mgmt](#crossplane-on-mgmt)).

Crossplane itself runs nothing but control loops. A claim ends up in one of two places, chosen by the cluster's
EnvironmentConfig: in the cluster, where the Composition renders objects for an operator addon (CloudNativePG, MOCO)
and no provider runs, or outside it, where the cloud providers create managed resources through the cloud APIs (RDS
or Aurora, Cloud SQL, Azure Flexible Server and their subnet group, security group or KMS key). The providers use the
cluster's workload identity; no package composes IAM roles or per-app cloud identities yet.

| Piece | Where | Owns |
|---|---|---|
| Crossplane core, RBAC manager, namespace (PSS `restricted`), PodMonitor | `addons/crossplane` (upstream chart) | the control loop |
| Functions + Providers, pinned `tag@sha256`, `DeploymentRuntimeConfig`s | `addons/crossplane/templates/packages.yaml` | everything that runs as a package pod |
| `Configuration` per API, pinned `tag@sha256`, `skipDependencyResolution: true` | `addons/crossplane/templates/configuration.yaml` | which API version a cluster runs |
| `EnvironmentConfig` per API (cluster facts) | `addons/crossplane/templates/environment-config.yaml` | backend, region, network ids, backup target |
| XRD + Composition(s), examples, render tests | `packages/<name>/` (Crossplane Project) | the API itself, versioned on its own (`<name>-vX.Y.Z`) |
| `ManagedResourceActivationPolicy`, `ClusterProviderConfig`, Kyverno policies | `addons/crossplane` | CRD footprint, workload identity, admission |

## Crossplane on mgmt

The management cluster runs addon crossplane too (`mgmt.addons.crossplane: true` in `installation.yaml`; the local
installation sets it) with `values/role-mgmt.yaml`: Crossplane core plus platform-level providers, and none of the data
APIs (`platformAPIs.enabled: false`: no Configuration packages, EnvironmentConfigs or their policies; apps and their
databases live on workload clusters). Two providers:

| Provider | For | Objects (namespace) |
|---|---|---|
| `provider-upjet-harbor` (crossplane-contrib, `harborProvider.package`, pinned `tag@sha256`) | addon harbor, when `registry.type: harbor` | Harbor projects, proxy-cache registries, replication, robot accounts (`harbor`, [build-plane.md](build-plane.md#declarative-configuration)) |
| `provider-upjet-github` (crossplane-contrib, `githubRepos.package`, pinned `tag@sha256`) | repository governance, when the installation sets `githubRepos.enabled` | `GitHubRepository` XRs and their repository settings, ruleset, collaborators (`crossplane-system`, [github-repos.md](github-repos.md)) |

The GitHub side is the one platform API on mgmt: the XRD and Composition live in the addon
(`files/github-repository/`, applied as is) rather than in a Configuration package, because only mgmt uses them and
every change must be live with the declarations that use it. For its Composition mgmt also runs `function-go-templating`
and `function-auto-ready` (the pins of `packages.functions`). It is turned on per installation, not by the role file:
exactly one mgmt may govern a GitHub account (`installations/local/addons/crossplane/cluster-mgmt.yaml`).

Same rules as on workload clusters: restricted `DeploymentRuntimeConfig`s (`provider-harbor`, `provider-github`,
`restricted` for the Functions), PSS `restricted` on `crossplane-system`, `defaultActivations: []` plus one
`ManagedResourceActivationPolicy` per provider listing exactly the kinds in use (`harborProvider.activate`,
`githubRepos.activate`), a namespaced `ProviderConfig` next to the objects that use it (`harbor` in `harbor`, `github`
in `crossplane-system`, credentials from ESO). Neither provider is ever granted `Delete`. charts/platform fails the
render when `registry.type` is harbor without `mgmt.addons.crossplane`. The objects sync one wave after what they need
with `SkipDryRunOnMissingResource`: on a clean bootstrap Argo CD retries them until the provider is Healthy.
Memory: core ~130-170 MiB, RBAC manager ~20 MiB, the Harbor provider requests 96 MiB, the GitHub provider 128 MiB.

### Provider Secret access on mgmt

Crossplane's RBAC manager binds every provider ServiceAccount to a generated ClusterRole
(`crossplane:provider:<name>-<hash>:system`) that allows all verbs on Secrets in every namespace; Crossplane 2.4 has no
switch to turn that off. On mgmt that would let two community providers read `fleet` (CAPI kubeconfigs, CA material),
`openbao`, `argocd` and `platform-secrets`. Three parts narrow it (`templates/provider-rbac.yaml`):

- A Kyverno `MutatingPolicy` (`crossplane-provider-roles-without-secrets`) removes `secrets` from the system roles of
  `provider-upjet-harbor` and `provider-upjet-github` as the RBAC manager writes them. Events, ConfigMaps and leases (leader
  election) and the managed-resource rules stay. It fails closed: while Kyverno is down the RBAC manager cannot write those
  roles. An existing role is rewritten at the RBAC manager's next sync (default one hour).
- A namespaced Role and RoleBinding per provider: `get` on the single Secret its ProviderConfig names, nothing else.
- Both providers run with `ENABLE_SECRET_CACHE=false`: they read that Secret with a GET instead of a cluster-wide
  list/watch informer (the default, which needs list and watch on all Secrets). Their ServiceAccounts are named
  (`provider-harbor`, `provider-github`) so the RoleBindings do not depend on the revision hash.

| Provider | Remaining Secret access | Why |
|---|---|---|
| `provider-upjet-harbor` | `get` Secret `harbor-platform` in `harbor` (`harborProvider.credentials`) | ProviderConfig `harbor` credential, robot account secrets (`secretSecretRef`) and the GHCR proxy-cache token, all keys of that Secret |
| `provider-upjet-github` | `get` Secret `github-repo-admin` in `crossplane-system` | ProviderConfig `github` credential (the repo-admin App key); no managed resource writes a connection Secret |

The data-API providers on workload clusters keep the generated role: AWS needs no Secret (workload identity), but GCP and
Azure read the generated password Secret `<name>-app` in each tenant namespace, which cannot be named in advance
(follow-up: [#436](https://github.com/Sparky-stack/platform/issues/436)). Crossplane core itself has Secret access by design.
Offline proof: `helm unittest addons/crossplane` (Roles, runtime config, policy) and `hack/tests/test_kyverno_policies.sh`
(the policy turns the real system roles into roles without `secrets`).

## Cluster facts: EnvironmentConfig

A package is one immutable artifact for every cluster, so nothing cluster-specific lives in it. The addon renders
`EnvironmentConfig platform-<api>` from values (`installations/<inst>/addons/crossplane/{values,cluster-<name>}.yaml`);
a missing required fact fails the Helm render, not the cluster (`templates/validate.yaml`; types, enums and package pins in
`values.schema.json`). The Composition's first step,
`function-environment-configs`, loads it by name (required) into the pipeline context; `function-go-templating` reads
it as `$facts` (`index .context "apiextensions.crossplane.io/environment"`). Developers never see or set facts.

PostgreSQL facts (`postgresql.*` values -> `EnvironmentConfig platform-postgresql`): `backend` (from
`postgresql.backendByProvider[cluster.provider]` or `postgresql.backend`), `cluster`, `environment`, and per backend
`postgresql.aws` (`vpcId`, two or more private `subnetIds`, `nodeSecurityGroupId`), `postgresql.gcp` (`project`,
`privateNetwork` with private services access, optional `allocatedIpRange`), `postgresql.azure` (`tenantID`,
`resourceGroupName`, `delegatedSubnetId`, `privateDnsZoneId`), `postgresql.cnpg` (image catalog, PodMonitor, backup
object store). Example: `installations/aws-example/addons/crossplane/values.yaml`. Identity values
(`postgresql.<cloud>.identity`) configure the provider ServiceAccounts, not the EnvironmentConfig.

## One Composition per API, templates laid out like a Helm chart

The XRD's `defaultCompositionRef` names one Composition, the same on every cluster: `environment`
(function-environment-configs) -> `compose-<api>` -> `ready` (function-auto-ready). `compose-<api>` is the Project's
embedded function (`crossplane function generate compose-<api> --language go-templating`): function-go-templating with
the templates of `functions/compose-<api>/` baked into its image. One file per composed object, file names say what
they render (the same convention in every package):

```text
packages/postgresql/functions/compose-postgresql/
  00-prelude.yaml.gotmpl            # facts, backend check (unknown = fatal result), XR spec defaults, derived values
  1x-<object>.yaml.gotmpl           # objects every backend composes (none in postgresql; e.g. mysql's connection Secret)
  90-xr-status.yaml.gotmpl          # the XR status (an object with the XR's apiVersion/kind)
  <backend>-<object>.yaml.gotmpl    # cnpg-cluster, aws-rds-kms-key, gcp-cloudsql-connection-secret, ...
```

The files render in name order as ONE template, so the prelude's variables reach every file; it runs on every
backend, so it never `fail`s outside the backend check. An object file starts with its guard
(`{{- if eq $backend "cnpg" }}`) and sets `gotemplating.fn.crossplane.io/composition-resource-name`; only
`$facts.backend`'s files render, so a cluster needs only that backend's providers. Add an object: add
`<backend>-<object>.yaml.gotmpl`, then run the render tests (below). Every file in the directory is a template: no
README or other files there.

The Composition references the function as `sparky-stack-platform-postgresqlcompose-postgresql`, the name Crossplane derives
from its package `ghcr.io/sparky-stack/platform/postgresql_compose-postgresql` (`crossplane project build --repository`
decides it); addons/crossplane installs the Function under that name. Upstream Functions keep the names the addon
installs them under (`function-environment-configs`, `function-auto-ready`), not the resolver's
`crossplane-contrib-function-*`: the cluster skips dependency resolution. CLI 2.4.1 builds go-templating functions `FROM
function-go-templating:v0.12.0` (not configurable) for amd64 + arm64.

## Dependencies stay pinned by the addon

The Configuration is installed with `skipDependencyResolution: true`. The resolver would install Functions and
Providers by semver tag with Crossplane's default runtime, which lacks the seccomp profile and capability drop that
PSS `restricted` requires in `crossplane-system`, and floating tags break digest pinning. So the addon declares each
Function and each Provider family member itself, pinned by multi-arch index digest, under DeploymentRuntimeConfig
`restricted` / `provider-<cloud>` (seccomp `RuntimeDefault`, drop `ALL`, non-root, read-only root filesystem). The
package's `crossplane-project.yaml` lists the same dependencies (schemas for validation, version floors); keep the
floors and the addon pins in step. VERIFY: whether a Crossplane 2.4 `ImageConfig` can attach a runtime config to
resolver-installed packages (then resolution could be turned on; follow-up issue, not done).

A `ManagedResourceActivationPolicy` activates only the managed resources the Composition composes
(`provider.defaultActivations` is empty), so each provider installs a handful of CRDs. Footprint (requests): core 50m /
128Mi, RBAC manager 10m / 64Mi, each Function 10m / 64Mi, each provider 50m / 256Mi.

## Build, sign, verify, promote

- `packages/<name>/` is a Crossplane Project. `.github/workflows/package-<name>.yaml` calls
  `app-crossplane-configuration.yaml` with `package_root: packages/<name>`: PRs run `crossplane resource validate`
  and `crossplane composition render` of every example against `tests/render/expected/`; `main` and `<name>-v*`
  tags run `crossplane project build` + `crossplane project push` to `ghcr.io/sparky-stack/platform/<name>` (tags: short
  SHA, `main`, `vX.Y.Z` from the component tag) plus its embedded function `<name>_compose-<name>` (same tags), then
  cosign keyless signing and SLSA provenance of both. release-please
  versions each package as its own component (`release-please-config.json`).
- Signature verification: OFF for now ([#247](https://github.com/Sparky-stack/platform/issues/247)). Crossplane 2.4's
  alpha cosign verifier only finds legacy `.sig` tags; cosign v3 signs with Sigstore bundles attached as OCI
  referrers, so every package failed with "no signatures found". Packages are still keyless-signed with SLSA
  provenance in CI. The ready-made config stays: `packages.signatureVerification.enabled: true` renders `ImageConfig
  platform-packages` (cosign keyless, issuer GitHub Actions, subject = the reusable workflow
  `app-crossplane-configuration.yaml` at `refs/heads/main` or a `postgresql-v*` tag) for every package under
  `ghcr.io/koorikla/platform/`; it also needs `--enable-signature-verification` in `crossplane.args`. The subject alone does not pin the calling repository (any repo can call a public reusable
  workflow); the push target `ghcr.io/koorikla/platform/*` is writable only by this repo, which closes that gap.
- Promotion: bump `packages.configuration` and its embedded Function `packages.functions.koorikla-platform-postgresqlcompose-postgresql`
  (same release tag `vX.Y.Z`, both `vX.Y.Z@sha256`, never `main`: the schema and the render test reject it; one Renovate group) in `addons/crossplane/values.yaml`; per-environment pins in
  `installations/<inst>/addons/crossplane/env-<env>.yaml` gate dev -> prod (the Argo CD gate is #57). Renovate proposes
  digest bumps (`renovate.json`, ghcr.io/koorikla/platform packages).

## Inner loop (Crossplane CLI 2.4 Project tooling, beta)

The CLI is pinned in `mise.toml`: `mise exec -- crossplane ...` inside the repository; outside it (a scratch
directory) `mise exec crossplane@2.4.1 -- crossplane ...`. Every API package (`packages/*`) and every repository from
the [`crossplane-api` golden path](project-templates.md) has this layout. `_output/`, `schemas/`, `.cache/` are
gitignored. The sequence below was run end to end with CLI v2.4.1 (VERIFY on CLI upgrades: the commands are beta):

```bash
crossplane project init widget --registry ghcr.io/koorikla   # crossplane-project.yaml, apis/ examples/ functions/ operations/ tests/
cd widget
$EDITOR examples/widget/example.yaml                          # a sample XR: apiVersion platform.example.io/v1alpha1, kind Widget, spec
crossplane xrd generate examples/widget/example.yaml --path widget/definition.yaml   # -> apis/widget/definition.yaml (paths are under apis/)
crossplane composition generate apis/widget/definition.yaml --path widget/composition.yaml   # + function-auto-ready dependency
crossplane function generate compose-widget apis/widget/composition.yaml   # functions/compose-widget/*.gotmpl, appended as a pipeline step
crossplane dependency add 'xpkg.crossplane.io/crossplane-contrib/function-auto-ready:>=v0.7.3'   # a real floor instead of >=v0.0.0
$EDITOR functions/compose-widget/01-compose.yaml.gotmpl       # one file per composed resource ({{ setResourceNameAnnotation "x" }})
crossplane composition render examples/widget/example.yaml apis/widget/composition.yaml   # builds the embedded function, ~20 s
crossplane project build                                      # _output/widget.xpkg: Configuration + function (amd64, arm64)
crossplane project push --tag v0.1.0                          # <repository>:v0.1.0 + <repository>_compose-widget
crossplane project run                                        # optional: local KIND dev control plane (project stop)
```

What to know:

- The embedded function's name is derived from `spec.repository` (host dropped, `/` -> `-`) + the function directory:
  `ghcr.io/sparky-stack/platform/mysql` + `compose-mysql` = `sparky-stack-platform-mysqlcompose-mysql`. Build and push with
  the same repository, else the Composition's `functionRef` no longer matches.
- Render in project mode passes no functions file (a functions file disables embedded functions). The package render
  tests pin their Functions instead: `PACKAGE_ROOT=packages/<name> bash ci/scripts/crossplane/validate-render.sh`
  (what CI runs; `UPDATE_EXPECTED=true` rewrites `tests/render/expected/`) and, from the repo root,
  `XP_RENDER_OUT=/tmp/r bash hack/tests/test_crossplane_render.sh` (every PostgreSQL backend). Both build the embedded
  function from the working tree; for a template refactor, render before and after and `diff -r`.
- `project run` resolves dependencies and has no EnvironmentConfig: apply `tests/render/environment/<backend>.yaml`
  before an example (VERIFY: not exercised in CI). The platform's k3d stack (`task up`) is the integration loop: it
  installs the published, digest-pinned package through `addons/crossplane`, never the working tree.
- CI (`.github/workflows/package-<name>.yaml` -> `app-crossplane-configuration.yaml`) runs the same `crossplane
  project build|push`, then signs and attests both packages. `hack/tests/test_crossplane_packages.sh` checks the layout
  and CI wiring of every package; it also builds each one when a package or its build changed (`task test:changed`
  and scoped PR CI), in the nightly portability run (`TEST_FULL=1`), or with `XP_PACKAGE_BUILD=1`.

## APIs and their status

Field-by-field reference of every XRD (generated): [reference/crossplane-apis.md](reference/crossplane-apis.md).

| API | Package | Local backend (operator) | Cloud backends | Status |
|---|---|---|---|---|
| PostgreSQL | [`packages/postgresql`](../packages/postgresql/README.md) | CloudNativePG | RDS / Aurora, Cloud SQL, Azure Flexible | tested locally |
| MySQL | [`packages/mysql`](../packages/mysql/README.md) | MOCO (Vitess evaluated: too heavy per app) | RDS, Cloud SQL, Azure Flexible (layout) | moco installed with addon moco (#256); cloud layout |
| Valkey | [`packages/valkey`](../packages/valkey/README.md) | valkey-io/valkey-operator | ElastiCache, Memorystore, Azure Cache for Redis | layout |
| Bucket | [`packages/bucket`](../packages/bucket/README.md) | RustFS operator | S3, GCS, Azure Blob | layout |
| KafkaTopic | [`packages/kafka-topic`](../packages/kafka-topic/README.md) | Strimzi | Event Hubs (MSK, Managed Kafka: no upjet kind yet) | layout |

*layout*: package, render tests and an OpenChoreo `ClusterResourceType` (kept in `packages/<api>/openchoreo/`, not
deployed) exist; no cluster installs it. Every package composes through a Crossplane Project **embedded function**
(`functions/compose-<api>/`, one go-template per composed object, `crossplane function generate`). **Object storage and COSI:** the Kubernetes Container Object Storage
Interface (SIG Storage, `BucketClaim` / `BucketAccess`) is the future standard for bucket provisioning but is still
alpha with few drivers (none for RustFS); Crossplane gives one API across RustFS and the three clouds today.

## Adding a new API

1. Scaffold with the [inner loop](#inner-loop-crossplane-cli-24-project-tooling-beta) under `packages/<name>/` (or a
   separate repository from the `crossplane-api` golden path), write `apis/<api>/definition.yaml` (namespaced XRD,
   `apiextensions.crossplane.io/v2`, no claims) and one Composition, add the Functions / Providers with
   `crossplane dependency add`, examples and `tests/render/` (functions pinned like the addon, an EnvironmentConfig per
   backend under `extra-resources/<example>`, `observed/`, `expected/`).
2. Copy `.github/workflows/package-postgresql.yaml`, add the release-please component, merge; record the pushed
   digest (`crane digest ghcr.io/sparky-stack/platform/<name>:<sha>`).
3. In `addons/crossplane`: the Configuration and EnvironmentConfig (required facts in `templates/validate.yaml`, new keys in `values.schema.json`), the new Functions /
   Providers pinned by digest, MRAP entries, aggregated RBAC for composed plain kinds, Kyverno rules that keep tenants on
   the XR. Tests: `hack/tests/test_crossplane_render.sh`, `addons/crossplane/tests`.
4. A developer-facing page for the API (like [data-services.md](data-services.md#postgresql-as-a-service)) and, for
   OpenChoreo, a `ClusterResourceType`. Every schema field gets a `description`; `task docs:reference` regenerates the
   field reference ([reference/crossplane-apis.md](reference/crossplane-apis.md)).

## Tests (offline)

`hack/tests/test_crossplane_render.sh`: the ApplicationSet render for dev1 has no XRD / Composition, one Configuration
pinned by digest with `skipDependencyResolution`, `EnvironmentConfig platform-postgresql` with backend `cnpg` and the
Functions (the embedded `koorikla-platform-postgresqlcompose-postgresql` included); every backend's addon render passes kubeconform and pins every package; a missing fact fails the
render. `crossplane render` (needs a Linux Docker engine, skipped otherwise) of `packages/postgresql`'s Composition with
each backend's EnvironmentConfig checks composed resources (kubeconform), HA / backup / deletion / Aurora mapping, the
identical Secret shape, no password in composed objects, and that an unknown backend is fatal. Renders share one Docker
network and one container per Function per run; at most `XP_RENDER_JOBS` (default 4) at once. Chart:
`addons/crossplane/tests`; admission: `hack/tests/test_kyverno_policies.sh`.

## Upgrading from the Helm-templated API

Before the package, the XRD and the Composition `postgresql-<backend>` were addon templates. The XRD name, group,
version and schema are unchanged; the Composition is now `postgresql`. In one Argo CD sync the chart stops rendering
the XRD and old Composition and installs the Configuration (wave 1), whose package manager takes over the XRD (VERIFY:
adoption of an identical existing XRD). Existing XRs keep `spec.crossplane.compositionRef.name: postgresql-<backend>`;
repoint each once (nothing is in production yet, #107):

```bash
kubectl get postgresql.platform.koorikla.io -A -o name | while read -r xr; do
  kubectl patch "$xr" --type merge -p '{"spec":{"crossplane":{"compositionRef":{"name":"postgresql"}}}}'; done
```

If Crossplane refuses to adopt the XRD, delete only the Helm-owned XRD object with `--cascade=orphan` so no XR or
composed resource is deleted. Never delete the XRD with cascade on a cluster that has XRs.
