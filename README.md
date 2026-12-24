# azure-sql-db-clone

Clone an **Azure SQL database** into a **local SQL Server** (a Docker container, or
any local instance) in a single command — without ever touching production load.

```
powershell -NoProfile -ExecutionPolicy Bypass -File clone-all.ps1
```

The script runs five phases end to end:

| # | Phase   | What happens |
|---|---------|--------------|
| 0 | Detect  | Reads the source DB's current tier (edition + service objective). |
| 1 | Copy    | `CREATE DATABASE ... AS COPY OF` on the Azure server → a transactionally-consistent snapshot. The copy's tier auto-matches the source (override with `-CopyTier`). |
| 1b | Wipe   | *Only with `-ExcludeTableData`*: empties those tables **on the copy**, so they clone with schema but no rows. |
| 2 | Export  | `sqlpackage /Action:Export` the **copy** → a local `.bacpac`. |
| 3 | Import  | `sqlpackage /Action:Import` the `.bacpac` → your local server (drops the existing local DB first). |
| 4 | Verify  | Compares table presence and per-table row counts between copy and local. |
| 5 | Cleanup | Drops the Azure copy (stops billing). The `.bacpac` is **kept** in `-WorkDir` unless you pass `-KeepBacpac:$false`. |

### Why a copy instead of reading the source directly?

Production is **never read directly and never scaled**. All reads (export, row-count
verification) hit the temporary copy, so prod load and tier are untouched. The copy
is created at the same tier as the source by default, so it costs the same hourly
rate while it lives — and the script drops it as soon as the import is verified.

---

## Prerequisites

1. **Windows + PowerShell 5.1+** — the script uses `System.Data.SqlClient`, which
   ships with the .NET Framework on Windows.

2. **sqlpackage** on your `PATH` (the DacFx CLI that does the export/import):
   ```
   dotnet tool install -g microsoft.sqlpackage
   ```
   Verify: `sqlpackage /version`. (Requires the .NET SDK; alternatively install the
   standalone build from Microsoft.)

3. **A local SQL Server to import into.** The included `docker-compose.yml` gives you
   one (SQL Server 2022, Developer edition). You need Docker Desktop for that — or
   point `-LocalServer` at any SQL Server you already run.

4. **Azure SQL permissions + connectivity.** The login in your source connection
   string must be able to:
   - run `CREATE DATABASE ... AS COPY OF` on the **logical server** (i.e. be a member
     of `dbmanager` on `master`, or the server admin), and
   - read the database.

   Your client IP must also be allowed through the Azure SQL **server firewall**.

---

## Setup

```sh
# 1. Get a local SQL Server running (skip if you already have one)
cp .env.example .env          # then edit .env: set a strong LOCAL_SQL_PASSWORD
docker compose up -d          # starts container "mssql-local" on localhost,1433

# 2. Tell the script how to reach the source Azure SQL DB.
#    Either put it in .env (SOURCE_SQL_CONNSTR) and export it to your shell,
#    or pass it directly as -SourceConnectionString (next section).
```

> **PowerShell does not auto-read `.env`.** `.env` feeds `docker compose`. For the
> script, either pass values as parameters, or make them real environment variables:
> ```powershell
> $env:SOURCE_SQL_CONNSTR = 'Server=tcp:...;Initial Catalog=mydb;User ID=...;Password=...;Encrypt=True'
> $env:LOCAL_SQL_PASSWORD = 'Local_Dev#2026!'
> ```
> `setx NAME "value"` persists them across sessions (the script reads Process, then
> User, then Machine scope, so a fresh `setx` is picked up without a restart).

---

## Usage

Simplest run — everything from environment variables / defaults:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File clone-all.ps1
```

Pass connection details inline instead of via env vars. `-LocalPassword` is a
**`SecureString`**, so convert a literal (or prompt) rather than passing plain text:

```powershell
.\clone-all.ps1 `
  -SourceConnectionString 'Server=tcp:myserver.database.windows.net,1433;Initial Catalog=appdb;User ID=admin;Password=***;Encrypt=True' `
  -LocalPassword (Read-Host 'Local SQL password' -AsSecureString)
```

Most of the time you don't pass it at all — set `LOCAL_SQL_PASSWORD` (the script reads
that env var and wraps it in a `SecureString` for you).

Faster export by forcing a higher copy tier, and keep the Azure copy too:

```powershell
.\clone-all.ps1 -CopyTier S12 -KeepCopy
```

The `.bacpac` is kept by default (next to the script, or wherever `-WorkDir` points), so a
re-import needs no second Azure copy. Drop it after a verified import with:

```powershell
.\clone-all.ps1 -KeepBacpac:$false
```

### Producing only the `.bacpac`, without touching the local database

Phase 3 drops and recreates the local target on every run, so a plain clone is not safe when
the local database holds work you want to keep. `-ExportOnly` stops once the file exists:

```powershell
.\clone-all.ps1 -ExportOnly
```

Phases 0–2 run as usual (detect, Azure copy, export), phases 3 and 4 are skipped, and phase 5
still drops the Azure copy so it stops billing. Nothing on the local server is opened, created
or dropped, and the copy's table and row counts are written to the log as the baseline a later
import has to reproduce.

### Recovering from a run that was killed

`try/catch/finally` does not run when the process is killed outright — an out-of-memory
reaper, `Ctrl-C`, a closed window. Phase 5 never fires and the Azure copy keeps billing with
nobody told. Two things cover that:

- The exact `DROP DATABASE` is written to `clone-all.log` the moment the copy is created, not
  at the end, so a killed run still leaves the remedy behind.
- `.\clone-all.ps1 -CleanupOrphans` scans the source server for `*-clonetmp` and drops what it
  finds. It needs only the source connection string, so it works even when nothing else does.

```powershell
.\clone-all.ps1 -CleanupOrphans -SourceEnvVar SOURCE_SQL_CONNSTR
```

### Cloning a DB whose connection string has no `Initial Catalog`

If the source connection string is a shared one that does **not** name a database (no
`Initial Catalog=` / `Database=`), pass the database name with `-SourceDb`. The script
injects it into the connection string, so tier detection and every source read target that
DB:

```powershell
.\clone-all.ps1 -SourceEnvVar MY_SHARED_CONNSTR -SourceDb the_db_to_clone -LocalDb my_local_db
```

### Cloning a table's schema but not its data

Pass `-ExcludeTableData` with one or more tables to clone **empty** — useful for a huge
audit/log table, or one holding data you don't want on your laptop. The rows are deleted
**on the temporary copy** before the export, so the source is untouched, the `.bacpac`
shrinks, and the table still exists locally with its schema, indexes and constraints —
just 0 rows:

```powershell
.\clone-all.ps1 -ExcludeTableData dbo.AuditLog, dbo.EmailQueue, reporting.Snapshots
```

Names may be `schema.table` or bracketed (`[dbo].[AuditLog]`); an unqualified `AuditLog`
means `dbo.AuditLog`. The env var `EXCLUDE_TABLE_DATA` works as a fallback and accepts a
comma/semicolon separated list:

```powershell
$env:EXCLUDE_TABLE_DATA = 'dbo.AuditLog;dbo.EmailQueue'
```

Two guards run **before** the billed copy is created, so a mistake costs nothing:

- every named table must exist in the source, and
- no table *outside* the list may reference a table *inside* it by foreign key —
  otherwise the clone would contain child rows whose parents are gone. The error names
  the referencing tables so you can add them to the list.

Verification still passes with no special-casing: the table is empty on both the copy and
the local DB, so Phase 4 compares 0 against 0.

The wipe uses `TRUNCATE TABLE` where SQL Server allows it. A table that other tables
reference by foreign key cannot be truncated at all, so those fall back to `DELETE` —
correct, but slower on a very large table; the log says which path each table took.

### Parameters

| Parameter                  | Default                         | Meaning |
|----------------------------|---------------------------------|---------|
| `-SourceConnectionString`  | *(from env)*                    | Full source conn string. If empty, read from the env var named by `-SourceEnvVar`. |
| `-SourceEnvVar`            | `SOURCE_SQL_CONNSTR`            | Name of the env var holding the source conn string. |
| `-SourceDb`                | *(from conn string / env `SOURCE_SQL_DB`)* | Source database name. Overrides `Initial Catalog`. Use when the conn string names no database. |
| `-CopyTier`                | *(auto)*                        | `SERVICE_OBJECTIVE` for the temp copy (e.g. `S6`, `S12`, `GP_S_Gen5_2`). Empty = **auto-match the source DB's current tier**. |
| `-LocalServer`             | `localhost,1433`                | Target SQL Server. |
| `-LocalUser`               | `sa`                            | Target login. |
| `-LocalPassword`           | *(from env `LOCAL_SQL_PASSWORD`)* | Target password, a **`SecureString`**. Required (param or env). Reaches the local server via `SqlCredential`, never a connection string. |
| `-LocalDb`                 | *(= source DB name)*            | Name of the local database to (re)create. |
| `-CopyDbName`              | `<sourceDb>-clonetmp`           | Name of the temporary Azure copy. |
| `-BacpacPath`              | `<WorkDir>\<sourceDb>.bacpac`   | Where the `.bacpac` is written. |
| `-WorkDir`                 | *(script folder)*               | Folder for the `.bacpac` and `clone-all.log`. |
| `-ExcludeTableData`        | *(none, or env `EXCLUDE_TABLE_DATA`)* | Tables to clone **empty** (schema yes, rows no). `schema.table`, `[schema].[table]` or bare `table` (= `dbo`). Rows are wiped on the temp copy, never on the source. |
| `-CleanupOrphans`          | off                             | Drop every leftover `*-clonetmp` copy on the source Azure server and exit. Needs only the source connection string — no local password, no `sqlpackage`, no `-SourceDb`. Use it after a run that was killed hard. |
| `-ExportOnly`              | off                             | Stop once the `.bacpac` exists: runs phases 0–2, **skips the import (3) and the verify (4)**, and still runs phase 5 so the Azure copy does not keep billing. The local database is never opened, created or dropped. Rejected together with `-KeepBacpac:$false`, which would delete the only output. |
| `-KeepCopy`                | off                             | Keep the Azure copy at the end (it keeps billing). |
| `-KeepBacpac`              | **on**                          | Keep the local `.bacpac` in `-WorkDir` at the end. Pass `-KeepBacpac:$false` to delete it after a verified import. |

---

## Final result

When the run finishes with `===== DONE ... =====`:

- A local database named **`<LocalDb>`** exists on **`<LocalServer>`**, reachable with
  the local login (`sa` by default). Connect with SSMS, Azure Data Studio, or any
  client at `localhost,1433`.
- Its schema and data are a verified clone of the source: **every application table's
  row count matches** the source copy (the only intentional exception is
  `dbo.sysdiagrams`, which `.bacpac` excludes by design). Tables listed in
  `-ExcludeTableData` exist locally with their full schema and 0 rows.
- The Azure copy is **dropped** (billing stopped) unless you passed `-KeepCopy`.
- The `.bacpac` is **left in `-WorkDir`** (the log prints its path and size) unless you
  passed `-KeepBacpac:$false`. It is git-ignored, but it is a full copy of the data — delete
  it when you no longer need it.
- A full timestamped transcript is in **`clone-all.log`** next to the script.

If verification fails, the script **keeps the Azure copy** and exits non-zero so you
can retry; it prints the exact `DROP DATABASE` to run when you're done.

---

## Safety & cost notes

- **The temporary Azure copy bills while it exists.** It is normally short-lived and
  dropped automatically, but it survives a `-KeepCopy` run or a verification failure —
  drop it manually then: on `master`, `DROP DATABASE [<sourceDb>-clonetmp];`.
- The script **drops and recreates** the local target DB on every run. Don't point
  `-LocalDb` at something you care about.
- Never commit real connection strings or passwords. `.env`, `*.bacpac`, and `*.log`
  are git-ignored.
- **Local password handling.** `-LocalPassword` is a `SecureString`; it reaches the local
  SQL Server through `SqlCredential`, so it is never placed in a connection string or the
  transcript. The one unavoidable exposure is the `sqlpackage` import: that CLI has no
  secure password input, so the password is briefly decrypted and passed as a command-line
  argument (visible to other processes on the same machine while the import runs). This is
  a **local dev login**, so the exposure is bounded to your own machine — don't reuse that
  password anywhere that matters.

## Troubleshooting

| Symptom | Likely cause / fix |
|---------|--------------------|
| `sqlpackage not found on PATH` | `dotnet tool install -g microsoft.sqlpackage`, reopen the shell. |
| `No source connection string` | Set `SOURCE_SQL_CONNSTR` (or your `-SourceEnvVar`) or pass `-SourceConnectionString`. |
| Login/timeout connecting to Azure | Add your IP to the Azure SQL server firewall; check `Encrypt=True`. |
| `CREATE DATABASE ... AS COPY OF` permission error | The source login needs `dbmanager` (or server admin) on `master`. |
| Can't connect to `localhost,1433` | Is the container up? `docker compose ps`. Password must match `LOCAL_SQL_PASSWORD`. |
| `Copy not Online within 90 min` | Large DB / low tier — rerun, or force a higher `-CopyTier`. |
| `-ExcludeTableData would orphan rows via FK` | A table you did **not** exclude has an FK into one you did. Add the listed referencing table(s) to `-ExcludeTableData`, or remove the referenced one. Nothing was copied. |
| `-ExcludeTableData names table(s) that do not exist` | Typo or wrong schema — an unqualified name means `dbo`. Nothing was copied. |
