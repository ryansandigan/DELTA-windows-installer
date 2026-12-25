# Windows Deployment

**Status:** Procedural guide. Runtime compatibility for this path has been established by static analysis ([05](05-windows-compatibility-assessment.md)); end-to-end operational validation on a real Windows Server is still pending — track it via [07 — Proof of Concept](07-windows-poc.md).
**Target:** Windows Server 2022, Node.js 24.x, PostgreSQL + PostGIS, Nginx for Windows.
**Related:** [01 — Runtime Architecture](01-runtime-architecture.md) · [04 — Database](04-database.md) · [05 — Compatibility Assessment](05-windows-compatibility-assessment.md) · [06 — Deployment Risks](06-deployment-risks.md)

---

## Prerequisites

| Requirement | Notes |
|---|---|
| Windows Server 2022 | x64 |
| Node.js 24.x (Windows x64 build) | The artifact pins no version (see [06 #10](06-deployment-risks.md#node-version-unpinned)). The installer ships a recommended security baseline (`NODE_VERSION` in `.env.installer`, currently 24.24.0) — a minimum to recommend, not an exact version to enforce. See [§Node.js version policy](#nodejs-version-policy). |
| PostgreSQL for Windows | The EDB distribution is the standard choice; ships a Stack Builder companion tool for extensions. `setup.ps1`'s `Install-PostgreSql` function (Phase 2A) now automates this step — see [§Automated installer status](#automated-installer-status). |
| PostGIS extension for that PostgreSQL install | Installed via Stack Builder, **before** running database initialization — see [06 #6](06-deployment-risks.md#postgis-installation). `CREATE EXTENSION` cannot install PostGIS itself. Not yet automated (Phase 2B, planned) — see [§Automated installer status](#automated-installer-status). |
| Nginx for Windows | Any recent stable release; used purely as a reverse proxy, no Windows-specific module requirements. |
| NSSM or WinSW | For running the Node process as a Windows Service. NSSM is simpler for a single instance; WinSW suits a versioned XML/YAML service definition. |

## Installation order

1. Install Node.js 24.x.
2. Install PostgreSQL for Windows, then add PostGIS via Stack Builder.
3. Choose the DELTA application directory (default `C:\DELTA`) and unpack the `dts_shared_binary` artifact into it — separate from wherever this installer repository itself was checked out. `setup.ps1`'s `Resolve-DeltaAppRoot` (the prompt) and `Install-DeltaRuntime` (the deployment) automate this step; see [§Deployment layout](#deployment-layout) below.
4. Run `init_website.bat` (installs Yarn, project dependencies, `dotenv-cli`).
5. Run `init_db.bat` (creates the database, loads the schema — see [04](04-database.md#initialization-fresh-install)).
6. Create and populate `.env` in the application directory.
7. Start DELTA and verify it responds — `setup.ps1` now does this automatically as an interim installation-validation step; see [§Automatic startup](#automatic-startup).
8. Register and start the Windows Service (supersedes step 7's interim automatic startup once implemented — see [§Windows Service installation](#windows-service-installation)).
9. Install and configure Nginx.
10. Validate — see [07](07-windows-poc.md#validation-checklist).

This document covers steps 4–9 in reference depth; [07 — Proof of Concept](07-windows-poc.md) is the same sequence expressed as a lean runbook.

## Deployment layout

Two directories matter, and they are never the same one:

| Directory | Contents | Owned by |
|---|---|---|
| The installer repository (wherever it was cloned/copied to) | `setup.ps1`, `init_db.ps1`, `upgrade_database.ps1`, `lib\`, `dts_shared_binary\` (the shipped artifact source), `.env.example` | This repository — installer code only, never executed as the running application |
| The DELTA application directory (**`C:\DELTA` by default — administrators may choose another location**) | The deployed DELTA runtime: everything from `dts_shared_binary\` (schema/upgrade SQL, compiled `build\`, `locales\`, `package.json`), plus the generated `.env`, plus `uploads\`/`logs\` | The DELTA application — this is what the Windows Service actually runs from |

**The application directory is configurable, not fixed.** A source code audit confirmed the application resolves `uploads/`, `logs/`, `translations/`, and markdown content relative to its own working directory (`process.cwd()`) rather than assuming any specific path — so the installer doesn't assume one either. The very first thing `setup.ps1` does (`Resolve-DeltaAppRoot`) is prompt:

```text
Enter DELTA application directory
(Default: C:\DELTA)

>
```

Pressing Enter accepts the default; any other absolute path is accepted instead (a relative path is rejected and re-prompted). The answer is stored once, in `$Script:DeltaRuntimeRoot`, and every later phase — runtime deployment, `uploads\`/`logs\` creation and permissions, `.env` generation, dependency installation, the eventual Windows Service working directory — derives its paths from that one variable. Nothing in the installer hardcodes `C:\DELTA` as an actual path; it only ever appears as the displayed default.

`Install-DeltaRuntime` creates the chosen directory and copies `dts_shared_binary`'s contents into it directly (not into a nested `dts_shared_binary\` subfolder — the application directory itself *is* the unpacked artifact root). The Linux-only `*.sh` scripts (`init_db.sh`, `init_website.sh`, `start.sh`, `upgrade_database.sh`) are deliberately not copied — they cannot execute on Windows, and `init_db.sh`/`upgrade_database.sh` are already fully replaced by this repository's own `init_db.ps1`/`upgrade_database.ps1`. `init_website.bat`/`start.bat` are still copied and still needed: `setup.ps1` (Phase 3, [08 — Development Roadmap](08-development-roadmap.md#phase-3--yarn--dependencies)) invokes `init_website.bat` itself rather than replacing it with native PowerShell logic, and `start.bat` remains a manual, operator-run step for this validation phase (see [§Smoke test](#smoke-test)).

**No `public\` directory is created, and this is intentional, not an omission.** The archived Docker design copied `build/client/` into a separate `/data/public/` directory; the native deployment here does not reproduce that step. `react-router-serve` (the `start` script) serves compiled client assets directly out of `build\client\` — confirmed by the compiled bundle's own exported `assetsBuildDirectory = "build/client"` — and the bundle contains no `express.static()` call of its own to require anything different. See [01 — Static asset serving](01-runtime-architecture.md#static-asset-serving--no-public-directory-required) for the full evidence trail, including why this also holds for user uploads (served through an authenticated route, not a static webroot). The same source audit that identified `uploads/`/`logs/`/`translations/`/markdown content as `cwd`-relative found no requirement for a `public\` directory either.

### Runtime directory permissions and validation

Immediately after deployment, `Initialize-DeltaRuntimeDirectories` prepares `<AppRoot>\uploads` and `<AppRoot>\logs`:

1. **Create** each directory if it doesn't already exist (idempotent — a repeat run doesn't disturb one that already has real content in it).
2. **Grant Modify permission**, inherited to child files and folders, to the account actually running the installer — not a hardcoded account like `Administrator`. Phase 5 (Windows Service) doesn't exist yet, so there is no separate configured service account to target; once it does, this will grant to that account instead.
3. **Validate write access** by creating a temporary file, writing to it, reading it back, and deleting it — a real functional check, not just an ACL inspection. If any directory fails this check, the installer stops immediately with a clear error naming the specific directory, rather than letting the problem surface later at the application's first upload or log write.

Nothing in this deployment path should ever hardcode the installer repository's own location — every script resolves it via `$PSScriptRoot`. The application directory works the same way in spirit: `C:\DELTA` is only a default (`$Script:DefaultDeltaRuntimeRoot` in `lib\DeltaInstaller.Common.ps1`), never assumed to be the actual value — every script resolves the real location into its own `$Script:DeltaRuntimeRoot`, set by the prompt described above.

## Automated installer status

Steps 1–2 above are being replaced by a PowerShell installer (`setup.ps1`), built incrementally — see [08 — Development Roadmap](08-development-roadmap.md) for the full phase breakdown. As of this writing:

| Step | Automated by | Status |
|---|---|---|
| DELTA runtime artifact (`dts_shared_binary`) acquisition/update | `setup.ps1` — `Update-DeltaRuntimeArtifact` (**Phase 0**, `lib\DeltaRuntimeArtifact.ps1`) | ✅ Implemented — runs first, before every other phase. Checks the bundled artifact against the [DELTA GitHub Releases API](https://api.github.com/repos/PreventionWeb/delta/releases/latest); downloads automatically if missing, prompts (default: keep bundled) if a newer release exists, and continues on GitHub connectivity failure as long as a bundled artifact already exists. See [08 — Phase 0](08-development-roadmap.md#phase-0--delta-runtime-artifact-management). |
| Node.js 24.x installation | `setup.ps1` — `Resolve-NodeJsRuntimePlan` / `Install-NodeJs` (Phase 1) | ✅ Implemented — baseline policy since installer v1.0.14: never downgrades, offers an upgrade for an older Node.js, and verifies the MSI's SHA-256. See [§Node.js version policy](#nodejs-version-policy). |
| PostgreSQL server installation | `setup.ps1` — `Install-PostgreSql` (**Phase 2A**) | ✅ Implemented — detects an existing install, silently installs via the EDB installer's own unattended mode, validates the service and `psql`/`postgres` binaries. If a matching install is already running, offers to reuse it instead — see [§Reusing an existing PostgreSQL installation](#reusing-an-existing-postgresql-installation). |
| PostGIS installation | Not yet automated (**Phase 2B**, planned) | ⬜ Still manual — install via Stack Builder as described in [Prerequisites](#prerequisites) above |
| DELTA database initialization | Not yet automated (**Phase 2C**, planned) | ⬜ Still manual — continue using `init_db.bat` per [§Running the installer scripts](#running-the-installer-scripts) below |
| Application dependency installation (Yarn, `node_modules`, `dotenv-cli`) | `setup.ps1` — `Install-DeltaDependencies` (**Phase 3**) | ✅ Implemented, idempotently — skips `init_website.bat` entirely if dependencies are already present. **Not yet a from-scratch fix**: it wraps the shipped `init_website.bat` as-is rather than correcting its known gaps at the source — see [08 §Phase 3](08-development-roadmap.md#phase-3--yarn--dependencies). Also applies a permanent, idempotent `dotenv-cli` PATH fix (`Add-YarnGlobalBinToPersistentPath`) — see [§Running the installer scripts](#running-the-installer-scripts) below. If the dependency download fails specifically because the package registry certificate cannot be validated, setup offers one retry with strict SSL verification disabled, defaulting to No — see [06 — Package registry certificate validation](06-deployment-risks.md#package-registry-certificate-validation). |
| Application startup | `setup.ps1` — `Resolve-DeltaApplicationPort` / `Update-DeltaApplicationPortEnvironment` / `Start-DeltaRuntimeForValidation` / `Confirm-DeltaRuntimeStarted` | ✅ Implemented, as an **interim installation-validation step** — not a substitute for Phase 5 (Windows Service). See [§Automatic startup](#automatic-startup) below. |

Do not assume PostGIS or the DELTA database are handled by running `setup.ps1` today — only run it for Node.js and the bare PostgreSQL server, then continue the rest of this guide manually until Phases 2B and 2C land. This section will be updated as each phase completes; the authoritative status lives in [08](08-development-roadmap.md#progress-dashboard), not here.

## Node.js version policy

Since installer **v1.0.14**, `NODE_VERSION` in `.env.installer` is the **recommended security baseline**: the latest Node.js 24.x LTS security release that has been checked on nodejs.org. It is the version the installer installs when it installs anything, and a minimum it recommends. It is **not** an exact version that must match. Until v1.0.13, any installed version other than the exact pin made setup run the pinned MSI. Over a newer Node.js that failed with MSI error 1603, because Windows Installer refuses to downgrade.

| Installed Node.js | What setup does | Blocks? |
|---|---|---|
| None | Installs the baseline. | Only if the install fails and still no usable Node.js exists |
| `node.exe` found, but `node -v` gives nothing usable | Installs the baseline. | Only if the install fails |
| Same as the baseline | Keeps it. | No |
| Newer 24.x | Keeps it. Never downgrades. | No |
| Newer major (25.x, 26.x, …) | Keeps it, with a warning that DELTA has not been validated on that major. | No |
| Older 24.x, or an older major | Warns, then **asks** whether to upgrade to the baseline. Declining keeps the existing Node.js and continues. | No |

- **Setup blocks only when no usable Node.js runtime exists at the end of Phase 1.** That covers a runtime that cannot run and an install that genuinely failed, never a version number on its own. The error lists what was found before and after, the MSI log paths, and the next steps.
- **A failed upgrade is not a failed installation.** If the MSI fails both of its bounded attempts, or exits 0 but the old `node.exe` still resolves first, setup re-detects the runtime. If the old runtime still works, setup continues with a warning that the upgrade did **not** take effect. It never reports an upgrade that the re-detected `node -v` does not show.
- **The upgrade prompt has no default.** Every other prompt in this installer treats Enter as No. This one requires an explicit `Y` or `N`, because either silent choice is wrong on a production server: replacing its runtime without being asked, or leaving known security fixes uninstalled. After five unusable answers (which is also what a closed stdin produces), the upgrade is treated as declined, and setup says so. A "No" is never remembered, so the question comes back on the next run.
- **The MSI is SHA-256 verified.** `NODE_SHA256` is mandatory and holds the official digest from `https://nodejs.org/dist/v<NODE_VERSION>/SHASUMS256.txt`. Every copy is checked before use: a cached file, a copy reused from a neighbouring installer directory, or a fresh download. A mismatching file is deleted and fetched once more. If it still mismatches, *that MSI* is not run, which blocks setup only when no usable Node.js exists.
- **Order:** the decision is made before DELTA is stopped (`Resolve-NodeJsRuntimePlan` runs before `Suspend-DeltaRuntimeForDeployment`). That covers detection, the prompt, and obtaining and verifying the MSI. As a result, a declined upgrade, a failed download, or a checksum mismatch never leaves a running DELTA stopped. A run that cannot end with a usable Node.js stops while DELTA is still serving. The MSI itself runs only after DELTA is suspended, so it never replaces a `node.exe` that the service holds open.
- **One rule set, three gates.** All three Node.js checks share `Get-DeltaNodeRuntimeState` and the pure decision functions `Get-DeltaNodeRuntimeAssessment` / `Resolve-DeltaNodeRuntimeOutcome` in `lib\DeltaInstaller.Common.ps1`. The checks are the up-front decision, the retry usability test, and the post-install validation, and they share PATH resolution, version parsing, and policy. Covered by `tools\test-delta-node-version-policy.ps1`.
- **No vulnerability claims.** The installer does not say that any version is free of vulnerabilities. It says only whether the installed version is below, at, or above the baseline, and points to the [Node.js security advisories](https://nodejs.org/en/blog/vulnerability).

**Bumping the baseline:** change `NODE_VERSION`, `NODE_INSTALLER`, `NODE_URL` and `NODE_SHA256` together, and only to a release confirmed on nodejs.org (`dist/index.json` shows it as a 24.x LTS security release with a `win-x64-msi` file). Copy the digest from that release's `SHASUMS256.txt`, never from memory.

## First screen: installation detection and the proposed operation

Since installer **v1.0.14**, `setup.ps1` no longer asks someone with a normal existing deployment to pick "1. Update DELTA" from a menu. It first checks the machine, read-only (`Get-DeltaInstallationFacts`). It checks:

- the `HKLM\SOFTWARE\PreventionWeb\DELTA` registration;
- the actual application directory and its deployed runtime version;
- `.env` and its `DATABASE_URL`;
- the database's schema version, read through that `DATABASE_URL`;
- whether DELTA runs as the `DeltaApp` Windows service or in the legacy launch mode (installer v1.0.11 and earlier, with no service);
- this installer's own artifact, and the latest published runtime.

It then shows what it found and the target versions, together with **one** proposed operation (`Resolve-DeltaInstallationState`).

The **target runtime** is the version this run would actually stage (`Resolve-DeltaTargetRuntime`). It follows the same rule as `Update-DeltaRuntimeArtifact`, so the screen never shows, approves or compares against a version lower than the one that will be deployed:

| Latest release vs bundled runtime | Target | Shown as |
|---|---|---|
| Latest release is newer | latest release (downloaded after approval) | `0.3.5 (latest release; bundled 0.3.4)` |
| Bundled runtime is newer | bundled runtime; its schema is the target schema | `0.3.4 (bundled; latest release 0.3.3)` |
| Equal | that version | `0.3.3 (latest release)` |
| GitHub not reachable | bundled runtime | `0.3.4 (bundled; GitHub not reachable)` |
| Both known but not comparable as versions | **none**: the state is Ambiguous, with no default operation (fail closed) | `unknown (latest release X and bundled Y cannot be compared)` |

Until this rule (found in testing, December 2026), a newer bundled runtime was ignored whenever GitHub answered: an installation on the latest release was reported "already current", and a legacy update was approved as `runtime 0.2.3 -> 0.3.3` while 0.3.4 was deployed.

| Detected state | Proposed | Enter means |
|---|---|---|
| Nothing DELTA-related on the machine | Install | exit |
| A complete deployment that is behind: runtime, schema, installer registration, or legacy launch mode (e.g. installer v1.0.11 + runtime 0.2.3, no service) | Update, listing each reason (`runtime 0.2.3 -> 0.3.3`, `installer 1.0.11 -> 1.0.14`, `launch mode: legacy -> DeltaApp Windows service`) | exit |
| Complete and current | nothing | management menu |
| Deployment or database newer than what this installer would deploy | nothing (an update would be a downgrade) | management menu |
| **Incomplete**: registered directory missing, files without `.env`, runtime files missing, no usable `DATABASE_URL`, or the configured database missing/uninitialized/unreadable | **no default** | (invalid) |
| **Ambiguous**: the registry and `C:\DELTA` point at different deployments | **no default** | (invalid) |

The answers are:

- `Y` carries out the proposed operation. `1` is also accepted for an Update, matching the old menu.
- `M` opens the management menu. It is unchanged: Update, Reinstall, service repair, Start/Stop/Restart, e-mail, password reset, access guide.
- `N` exits **without changing anything**.
- For an incomplete or ambiguous state, `R` runs the full installer with every choice asked explicitly. Such a state is never overwritten on a single keypress.

After five unusable answers (which is also what a closed stdin produces), setup exits without changes.

A confirmed Update is not asked again later. Setup uses the detected application directory and the Upgrade lifecycle, and downloads the runtime version that was shown, but only if the latest release is still exactly that version. Right after staging, before anything on the server changes, `Assert-DeltaStagedRuntimeMatchesApproval` checks that the staged runtime is exactly the approved version (a leading `v` aside). Otherwise, for example when GitHub became unreachable or another release appeared in between, or the version cannot be read, setup stops with nothing changed. Every safety gate below still runs. Update and Reinstall chosen from the management menu keep all their original prompts. A database that cannot be reached during detection is shown as "verified before anything changes"; it is never treated as a reason to call the installation broken.
## Deployment safety: staging, database preflight, backups, activation

Since installer **v1.0.14**, an install or update changes nothing on the server until the new runtime artifact, the prerequisites, the existing database and the migration plan have all been checked, and backups have been taken and verified. The order:

| # | Step | What changes |
|---|---|---|
| 1 | `Update-DeltaRuntimeArtifact` downloads (SHA-256 verified) or keeps the artifact | The artifact is **staged** in the installer folder only. Nothing is deployed yet. |
| 1a | `Assert-DeltaStagedRuntimeMatchesApproval`: after an approved Update, the staged runtime must be exactly the approved version | Nothing. A mismatch stops setup with DELTA still running. |
| 2 | `Assert-DeltaStagedArtifactContract` validates the staged artifact's database contract | Nothing. An invalid contract stops setup with DELTA still running. |
| 3 | `Resolve-NodeJsRuntimePlan` (see above) | Nothing yet. |
| 4 | `Invoke-DeltaEarlyDatabasePreflight`: read-only. Uses the existing `.env`'s `DATABASE_URL` to read the database's schema and plan against the staged artifact | Nothing. A database the artifact cannot carry (newer, unknown version, broken chain) stops setup **before DELTA is stopped**. If the database cannot be reached here, the check is deferred to step 6. |
| 5 | Suspend DELTA, choose the lifecycle, install Node.js / PostgreSQL / PostGIS | Prerequisites only. |
| 6 | `Resolve-DeltaDatabasePlan`: the authoritative decision (database name, Upgrade / Recreate / Keep / Initialize) and plan, including the database's post-chain ledger (a database at the target schema with a post-chain step not yet recorded is a post-chain-only Migrate). Then `New-DeltaDeploymentBackup` | Backups only. Blocked plans, a declined Recreate, Keep with a mismatched schema or a pending post-chain step, and any failed backup all stop setup here. Optional post-chain steps that are not recorded are listed as not required; setup never asks for the former default super-admin password. |
| 7 | `Install-DeltaRuntime`, dependencies, directories | **First change to the deployment.** |
| 8 | `Complete-DatabaseSetup` carries out the plan. The deployed SQL must match the verified staged copy | The migration runs in **one transaction**, verified before commit: target version **and** every mandatory post-chain ledger row (see [04](04-database.md#the-installers-schema-gate-v1014-artifact-driven)). Unattended: no operator input ([04](04-database.md#post-chain-steps-mandatory-and-optional-delta-034)). |
| 9 | Start, then `Confirm-DeltaRuntimeStarted` (process, port, HTTP), then `Confirm-DeltaDeploymentActivated` | Activation. |

**Backups** go to `<AppRoot>-backups\<yyyy-MM-dd-HHmmss>\` (`C:\DELTA-backups\...` by default):

- `runtime\`: the deployed runtime, including `node_modules`, `.env` and, when service-managed, `service\`. Copied with robocopy, which handles paths beyond MAX_PATH, and then verified by a second, list-only pass. `uploads\` and `logs\` are not copied: no path ever replaces or deletes them, and they stay in place.
- `<database>.dump`: `pg_dump -Fc`. Before the dump, setup checks the free disk space. After it, the dump must read back with `pg_restore --list` and must contain the `dts_system_info` data. Taken whenever the database will be migrated or dropped.
- `RECOVERY.txt`: the exact full-rollback commands for these files, written before anything changes. If setup stops, what happened is appended to it.

Backups are never deleted automatically.

**Activation is verified, not assumed.** "Update complete" is reported, and `RuntimeVersion`/`SchemaVersion` are recorded under `HKLM\SOFTWARE\PreventionWeb\DELTA`, only after these checks pass:

- the deployed runtime has the verified artifact's package version and database-contract fingerprint;
- the database is at the artifact's schema, with every **mandatory** post-chain step recorded in `delta_migrations.applied` (an optional step's missing row is reported, not required);
- the service, when service-managed, is running;
- DELTA answers over HTTP.

The completion screen shows the runtime before and after, the schema before and after, and where the backups are.

**When setup stops**, `Invoke-DeltaFailureRecovery` works out the safe action from what actually happened:

| Where it stopped | Database | What setup does / tells you |
|---|---|---|
| Before step 7 | unchanged | Nothing was deployed: the new artifact was only staged. If this run stopped a service-managed DELTA, setup restarts it under the rules below; otherwise it says DELTA is stopped and gives the start command. |
| Steps 7-8, migration failed or never ran | **verified unchanged** (the transaction rolled back) | **Restores the previous application files automatically** from the verified backup. This is safe because files and database match again. Then it restarts DELTA under the rules below, or gives the start command. |
| After the migration committed (activation or startup failed) | **changed** | Never rolls the code back on its own: the previous version does not match the new schema. Offers (A) fix forward: fix the cause and re-run setup, which finds the schema current. Or (B) full rollback: stop, `pg_restore --clean --if-exists --create` the dump, restore `runtime\`, restore the previous launch mode, start. When the run committed a post-chain step (e.g. the published-seed remediation), (B) carries a **security note**: the restored database re-enables the accounts it disabled, under an older version that may not refuse the former default. |

The **launch mode** is restored together with the files, whether automatically or by the printed rollback. The service definition is generated against the deployed `node_modules`, so a definition written for the new runtime may not start the previous one.

- `service\` is part of the runtime backup, but the file mirror never deletes it on its own.
- If the backup holds `service\` (a service-managed deployment), those service files are restored.
- If it does not (a legacy deployment from installer v1.0.11 or earlier), the `DeltaApp` service registered by the update is removed, and DELTA is started the way it ran before.

**Restarting after recovery** (`Resume-DeltaAfterFailureRecovery`). Setup restarts DELTA only when it can prove that the previous deployment is back exactly as it was. Every one of these must hold:

- this run stopped DELTA, and DELTA was running as the `DeltaApp` service;
- the previous files were restored and verified, or were never replaced;
- the database is verified unchanged, and when read again it is at the schema it had before;
- the runtime's package version is the one deployed before;
- the service is still registered.

Setup then starts the service and runs the same startup check as a deployment: process, then port, then HTTP.

| Outcome | Reported as |
|---|---|
| Healthy | "has been RESTARTED on the restored previous version", with the runtime, schema and port. |
| Start or health check fails | **RECOVERY INCOMPLETE**: files and database are restored, but DELTA is not running. The error and the start command are shown. |
| Any precondition not proven (database unreadable or at another schema, runtime mismatch, files not restored, no PostgreSQL credential collected in this run, ...) | Not restarted (fail closed). The reason is printed with the start command. Recovery never prompts. |
| DELTA was stopped before the run | Stays stopped. |
| Legacy launch mode (no service; installer v1.0.11 and earlier) | Never started by the installer, and no service is created for it. Start it with `start.bat` as before. |

This was found in testing (December 2026): a service-managed update that failed at the pre-release 0.3.4 remediation was rolled back and restored, but left Stopped.

### DELTA 0.3.4: super-admin remediations and the administrator account

Official DELTA 0.3.4 ships a **mandatory** post-chain step that disables password login for super-admin accounts whose password is still a published release seed, and an **optional** sweep for the former default password that the installer never runs with input. DELTA itself refuses the former default at sign-in, and its schema no longer seeds `admin@admin.com`. What that means for each path:

- **Fresh install / Recreate.** `init_db.ps1` restores the schema (both steps only record themselves, since there is no account yet), verifies the mandatory ledger row, then **creates** `admin@admin.com` (`INSERT ... ON CONFLICT (email) DO UPDATE`). The password is either a generated secure 20-character one (the recommended default, shown once) or one the operator enters. Details: [04 §Administrator account](04-database.md#administrator-account).
- **Update.** Unattended: nothing is asked. The mandatory step disables accounts still on a published seed and leaves rotated passwords and SSO accounts as they are. The optional sweep skips (a NOTICE, no ledger row), which is reported as not required and never re-triggers a migration on later runs. Details: [04 §Post-chain steps](04-database.md#post-chain-steps-mandatory-and-optional-delta-034).
- **After an update.** If any super-admin account was left without password login, the completion screen lists it and **offers** the *Reset administrator password* flow. The default is No. The update itself never resets, recreates or re-enables an account.
- **Reset administrator password** (main menu). It sets a new password (operator's explicit choice), which also re-enables an account the remediation disabled. If `admin@admin.com` does not exist, it offers to create it (explicit yes) instead of stopping.

## Reusing an existing PostgreSQL installation

When `setup.ps1` finds a PostgreSQL installation matching the required major version (16.x) with its service already running, it does not silently skip past it — it asks:

```text
An existing PostgreSQL installation was detected.

Version:      16.6
Service status: Running
Host:         localhost
Port:         5432

1) Reuse the existing PostgreSQL installation (recommended)
2) Install a new PostgreSQL instance
```

**Choosing "Reuse"** prompts for the superuser password and validates it live (a real `psql` connection, not just "typed twice consistently"). If authentication succeeds, `setup.ps1` then checks whether the configured DELTA database already exists on that instance:

- **If it doesn't exist yet**, it's simply created via `init_db.ps1`, then `upgrade_database.ps1` runs unconditionally right after — see below.
- **If it already exists**, `upgrade_database.ps1` runs against it unconditionally — no prompt of any kind. There is no option to recreate an existing DELTA database as part of this flow, and no confirmation asking whether to. Database recreation is not part of the normal install/update path; if it's ever needed, it belongs in a separate, dedicated maintenance operation, never here.

Either way — freshly initialized or already existing — `upgrade_database.ps1` always runs against the database before setup continues, applying the self-selecting `upgrade_from_*.sql` chain if the schema version is behind, or reporting that no migration was necessary if it's already current (see [04 — Upgrade mechanism](04-database.md#upgrade-mechanism)). There is no way to keep an existing DELTA database without its schema version being checked. Since v1.0.14 that check, against the artifact's own migration contract, runs **before** any application file is replaced (see [§Deployment safety](#deployment-safety-staging-database-preflight-backups-activation)). A database the artifact cannot carry to its schema stops setup with the previous deployment untouched.

The application directory's `.env` (`C:\DELTA\.env` by default — see [§Deployment layout](#deployment-layout)) is regenerated with the resulting `DATABASE_URL` in every case.

**If authentication fails**, the installer does not abort:

```text
Authentication failed.

1) Try again
2) Reset the PostgreSQL superuser password
3) Cancel installation
```

**Resetting the password** is aimed at development/POC machines the operator already administers, not production — it warns explicitly that it changes credentials for the *existing* server (other applications using that instance may need updating too), requires confirmation, and only proceeds afterward. Mechanically, it's the standard "forgot the postgres password" recovery: a temporary trust rule is added to the top of `pg_hba.conf`, the service is restarted, the new password is set, then the original `pg_hba.conf` is restored and the service restarted again — the net effect is only the password changes, not the instance's authentication policy. This assumes the default EDB data directory layout (`<install dir>\data`); a custom data directory needs a manual reset instead.

**Choosing "Install a new instance"** (either from the initial prompt or after declining to reuse) falls through to the same unattended installation `setup.ps1` already performs for a genuinely fresh machine — nothing about the fresh-install path changes.

## Running the installer scripts

When run via `setup.ps1`, `init_website.bat` and `init_db.bat` are invoked automatically — `Install-DeltaDependencies` (Phase 3) runs `init_website.bat` only if Yarn, `node_modules`, and `dotenv-cli` aren't already all present, and `Complete-DatabaseSetup` runs `init_db.ps1` (which does what `init_db.bat` does, natively). The manual commands below are for running them standalone, outside `setup.ps1`:

```powershell
.\init_website.bat
.\init_db.bat
```

> **Execution policy.** If Windows PowerShell refuses to run any of this repository's `.ps1` scripts (`setup.ps1 cannot be loaded because running scripts is disabled on this system`), lift the restriction for the current session only, then run the script from that same session:
>
> ```powershell
> Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
> .\setup.ps1
> ```
>
> `-Scope Process` leaves the machine-wide and user-level policies unchanged, and closing the window restores the normal effective execution-policy behaviour. See [README — If PowerShell refuses to run the scripts](../README.md#if-powershell-refuses-to-run-the-scripts).

`init_website.bat` installs Yarn globally and runs `yarn install --production`. **Known gaps in this script** — missing `--force` on the Yarn install, and PATH handling that targets npm's global folder rather than Yarn Classic's own global bin (where `dotenv-cli`, needed by `start.bat`, actually lands) — are documented in [06 — Installation tooling gaps](06-deployment-risks.md#installation-tooling-gaps) and not yet fixed at the source (see [08 §Phase 3](08-development-roadmap.md#phase-3--yarn--dependencies)). Verify manually after running it standalone that a **new** shell can resolve the `dotenv` command:

```powershell
where dotenv
```

If it fails, resolve the actual install location and add it to PATH persistently:

```powershell
yarn global bin
setx PATH "%PATH%;<path printed above>"
```

**When `setup.ps1` runs `init_website.bat` itself**, it performs the equivalent of this `setx` step automatically (`Add-YarnGlobalBinToPersistentPath`): it appends Yarn's global bin directory to the *persistent User PATH* (via `[Environment]::SetEnvironmentVariable(...,'User')`, not just `$env:Path`), then refreshes the current session so `dotenv` resolves immediately without needing a new shell. This was previously a session-only workaround — confirmed during end-to-end validation to leave `dotenv` unresolvable in any new console or after a reboot — and is now a permanent, idempotent fix: a repeat run detects the directory is already on the User PATH and does nothing further.

`init_db.bat` prompts interactively for host, port, database name, and username, then runs `createdb` followed by `psql -f dts_database\dts_db_schema.sql`. It does not pass encoding/locale flags — see [06 — UTF-8 and locale](06-deployment-risks.md#utf-8-and-locale-at-database-creation) if deploying for a non-English-locale audience. Full detail on what the schema does: [04 — Database](04-database.md).

Both scripts end in `pause` and are meant to be run interactively, not from an unattended pipeline, as shipped — see [06 #2](06-deployment-risks.md#installation-tooling-gaps).

## Environment variables

Create `.env` in the application directory (`C:\DELTA` by default, or whatever was chosen at the `Resolve-DeltaAppRoot` prompt — see [§Deployment layout](#deployment-layout)). When `setup.ps1` is used, `Install-DeltaRuntime` creates that directory and the database stage generates this file automatically from `.env.example`: `DATABASE_URL` is computed and written for you, `PORT` and `PUBLIC_URL` ship as explicit, mutually consistent defaults (`3000` and `http://localhost:3000`) in the template itself and are confirmed or changed by [§Automatic startup](#automatic-startup) below, and the other variables still need to be filled in. The full variable reference (purpose, required/optional) lives in [05 — Environment variable compatibility](05-windows-compatibility-assessment.md#environment-variable-compatibility) — this section lists only what's specific to a Windows deployment:

```env
DATABASE_URL=postgresql://<user>:<password>@localhost:5432/<database>
PORT=3000
SESSION_SECRET=<random-secret>
NODE_ENV=production
PUBLIC_URL=http://localhost:3000
HOSTNAME=%COMPUTERNAME%
LOG_DIR=logs
```

- `PUBLIC_URL` is the externally meaningful base address DELTA builds outbound links from (e.g. in emails). `.env.example` ships it as `http://localhost:3000`, matching the template's own `PORT`, so a fresh install is immediately usable locally — but that value is only correct for local testing. **Once DELTA is reachable from outside the machine, `PUBLIC_URL` must become the externally-visible `https://` address Nginx serves — not the internal Node listen address** — or outbound links will point at the wrong host. Configuring a reverse proxy through `setup-nginx.ps1`/`setup-iis.ps1` sets it for you (see [§Reverse proxy configuration](#reverse-proxy-configuration)); a proxy configured by hand does not, and needs this edited manually.
- `PUBLIC_URL` and `PORT` are related but not interchangeable: `PORT` is the local TCP port the Node process binds, while `PUBLIC_URL` is what the outside world uses. Behind a reverse proxy they are deliberately different — `https://delta.example.org` in front, `http://localhost:<PORT>` behind — and the installer never derives one from the other except in the single narrow case described in [§Automatic startup](#automatic-startup) step 2.
- `SESSION_SECRET` signs DELTA's session cookies. Anyone who knows the value can forge them, so it must be a secret unique to the server (installer v1.0.16):
  - **Fresh install:** `setup.ps1` generates it: 48 random bytes from the operating system's cryptographic random generator, written base64url-encoded (64 characters). `.env.example` only carries the placeholder `__GENERATED_BY_INSTALLER__`, which the installer always replaces.
  - **Update, reinstall or repeat run:** an existing value is kept exactly as it is, unless it is missing, empty, the installer placeholder, or a value that has been published. Published values are the example that `.env.example` shipped until v1.0.15 and DELTA's development default `not-random-dev-secret`, recognised by their SHA-256. Such a value is replaced by a newly generated secret in the same `.env` write as `DATABASE_URL`. That write happens only within the install or update the operator approved on the first screen, after the `.env` backup.
  - **Consequence of a replacement:** every signed-in user is signed out once and must sign in again. Setup says so during the run and in the summary. Nothing else changes, and no data is touched.
  - **Never shown:** the secret is never printed or logged. Setup reports only the reason for a replacement, never the value.
  - **Rollback:** if the update fails and setup restores the previous application files, the previous `.env` (and so the previous secret) is restored with them. The same holds for the full rollback in `RECOVERY.txt`.
  - **Permissions:** the `.env`, its `.env.bak-*` copies, the copies inside the pre-deployment runtime backup, and a `.env` put back by an automatic restore are restricted to Administrators and SYSTEM (plus read for the DELTA service account where it needs it).
  - **Custom values:** a value of the operator's own choice is never replaced. If it is shorter than 32 characters, setup prints a warning and leaves it unchanged.
- `HOSTNAME` is not populated automatically on Windows the way it is on Linux; set it explicitly if per-instance log correlation matters ([06 #9](06-deployment-risks.md#hostname-log-field)).
- `NODE_ENV=production` marks the session cookies (`__session`, `__super_admin_session` — `HttpOnly; Secure; SameSite=Lax; Path=/`, host-only, 1 hour) as `Secure`. That flag is driven **solely** by `NODE_ENV` — never by `PUBLIC_URL`, the request protocol, or `X-Forwarded-Proto`, none of which the application reads for this purpose — so the cookies are always marked `Secure` in production, whatever the connection looks like.

  Where that is safe to serve over plain HTTP:

  - **`http://localhost:<PORT>` on the server itself — works.** Browsers treat `localhost` as a [potentially trustworthy origin](https://w3c.github.io/webappsec-secure-contexts/), so Edge, Chrome, and Firefox accept `Secure` cookies over plain HTTP there. This is why the shipped `PUBLIC_URL="http://localhost:3000"` default is usable for local testing without HTTPS. (Safari does not implement this exception, but does not run on Windows Server.)
  - **Any other plain-HTTP origin — login will fail.** Reaching DELTA over `http://<server-name-or-IP>:<PORT>` from another machine, or through a reverse proxy serving plain HTTP on a real domain, is not a trustworthy origin, so the browser silently discards the session cookie. Because the login form's CSRF token lives in that cookie, the POST is then rejected with HTTP 400 *"CSRF validation failed… please restart your browser and try again"* — the page loads and credentials appear to be accepted, but the session never persists. **Serve HTTPS for any access that is not local `localhost`.** See [§Reverse proxy configuration](#reverse-proxy-configuration).

  Changing the backend `PORT` does not affect an existing session: cookies are scoped by host and path, never by port.

## Automatic startup

**`setup.ps1` now starts DELTA automatically at the end of a successful install or update and verifies it actually works** (except in one specific, explicitly-reported case — see [§Deployment completed vs. deployment activated](#deployment-completed-vs-deployment-activated) below). This is an interim installation-validation convenience — it stands in for Phase 5 (Windows Service, see [08](08-development-roadmap.md#phase-5--windows-service)), not a replacement for it: there is no restart policy, no crash supervision, and no watchdog behavior. It starts DELTA once and verifies that one start succeeded; a real service is still required for production-grade supervision.

The sequence, all in `setup.ps1`, after the database stage:

1. **`Resolve-DeltaApplicationPort`** — reads `PORT` from the just-generated `.env` (via the same `Resolve-DeltaBackendPort` helper `setup-nginx.ps1`/`setup-iis.ps1` already use — see [§Reverse proxy configuration](#reverse-proxy-configuration)). `.env.example` ships `PORT=3000` as an explicit default (like `PUBLIC_URL` or `SESSION_SECRET`), so a fresh install always has a concrete value here — falling back to `3000` for an absent `PORT` only remains as a backward-compatibility path for a hand-edited or pre-existing `.env`, never the expected case going forward. If that port is free, it's used as-is. If it's occupied, the installer first determines *whose* process that is (see [§Restarting an already-running managed instance](#restarting-an-already-running-managed-instance) below) — only a genuine conflict with something else prompts for a replacement port, re-prompting on an invalid or also-occupied value until a valid, free one is supplied. **The port is never changed silently**; only an explicit operator answer moves it.
2. **`Update-DeltaApplicationPortEnvironment`** — writes the resolved `PORT` back into `.env` (via the same managed-values mechanism `DATABASE_URL` already uses), but only if the operator actually had to pick a different port. A `.env` whose configured port was already free — the default `3000` from the template, or whatever a previous run already settled on — is left completely untouched: the installer never re-decides a port that's already correctly recorded.

   `PUBLIC_URL` is carried along in that same write **only** when it is still recognizably the installer's own localhost default for the port `.env` described before the change — i.e. exactly `http://localhost:<previous-port>`. Since `.env.example` ships `PUBLIC_URL="http://localhost:3000"` alongside `PORT="3000"`, a fresh install pushed onto `3001` ends up with `PUBLIC_URL="http://localhost:3001"` and `PORT="3001"`, rather than a `.env` whose two lines contradict each other. Anything else is left exactly as it is: a real public domain, any `https://` URL, `127.0.0.1`, or a localhost URL carrying a path, query, fragment, or credentials is an operator or reverse-proxy decision, and a `.env` that never declared `PUBLIC_URL` does not gain one. So `PUBLIC_URL=https://delta.example.org` with `PORT=3000` becomes `PUBLIC_URL=https://delta.example.org` with `PORT=3001` — the public address does not have to expose the Node backend port. The ownership rule is `Resolve-DeltaLocalhostPublicUrlSync` and the write is `Update-DeltaBackendPortEnvironment`, both in `lib\DeltaInstaller.Common.ps1`; `tools\test-delta-public-url-port-sync.ps1` covers it.
3. **`Confirm-DeltaRuntimeNotRunning`** — stops any DELTA instance left running from a previous `setup.ps1` run. Matching requires both the `build/server/index.js` entry point *and* the resolved application directory to appear in a `node.exe` process's own command line (slash- and case-normalized, so `./build/server/index.js`, `.\build\server\index.js`, and an absolute form all match equally — see `Test-DeltaManagedProcessCommandLine` in `lib\DeltaInstaller.Common.ps1`) — never a blanket sweep of every `node.exe`, and never fooled by an unrelated Node application elsewhere that happens to share the same entry-point convention. A no-op if the operator chose to leave an already-running managed instance untouched (see below).
4. **`Start-DeltaRuntimeForValidation`** — starts DELTA detached, running the same `dotenv -e .env -- yarn start` command `start.bat` wraps (never `start.bat` itself — its trailing `pause` would hang a non-interactive caller, exactly as the [Windows Service installation](#windows-service-installation) section below already warns), with stdout/stderr redirected to `<AppRoot>\logs\delta-startup-stdout.log` / `delta-startup-stderr.log`. Also a no-op in the same case.
5. **`Confirm-DeltaRuntimeStarted`** — layered verification, never trusting a single signal: the process must still be running, then the configured port must actually be listening, then an HTTP request to `http://localhost:<PORT>/` must get a real response. If any of these fails, the installer stops immediately with a diagnostic pointing at the two log files above (including the last lines of stderr inline when available) — the installation is **not** registered as complete.

Once verification succeeds, the final summary reports DELTA as already running and gives the operator the exact URL to browse to — no manual step required for a first run.

### Restarting an already-running managed instance

On an "Update DELTA" run, the configured port is very often occupied by DELTA's own *previous* run — not a real conflict. `Resolve-DeltaApplicationPort` tells the two apart by cross-referencing the port's owning process ID against `Get-RunningDeltaProcesses` (the same command-line/application-root matching `Confirm-DeltaRuntimeNotRunning` already uses — **process ownership is never determined from the registry**, only from that existing detection). If the owner isn't DELTA, it's a genuine conflict and the installer prompts for a different port as described above.

If the owner *is* the managed DELTA instance, this is presented as the routine maintenance operation it actually is — not a conflict, since nothing is wrong:

```
----------------------------------------
DELTA Runtime
----------------------------------------

Configured backend port:
3000

Existing DELTA instance detected.

PID:
7400
```

Restarting it (rather than treating it as a conflict) is the obvious next step, but asking every single time becomes repetitive during routine maintenance — so the installer remembers the operator's answer in the registry, under the same key `Register-DeltaInstallation` already uses:

```
HKLM\SOFTWARE\PreventionWeb\DELTA
    ManagedInstanceRestartPolicy   REG_DWORD   0 or 1
```

Named as a *policy*, not an `AutoRestart` flag, so a future third option (e.g. restart only during a maintenance window) could be added as a new accepted value under this same name later, without a second registry value or a migration — only `0` and `1` are actually accepted today.

- **Not yet set** (a fresh installation, or one from before this preference existed) — the installer asks once, right after the banner above:

  ```
  ----------------------------------------

  Would you like future updates to automatically stop and restart this DELTA instance?

  [Y] Yes (recommended)
  [N] No (always ask)

  ----------------------------------------
  ```

  The answer is both persisted for future runs *and* applied to this one — a "Yes" restarts the instance now and every time from then on; a "No" leaves it running now, is saved as `0`, and the installer asks again on the next run that hits this same situation.
- **`1`** — the installer proceeds automatically:

  ```
  Restart policy:
  Always restart automatically.

  Preparing to stop and restart DELTA...
  ```
- **`0`** — the installer asks again each time (a plain "stop and restart it now?" confirmation, bare Enter meaning No), without changing the saved preference.

This preference is registry state only — it is never used to decide *whether* a given process is DELTA's; that determination stays exclusively with `Get-RunningDeltaProcesses`, unchanged by this feature.

#### Deployment completed vs. deployment activated

Declining a restart (either the first time, or the per-run question under `0`) leaves the existing instance running exactly as it was — `Confirm-DeltaRuntimeNotRunning` and `Start-DeltaRuntimeForValidation` become no-ops, and `Confirm-DeltaRuntimeStarted` never runs its HTTP check. The installer still registers the installation (`Register-DeltaInstallation` runs unconditionally — the files, dependencies, `.env`, and database genuinely were updated; that fact doesn't depend on which process happens to be listening on the port right now), but it does **not** report this the same way as a normal successful run. Two separate, deliberately distinct signals cover this:

- **A banner at the point verification is skipped:**

  ```
  ----------------------------------------

  Deployment completed.

  The existing DELTA instance was left running.

  The updated deployment will become active after DELTA is restarted manually.

  Current running instance may still be the previous deployment.

  ----------------------------------------
  ```

- **The final summary's "Deployment Status" section**, which always shows both facts explicitly rather than one combined verdict:

  | Outcome | Deployment | Activation |
  |---|---|---|
  | Restarted and verified | Completed | Active |
  | Existing instance left running | Completed | Pending (manual restart required) |

  In the second case, the summary's "First Run" section skips the browse-to URL entirely and points at `start.bat` for a manual restart instead — the installer never implies HTTP validation succeeded when it never ran.

`start.bat` itself still exists and is still useful for a *manual* restart later — after a reboot, for instance, since nothing yet keeps DELTA running across one (that's exactly what Phase 5 will add):

```powershell
.\start.bat
```

## Windows Service installation

**Automated.** `setup.ps1` installs and configures the DELTA Windows Service itself (`Install-DeltaWindowsService`, backed by `lib\DeltaInstaller.Service.ps1`) — there is no manual step, and no NSSM/WinSW command to run by hand. This supersedes [§Automatic startup](#automatic-startup) above: the unsupervised detached process described there is no longer used once the service is registered, and the two never run alongside each other.

**After installation, DELTA starts automatically when Windows boots, with no interactive login.** Logging out or disconnecting RDP no longer stops it.

| Property | Value |
|---|---|
| Service name | `DeltaApp` |
| Display name | DELTA Application |
| Startup type | Automatic |
| Runs as | `NT SERVICE\DeltaApp` (per-service virtual account — no password to manage) |
| Wrapper | WinSW, pinned and SHA-256 verified via `.env.installer` (`WINSW_*`) |
| Wrapper location | `<AppRoot>\service\DeltaApp.exe` + `DeltaApp.xml` |
| Depends on | The local PostgreSQL service, when `DATABASE_URL` points at this machine |

**Startup type is plain Automatic, not Automatic (Delayed Start).** DELTA begins starting as soon as the SCM can start it — a production server should not spend a window after every boot installed, healthy, and not yet answering. Ordering is handled by the two mechanisms that actually address it: the `<depend>` element makes the SCM start PostgreSQL first, and the bounded recovery policy below covers the remainder, since a service dependency guarantees PostgreSQL is *Running* rather than already accepting connections. A DELTA that starts a moment too early is retried at 10s / 30s / 60s; deferring every boot to make the first attempt more likely was the more expensive way to buy the same outcome. Readiness is still decided independently — process, then port, then a real HTTP response.

### What the service actually runs

```text
<node.exe> --env-file="<AppRoot>\.env" "<resolved serve CLI>" ./build/server/index.js
```

with `<AppRoot>` as the working directory. Three things about this are deliberate:

- **`node.exe` directly** — not `start.bat` (its trailing `pause` hangs a non-interactive caller forever), and not the `cmd.exe` → `dotenv` → `yarn` → `react-router-serve` chain. That chain is four processes with no parent/child lifetime coupling on Windows, and `dotenv`/`yarn` resolve only through the *User* PATH of whoever ran the installer — which a service identity does not share.
- **The serve CLI path is resolved at install time from the installed package's own `package.json` `bin` field**, never hardcoded. An earlier revision of this document gave the path as `node_modules\@react-router\serve\dist\cli.js`; **that is wrong** for the version actually shipped (`@react-router/serve` 7.18.2 uses `bin.js`), and a hardcoded path produces a service that cannot start.
- **`.env` stays the single source of configuration**, loaded by Node's own `--env-file`. No secret is ever copied into the service definition. The compiled bundle does not read `.env` itself — it only reads `process.env.*` — so something has to load it, and `--env-file` was verified to parse this project's real `.env` identically to `dotenv-cli`.

| Setting | Value | Why |
|---|---|---|
| Working directory | Application root | Relative `uploads`/`logs` paths resolve from here — see [01 — Statelessness](01-runtime-architecture.md#statelessness). |
| Environment | `.env` in the working directory, via `--env-file` | Keeps one source of truth and keeps secrets out of the service configuration. |
| Restart strategy | `<onfailure>` restart at 10s / 30s / 60s, then stop, with a 1-hour reset period | WinSW translates these into **native SCM recovery actions**, so there is exactly one restart mechanism, not two. Bounded by design — no crash-loop storms. |
| Application-level logging | `winston-daily-rotate-file` into `LOG_DIR`, unchanged | The service additionally captures stdout/stderr to `<AppRoot>\logs\DeltaApp.out.log` / `.err.log` / `.wrapper.log`, rolled by size, for anything logged before Winston initializes. |
| Shutdown behavior | **Verified.** Stopping the service delivers `SIGINT` to Node; the application's cleanup handler runs, Winston transports are closed, and the process exits with code 0 — see [06 #5](06-deployment-risks.md#windows-service-shutdown-behavior). |

### Service repair and migration

**A DELTA deployment without a healthy `DeltaApp` registration is a repair condition, not a runtime state.** The service is how DELTA is supported to run, so `setup.ps1` recognises a missing, damaged, misdirected, or disabled registration when it starts and repairs or migrates it, rather than presenting it as one more thing for an administrator to diagnose. Nobody needs to know what WinSW is, or pick "Update DELTA", merely to obtain the service.

The governing rule: **a missing `DeltaApp` service is not a reason to update or reinstall DELTA.** A deployment that already has everything a registration needs — `.env` with `DATABASE_URL`, a valid `PORT`, `node.exe`, `node_modules`, a resolvable `@react-router/serve`, `build\server\index.js`, `logs\` and `uploads\` — is converted in place. No application files are redeployed, no dependencies reinstalled, no configuration rewritten, and the database is never touched.

Detection is split in two so a healthy installation pays nothing: `Get-DeltaServiceRepairCondition` is pure and runs off state the management menu has already read, and the prerequisite survey (`Get-DeltaServicePrerequisiteReport`, which resolves `node.exe` and the serve CLI) runs only once a condition is actually found. Both feed `Get-DeltaServiceRepairPlan`, a single decision table; `setup.ps1` performs the resulting plan by composing the same installation phases a full run uses, never a second implementation of them.

| Condition | Action | Behavior |
|---|---|---|
| No registration at all | Repair | The migration path for deployments predating the service. Announced, then performed. |
| WinSW executable missing | Repair | Re-copied from the verified cache and re-registered. |
| Definition file missing | Repair | Regenerated from the template and re-registered. |
| Definition file present but not parseable | Repair | Same. A service that fails at every boot for a reason no restart fixes must be distinguishable from one that is merely stopped. |
| Registered against a different application directory | Repair | Re-registered against this deployment. |
| Wrong service identity | Repair | Re-registered under `NT SERVICE\DeltaApp`. |
| Startup type drifted (Manual, or Automatic still carrying the delayed-start flag) | Configure | One `sc.exe` start-mode change plus clearing the delayed-start registry value. Nothing is re-registered, rewritten, or restarted — a serving DELTA keeps serving straight through it, with the same `node.exe` PID. |
| **Disabled** | Enable | **Always confirmed, never automatic.** Disabled is the one state that can encode a deliberate "DELTA must not run here". |
| A prerequisite is genuinely missing | Update | Hands off to the existing full installation flow, which already owns restoring it. |
| An unrelated process holds the configured `PORT` | Blocked | Reported with the owning process named, and left running untouched. A service that could not bind would leave the installation worse than it was found. |
| Nothing wrong | None | The ordinary management menu, unchanged. |

A repair is only reported as successful once the service-managed runtime passes the existing readiness verification — process, then port, then a real HTTP round trip. Confirmation is requested wherever proceeding interrupts something visible: a running DELTA (any repair restarts it under the service), a deliberately disabled service, or a hand-off to the longer full-installation flow. Converting a stopped deployment is announced and then simply done.

Repair is idempotent. Once the service is registered, enabled, intact, and correctly configured, a repeated run finds no condition and therefore re-registers nothing, rewrites nothing, and restarts nothing.

#### Disabled after an uninstall

`uninstall.ps1` stops and disables `DeltaApp` — rather than removing it — when the administrator keeps the DELTA application directory, because that uninstall removes Node.js unconditionally and an Automatic service pointed at a missing `node.exe` would fail at every boot forever. That disable is deliberate, and Windows records nothing about intent in the service registration itself, so the uninstall also writes a `ServiceDisabledByUninstall` marker under `HKLM:\SOFTWARE\PreventionWeb\DELTA`.

Re-running `setup.ps1` against that retained deployment recognises it and offers to re-enable it, with the explanation matched to what actually happened: an uninstall-disabled service is described as such, while one disabled outside the installer is described as possibly deliberate. **Neither is re-enabled without confirmation** — no `sc.exe` cleanup by hand is required, and no deliberate decision is silently overturned. In practice the same uninstall also removed Node.js, so the prerequisite survey routes that deployment through a normal update, which reinstalls Node and re-enables the service on the way past. The marker is cleared the moment the service is genuinely back on automatic startup, so it can never outlive the state it describes.

### Administrator operations

The DELTA management menu (`setup.ps1`) reports service state alongside DELTA's own process/port evidence and offers Start / Stop / Restart. Standard Windows tooling works too:

```powershell
Get-Service DeltaApp
Start-Service DeltaApp
Stop-Service DeltaApp
Restart-Service DeltaApp
```

**A running service is not the same thing as a ready application.** `Get-Service` reporting `Running` only means the wrapper is up; DELTA is ready when it is listening on its configured port and answering HTTP. The installer always verifies the second, and the management menu reports both.

> **Note — the reverse proxy is separate.** IIS (`W3SVC`) is a Windows service and starts at boot on its own. NGINX, as installed by `setup-nginx.ps1`, is **not** currently registered as a service and therefore does not restart automatically after a reboot. That is independent of DELTA's own service and is tracked separately.

## Reverse proxy configuration

The application reads `x-forwarded-for`/`x-real-ip` headers directly and derives cookie security from `NODE_ENV` rather than `req.secure` (full detail: [05 — Reverse proxy compatibility](05-windows-compatibility-assessment.md#reverse-proxy-compatibility)) — no Express `trust proxy` setting is needed. **Since DELTA 0.3.3, one proxy-side rule is required for HTTPS: the origin rule below.** Without it every login and form POST through an HTTPS proxy fails with HTTP 400.

```nginx
# http level (C:\nginx\conf\conf.d\*.conf is included inside http {})
map "$scheme|$host|$http_origin" $delta_proxy_origin {
    default $http_origin;
    "~*^https\|delta\.example\.org\|https://delta\.example\.org$" "http://delta.example.org";
}

server {
    listen 443 ssl;
    server_name delta.example.org;

    ssl_certificate     C:/nginx/certs/delta.crt;
    ssl_certificate_key C:/nginx/certs/delta.key;

    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Origin $delta_proxy_origin;
    }
}
```

**This step is not optional.** With `NODE_ENV=production` and no TLS-terminating front end, the browser will refuse the `Secure` session cookie and login will not persist — this is a property of the application, true on every platform, not a Windows-specific bug.

### The origin rule (DELTA 0.3.3 and later; installer v1.0.16)

**Why it is needed.** DELTA 0.3.3 moved to React Router 8. Before any action runs, React Router compares the browser's `Origin` header with the origin of the URL the application rebuilds for the request, unless the host is in the build's `allowedActionOrigins` list. The official builds ship that list empty. `@react-router/serve` never enables Express `trust proxy`, so the URL is always rebuilt as `http://<Host>`, and `X-Forwarded-Proto` is ignored. Behind an HTTPS proxy the browser sends `Origin: https://<host>`, the two never match, and every POST is refused with HTTP 400 before authentication runs. `.data` requests log `Error: Bad Request`. Document POSTs log "`request.url` origin does not match `origin` header" and return a plain `Bad Request`. Direct `http://localhost:<PORT>` access is unaffected because there the origins match. This is a property of the official artifact, not of the installer version: it began with the 0.3.3 builds. It was reproduced in a Windows Server 2022 test environment behind IIS/ARR with TLS.

**What the rule does.** It rewrites the `Origin` header **only** when all three hold: the request arrived over HTTPS, the `Host` is exactly the site's public host name, and the `Origin` is exactly `https://<that host>`. In that one case the header becomes `http://<that host>`, the origin the application rebuilds. Every other value passes through unchanged and is still refused by the application: a foreign origin, a suffix or subdomain lookalike, an explicit port, a path, `null`, or a forged `Host`. No `Origin` at all also passes unchanged and is accepted, as before. CSRF protection stays on, and the header is never stripped. The application, its build, and `dts_shared_binary` are not modified.

| | IIS | NGINX |
|---|---|---|
| Where | The site's `web.config`: rule `DELTA Origin (fixed public origin)`, first in `<rules>` (after any `<clear/>`), before the proxy rule | `delta.conf`: a `map` at http level, plus `proxy_set_header Origin $delta_proxy_origin;` in every HTTPS `location` that proxies to DELTA |
| Conditions | `{HTTPS}` = `^on$`, `{HTTP_HOST}` = `^<host>$`, `{HTTP_ORIGIN}` = `^https://<host>$` (all anchored, the host regex-escaped) | Map key `"$scheme\|$host\|$http_origin"` against `~*^https\|<host>\|https://<host>$` |
| Action | Set server variable `HTTP_ORIGIN` = `http://<host>`, action `None` (rule evaluation continues to the proxy rule) | The map value replaces the forwarded `Origin` header; `default $http_origin` passes everything else through |
| Prerequisites | `HTTP_ORIGIN` in the machine-wide `allowedServerVariables` (next to the X-Forwarded variables; site-level declaration fails with 500.52), and ARR `preserveHostHeader=True` (without the original Host the rule cannot help) | `proxy_set_header Host $host;` (the templates already set it) |
| Validated | Windows Server 2022 test environment, IIS 10 + ARR 3.0 with TLS, installer v1.0.15 baseline, official 0.3.4. The installer's in-place repair of a customised v1.0.15 site passed every acceptance check: admin and regular-user logins through HTTPS in both request modes, wrong passwords reaching authentication, negative origin cases (cross-site, suffix and subdomain lookalikes, `null`, explicit port, forged Host), custom rules and bindings kept, backup, rollback on a failed write, repeated runs unchanged, HTTPS-only including a TLS-offload request, and an HTTPS binding round trip that restores the file byte for byte, also for a file with mixed line endings | nginx 1.29.2 for Windows with TLS in the same environment, IIS stopped. The installer's in-place repair of a v1.0.15 `delta.conf` with custom additions passed every acceptance check (35 of 35): admin and regular-user logins through HTTPS in both request modes, the same negative origin cases, `nginx -t` and reload, backup, rollback on a failed write, repeated runs unchanged, custom location and header kept, and the port-80 redirect |

Known limits, by design:
- The site must have exactly one public host name. Reaching it by IP address or under a second name is not covered, and such requests keep failing.
- If the host name changes, the rule must change with it. setup-iis.ps1, setup-nginx.ps1 and setup.ps1 all regenerate or update it from the configured name.
- An `Origin` of `http://<host>` is accepted with or without the rule: the application rebuilds that origin itself. A browser sends it only for a page served over plain HTTP from the same host. Serving HTTPS only closes that path; see [§Proxy topology and HTTPS-only](#proxy-topology-and-https-only-installer-v1016). HSTS would be the follow-up, and is not part of this release.

**How the installer applies it.**
- **Fresh configuration:** `templates\iis\web.config` and `templates\nginx\delta-https.conf` carry the rule, filled in from the configured website domain. setup-iis.ps1's ARR phase permits `HTTP_ORIGIN` along with the X-Forwarded variables. The plain-HTTP NGINX template needs no rule.
- **Existing configuration (setup.ps1):** after every install, update or reinstall run, and once it has registered the deployment, setup.ps1 detects the front ends that send traffic to this DELTA (`Invoke-DeltaReverseProxyOriginRepair`, `lib\DeltaReverseProxy.Origin.ps1`):
  - IIS: every site whose root `web.config` holds a rewrite rule targeting `localhost`, `127.0.0.1` or `[::1]` on DELTA's `PORT`.
  - NGINX: the installer's own `C:\nginx\conf\conf.d\delta.conf`, identified by its template marker.

  For each recognised configuration it first classifies the topology ([§Proxy topology and HTTPS-only](#proxy-topology-and-https-only-installer-v1016)) and stops for that configuration if the topology is not one it can handle. Otherwise it changes **only the origin rule and, for IIS where it applies, the HTTPS-only rule**, using the steps below. A proxy problem never undoes the DELTA deployment and never stops setup; it is reported in a "Reverse Proxy Login Compatibility" section.
  1. **Back up.** The file is copied to `<AppRoot>-backups\proxy-origin-<timestamp>\`, with a `RESTORE.txt`. The copy goes outside every web root and outside `conf.d`, where NGINX would load a `*.conf` copy. `applicationHost.config` is copied too when the allow-list must change.
  2. **Edit in place.** The IIS rule is inserted through the XML document model, or replaced where it is outdated or misplaced. The NGINX map and header are inserted at parsed positions. Every other rule, map, location, header, comment and binding is kept, along with line endings, indentation, the XML declaration and a byte-order mark.
  3. **Validate.** The file must re-read as current. For IIS, IIS itself must report the rule ahead of the proxy rule, and `HTTP_ORIGIN` must read back as permitted. For NGINX, `nginx -t` must pass, and a running NGINX is reloaded and must still be running.
  4. **Roll back** on any failure. The file is restored byte for byte, an `HTTP_ORIGIN` entry added by the run is removed, and a running NGINX is reloaded onto the restored file.

  The same check runs, asked rather than automatic, when the management menu opens (`setup.ps1` → M). doctor.ps1 and setup-iis.ps1 report a missing rule and offer the same targeted repair. They regenerate `web.config` only when the proxy rule itself is broken, as before.
- **Not changed automatically (reported with the reason):**
  - proxy rules at server level (`globalRules`) or in `applicationHost.config` `<location>` sections;
  - a proxy rule inside a `<location>` element, or rules loaded through `configSource`;
  - more than one rule proxying to DELTA;
  - another rule that already sets `HTTP_ORIGIN`, or a custom `Origin` header in NGINX;
  - a site with no host name, or more than one host name, in its bindings;
  - a host name that is not a plain DNS name or IPv4 address;
  - ARR `preserveHostHeader=False`: it is a server-wide setting, so setup.ps1 leaves it to setup-iis.ps1;
  - NGINX: more than one TLS server block, a `server_name` that is not one exact host, a DELTA `location` that relies on inherited `proxy_set_header` directives (adding one there would drop them), any other NGINX file that proxies to DELTA, or a `delta.conf` without the template marker.

  Nothing in these cases is modified. The report names the file and the reason, and the rule above is the manual fix.

### Proxy topology and HTTPS-only (installer v1.0.16)

Before changing a recognised configuration, setup.ps1 (and setup-iis.ps1 after it configures a certificate) classifies how TLS reaches DELTA. Two inputs are used: the proxy's own configuration (IIS bindings and certificate store, or NGINX server blocks) and `PUBLIC_URL` from DELTA's `.env`. Nothing is probed on the network.

| Topology | Recognised by | Origin rule | HTTPS-only |
|---|---|---|---|
| **TLS at the proxy** (browsers, or a front end that re-encrypts, connect to IIS/NGINX over HTTPS) | IIS: an `https` binding that serves the site's host and whose certificate is present in the machine store. NGINX: a TLS server block for the host | added or updated | **IIS:** rule `DELTA HTTPS only`, added only when the site also has an `http` binding for that host and no existing rule already redirects to `https://`. **NGINX:** the HTTPS template's port 80 server already returns 301. An existing `delta.conf` whose port 80 server proxies instead is reported, not changed |
| **Plain HTTP only** | No TLS at the proxy, and `PUBLIC_URL` is not `https://<host>` | added (inert until HTTPS exists) | none: there is nothing to redirect to |
| **TLS terminated upstream** (a WAF or load balancer decrypts and forwards plain HTTP) | No TLS at the proxy for the host, but `PUBLIC_URL` is `https://<host>` | **stop**: nothing is changed and the configuration is reported | none: redirecting there would loop |
| **Ambiguous** | An `https` binding whose certificate is missing from the store, a site with zero or several host names, or any layout listed under "Not changed automatically" | **stop**: nothing is changed and the configuration is reported | none |

Why "TLS terminated upstream" stops: the proxy cannot see the upstream TLS, so the origin rule's HTTPS condition never matches. Logins through that path keep failing until the front end forwards over HTTPS (re-encrypts) to the proxy. Then the configuration becomes "TLS at the proxy" and is handled automatically. Rewriting `Origin` based on a forwarded header instead would widen the validated rule, so it is left to a deliberate, separate decision.

The IIS HTTPS-only rule, placed first in `<rules>`:

```xml
<rule name="DELTA HTTPS only" stopProcessing="true">
    <match url="(.*)" />
    <conditions logicalGrouping="MatchAll" trackAllCaptures="false">
        <add input="{HTTPS}" pattern="^off$" />
        <add input="{HTTP_HOST}" pattern="^delta\.example\.org$" />
        <add input="{HTTP_X_FORWARDED_PROTO}" pattern="^https$" negate="true" />
    </conditions>
    <action type="Redirect" url="https://delta.example.org/{R:1}" appendQueryString="true" redirectType="Permanent" />
</rule>
```

- It redirects only plain-HTTP requests for exactly the public host. Requests for other hosts on a shared binding are untouched.
- The `X-Forwarded-Proto: https` exclusion keeps a TLS-offloading front end from looping. Such requests are served rather than redirected, and they still cannot log in (see above).
- A client that sends the header itself only avoids its own redirect. It gains nothing it could not get from plain HTTP.
- The redirect is permanent (301), as in the NGINX template.
- If a site later loses its HTTPS binding or certificate, the next setup.ps1 run removes `DELTA HTTPS only`, so the site never redirects to an HTTPS endpoint that no longer exists.
- NGINX: the HTTPS template's port 80 server redirects unconditionally (released behaviour, unchanged). A front end that terminates TLS must forward to port 443, re-encrypting, which the origin rule needs anyway; otherwise it loops on port 80.

### Compatibility and retirement (the origin rule is temporary)

The origin rule works around a property of the official runtime: React Router 8 with `allowedActionOrigins` empty and no proxy trust. It is not meant to stay. A future DELTA may set allowed origins or honour `X-Forwarded-Proto`. **On a runtime that honours `X-Forwarded-Proto`, the rule becomes harmful.** That runtime rebuilds `https://<host>`, the rule still rewrites the browser's origin to `http://<host>`, and every login would fail again. So the rule must disappear at the moment the runtime changes, and only then.

**Compatibility, as validated:**

| Runtime | Needs the origin rule behind an HTTPS proxy |
|---|---|
| DELTA 0.3.2 and earlier (React Router 7) | No (the problem began with 0.3.3); the rule is harmless there |
| DELTA 0.3.3, 0.3.4 (React Router 8, official builds) | **Yes**: verified for 0.3.4 by reproduction and fix, and for 0.3.3 from production logs |
| Later releases | Not assumed. Decided per deployment by the runtime check below, never by version number |

**Installer-managed identities.** Only these are ever added, updated or removed:
- IIS: the rules named `DELTA Origin (fixed public origin)` and `DELTA HTTPS only`.
- NGINX: the `map` that defines `$delta_proxy_origin`, every `proxy_set_header Origin $delta_proxy_origin;`, and the marker comments directly above them, whose first line names `DELTA Origin (fixed public origin)`.

Anything else, including a rule an administrator changed, is never removed.

**Runtime check (behaviour, not version).** Whenever setup.ps1 evaluates the proxies (after every install or update, and from the management menu), it sends one dummy login POST (`/en/user/login.data`) to DELTA on localhost. The POST carries exactly the headers a proxy forwards (`Host`, `X-Forwarded-Proto: https`, `X-Forwarded-Host`, `X-Forwarded-Port`) and `Origin: https://<host>`, without the rewrite. It has no valid credentials and no CSRF token, so it can never sign anyone in or create a session.
- **Origin refusal (rejected):** the runtime still needs the rule (today's runtimes). The check uses the single-fetch `.data` request, which a refusal answers with status 400 and a sanitized server error. Any other server error is read the same way, so the outcome stays on the safe side. The rule is added or kept as described above.
- **CSRF or credential error (accepted):** the origin check passed on its own, so the runtime handles the proxy. The rule is **not added**, and an existing installer-managed rule is **retired**.
- **No usable answer (DELTA stopped, an error):** nothing about the rule is changed, and the validated behaviour stays in place.

Each rejected check leaves one "origin does not match" line in DELTA's error log. That is expected.

**Retirement procedure (reversible).** It is automatic after an approved install or update, asked first from the management menu, and report-only in Check mode.
1. Back up the file (`<AppRoot>-backups\proxy-origin-<timestamp>\…before-retirement`, with `RESTORE.txt`). Backups are never deleted.
2. Remove only the exact installer-managed rule. A changed rule is refused and reported.
3. Validate:
   - the file re-reads without the rule;
   - IIS no longer reports it, or for NGINX `nginx -t` passes and the reload leaves it running;
   - **a login POST through the proxy over HTTPS passes the origin check without the rule.** This is the same dummy POST, sent to the local proxy for the public host.
4. On any failure, restore the file byte for byte (and reload NGINX), and re-check and report the login path. A stopped NGINX is not retired, because the login path could not be validated.

The `DELTA HTTPS only` rule and the `HTTP_ORIGIN` allow-list entry stay: HTTPS-only is not part of the workaround, and the allow-list entry is harmless on its own. To restore a retired rule by hand, use the backup and `RESTORE.txt`, or run setup.ps1 on a runtime that needs it again.

**Templates.** They keep the rule until an installer release is validated against a runtime that no longer needs it. A fresh configuration on such a runtime would be corrected by the next setup.ps1 or setup-iis.ps1 run through the same check and retirement. Removing the rule from the templates is then a deliberate installer change, made with the version that proves it, not a guess.

**Upstream.** The lasting fix belongs in DELTA itself: configurable `allowedActionOrigins`, or honouring `X-Forwarded-Proto`. The runtime check detects either, without a release-specific switch.

## Current limitations (as assessed)

These are carried forward from [05](05-windows-compatibility-assessment.md) and [06](06-deployment-risks.md) — listed here so this guide doesn't imply more certainty than currently exists:

- No end-to-end Windows Server deployment has been executed yet; everything above reflects static analysis plus standard platform practice, not an observed run. See [07 — Proof of Concept](07-windows-poc.md).
- The shipped `.bat` scripts have real correctness gaps (quoting, PATH, `--force`, blocking `pause`) — see [06 #2](06-deployment-risks.md#installation-tooling-gaps).
- Graceful shutdown under a Windows Service has not been confirmed to actually invoke the app's cleanup handler — see [06 #5](06-deployment-risks.md#windows-service-shutdown-behavior).
- No `yarn.lock` ships with the artifact, so installs are not currently reproducible — see [06 #1](06-deployment-risks.md#no-yarnlock).
