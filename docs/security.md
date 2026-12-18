# Security Posture

The security controls wired into the repository and its CI. This is a
**state document**: controls shipped in Phase 0.0 exist and run in CI; reality
is reported as it is. From Phase 1 the checkov **baseline** gates new IaC
findings and the cluster smoke is a required PR check (`Smoke` on `main`,
branch protection) — see
[ci-cd.md](ci-cd.md)). For secret handling see [secrets.md](secrets.md); for
the CI workflow map see [ci-cd.md](ci-cd.md).

## CI security controls

| Control | Workflow | Behavior today |
| --- | --- | --- |
| gitleaks | security.yml (via shared template) | Secrets/password scan on push and PR; blocks on findings |
| checkov (static IaC) | security.yml (via shared template) | IaC misconfiguration scan of YAML manifests |
| osv-scanner (SCA) | security.yml (via shared template) | Open-source dependency vulnerability scan on push + PR; honours `.github/osv-scanner.toml` ignores |
| checkov baseline | security.yml (via shared template) | `.github/checkov-baseline.json` gates **new** findings since Phase 1 — the pod on `bootstrap/local-git-server.yaml` (local-only tooling) and the zero-request `floci-buckets` Job (bootstrap-only scheduling) are documented; anything else fails the PR as it would without the baseline |
| CodeQL | codeql.yml (shared template) | Static analysis on push + PR + weekly schedule |
| Pin guards | security.yml (local job) | Fails any chart reference or image tag that is `latest` or floating. Trees: `infrastructure`/`charts`/`argocd` **and `bootstrap`** — the smoke framework carries script-inline manifests and the image-pin SSOT (`bootstrap/versions.sh`), so the guards also reject a floating tag on a non-comment shell line there |
| Release tag signing | release.yml (shared template) | Every release tag is re-signed with the dedicated **release-bot** GPG key (private key in repo secret `RELEASE_GPG_PRIVATE_KEY`) |

`security.yml` runs gitleaks, osv-scanner and checkov through the org shared
`shared-security-scan.yml` (SHA-pinned; the checkov baseline, framework and
hash-pinned requirements use the template defaults) and keeps only the pin
guards as a local job. The wrapper workflows delegate to
[sca-templates/CI-CD-Templates](https://github.com/sca-templates/CI-CD-Templates)
— see [ci-cd.md](ci-cd.md) for the map. A gitleaks finding still fails the PR;
the shared template uploads the SARIF only on non-PR events, so PR runs block
on findings but skip the code-scanning alert (same-repo PRs included).

Deploy-time security (no pages by design in the radar, manual prod sync) is
covered in [observability-radar.md](observability-radar.md) and
[workflow.md](workflow.md). Service dev/qa deploys run outside this repo: the
service's `promote` workflow talks to the ArgoCD API with a **scoped token**
(`ARGOCD_SERVER` / `ARGOCD_TOKEN`, RBAC restricted to `sync`/`get` on the
service's own `<service>-dev` and `<service>-qa` applications) — no kubeconfig
or cluster credential is ever stored in CI, and no pipeline can touch other
services or prod.

## Release signing

Release tags are signed by a dedicated, single-purpose release-bot key —
fingerprint `E272B06540C49A7EF2AA22A22D7114035EB46A21`, public trust anchor in
`.github/release-bot-gpg.pub`. The private key lives only in the
`RELEASE_GPG_PRIVATE_KEY` repo secret and a lockbox backup; it is imported (by
SHA-pinned `crazy-max/ghaction-import-gpg`) only inside the `sign-tag` job of
the shared `shared-release-flow.yml` (invoked by `release.yml`). Verification
and rotation policy in
[versioning.md](versioning.md).

## Python dependency pinning

All CI Python dependencies are hash-pinned. Each install uses
`pip install --require-hashes -r <lockfile>` so every transitive dependency is
verified against a SHA-256 digest (checkov is the one install that also needs
`--no-deps`, for the reason in the override section below):

| Tool | Lockfile | Source |
| --- | --- | --- |
| checkov (IaC) | `.github/requirements.txt` | compiled with `uv pip compile --generate-hashes` |
| yamllint | `.github/requirements-yamllint.txt` | compiled with `uv pip compile --generate-hashes` |

Lockfiles are generated, not hand-edited. To regenerate after a tool bump:

```bash
printf 'checkov==<version>\n' | uv pip compile --generate-hashes --python-version 3.11.5 -o .github/requirements.txt -
printf 'yamllint==<version>\n' | uv pip compile --generate-hashes --python-version 3.11 -o .github/requirements-yamllint.txt -
```

Always pass `--exclude-newer <ISO-8601 cutoff>`: a lockfile is a snapshot of one
day, and without a cutoff uv also lifts every unrelated package in the closure
to its newest release, burying the intended bump in a thousand-line diff.

### The uv overrides (checkov)

Two `.github/*-override.txt` files constrain the checkov closure so the lockfile
carries a fix rather than the manifest carrying a waiver. They are consumed
together (both `--overrides` flags on every compile), and neither is a plain
requirements file:

| Override | Why |
| --- | --- |
| `.github/asteval-override.txt` | `checkov==3.3.16` hard-pins `asteval==1.0.6` in every 3.3.x release (3.3.16 through 3.3.19, the latest), and two advisories reach us only through that pin (`>=1.0.9` fixes them). The closure is unsatisfiable as resolved, so the fixed version is forced. |
| `.github/beartype-override.txt` | `beartype==0.22.9` (transitive: `checkov → spdx-tools → beartype`) does `from typing import no_type_check_decorator`, a symbol CPython removed in 3.15, so the IaC gate dies at import on a runner whose `python-version: "3.x"` resolves to 3.15. `beartype==0.23.1` drops the import; `spdx-tools` places no upper bound on beartype. |

- `.github/requirements.txt` — compiled against both, so `asteval==1.0.10` and
  `beartype==0.23.1` are hash-pinned and reviewed like every other entry;
- `.github/workflows/security.yml` — installs the set with
  `--no-deps --require-hashes`.

```bash
printf 'checkov==3.3.16\n' | uv pip compile --generate-hashes --python-version 3.11.5 \
  --exclude-newer 2026-11-05T00:00:00Z \
  --overrides .github/asteval-override.txt \
  --overrides .github/beartype-override.txt \
  --upgrade-package soupsieve -o .github/requirements.txt -
```

Compiling **in place** (so the existing output file supplies version
preferences) with `--upgrade-package <pkg>` — or forcing a version via
`--overrides` — keeps a bump to a single entry. A fresh output file, or a global
`--upgrade`, re-resolves the whole closure to "latest" and drags ~20 unrelated
packages with it. The cutoff must be late enough to admit every forced/fixed
version, or uv cannot see it at all — it is raised only when one postdates the
current cutoff
(beartype 0.23.1 and later certifi 2026.10.19 moved it to
`2026-10-21T00:00:00Z`; soupsieve 4.0.1 moved it to `2026-11-05T00:00:00Z`).

The cutoff is also what makes a fix installable, and `--upgrade-package` is
required either way: `uv pip compile` treats the versions already in the output
file as *preferences*, so a re-compile never revisits them. Without the flag the
lockfile recompiles unchanged and the advisory stays — nothing constrains the
package, it is simply never re-resolved. What differs is whether the cutoff
moves:

- **The fixed version predates the current cutoff** — the cutoff already admits
  it, so only the package is named. `gitpython` is the case in point:
  `3.1.62` shipped 2026-09-07, well inside the cutoff, but `3.1.61` had
  been pinned before it and survived as a preference. Three-line diff, header
  untouched.
- **The fixed version postdates the current cutoff** — the cutoff has to move to
  the day of the fix release, or the version does not exist as far as the
  resolver is concerned. `urllib3==2.8.0` shipped 2026-09-15, after the
  `2026-09-02` cutoff, so that bump moved it to `2026-09-16T00:00:00Z`; later,
  `multidict==6.9.1` shipped 2026-09-21, after that cutoff, so the bump moved it
  again to `2026-09-22T00:00:00Z`. Either way a two-hunk diff: the cutoff in the
  header plus the single package entry.
- **The fixed version also raises the Python floor** — `soupsieve==4.0.1`
  (GHSA-mmhr-3c5m-f64f) shipped 2026-11-04 and requires Python `>=3.11.5`, so
  the lockfile was recompiled with `--python-version 3.11.5
  --exclude-newer 2026-11-05T00:00:00Z --upgrade-package soupsieve`. Because the
  recompile targets the existing output file, the other pins stay preferences
  and the diff remains the single `soupsieve` entry.

```bash
printf 'checkov==3.3.16\n' | uv pip compile --generate-hashes --python-version 3.11.5 \
  --exclude-newer 2026-11-05T00:00:00Z \
  --overrides .github/asteval-override.txt \
  --overrides .github/beartype-override.txt \
  --upgrade-package <pkg> -o .github/requirements.txt -
```

Read the release date of the fixed version against the cutoff in the header
before recompiling: it decides the `--exclude-newer` value. Both mistakes are
cheap to make and only the missing `--upgrade-package` fails silently, as a
lockfile that diffs to nothing.

### The Python-version drift (root cause, owed upstream)

The lockfile is compiled `--python-version 3.11.5`, but the shared security
template (`.github/workflows/security.yml` → `CI-CD-Templates`'s
`shared-security-scan.yml`) installs it under `python-version: "3.x"`, which
tracks whichever interpreter the runner image advertises — 3.15.0 on the runs
that failed. The two do not have to agree, so a dependency that imports a symbol
CPython later removed (beartype's `no_type_check_decorator` on 3.15) breaks the
gate with no change on our side, intermittently, as the toolcache drifts. The
beartype override patches the one such symbol reachable today; the durable fix
is to pin `python-version` in the shared template to match the lockfile (3.11.5). Until
that lands, treat any `ImportError` in the checkov job as this drift before
suspecting the lockfile.

`--no-deps` is a requirement of the override, not a shortcut. pip re-checks the
install against the *declared metadata* of every distribution, and checkov's own
`asteval==1.0.6` pin conflicts with the overridden version, so a resolving
install fails with `ResolutionImpossible`. Skipping re-resolution makes the
reviewed lockfile the truth: every distribution is hash-verified, the closure
was hand-picked and diffed in review, and only checkov's declared metadata goes
unchecked at install time — a build-time tool that scans manifests, not a
runtime component. Regenerate with `uv`, never `pip-compile`, so the override
applies and the closure stays minimal.

There is deliberately **no `pip` Dependabot watch** on `/.github`. Dependabot's
pip updater cannot read a uv override or honour `--exclude-newer`: it treats the
`.github/*-override.txt` files as requirements (the `==` is a valid pin) and
rewrites the versions this repository forces into the toolchain, then re-resolves
the whole closure to "latest". That lands versions which violate checkov's own
declared constraints — `networkx<2.7`, `packaging<24.0`, `cachetools<6.0.0`,
`cyclonedx-python-lib<8.0.0`, `aiodns<4.0.0`, `boto3==1.35.49` — so the lockfile
stops describing an installable set and the IaC gate fails. Bumps are applied by
hand with the commands above and reviewed as the ~6-line diff they are. Each
override retires on its own trigger: drop `.github/asteval-override.txt` when
checkov adopts `asteval>=1.0.9` (then `--no-deps` and the two `IgnoredVulns`
entries go too), and `.github/beartype-override.txt` once the shared template
pins `python-version` or checkov adopts a `beartype` floor `>=0.23.1`.

### Ignored OSV advisories (via osv-scanner.toml)

The shared security scan flags OSV advisories in the checkov dependency chain
that are **inherent to checkov and have no fix in their resolution**, so they
are explicitly ignored through `.github/osv-scanner.toml` (the standard ignore
mechanism, honoured by `osv-scanner`) placed next to the
`.github/requirements.txt` manifest that carries them:

| OSV | Package | Advisory | Mechanism |
| --- | --- | --- | --- |
| PYSEC-2026-1325 | ecdsa | Minerva P-256 timing attack | ignored — no upstream fix (out of scope) |
| PYSEC-2026-4403 | orjson | Hash collision in `loads()` | ignored — no fixed release (latest 3.13.0 affected) |
| PYSEC-2026-4404 | orjson | Heap overflow in `dumps()` | ignored — no fixed release (latest 3.13.0 affected) |
| PYSEC-2026-4405 | orjson | Use-after-free in `loads()` | ignored — no fixed release (latest 3.13.0 affected) |
| PYSEC-2026-4406 | orjson | Heap overflow in `dumps()` | ignored — no fixed release (latest 3.13.0 affected) |

Rationale for `ecdsa`: `checkov==3.3.16` (current) declares
`ecdsa<1.0.0,>=0.19.0`, which resolves to `ecdsa==0.19.2` (latest), and that
release still carries the Minerva advisory — upstream explicitly considers
side-channel attacks out of scope and publishes no fix. `ecdsa` is a build-time
CI dependency, not a runtime component of the platform, and its vulnerable
surface is not reachable from `checkov`'s IaC-scanning usage.

Rationale for `orjson`: `checkov==3.3.16` pulls `orjson==3.12.0`; PyPI's latest
release (`3.13.0`) is still inside every affected range and OSV lists no fixed
release. `orjson` is a build-time CI dependency used to parse IaC manifests,
not untrusted runtime input of the platform. All four entries are re-evaluated
when upstream publishes a fix.

The two `asteval` advisories (GHSA-89v8-rhwq-hf77, GHSA-9w56-46f6-3qhx) are
**no longer ignored**. `checkov==3.3.16` hard-pins `asteval==1.0.6`, from which
they are reachable, but the lockfile override above forces `asteval==1.0.10`
past that pin, so the vulnerable version is not in the closure at all. Accepted
risk was the fallback while no fix was installable; the fix is installable, so
the entries are gone rather than re-justified.

## Repository rules that enforce the posture

- **Pinning enforcement**: images and charts are official upstream releases
  pinned by version — never `latest`, never floating tags (repo rule, CI
  guard, and ADR). The previous attempt drifted because this was not enforced.
- **Secrets never in git**: `.env`, `.secrets/`, kubeconfigs, unseal keys and
  tokens are gitignored; Vault is the SSOT (see [secrets.md](secrets.md)).
  The CI release secrets (`APP_ID`, `APP_PRIVATE_KEY`,
  `RELEASE_GPG_PRIVATE_KEY`) live only as encrypted GitHub Actions secrets,
  never in the repository (storage model in [secrets.md](secrets.md)).
  Any committed key or token fails the gitleaks gate. `.gitleaks.toml` only
  allowlists the historical Linkerd trust anchor and ExternalSecret
  `remoteRef.key` Vault path names; both allowlists are path- and line-scoped.
- **No commit-time credentials**: Vault design is described in the docs but
  never filled; placeholders are `{{GIT_REPO_URL}}`-style and substituted at
  bootstrap.
- **Sign-offs**: prod sync is manual with a human go/no-go in the deploy
  window; nothing is deployed by hand after bootstrap.

## PostgreSQL break-glass access

The break-glass `Role` in `data` is declared in `breakglass-rbac-<env>.yaml`: it grants only `get` on `pods` and `create` on `pods/exec`, with `resourceNames` limited to `postgres-app-1` / `zitadel-db-1` in `local`/`dev` and `-1`/`-2`/`-3` in `qa`/`prod`, at wave 0 with SSA merge and no `secrets` rule in any binding. Its `RoleBinding` maps the conventional group `sca-db-breakglass` until the real SSO group is known, so no external identity is granted by default; replace that subject before enabling break-glass in `dev`/`qa`/`prod`. The `db-access=true` label belongs to client namespaces and is unrelated to this RBAC: it only opens the CNPG `NetworkPolicy` on port 5432.

- Request break-glass access with a ticket naming the cluster, the pod and the reason; a second person approves before the session starts and the approval is recorded in the ticket.
- Use `kubectl -n data exec -it <pod> -- psql ...` for the shortest window that completes the task, capture the session output, and hand back access when it ends.
- Rotate any credential exposed during the session through Vault, the secrets SSOT; never write a token or dump into git or `.secrets/`.

Second-person approval is a human procedure, not something RBAC can enforce: the Role narrows which pods an SSO group member can exec into, but it cannot require a different human to approve the request.

Static audit of the repository manifests found no `Role` or `RoleBinding` granting `pods/exec` or `secrets` in `data`; the only `ClusterRoleBinding` in git is the CNI kube-proxy one, and chart-generated cluster RBAC (Vault, ESO and the operators) is provisioned outside this repository. The live audit on the local emulated EKS cluster (`kubectl get rolebindings,clusterrolebindings -A -o wide`, 2026-11-25) found only the CNPG service-account bindings in `data` and no human group with `pods/exec` or `secrets`; `cluster-admin` is bound to `system:masters` and the Velero server holds a chart-generated `cluster-admin` binding, so namespace RBAC cannot constrain either. If you are `cluster-admin`, namespace RBAC does not constrain you at all: the break-glass Role limits scoped operators, not administrators, and that is declared here instead of simulated. The new binding must be audited again after merge in `dev`/`qa`.

### CNPG NetworkPolicy test matrix

- Use the pinned `ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie` image already present on the node as the netshoot-equivalent client: `kubectl run netshoot-pg -n <namespace> --image=ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie --restart=Never --command -- sleep 3600`.
- From an unlabelled namespace, `psql` to `postgres-app-rw.data.svc.cluster.local:5432` must time out; from a namespace labelled `db-access=true`, the same connection with `sslmode=verify-full` and the CA from `<cluster>-ca` must succeed. `bootstrap/smoke-postgres-app.sh` now performs both probes for each cluster.
- The same smoke asserts every instance pod has `status.qosClass=Guaranteed`, the image has no `-system-` suffix, `pgaudit` is installed, and `app_migrator`, `app_ro`, `app_rw` and `vault_admin` exist with neither `rolsuper` nor `rolbypassrls`.
- From `data`, the pooler selectors must allow `5432` to both clusters; from `cloudnative-pg` port `8000` and from `observability` port `9187` must answer, while other ports are dropped.
- Egress from CNPG pods must allow DNS, `443` to the API/S3 endpoint, peer `5432`, and nothing else; `local` also allows `172.16.0.0/12:6443` because Calico enforces egress after kube-proxy DNAT to the k3s API endpoint, while `dev`/`qa`/`prod` keep the API on `443`; re-run `make smoke COMPONENT=postgres-app`, `make smoke COMPONENT=redis` and `make smoke COMPONENT=nats` after applying the policies.

## Baseline re-evaluation (Phase 18)

The checkov baseline (`.github/checkov-baseline.json`) gates new findings from
Phase 1: entries are documented, intentional manifests whose findings are
accepted and recorded (currently the local git-server Pod and the zero-request
`floci-buckets` Job). The baseline is **re-evaluated** post Phase 18 from a
green platform and its entries annotated with owners. Until then the only way a
new entry appears is a reviewed PR that regenerates the baseline — new findings
never pass silently.

## Settings checklist (out of repo)

When publishing the repository to GitHub, enable inline: secret scanning and
push protection; branch protection on `main` (require review + status checks
including `Smoke` for `pr-cluster.yml`); CODEOWNERS for `argocd/` (optional,
if the org wants it). This list lives here because it is configuration of the
hosting side, not of this repository.

## Runbook: leaked secret

1. gitleaks (CI) blocks; rotate the secret **before** deleting it.
2. If it reached history: rewrite/delete it, then rotate again (it is
   compromised).
3. Record the incident in the [deviations log](architecture.md#deviations-log)
   so the admission control improves.
4. Never `git push --force` past a secure baseline without the rotation.
