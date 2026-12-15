# Database

**Status:** Conceptual + procedural reference, platform-independent. Windows- and Linux-specific installer steps live in [02](02-windows-installation.md) and [03](03-linux-installation.md); this document covers what's true regardless of OS.
**Related:** [01 — Runtime Architecture](01-runtime-architecture.md) · [06 — Deployment Risks](06-deployment-risks.md#utf-8-and-locale-at-database-creation)

---

## Required components

| Component | Version basis | Required? |
|---|---|---|
| PostgreSQL | Schema was dumped from **16.6** (`dts_database/dts_db_schema.sql:5-6`) | Yes |
| PostGIS | `CREATE EXTENSION IF NOT EXISTS postgis` (`dts_db_schema.sql:37`) | Yes — see below |
| pgcrypto | `CREATE EXTENSION IF NOT EXISTS pgcrypto` (`dts_db_schema.sql:23`) | Yes — bundled with core PostgreSQL, no extra install |

No other extensions appear anywhere in the schema.

## Why PostGIS is mandatory

This is not a defensive dependency or a leftover from an earlier design — the schema defines real spatial columns:

```sql
geom public.geometry(Geometry,4326)   -- dts_db_schema.sql:650
bbox public.geometry(Geometry,4326)   -- dts_db_schema.sql:651
```

`4326` is WGS 84 (standard latitude/longitude). These columns back the application's mapping features, consistent with the `ol` (OpenLayers) client dependency and the `@turf/*` geometry-processing dependencies in `package.json`. `CREATE EXTENSION` only *registers* an already-installed extension — it cannot install PostGIS itself, so the target PostgreSQL instance must have the PostGIS package present at the OS level before schema initialization runs. This applies identically on Windows and Linux.

## Connection model

The application connects over plain TCP via a single `DATABASE_URL` connection string, consumed directly by Drizzle ORM (`build/server/index.js:1386`). There is no Unix-domain-socket dependency and no OS-conditional connection logic — `DATABASE_URL` is the only thing that needs to be correct:

```text
DATABASE_URL=postgresql://<user>:<password>@<host>:<port>/<database>
```

The application throws synchronously at startup if `DATABASE_URL` is unset.

## Initialization (fresh install)

Schema initialization is two steps, wrapped by `init_db.sh`/`init_db.bat`:

1. `createdb` — creates an empty database.
2. `psql -f dts_database/dts_db_schema.sql` — loads the full schema dump (extensions, types, functions, tables, and seed/reference data such as hazard taxonomies), and seeds `dts_system_info.version_no` - the schema version the artifact's runtime expects (`0.2.3` in the 0.2.3 artifact, `0.3.1` in 0.3.1 **and 0.3.2**, `0.3.3` in 0.3.3, `0.3.4` in 0.3.4). The package version and the schema version are different facts: 0.3.2 changed no schema.

**Super-admin account.** Up to 0.3.3 the schema seeds one super admin, `admin@admin.com`, with a known default password, which the installer then replaced. From **0.3.4** the schema seeds **no** super admin, and ends with `\ir 20261209120000_disable_legacy_super_admin_password.sql` (a post-chain step, see below), which on a fresh database only records itself in `delta_migrations.applied`. The installer therefore **creates** the administrator account after the restore (`init_db.ps1`, `INSERT ... ON CONFLICT (email) DO UPDATE`, see [§Administrator account](#administrator-account)). Because `psql` resolves `\ir` relative to the script's own directory, the include works as long as the file is deployed next to `dts_db_schema.sql`, which `init_db.ps1` runs in place.

Platform-specific invocation (prompts, exact command syntax) is documented in [02 §Database initialization](02-windows-installation.md#database-initialization) and [03 §Database initialization](03-linux-installation.md#database-initialization) — this document covers only what the SQL itself does.

`dts_system_info` is the single source of truth for schema version; the upgrade mechanism reads `version_no` from this table to decide what to apply next.

## Upgrade mechanism

`upgrade_database.sql` is a **self-selecting migration chain**. It reads `version_no` from `dts_system_info` and, for each recognized version, uses `psql`'s `\if`/`\gset` meta-commands to conditionally `\ir` (include relative) the matching incremental SQL file:

| From | To | File |
|---|---|---|
| 0.1.1 | 0.1.3 | `upgrade_from_0.1.2_to_0.1.3.sql` *(filename/version naming mismatch is documented inline in the SQL itself)* |
| 0.1.3 | 0.2.0 | `upgrade_from_0.1.3_to_0.2.0.sql` |
| 0.2.0 | 0.2.1 | `upgrade_from_0.2.0_to_0.2.1.sql` |
| 0.2.1 | 0.2.2 | `upgrade_from_0.2.1_to_0.2.2.sql` |
| 0.2.2 | 0.2.3 | `upgrade_from_0.2.2_to_0.2.3.sql` |
| 0.2.3 | 0.3.0 | `upgrade_from_0.2.3_to_0.3.0.sql` *(0.3.1 artifact onward)* |
| 0.3.0 | 0.3.1 | `upgrade_from_0.3.0_to_0.3.1.sql` *(0.3.1 artifact onward)* |
| 0.3.1 | 0.3.3 | `upgrade_from_0.3.1_to_0.3.3.sql` *(0.3.3 artifact)* |
| 0.3.3 | 0.3.4 | `upgrade_from_0.3.3_to_0.3.4.sql` *(0.3.4 artifact; checked against a pre-release build)* |

After the last block, the 0.3.4 artifact's `upgrade_database.sql` has one **unconditional** line, outside any `\if`: `\ir 20261209120000_disable_legacy_super_admin_password.sql`. psql runs it on every upgrade, whatever version the chain started from. This is a **post-chain step** (below).

This table describes the official artifacts up to 0.3.3 (checked against the published GitHub release assets). The installer does not rely on it: since v1.0.14 it reads the chain from whichever artifact it deploys (below).

These `\if` meta-commands are interpreted by `psql.exe`/`psql` itself, not by the calling shell — behavior is identical whether invoked from Bash or from `cmd.exe`/PowerShell, since the same binary does the branching either way. This is one of the few pieces of tooling in the artifact that is genuinely OS-agnostic without modification.

### The installer's schema gate (v1.0.14: artifact-driven)

`upgrade_database.sql` itself is unmodified and untouched by the installer tooling. What changed in installer v1.0.14 is how the installer decides what the chain must achieve. Up to v1.0.13, `upgrade_database.ps1` hard-coded a latest schema of `0.2.3` and the list `0.1.1, 0.1.3, 0.2.0, 0.2.1, 0.2.2`. Two consequences followed, both reproduced in testing:

- every 0.3.x artifact was refused on a fresh install (`schema version '0.3.1' ... does not recognize`);
- an update to 0.3.x over a database at 0.2.3 reported "already current", ran no migration, and would have activated 0.3.x code on the 0.2.3 schema.

Since v1.0.14 the gate is **derived from the artifact being deployed** (`lib\DeltaDatabaseMigration.ps1`):

- **Target schema** = the `version_no` of the single `INSERT INTO public.dts_system_info` in that artifact's `dts_db_schema.sql`. The column is located by name from the `CREATE TABLE` (0.2.3 puts it fourth, 0.3.x second). `package.json`'s version is reported but never used as the schema version.
- **Migration path** = the artifact's own `upgrade_database.sql`, parsed against the strict grammar it uses (`SELECT (version_no='X') ... \gset` / `\if` / `\ir <step>` / `\endif`, plus `\echo`, `\encoding`, `SHOW client_encoding`, comments). Each step's destination is read from the step file's own `SET version_no = 'Y'`. The path for a database is simulated exactly as psql runs the file, top to bottom.
- **Post-chain steps** = unconditional `\ir <file>.sql` lines **after the last chain block**, outside any `\if` (first used by DELTA 0.3.4). The contract accepts one only if: it comes after the last chain block (never before, between, or inside one, and never between a version `SELECT` and its `\if`); its name is a plain file name inside `dts_database` (no `..`, no path separator) and the file exists; the file contains no psql meta-command, never sets `version_no` and never writes `dts_system_info`; it is **ledger-guarded**: it checks `delta_migrations.applied` for its own name before acting and records exactly one name there (`INSERT INTO delta_migrations.applied (name) VALUES ('<name>')`), which is how the installer tells whether a database has it; and any custom session setting it reads (`current_setting('x.y')`) is one the installer knows how to ask the operator for (today only `delta.legacy_super_admin_password`). Every `\ir` in `dts_db_schema.sql` must name a declared post-chain step. Post-chain files are part of the contract **fingerprint**, so a deployed copy that differs from the verified staged one is refused like any step file.
- **Fail closed.** The contract is invalid, and nothing is deployed or migrated, if any of these hold: a line outside the grammar; a step file that is missing, outside `dts_database`, sets no version or several, or contains psql meta-commands; a step that goes backwards; two blocks for one version; a version `SELECT` never followed by its `\if`; a post-chain include or file that breaks any rule above; a seed that is missing, repeated, `COPY`-format, or not a version, or that includes anything but a declared post-chain step; or any starting version whose chain does not end on the seed.

The decision for a database (`Resolve-DeltaSchemaMigrationPlan`, given the database's post-chain ledger from `Get-DeltaPostChainState`):

| Database | Action |
|---|---|
| does not exist | **Initialize** from `dts_db_schema.sql`; `init_db.ps1` verifies it landed on the target, with the post-chain steps the schema includes recorded |
| at the target schema, every post-chain step recorded | **Current** - nothing runs |
| at the target schema, a post-chain step **not** recorded | **Migrate**, post-chain only (`PostChainOnly`): no chain block fires, the post-chain steps run, with the same verified backup, single transaction and verification as any migration. Keep is refused until it has run. |
| a version the chain carries to the target | **Migrate** |
| newer than the target | **Blocked** - never downgrade a schema, never run older code on a newer one |
| a version with no block | **Blocked** (unknown) |
| chain starts but stops short | **Blocked** (broken chain) |
| no `dts_system_info`, or not exactly one readable row | **Blocked** |

**Migration is one transaction.** `Invoke-DeltaSchemaMigration` runs the artifact's own `upgrade_database.sql`, followed by a generated verification script, with `psql --single-transaction` and `ON_ERROR_STOP=on`. The verification script raises an exception unless `dts_system_info` holds exactly one row at the target **and** every post-chain step's name is recorded in `delta_migrations.applied`. So either the database lands on the target with every post-chain step recorded, or the whole run, every included step, is rolled back. After the run the installer re-reads both the version and the ledger, and reports success only if both match.

### Post-chain steps and operator input (DELTA 0.3.4)

The 0.3.4 post-chain step `20261209120000_disable_legacy_super_admin_password.sql` disables password login for super-admin accounts still using the former default password. When it has not run yet and **any** `public.super_admin_users` row has a non-empty password, it requires the former default password as the session setting `delta.legacy_super_admin_password`. It checks that value against a fixed verifier **before** changing anything, and raises otherwise. Note that an installer-created install whose admin password was already changed still needs the value: its account is simply not matched, so nothing is blanked.

| Situation | What the installer does |
|---|---|
| Before migrating, the ledger has no row for the step and a password account exists (`Get-DeltaPostChainState`) | `setup.ps1` warns at the plan stage; `upgrade_database.ps1` asks for the value with `Read-Host -AsSecureString`, explaining that it is the former default super-admin password from the operator's authorized release records (DELTA installation guide). |
| The step raises *requires operator input* (for example, a case the pre-check could not see) | Mapped to a plain message; the run was rolled back, the database is unchanged, the operator is asked and the run is retried. |
| The step raises *Incorrect former default super-admin password* | "Not the former default super-admin password; rolled back; unchanged". Asked again: 3 attempts in total, then setup stops with the database unchanged (and the previous files restored automatically, as for any rolled-back migration). |
| Empty input | Cancel: nothing is run, the database is unchanged. |
| Nobody can be asked (`-NonInteractive`, a service or scheduled task) | Stops before migrating, database unchanged. A remote session (PowerShell Direct / WinRM) does prompt: the masked prompt appears on the caller's console. **There is no unattended way to supply the value**: setup has no parameters, and no value is ever read from a file, an argument or the environment. |

**How the value travels.** Only to the one `psql` process that runs the migration, as `PGOPTIONS="-c delta.legacy_super_admin_password=<value>"`. `Invoke-DeltaPgCommand` sets it exactly the way it sets `PGPASSWORD`: escaped as libpq requires (every backslash doubled, every whitespace character backslash-escaped), appended to any `PGOPTIONS` the operator already had, and restored or removed in a `finally` block on success, a non-zero exit and an exception alike. It is never on a command line, in a file, in a log or on the console, and any captured client output containing it (plain or escaped) is redacted. The value should be ASCII: `PGOPTIONS` passes through the process environment, where non-ASCII characters may not survive the Windows code-page conversion.

**Backups.** `setup.ps1` takes and verifies a `pg_dump` backup before every migration, a post-chain-only one included. A **standalone** `upgrade_database.ps1` run (Mode 2) still does not take its own backup: it asks the operator to confirm that one exists, exactly as in v1.0.14. Take and verify one before running it.

**Live testing.** `tools\test-delta-database-migration.ps1 -LiveDatabase` (disposable machines only, scratch databases named by `-ScratchPrefix`) exercises all of the above against a real PostgreSQL: no input, wrong input, retry, a database at the target with the ledger row missing, re-run idempotence and the administrator statement, each migration attempt behind a verified backup. The correct former default value is accepted only interactively, as a masked prompt (`-PromptLegacySuperAdminPassword`) or a SecureString from an interactive caller (`-LegacySuperAdminPassword`). Without it, those cases are reported as skipped, never as passed.

**After the upgrade**, accounts with an empty password (password login disabled) are listed. The upgrade never resets, recreates or re-enables an account. `setup.ps1` offers, after an update has completed and been verified, to run the existing *Reset administrator password* flow; the default is No, and the flow keeps its own confirmation.

### Administrator account

Both the fresh-install step (`init_db.ps1`) and the operator-confirmed reset flow (`setup.ps1` → *Reset administrator password*) run the same statement (`Get-DeltaAdminAccountUpsertSql`):

```sql
INSERT INTO public.super_admin_users (first_name, last_name, email, password)
VALUES ('admin', 'admin', 'admin@admin.com', crypt(:'password', gen_salt('bf', 10)))
ON CONFLICT (email) DO UPDATE SET password = EXCLUDED.password
RETURNING email;
```

The email stays the fixed `admin@admin.com`. The password reaches psql via `\getenv` from an environment variable set for that one process, never inline. At a fresh install, `init_db.ps1` asks how to set it: **1. Generate a secure password (recommended, the default on Enter)**, which is the same CSPRNG generator and 20-character length as the reset flow, shown once after the account is stored; or **2. Enter a password** (typed twice, never echoed). With a 0.3.3 schema the row exists and only its password changes; with a 0.3.4 schema it is created. The reset flow, when the account does not exist, **offers** to create it (explicit yes, default No) instead of stopping.

PostgreSQL DDL is transactional. None of the official step files (0.2.3 through 0.3.3), nor the 0.3.4 pre-release step and post-chain files, uses a statement that cannot run inside a transaction block. They were checked for: VACUUM, CONCURRENTLY, ALTER TYPE ... ADD VALUE, explicit BEGIN/COMMIT, and psql meta-commands. A future artifact that needs one would fail and roll back, not half-apply.

Before running anything, `upgrade_database.ps1` still tells apart a database that does not exist from one that was never initialized. Both point at `init_db.ps1`, as before.
**Operational notes, true on both platforms:**

- No down-migrations exist. Rollback is restore-from-backup only.
- `ON_ERROR_STOP=on` halts the script on the first SQL error, and since v1.0.14 the whole chain runs in one transaction, so a failure rolls everything back. `setup.ps1` takes and verifies a `pg_dump -Fc` backup before every migration or database recreation (`<AppRoot>-backups\<timestamp>\`, see [02](02-windows-installation.md)). A standalone `upgrade_database.ps1` run still leaves the backup to the operator, and says so.
- The single-hop step (one version behind, e.g. `0.2.2` → `0.2.3`) and the zero-hop "already current" path (fresh `init_db.ps1` immediately followed by `upgrade_database.ps1`) have both been verified end-to-end against a real PostgreSQL 16 instance. A genuine multi-hop upgrade (e.g. `0.1.1` all the way to `0.2.3`) could **not** be verified end-to-end from this repository alone: only the final, cumulative `dts_db_schema.sql` dump ships here, not a real historical `0.1.1`-era database to upgrade from. Simulating one by taking the current dump and rewriting `version_no` back to `0.1.1` is not equivalent and was confirmed directly to fail (`\ir upgrade_from_0.1.2_to_0.1.3.sql` errors with `type "entity_validation_type" already exists`, since that type is already in the current dump) — this failure is an artifact of the simulation, not evidence the real chain is broken, but it means the multi-hop path genuinely remains unverified. Treat it as something to validate during a rehearsal upgrade against a real old backup, not an assumption. See [06](06-deployment-risks.md).

## Authentication

Both `init_db` and `upgrade_database` scripts prompt for a username and use `psql -W` (force password prompt) rather than relying on trust/peer authentication. Since the application and scripts always connect over TCP with an explicit host (never falling back to a local Unix socket), this behaves identically on Windows PostgreSQL and Linux PostgreSQL installations — neither depends on POSIX-only authentication mechanisms.

## UTF-8 and locale

Neither `init_db.sh` nor `init_db.bat` passes `-E UTF8` or `--locale` to `createdb` — the new database silently inherits whatever encoding/locale the PostgreSQL cluster's `template1` was initialized with. `dts_db_schema.sql` itself sets `SET client_encoding = 'UTF8';` at the top of the dump, but that governs only the *restore session's* encoding, not the encoding the database was actually created with.

This matters because DELTA ships UI and content locale files for Arabic, Chinese, Russian, and Serbian (`locales/app/{ar,zh,ru,sr}.json`) alongside English, French, and Spanish — non-English deployments are an expected use case, not an edge case. If the target cluster's default isn't UTF-8, multi-byte content can be silently corrupted or fail to write. This risk is identical on Windows and Linux; see [06 — UTF-8 and locale at database creation](06-deployment-risks.md#utf-8-and-locale-at-database-creation) for the recommended mitigation.
