# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A single-purpose tool: clone an Azure SQL database into a local SQL Server in one
command. The entire implementation is one PowerShell script, `clone-all.ps1`. There is
no build system, package manager, or test suite — `docker-compose.yml`, `.env.example`,
and the README are supporting infrastructure for that one script.

## Commands

```powershell
# Run the clone end-to-end (the only "command" this project has)
powershell -NoProfile -ExecutionPolicy Bypass -File clone-all.ps1

# Bring up the local SQL Server import target (reads LOCAL_SQL_PASSWORD from .env)
docker compose up -d          # container "mssql-local" on localhost,1433
docker compose ps             # check it's running

# Prerequisite the script hard-fails without
dotnet tool install -g microsoft.sqlpackage   # the DacFx CLI used for export/import
```

There are no tests, linters, or a build step. Validation is the script's own Phase 4
(row-count comparison); a successful run ends with `===== DONE ... =====` and exits 0,
a verification mismatch exits non-zero.

Runs are Windows + PowerShell 5.1+ only — the script uses `System.Data.SqlClient` from
the .NET Framework, and depends on `setx`/registry env-var scopes (see below).

## Architecture

`clone-all.ps1` runs six numbered phases (0–5) inside one `try/catch/finally`, wrapped in
`Start-Transcript`/`Stop-Transcript` so the whole run is logged to `<WorkDir>\clone-all.log`:

- **Phase 0 Detect** — read the source DB's edition + service objective.
- **Phase 1 Copy** — `CREATE DATABASE ... AS COPY OF` on the Azure logical server, then
  poll `sys.dm_database_copies` until the copy is `ONLINE` (90-min deadline).
- **Phase 1b Wipe** — only when `-ExcludeTableData` is set: disable the constraints on those
  tables, `TRUNCATE` (falling back to `DELETE`) them **on the copy**, then re-enable `WITH
  CHECK`. Validation for the list runs earlier, in Phase 0b, against the source's `sys.*`
  catalog so a typo or an orphaning exclusion fails before the billed copy exists.
- **Phase 2 Export** — `sqlpackage /Action:Export` the **copy** to a local `.bacpac`.
- **Phase 3 Import** — drop the existing local DB, then `sqlpackage /Action:Import` the
  `.bacpac` into the local server.
- **Phase 4 Verify** — compare table presence and per-table row counts between copy and
  local via `sys.dm_db_partition_stats`.
- **Phase 5 Cleanup** — drop the Azure copy. The `.bacpac` is kept in `WorkDir` by default
  (`-KeepBacpac` defaults to `$true`); `-KeepBacpac:$false` deletes it.

**A hard kill bypasses `catch`/`finally`, so cleanup cannot be the only safeguard.** On
2026-09-21 an OOM reaper killed a run mid-export and an S6 copy billed unnoticed for hours.
Two mechanisms cover it and both must survive edits: the `DROP DATABASE` is logged the moment
the copy is created (not at the end, when there may be no process left to log it), and
`-CleanupOrphans` scans the source server for `*-clonetmp` and drops what it finds. That
switch deliberately requires neither the local password nor `sqlpackage` nor `-SourceDb` —
it has to work when the normal path cannot.

`-ExportOnly` runs 0→2 and then **5**, skipping 3 and 4. It exists because phase 3 is
destructive and there was no way to get a `.bacpac` without paying that price. Two things make
it safe rather than just shorter: cleanup still runs (an export-only run must not leak a billing
copy), and the local password becomes optional, so the run cannot even open the local server.
It logs the copy's table/row counts in place of the verify it skipped. `-ExportOnly` with
`-KeepBacpac:$false` is rejected up front — it would delete the only output.

### Load-bearing invariants — don't break these when editing

- **Production is never read directly and never scaled.** Every read (export, row-count
  verification) targets the temporary COPY, never the source. The copy auto-matches the
  source tier unless `-CopyTier` overrides it. Any change that points export/verify at the
  source connection string (`$cs`) instead of the copy (`$copyCs`) violates the core safety
  promise of the tool.
- **The Azure copy bills while it exists**, so cleanup is safety-critical. The copy is
  dropped only when verification passed and `-KeepCopy` is off. On verification failure or
  any exception, the copy is deliberately **kept** (the `catch` block re-warns) so the user
  can retry, and the script prints the exact `DROP DATABASE` to run manually. Preserve this:
  silently dropping on failure loses the seeded copy; silently keeping on success leaks cost.
- **Excluding table data means mutating the COPY, never the source.** `-ExcludeTableData`
  is implemented as a wipe on the copy (Phase 1b), not as an export/verify filter. That is
  deliberate: the copy is disposable, and because the table ends empty on *both* sides,
  Phase 4 still compares every table (0 == 0) instead of growing a skip-list. Never
  reimplement this as `sqlpackage /p:TableData=` or a Phase 4 exemption. The FK guard in
  Phase 0b (nothing outside the exclusion set may reference something inside it) is what
  keeps the clone free of orphan rows — don't downgrade it to a warning.
- **`dbo.sysdiagrams` is excluded from verification by design** — `.bacpac` does not carry
  it, so it is explicitly skipped in the row-count comparison rather than flagged as a
  mismatch.
- **The local target DB is dropped and recreated every run** (Phase 3, with `SINGLE_USER
  WITH ROLLBACK IMMEDIATE`). `-LocalDb` must never point at a database to keep.

### Configuration resolution

Inputs come from script parameters first, falling back to environment variables. The
source connection string falls back to the env var named by `-SourceEnvVar` (default
`SOURCE_SQL_CONNSTR`); the local password falls back to `LOCAL_SQL_PASSWORD`; the
empty-table list falls back to `EXCLUDE_TABLE_DATA` (comma/semicolon separated).
`Resolve-EnvVar` reads **Process → User → Machine** scope in order, so a fresh `setx` is
picked up without restarting the shell. Note `.env` is consumed only by `docker compose`;
PowerShell does **not** auto-read it — the script relies on real OS env vars or parameters.

Connection strings are manipulated textually by helpers (`Get-ConnField`, `Set-Catalog`)
rather than parsed by a builder: the source string is rewritten to point `Initial Catalog`
at `master` (for `CREATE/DROP DATABASE`) or at the copy DB (for export/verify). The source
DB name itself is derived from `Initial Catalog`/`Database` in the connection string and
drives the default copy name (`<srcDb>-clonetmp`), bacpac path, and local DB name.

## Conventions

- All progress goes through `Log()` (timestamped `Write-Host`), which the transcript
  captures — match this rather than bare `Write-Host`/`Write-Output`.
- DB access uses the thin `Invoke-Scalar` / `Invoke-NonQuery` / `Get-RowMap` SqlClient
  wrappers; reuse them rather than opening connections inline.
- After `sqlpackage` calls, always check `$LASTEXITCODE` and `throw` on non-zero — the
  existing phases do this and the catch block depends on it.
- `.env`, `*.bacpac`, and `*.log` are git-ignored. Never commit real connection strings or
  passwords.
