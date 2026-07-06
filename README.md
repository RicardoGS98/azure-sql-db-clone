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
| 2 | Export  | `sqlpackage /Action:Export` the **copy** → a local `.bacpac`. |
| 3 | Import  | `sqlpackage /Action:Import` the `.bacpac` → your local server (drops the existing local DB first). |
| 4 | Verify  | Compares table presence and per-table row counts between copy and local. |
| 5 | Cleanup | Drops the Azure copy (stops billing) and removes the `.bacpac`. |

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

Faster export by forcing a higher copy tier, and keep the artifacts:

```powershell
.\clone-all.ps1 -CopyTier S12 -KeepCopy -KeepBacpac
```

### Cloning a DB whose connection string has no `Initial Catalog`

If the source connection string is a shared one that does **not** name a database (no
`Initial Catalog=` / `Database=`), pass the database name with `-SourceDb`. The script
injects it into the connection string, so tier detection and every source read target that
DB:

```powershell
.\clone-all.ps1 -SourceEnvVar MY_SHARED_CONNSTR -SourceDb the_db_to_clone -LocalDb my_local_db
```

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
| `-KeepCopy`                | off                             | Keep the Azure copy at the end (it keeps billing). |
| `-KeepBacpac`              | off                             | Keep the local `.bacpac` at the end. |

---

## Final result

When the run finishes with `===== DONE ... =====`:

- A local database named **`<LocalDb>`** exists on **`<LocalServer>`**, reachable with
  the local login (`sa` by default). Connect with SSMS, Azure Data Studio, or any
  client at `localhost,1433`.
- Its schema and data are a verified clone of the source: **every application table's
  row count matches** the source copy (the only intentional exception is
  `dbo.sysdiagrams`, which `.bacpac` excludes by design).
- The Azure copy is **dropped** (billing stopped) and the local `.bacpac` is removed,
  unless you passed `-KeepCopy` / `-KeepBacpac`.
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
