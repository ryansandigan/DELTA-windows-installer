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
2. `psql -f dts_database/dts_db_schema.sql` — loads the full schema dump (extensions, types, functions, tables, and seed/reference data such as hazard taxonomies), and seeds `dts_system_info.version_no` - the schema version the artifact's runtime expects (`0.2.3` in the 0.2.3 artifact, `0.3.1` in 0.3.1 **and 0.3.2**, `0.3.3` in 0.3.3). The package version and the schema version are different facts: 0.3.2 changed no schema.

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

This table describes the official artifacts up to 0.3.3 (checked against the published GitHub release assets). The installer does not rely on it: since v1.0.14 it reads the chain from whichever artifact it deploys (below).

These `\if` meta-commands are interpreted by `psql.exe`/`psql` itself, not by the calling shell — behavior is identical whether invoked from Bash or from `cmd.exe`/PowerShell, since the same binary does the branching either way. This is one of the few pieces of tooling in the artifact that is genuinely OS-agnostic without modification.

### The installer's schema gate (v1.0.14: artifact-driven)

`upgrade_database.sql` itself is unmodified and untouched by the installer tooling. What changed in installer v1.0.14 is how the installer decides what the chain must achieve. Up to v1.0.13, `upgrade_database.ps1` hard-coded a latest schema of `0.2.3` and the list `0.1.1, 0.1.3, 0.2.0, 0.2.1, 0.2.2`. Two consequences followed, both reproduced in testing:

- every 0.3.x artifact was refused on a fresh install (`schema version '0.3.1' ... does not recognize`);
- an update to 0.3.x over a database at 0.2.3 reported "already current", ran no migration, and would have activated 0.3.x code on the 0.2.3 schema.

Since v1.0.14 the gate is **derived from the artifact being deployed** (`lib\DeltaDatabaseMigration.ps1`):

- **Target schema** = the `version_no` of the single `INSERT INTO public.dts_system_info` in that artifact's `dts_db_schema.sql`. The column is located by name from the `CREATE TABLE` (0.2.3 puts it fourth, 0.3.x second). `package.json`'s version is reported but never used as the schema version.
- **Migration path** = the artifact's own `upgrade_database.sql`, parsed against the strict grammar it uses (`SELECT (version_no='X') ... \gset` / `\if` / `\ir <step>` / `\endif`, plus `\echo`, `\encoding`, `SHOW client_encoding`, comments). Each step's destination is read from the step file's own `SET version_no = 'Y'`. The path for a database is simulated exactly as psql runs the file, top to bottom.
- **Fail closed.** The contract is invalid, and nothing is deployed or migrated, if any of these hold: a line outside the grammar; a step file that is missing, outside `dts_database`, sets no version or several, or contains psql meta-commands; a step that goes backwards; two blocks for one version; a seed that is missing, repeated, `COPY`-format, or not a version; or any starting version whose chain does not end on the seed.

The decision for a database (`Resolve-DeltaSchemaMigrationPlan`):

| Database | Action |
|---|---|
| does not exist | **Initialize** from `dts_db_schema.sql`; `init_db.ps1` verifies it landed on the target |
| at the target schema | **Current** - nothing runs |
| a version the chain carries to the target | **Migrate** |
| newer than the target | **Blocked** - never downgrade a schema, never run older code on a newer one |
| a version with no block | **Blocked** (unknown) |
| chain starts but stops short | **Blocked** (broken chain) |
| no `dts_system_info`, or not exactly one readable row | **Blocked** |

**Migration is one transaction.** `Invoke-DeltaSchemaMigration` runs the artifact's own `upgrade_database.sql`, followed by a generated verification script, with `psql --single-transaction` and `ON_ERROR_STOP=on`. The verification script raises an exception unless `dts_system_info` holds exactly one row at the target. So either the database lands on the target, or the whole chain, every included step, is rolled back.

PostgreSQL DDL is transactional. None of the official step files (0.2.3 through 0.3.3) uses a statement that cannot run inside a transaction block. They were checked for: VACUUM, CONCURRENTLY, ALTER TYPE ... ADD VALUE, explicit BEGIN/COMMIT, and psql meta-commands. A future artifact that needs one would fail and roll back, not half-apply.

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
