# Changelog

All notable changes to the DELTA Windows Installer will be documented in this file.

## [1.0.16] - candidate, not released

### Fixed

- Logins through an HTTPS reverse proxy (IIS or NGINX) failed with HTTP 400 "Bad Request" on DELTA 0.3.3 and later.
  - DELTA's form protection compares the browser's `Origin` header with the plain-HTTP address the application sees behind the proxy, so every login and form submission through HTTPS was refused before the credentials were checked.
  - Direct access on the server (`http://localhost:<PORT>`) was not affected.
  - The cause is in the official DELTA builds from 0.3.3 on, not in a particular installer version.

### Added

- The reverse-proxy origin rule. The proxy rewrites the `Origin` header only when it is exactly the site's own public HTTPS address, for an HTTPS request to that host. Every other value is passed on unchanged and is still refused by DELTA, so the protection stays on. See `docs\02-windows-installation.md`, "The origin rule".
  - New IIS and NGINX configurations get the rule from the templates. `setup-iis.ps1` also permits the `HTTP_ORIGIN` server variable machine-wide, next to the forwarded headers.
  - `setup.ps1` brings an existing IIS site or installer-generated NGINX `delta.conf` that proxies to DELTA up to date automatically after an install or update:
    - Only the origin rule is inserted or updated. Every other rule, header, location and binding is kept.
    - The current file is backed up to `<AppRoot>-backups\proxy-origin-<timestamp>\` with restore instructions.
    - The change is validated by IIS itself, or by `nginx -t` and a reload.
    - Any failure restores the previous file exactly.
    - Layouts that cannot be edited safely are reported with the reason and left unchanged. This covers server-level rules, more than one host name, a custom `Origin` header, and ARR `preserveHostHeader` turned off, among others.
    - A proxy problem never undoes or stops the DELTA update.
  - The management menu (`setup.ps1` → M) offers the same repair when it finds a configuration without the rule.
  - `doctor.ps1` and `setup-iis.ps1` report a missing rule and offer the same in-place repair.
- HTTPS-only for IIS: when a site terminates TLS itself (an HTTPS binding with its certificate) and also has an HTTP binding for the same host, plain-HTTP requests for that host are redirected permanently to HTTPS.
  - The redirect is the rule `DELTA HTTPS only`, added in place by `setup.ps1` and by `setup-iis.ps1` after it configures a certificate.
  - Requests marked `X-Forwarded-Proto: https` by a TLS-offloading front end are not redirected, so there is no loop.
  - An administrator's own HTTPS redirect is respected.
  - The rule is removed again if the site loses its HTTPS binding.
  - The NGINX HTTPS template already redirected port 80.
- Topology check before any proxy change. Two cases stop with a report and change nothing: TLS terminated by a front end that forwards plain HTTP (`PUBLIC_URL` is https but the proxy has no TLS for the host), and an HTTPS binding whose certificate is missing. In these topologies the origin rule cannot work, and a redirect could loop.
- The origin rule is treated as temporary. setup.ps1 checks the running DELTA's behaviour, not its version, before adding or keeping it, using a dummy login with the proxy's forwarded headers.
  - If a future runtime handles the reverse proxy itself, the rule is not added, and an existing installer-managed rule is retired.
  - Retirement removes only the exact installer-managed rule, keeps a backup, and confirms afterwards that logins still pass through the proxy. If that check fails, the rule is restored.
  - A rule changed by hand is never removed.
  - See `docs\02-windows-installation.md`, "Compatibility and retirement".
- `tools\test-delta-reverse-proxy-origin.ps1` covers the rule's patterns, the in-place edits of `web.config` and `delta.conf` (including the v1.0.15 layouts and custom configurations), the templates, and backup and rollback.

### Security

- `SESSION_SECRET` is now unique to each installation. Until v1.0.15 a fresh installation copied the example value from `.env.example`.
  - A fresh installation gets a newly generated secret: 48 random bytes from the operating system's cryptographic random generator, base64url-encoded. `.env.example` now carries only a placeholder.
  - An update replaces the secret only when it is missing, empty, the placeholder, or a value that was published: the former `.env.example` example or DELTA's development default. An operator's own value is never changed. A value shorter than 32 characters is kept, with a warning.
  - After a replacement everyone signed in to DELTA must sign in again once. Setup says so during the run and on the completion screen. No data is changed.
  - The secret is never shown or logged. The `.env` is backed up first, and a failed update that restores the previous application files restores the previous `.env` with them.
  - The copies of `.env` inside the pre-deployment backup, and a `.env` put back by an automatic restore, are now restricted to Administrators and SYSTEM, like `.env` itself.
  - `tools\test-delta-session-secret.ps1` covers detection, generation, fresh install, update, idempotency, Recreate, the backup, the permissions, and that no secret reaches the console.
- The recommended Node.js baseline is now **24.24.0**, the 24.x LTS ("Krypton") release of the Node.js December 9, 2026 security releases (highest severity on the 24.x line: HIGH). It was 24.22.3.
  - An older Node.js is offered the upgrade, as before. An installed Node.js that is equal to or newer than 24.24.0, including a newer major, is kept and never downgraded.
  - The MSI digest comes from the release's signed `SHASUMS256.txt`, and setup still verifies it before running the MSI.
  - The critical `JSON.parse` advisory of December 2026 affects Node.js 26 only. Node.js 24 is not affected.

## [1.0.15]

Adds support for DELTA v0.3.4 and fixes the PostGIS download URL.

## [1.0.14]

### Changed

- The pinned Node.js version is now a recommended security baseline rather than an exact requirement. The baseline is now Node.js **24.22.3**, the 24.x LTS security release of 2026-11-10.
  - An installed Node.js that is equal to or newer than the baseline is kept, and is never downgraded.
  - A newer major version (25.x, 26.x, …) is kept with a warning that it has not been validated.
  - An older Node.js gets a warning and an offer to upgrade. Declining continues the installation with the existing runtime.
- Setup now stops for Node.js only when no usable Node.js runtime is available, never because of the version number alone. If an upgrade fails but the existing runtime still works, setup continues with a warning and does not report the upgrade as done.
- The Node.js decision (detection, the upgrade prompt, obtaining and verifying the installer) now happens before a running DELTA is stopped. A declined upgrade or a failed download no longer leaves DELTA stopped.
- `DELTA_VERSION` in `.env.installer` is back in step with the installer version.
- The database schema gate is now read from the runtime artifact being deployed, instead of being hard-coded at schema 0.2.3:
  - The target schema comes from the artifact's `dts_db_schema.sql`.
  - The migration path comes from the artifact's own `upgrade_database.sql` chain.
  - Both are validated before anything changes. A missing, ambiguous or incomplete chain stops setup.
  - A database that is newer than the artifact, or at an unknown version, is refused, so a schema is never downgraded.
- Database migrations now run as a single transaction that is verified before it commits. A failed migration leaves the database exactly as it was.
- Every database decision is now made before any application file is replaced: the database name, Upgrade, Recreate or Keep, and the migration plan. An existing deployment's database is also checked read-only before DELTA is stopped. "Keep the existing database" is only accepted when it already matches the new runtime.
- On an existing installation, setup's first screen no longer requires choosing "1. Update DELTA":
  - It first checks, read-only, the registry, the application directory and runtime version, `.env`, the database schema, and whether DELTA runs as the Windows service or the legacy way.
  - It then shows the installed and target versions with one proposed operation and asks for confirmation. Declining changes nothing.
  - Incomplete or ambiguous installations get no default operation.
  - The previous menu (Update, Reinstall, service repair, Start/Stop and maintenance) is still available as "M".
- Setup now reports an update as complete only after it has verified the deployed runtime version, the database schema, the service and HTTP. The completion screen shows the runtime and schema before and after. A downloaded artifact is reported as staged until it is actually deployed.

### Added

- The Node.js installer is now verified against its official SHA-256 checksum (`NODE_SHA256`, mandatory) before it runs. This applies to cached, reused and freshly downloaded copies alike. A copy that fails verification is never run.
- `tools\test-delta-node-version-policy.ps1` covers the Node.js version policy, the checksum verification and all three Node.js validation gates.
- Before an update replaces any files, setup takes verified backups under `<AppRoot>-backups\<timestamp>\`:
  - the deployed runtime, checked with robocopy;
  - the database, as a `pg_dump` archive that is read back to confirm it;
  - a `RECOVERY.txt` with the exact rollback commands.
- If an update fails after the new files are deployed but before the database changes, setup restores the previous application files automatically. Once the database has been migrated, setup never rolls the code back on its own. Instead it explains the two options: fix the problem and re-run setup, or restore the database and the files together.
- Recovery also restores how DELTA was launched before the update:
  - The runtime backup includes the Windows service files of a service-managed deployment, and those files are restored with it.
  - When the previous deployment ran without a Windows service, the service registered during the update is removed and DELTA is started the way it ran before.
  - The printed rollback steps and `RECOVERY.txt` cover both cases.
- Updates keep the existing configuration (`.env`), uploads and logs. The runtime backup and restore never overwrite or delete `uploads\` or `logs\`.
- `RuntimeVersion` and `SchemaVersion` are recorded under `HKLM\SOFTWARE\PreventionWeb\DELTA` after a verified activation.
- `tools\test-delta-installation-detection.ps1` covers installation-state detection, the proposed operation, cancelling, the legacy v1.0.11 baseline, and incomplete and ambiguous states.
- `tools\test-delta-database-migration.ps1` covers the schema contract against the official 0.2.3, 0.3.1, 0.3.2 and 0.3.3 artifacts, migration planning, the transactional migration, the backups, and recovery. An opt-in `-LiveDatabase` mode runs a real 0.2.3 to 0.3.3 migration, a failure rollback and a backup restore against scratch databases.

### Fixed

- Running the installer on a machine that already had a newer Node.js than the pinned version failed with MSI error 1603, because Windows Installer refuses to downgrade. Setup now keeps the newer version instead.
- No installer could install or update to a 0.3.x DELTA runtime. A fresh install stopped with "schema version '0.3.1' ... does not recognize". An update over a database at 0.2.3 reported "already current" without migrating it, and would have started 0.3.x code on the old schema.

## [1.0.13]

### Added

- DELTA now runs as a Windows Service (`DeltaApp`) and starts automatically after a server reboot, without requiring an interactive user session.
- Added automatic recovery for dependency installation failures caused by certificate trust issues. When detected, the installer can optionally retry with strict SSL verification temporarily disabled, with administrator confirmation.
- Dependency installers can now be reused from neighbouring installer directories when available, reducing unnecessary downloads between installer releases.

### Changed

- DELTA Start, Stop, and Restart operations now use the Windows Service when available.

### Fixed

- Increased the Yarn dependency download timeout to improve installation reliability on slower or unstable networks and reduce `ESOCKETTIMEDOUT` failures.
- Improved protection of DELTA environment configuration files containing application credentials.

## [1.0.12]

### Changed

- The generated `.env` now defaults `PUBLIC_URL` to `http://localhost:3000`, matching the default `PORT`, so a fresh installation is usable immediately without editing configuration. Set `PUBLIC_URL` to the externally-visible address before exposing DELTA publicly.
- When the installer has to move DELTA onto a different backend port, it now keeps that localhost `PUBLIC_URL` in step with the new port. A `PUBLIC_URL` that has been customized — a public domain, any `https://` address, or any other non-default value — is never rewritten, and existing installations keep their configuration on update.

### Fixed

- Improved DELTA startup verification to prevent false setup failures during longer first-run initialization.

### Added

- Added DELTA Start, Stop, and Restart controls to the management menu.
- Added DELTA Access Guide with local application, administrator, and user login URLs.
- Added Email / SMTP configuration with support for `file` and `smtp` transports.