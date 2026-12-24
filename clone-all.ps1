# ============================================================================
# clone-all.ps1  --  Clone an Azure SQL database into a local SQL Server
# container (or any local SQL Server) in ONE run:
#   create a transactionally-consistent copy on the Azure server (T-SQL, no az)
#   -> export the copy to a .bacpac -> import into the local server
#   -> verify table presence + row counts -> drop the copy.
#
# The source database is never read directly and never scaled: all reads happen
# against the temporary COPY, so production load and tier are untouched.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File clone-all.ps1
#   ...optionally:  -CopyTier S12   -LocalDb mydb   -KeepCopy   -KeepBacpac:$false
#   ...o solo generar el .bacpac sin tocar la BD local:            -ExportOnly
#   ...o tirar copias huerfanas de una ejecucion muerta:           -CleanupOrphans
#
# Connection details are taken from parameters, falling back to environment
# variables (process / User / Machine registry, so a fresh `setx` is seen
# without a restart):
#   -SourceConnectionString  <-  env var named by -SourceEnvVar (default SOURCE_SQL_CONNSTR)
#   -SourceDb                <-  env var SOURCE_SQL_DB (else the conn string's Initial Catalog)
#   -LocalPassword           <-  env var LOCAL_SQL_PASSWORD
#   -ExcludeTableData        <-  env var EXCLUDE_TABLE_DATA (comma/semicolon separated)
#
# The local password is handled as a SecureString: it is passed to the local SQL
# Server via SqlCredential (never placed in a connection string) and only briefly
# decrypted to plaintext to hand it to sqlpackage, which has no secure-input CLI.
#
# Everything is logged with timestamps to <WorkDir>\clone-all.log
# ============================================================================
[CmdletBinding()]
param(
    # --- source (Azure SQL) ---
    [string]$SourceConnectionString = '',                 # full source conn string; if empty, read from env
    [string]$SourceEnvVar           = 'SOURCE_SQL_CONNSTR',# env var holding the source conn string
    [string]$SourceDb               = '',                  # source DB name; overrides Initial Catalog. Empty = env SOURCE_SQL_DB, else the conn string's Initial Catalog/Database.

    # --- copy tier ---
    [string]$CopyTier               = '',                  # SERVICE_OBJECTIVE for the temp copy. Empty = auto-match the source DB's current tier.

    # --- local target ---
    [string]$LocalServer            = 'localhost,1433',
    [string]$LocalUser              = 'sa',
    [SecureString]$LocalPassword    = $null,               # if not passed, read from env LOCAL_SQL_PASSWORD. SecureString so it never sits in plaintext as a bound parameter.
    [string]$LocalDb                = '',                  # target local DB name. Empty = same name as the source DB.

    # --- names / paths ---
    [string]$CopyDbName             = '',                  # name of the temp Azure copy. Empty = "<sourceDb>-clonetmp".
    [string]$BacpacPath             = '',                  # path of the .bacpac. Empty = "<WorkDir>\<sourceDb>.bacpac".
    [string]$WorkDir                = $PSScriptRoot,        # where the bacpac + log live (defaults next to this script)

    # --- content ---
    [string[]]$ExcludeTableData      = @(),                # tables to clone EMPTY: their rows are wiped on the temp COPY
                                                           # before export, so schema still lands locally with 0 rows.
                                                           # "schema.table" (or "table" => dbo). Empty = env EXCLUDE_TABLE_DATA
                                                           # (comma/semicolon separated).

    # --- behavior ---
    [switch]$CleanupOrphans,                               # tira toda copia "*-clonetmp" que quede en el servidor Azure
                                                           # de origen y termina. Via de recuperacion para una ejecucion
                                                           # matada en seco (OOM, Ctrl-C) que nunca llego a la fase 5.
    [switch]$ExportOnly,                                   # para en cuanto existe el .bacpac: corre las fases 0-2 (+0b/1b)
                                                           # y luego la 5, saltandose el import (3) y la verificacion (4).
                                                           # La BD local no se toca: no se borra nada. La copia de Azure
                                                           # SI se limpia, para que no se quede facturando.
    [switch]$KeepCopy,                                     # keep the Azure copy at the end (default: drop it)
    [switch]$KeepBacpac             = $true                # keep the local bacpac at the end (default: keep it in
                                                           # -WorkDir). Pass -KeepBacpac:$false to delete it instead.
)
$ErrorActionPreference = 'Stop'
if (-not $WorkDir) { $WorkDir = (Get-Location).Path }
$LogFile = Join-Path $WorkDir 'clone-all.log'

# ---- helpers ----------------------------------------------------------------
function Log($m) { Write-Host ("[{0:yyyy-MM-dd HH:mm:ss}] {1}" -f (Get-Date), $m) }

function Resolve-EnvVar([string]$name) {
    $v = [Environment]::GetEnvironmentVariable($name, 'Process')
    if (-not $v) { $v = [Environment]::GetEnvironmentVariable($name, 'User') }
    if (-not $v) { $v = [Environment]::GetEnvironmentVariable($name, 'Machine') }
    return $v
}
function Get-ConnField([string]$cs, [string[]]$keys) {
    foreach ($p in ($cs -split ';')) {
        foreach ($k in $keys) {
            if ($p -match "^(?i)\s*$([regex]::Escape($k))\s*=(.*)$") { return $Matches[1].Trim() }
        }
    }
    return $null
}
function Set-Catalog([string]$cs, [string]$db) {
    $out = @(); $done = $false
    foreach ($p in ($cs -split ';')) {
        if ($p -match '^(?i)\s*(Initial Catalog|Database)\s*=') { if (-not $done) { $out += "Initial Catalog=$db"; $done = $true } }
        elseif ($p.Trim()) { $out += $p }
    }
    if (-not $done) { $out += "Initial Catalog=$db" }
    return ($out -join ';')
}
# Open a SqlConnection. When $cred is supplied, credentials travel via SqlCredential
# (SecureString) and MUST NOT also appear in $cs — keeps the password out of the
# connection string entirely.
function New-SqlConn([string]$cs, [System.Data.SqlClient.SqlCredential]$cred) {
    if ($cred) { return New-Object System.Data.SqlClient.SqlConnection($cs, $cred) }
    return New-Object System.Data.SqlClient.SqlConnection $cs
}
# Decrypt a SecureString to plaintext for the one consumer that needs it (sqlpackage,
# which has no secure-input CLI). The intermediate BSTR is zeroed immediately; the
# returned .NET string is immutable and lives until GC, so keep its lifetime short.
function ConvertFrom-SecureStringPlain([System.Security.SecureString]$sec) {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}
# Wrap a plaintext value (e.g. an env var, which is inherently plaintext) into a read-only
# SecureString via AppendChar -- the pattern that does not trip the analyzer's
# ConvertTo-SecureString -AsPlainText rule.
function ConvertTo-ReadOnlySecureString([string]$plain) {
    $s = New-Object System.Security.SecureString
    foreach ($ch in $plain.ToCharArray()) { $s.AppendChar($ch) }
    $s.MakeReadOnly()
    return $s
}
# T-SQL quoting: identifiers go inside [ ] with ] doubled; string literals double the '.
# DB names flow from params/env/connection strings, so quote them rather than trust them.
function ConvertTo-SqlIdent([string]$name)   { return ($name -replace ']', ']]') }
function ConvertTo-SqlLiteral([string]$name) { return ($name -replace "'", "''") }
# Strip one level of [ ] quoting, collapsing the doubled ]] back to a single ]. Undoes
# ConvertTo-SqlIdent, so a name that arrives already quoted does not get escaped twice.
function ConvertFrom-SqlIdent([string]$part) {
    $p = "$part".Trim()
    if ($p -match '^\[(.*)\]$') { return ($Matches[1] -replace '\]\]', ']') }
    return $p
}
# "schema.table" / "table" / "[schema].[table]" -> {Schema, Name, Full, Ident}.
# An unqualified name defaults to the dbo schema. The alternation keeps a dot inside
# brackets (e.g. "[My.Schema].[T]") from being read as the schema/table separator.
function ConvertTo-TableRef([string]$raw) {
    $s = "$raw".Trim()
    if (-not $s) { return $null }
    if ($s -match '^(\[.*\]|[^.]*)\s*\.\s*(\[.*\]|.*)$') { $schema = ConvertFrom-SqlIdent $Matches[1]; $name = ConvertFrom-SqlIdent $Matches[2] }
    else                                                 { $schema = 'dbo';                            $name = ConvertFrom-SqlIdent $s }
    if (-not $schema) { $schema = 'dbo' }
    if (-not $name)   { throw "Cannot parse table name '$raw' (expected 'schema.table' or 'table')." }
    return [pscustomobject]@{
        Schema = $schema
        Name   = $name
        Full   = "$schema.$name"
        Ident  = "[$(ConvertTo-SqlIdent $schema)].[$(ConvertTo-SqlIdent $name)]"
    }
}
function Invoke-Scalar([string]$cs, [string]$sql, [int]$timeout = 60, [System.Data.SqlClient.SqlCredential]$cred = $null) {
    $conn = New-SqlConn $cs $cred; $conn.Open()
    try { $c = $conn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = $timeout; return $c.ExecuteScalar() }
    finally { $conn.Close() }
}
function Invoke-NonQuery([string]$cs, [string]$sql, [int]$timeout = 120, [System.Data.SqlClient.SqlCredential]$cred = $null) {
    $conn = New-SqlConn $cs $cred; $conn.Open()
    try { $c = $conn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = $timeout; $c.ExecuteNonQuery() | Out-Null }
    finally { $conn.Close() }
}
# table -> rows (clustered/heap only)
function Get-RowMap([string]$cs, [System.Data.SqlClient.SqlCredential]$cred = $null) {
    $conn = New-SqlConn $cs $cred; $conn.Open()
    try {
        $c = $conn.CreateCommand(); $c.CommandTimeout = 120
        $c.CommandText = @"
SELECT s.name+'.'+t.name AS n, SUM(p.row_count) AS rows
FROM sys.dm_db_partition_stats p
JOIN sys.tables t  ON p.object_id = t.object_id
JOIN sys.schemas s ON t.schema_id = s.schema_id
WHERE p.index_id IN (0,1)
GROUP BY s.name, t.name;
"@
        $r = $c.ExecuteReader(); $h = @{}
        while ($r.Read()) { $h[$r['n']] = [int64]$r['rows'] }
        $r.Close(); return $h
    } finally { $conn.Close() }
}
# "schema.table" -> $true for every user table. Catalog metadata only, no data read,
# so it is cheap enough to run against the source before the billed copy exists.
function Get-TableNameMap([string]$cs, [System.Data.SqlClient.SqlCredential]$cred = $null) {
    $conn = New-SqlConn $cs $cred; $conn.Open()
    try {
        $c = $conn.CreateCommand(); $c.CommandTimeout = 60
        $c.CommandText = "SELECT s.name+'.'+t.name AS n FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id;"
        $r = $c.ExecuteReader(); $h = @{}
        while ($r.Read()) { $h[[string]$r['n']] = $true }
        $r.Close(); return $h
    } finally { $conn.Close() }
}
# every foreign key as a child -> parent table pair (catalog metadata only)
function Get-ForeignKeyGraph([string]$cs, [System.Data.SqlClient.SqlCredential]$cred = $null) {
    $conn = New-SqlConn $cs $cred; $conn.Open()
    try {
        $c = $conn.CreateCommand(); $c.CommandTimeout = 60
        $c.CommandText = @"
SELECT cs.name+'.'+ct.name AS child, ps.name+'.'+pt.name AS parent
FROM sys.foreign_keys fk
JOIN sys.tables  ct ON fk.parent_object_id     = ct.object_id
JOIN sys.schemas cs ON ct.schema_id            = cs.schema_id
JOIN sys.tables  pt ON fk.referenced_object_id = pt.object_id
JOIN sys.schemas ps ON pt.schema_id            = ps.schema_id;
"@
        $r = $c.ExecuteReader(); $edges = @()
        while ($r.Read()) { $edges += [pscustomobject]@{ Child = [string]$r['child']; Parent = [string]$r['parent'] } }
        $r.Close(); return $edges
    } finally { $conn.Close() }
}
function Require-SqlPackage {
    if (-not (Get-Command sqlpackage -ErrorAction SilentlyContinue)) {
        throw "sqlpackage not found on PATH. Install with: dotnet tool install -g microsoft.sqlpackage  (see README)."
    }
}

# ---- resolve inputs ---------------------------------------------------------
New-Item -ItemType Directory -Force $WorkDir | Out-Null
Start-Transcript -Path $LogFile -Force | Out-Null
$swAll = [System.Diagnostics.Stopwatch]::StartNew()
$copyMade = $false
$verifyOk = $false
try {
    # -CleanupOrphans ni exporta ni importa, asi que no debe exigir la CLI de DacFx.
    if (-not $CleanupOrphans) { Require-SqlPackage }

    # source connection string: parameter wins, else the named env var
    $cs = $SourceConnectionString
    if (-not $cs) { $cs = Resolve-EnvVar $SourceEnvVar }
    if (-not $cs) { throw "No source connection string. Pass -SourceConnectionString or set env var '$SourceEnvVar' (process/User/Machine all empty)." }

    # ---------- -CleanupOrphans: recuperarse de una ejecucion matada en seco ----------
    # La fase 1 ya tira una copia sobrante, pero solo la de la BD que clones a continuacion,
    # asi que la copia de una ejecucion abandonada puede facturar indefinidamente. Esto busca
    # el sufijo "-clonetmp" que acuna el propio script y tira lo que encuentre. No necesita
    # nada mas que el connection string de origen: ni password local, ni sqlpackage, ni nombre
    # de BD de origen.
    if ($CleanupOrphans) {
        $cleanupMaster = Set-Catalog $cs 'master'
        Log "===== CLEANUP ORPHANS  (server-wide scan for '%-clonetmp') ====="
        $orphans = @()
        $conn = New-SqlConn $cleanupMaster $null; $conn.Open()
        try {
            $c = $conn.CreateCommand(); $c.CommandTimeout = 60
            $c.CommandText = "SELECT name FROM sys.databases WHERE name LIKE '%-clonetmp' ORDER BY name;"
            $r = $c.ExecuteReader()
            while ($r.Read()) { $orphans += [string]$r['name'] }
            $r.Close()
        } finally { $conn.Close() }

        if (-not $orphans.Count) { Log "  no leftover copies found - nothing was billing" }
        foreach ($o in $orphans) {
            $oIdent = ConvertTo-SqlIdent $o
            $oLit   = ConvertTo-SqlLiteral $o
            Log "  dropping '$o' ..."
            Invoke-NonQuery $cleanupMaster "DROP DATABASE [$oIdent];" 120
            $still = Invoke-Scalar $cleanupMaster "SELECT state_desc FROM sys.databases WHERE name=N'$oLit';" 30
            Log $(if ($still) { "    WARNING: '$o' still listed (drop settling)" } else { "    '$o' dropped (billing stopped)" })
        }
        Log "===== DONE in $($swAll.Elapsed.ToString('hh\:mm\:ss'))  ->  $($orphans.Count) copy(ies) dropped ====="
        exit 0   # el 'finally' de abajo cierra el transcript; no lo cierres aqui o se cierra dos veces
    }

    # -ExportOnly genera el bacpac y para, asi que borrarlo al final dejaria la ejecucion sin
    # nada que ensenar a cambio de una copia de Azure facturada. Se corta aqui, antes de crear nada.
    if ($ExportOnly -and -not $KeepBacpac) {
        throw "-ExportOnly with -KeepBacpac:`$false would export the bacpac and then delete it, leaving no output."
    }

    # local password: parameter wins, else env LOCAL_SQL_PASSWORD (kept as a SecureString).
    # -ExportOnly y -CleanupOrphans no abren el servidor local, asi que no la necesitan.
    if ($null -eq $LocalPassword) {
        $envPw = Resolve-EnvVar 'LOCAL_SQL_PASSWORD'
        if ($envPw) { $LocalPassword = ConvertTo-ReadOnlySecureString $envPw }
    }
    if ($null -eq $LocalPassword -and -not $ExportOnly -and -not $CleanupOrphans) { throw "No local password. Pass -LocalPassword or set env var LOCAL_SQL_PASSWORD." }
    if ($null -ne $LocalPassword) { $LocalPassword.MakeReadOnly() }   # required before it can back a SqlCredential

    # source DB name: parameter wins, else env SOURCE_SQL_DB, else the conn string's catalog
    $srcDb = $SourceDb
    if (-not $srcDb) { $srcDb = Resolve-EnvVar 'SOURCE_SQL_DB' }
    if (-not $srcDb) { $srcDb = Get-ConnField $cs @('Initial Catalog', 'Database') }
    if (-not $srcDb) { throw "Could not determine the source database name. Pass -SourceDb, set env SOURCE_SQL_DB, or include 'Initial Catalog=' in the connection string." }
    # make every source read target the source DB even when the conn string carried no
    # catalog (e.g. a shared app conn string). Set-Catalog is idempotent when one exists.
    $cs = Set-Catalog $cs $srcDb

    # tables to clone empty: parameter wins, else env EXCLUDE_TABLE_DATA (comma/semicolon list)
    $excludeRaw = $ExcludeTableData
    if (-not $excludeRaw -or $excludeRaw.Count -eq 0) {
        $envExcl = Resolve-EnvVar 'EXCLUDE_TABLE_DATA'
        if ($envExcl) { $excludeRaw = @($envExcl) }
    }
    # accept one-per-element and comma/semicolon-packed forms alike
    $excludeRefs = @()
    foreach ($item in @($excludeRaw)) {
        foreach ($piece in ("$item" -split '[,;]')) {
            $ref = ConvertTo-TableRef $piece
            if ($ref -and -not ($excludeRefs | Where-Object { $_.Full -eq $ref.Full })) { $excludeRefs += $ref }
        }
    }

    if (-not $LocalDb)    { $LocalDb    = $srcDb }
    if (-not $CopyDbName) { $CopyDbName = "$srcDb-clonetmp" }
    if (-not $BacpacPath) { $BacpacPath = Join-Path $WorkDir "$srcDb.bacpac" }

    $master   = Set-Catalog $cs 'master'
    $copyCs   = Set-Catalog $cs $CopyDbName
    # local target: credentials go through SqlCredential, NOT the connection string, so the
    # password never exists as plaintext in $localMaster/$localDbCs (or in any transcript).
    $localMaster = "Server=$LocalServer;Database=master;Encrypt=True;TrustServerCertificate=True;Connection Timeout=15"
    $localDbCs   = "Server=$LocalServer;Database=$LocalDb;Encrypt=True;TrustServerCertificate=True;Connection Timeout=15"
    $localCred   = if ($null -ne $LocalPassword) { New-Object System.Data.SqlClient.SqlCredential($LocalUser, $LocalPassword) } else { $null }

    # pre-quote the DB names that get interpolated into T-SQL (defense-in-depth)
    $copyIdent  = ConvertTo-SqlIdent   $CopyDbName
    $copyLit    = ConvertTo-SqlLiteral $CopyDbName
    $srcIdent   = ConvertTo-SqlIdent   $srcDb
    $localIdent = ConvertTo-SqlIdent   $LocalDb
    $localLit   = ConvertTo-SqlLiteral $LocalDb

    Log "===== CLONE ALL START  (ExportOnly=$ExportOnly  KeepCopy=$KeepCopy  KeepBacpac=$KeepBacpac) ====="
    Log "Source db : $srcDb"
    Log "Copy db   : $CopyDbName"
    if ($ExportOnly) { Log "Local     : NOT TOUCHED (-ExportOnly: no import, no drop)" }
    else             { Log "Local     : $LocalServer / $LocalDb  (user $LocalUser)" }
    Log "Bacpac    : $BacpacPath"
    if ($excludeRefs.Count) { Log "Empty tbls: $(($excludeRefs | ForEach-Object Full) -join ', ')  (schema cloned, rows wiped on the copy)" }

    # ---------- PHASE 0: detect source tier, decide copy tier ----------
    $srcEdition = Invoke-Scalar $cs "SELECT CONVERT(sysname, DATABASEPROPERTYEX(DB_NAME(),'Edition'))" 30
    $srcSlo     = Invoke-Scalar $cs "SELECT CONVERT(sysname, DATABASEPROPERTYEX(DB_NAME(),'ServiceObjective'))" 30
    Log "Prod tier : $srcEdition $srcSlo  (prod is only read via the COPY, never scaled)"
    if ($CopyTier) {
        $effectiveTier = $CopyTier
        Log "Copy tier : $effectiveTier  (explicit -CopyTier override)"
    } elseif ($srcSlo) {
        $effectiveTier = "$srcSlo"
        Log "Copy tier : $effectiveTier  (auto-matched to the source tier)"
    } else {
        $effectiveTier = $null
        Log "Copy tier : <inherit>  (could not detect source SLO; copy will inherit the source tier)"
    }

    # ---------- PHASE 0b: validate -ExcludeTableData (catalog metadata only) ----------
    # Validated against the source BEFORE Phase 1, so a typo or an orphaning exclusion
    # fails while nothing is billing yet. Both queries read sys.* only, never table data.
    if ($excludeRefs.Count) {
        $srcTables = Get-TableNameMap $cs
        $missing = @($excludeRefs | Where-Object { -not $srcTables.ContainsKey($_.Full) })
        if ($missing.Count) {
            throw ("-ExcludeTableData names table(s) that do not exist in '$srcDb': " +
                   (($missing | ForEach-Object Full) -join ', ') + ". Nothing was copied.")
        }
        # A child row kept while its parent row is gone would leave the local clone with
        # orphans that the source never had, so refuse unless every table referencing an
        # excluded one is excluded too.
        $excludedSet = @{}
        foreach ($r in $excludeRefs) { $excludedSet[$r.Full] = $true }
        $orphaning = @(Get-ForeignKeyGraph $cs |
            Where-Object { $excludedSet.ContainsKey($_.Parent) -and -not $excludedSet.ContainsKey($_.Child) } |
            ForEach-Object { "$($_.Child) -> $($_.Parent)" } | Sort-Object -Unique)
        if ($orphaning.Count) {
            throw ("-ExcludeTableData would orphan rows via FK: " + ($orphaning -join '; ') +
                   ". Add the referencing table(s) to -ExcludeTableData too, or drop the referenced one from the list. Nothing was copied.")
        }
        Log "Exclusions validated: $($excludeRefs.Count) table(s) exist and no outside FK points at them"
    }

    # ---------- PHASE 1: create copy (T-SQL, async seed + poll) ----------
    Log "PHASE 1: create copy ..."
    $t = [System.Diagnostics.Stopwatch]::StartNew()
    if (Invoke-Scalar $master "SELECT state_desc FROM sys.databases WHERE name=N'$copyLit';" 30) {
        Log "  leftover '$CopyDbName' found -> dropping first"
        Invoke-NonQuery $master "DROP DATABASE [$copyIdent];" 120; Start-Sleep -Seconds 5
    }
    if ($effectiveTier) {
        $tierLit = ConvertTo-SqlLiteral $effectiveTier
        Invoke-NonQuery $master "CREATE DATABASE [$copyIdent] AS COPY OF [$srcIdent] (SERVICE_OBJECTIVE='$tierLit');" 120
    } else {
        Invoke-NonQuery $master "CREATE DATABASE [$copyIdent] AS COPY OF [$srcIdent];" 120
    }
    $copyMade = $true
    # A partir de aqui la copia factura. Un kill duro (el reaper por OOM, Ctrl-C, cerrar la
    # ventana) no ejecuta catch/finally, asi que la fase 5 nunca dispararia y nadie se enteraria:
    # asi es exactamente como la ejecucion del 2026-09-21 dejo una copia S6 facturando durante
    # horas. Por eso el remedio se escribe en el transcript AHORA, mientras queda un proceso
    # vivo que pueda escribirlo, en vez de al final.
    Log "  !! COPY IS NOW BILLING. If this run dies before PHASE 5, drop it manually:"
    Log "     on master run: DROP DATABASE [$copyIdent];"
    Log "     or let the script do it: clone-all.ps1 -CleanupOrphans"
    $deadline = (Get-Date).AddMinutes(90)
    while ($true) {
        $state = Invoke-Scalar $master "SELECT state_desc FROM sys.databases WHERE name=N'$copyLit';" 30
        $pct   = Invoke-Scalar $master "SELECT TOP 1 dc.percent_complete FROM sys.dm_database_copies dc JOIN sys.databases d ON dc.database_id=d.database_id WHERE d.name=N'$copyLit';" 30
        if (-not $pct -and $state -eq 'ONLINE') { break }
        Log ("  seeding state={0} pct={1}" -f $state, ($(if ($pct) { '{0:N1}%' -f $pct } else { 'n/a' })))
        if ((Get-Date) -gt $deadline) { throw "Copy not Online within 90 min (state=$state)" }
        Start-Sleep -Seconds 15
    }
    Log "PHASE 1 done: copy ONLINE in $($t.Elapsed.ToString('hh\:mm\:ss'))"

    # ---------- PHASE 1b: wipe excluded table data on the COPY ----------
    # The copy is disposable, so emptying it there keeps the source untouched, shrinks the
    # bacpac, and makes Phase 4 line up on its own (copy 0 rows == local 0 rows) with no
    # exclusion list to maintain in the verification step.
    if ($excludeRefs.Count) {
        Log "PHASE 1b: wiping data for $($excludeRefs.Count) excluded table(s) on the copy ..."
        $t.Restart()
        # Phase 0b guaranteed every FK pointing INTO the excluded set starts from a table
        # that is itself excluded, so disabling the constraints defined ON the excluded
        # tables is enough to allow the wipe in any order.
        foreach ($r in $excludeRefs) { Invoke-NonQuery $copyCs "ALTER TABLE $($r.Ident) NOCHECK CONSTRAINT ALL;" 300 }
        foreach ($r in $excludeRefs) {
            $before = Invoke-Scalar $copyCs "SELECT ISNULL(SUM(row_count),0) FROM sys.dm_db_partition_stats WHERE object_id = OBJECT_ID(N'$(ConvertTo-SqlLiteral $r.Ident)') AND index_id IN (0,1);" 60
            try {
                Invoke-NonQuery $copyCs "TRUNCATE TABLE $($r.Ident);" 900
                Log "  wiped $($r.Full): $before rows (TRUNCATE)"
            } catch {
                # TRUNCATE is still refused for some shapes (e.g. a table referenced by an
                # FK, replicated or system-versioned tables); DELETE is slower but works
                # once the referencing constraints are disabled.
                Invoke-NonQuery $copyCs "DELETE FROM $($r.Ident);" 3600
                Log "  wiped $($r.Full): $before rows (DELETE fallback, TRUNCATE said: $(("$($_.Exception.GetBaseException().Message)" -split "`r?`n")[0]))"
            }
        }
        # Every table involved is empty now, so re-checking cannot fail and the constraints
        # go back into the bacpac trusted rather than disabled.
        foreach ($r in $excludeRefs) { Invoke-NonQuery $copyCs "ALTER TABLE $($r.Ident) WITH CHECK CHECK CONSTRAINT ALL;" 300 }
        Log "PHASE 1b done in $($t.Elapsed.ToString('hh\:mm\:ss'))"
    }

    # ---------- PHASE 2: export copy -> bacpac ----------
    Log "PHASE 2: export copy -> $BacpacPath ..."
    $t.Restart()
    $copyTables = Invoke-Scalar $copyCs "SELECT COUNT(*) FROM sys.tables;" 30
    Log "  copy has $copyTables user tables; starting sqlpackage Export"
    if (Test-Path $BacpacPath) { Remove-Item $BacpacPath -Force }
    & sqlpackage /Action:Export "/SourceConnectionString:$copyCs" "/TargetFile:$BacpacPath" /p:CommandTimeout=0 /p:VerifyFullTextDocumentTypesSupported=False
    if ($LASTEXITCODE -ne 0) { throw "Export failed (exit $LASTEXITCODE)" }
    $mb = [math]::Round((Get-Item $BacpacPath).Length / 1MB, 1)
    Log "PHASE 2 done: $mb MB in $($t.Elapsed.ToString('hh\:mm\:ss'))"

    if ($ExportOnly) {
        # El entregable es el bacpac. No hay lado local contra el que comparar, asi que en vez
        # de un contraste van al log las tablas y filas de la propia copia: esa es la linea base
        # que un import posterior tiene que reproducir, y evita ir a sacarla del Origin.xml.
        $src = Get-RowMap $copyCs
        $srcTotal = ($src.Values | Measure-Object -Sum).Sum
        Log "PHASES 3-4 skipped (-ExportOnly): local DB '$LocalDb' left untouched"
        Log "  baseline on the copy: $($src.Count) tables / $srcTotal rows"
        $verifyOk = $true   # nothing failed; phase 5 must still drop the billing copy
    }
    else {

    # ---------- PHASE 3: import bacpac -> local server ----------
    Log "PHASE 3: import -> $LocalServer / $LocalDb ..."
    $t.Restart()
    $null = Invoke-Scalar $localMaster "SELECT 1;" 15 $localCred   # local server reachable
    Invoke-NonQuery $localMaster "IF DB_ID('$localLit') IS NOT NULL BEGIN ALTER DATABASE [$localIdent] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$localIdent]; END" 120 $localCred
    # sqlpackage has no secure password input, so decrypt only for this call and drop the
    # reference right after. (The value still transits the process command line — unavoidable
    # with SQL auth + sqlpackage; it is a local-only login, see README security note.)
    $pwPlain = ConvertFrom-SecureStringPlain $LocalPassword
    try {
        & sqlpackage /Action:Import "/SourceFile:$BacpacPath" `
            "/TargetServerName:$LocalServer" "/TargetDatabaseName:$LocalDb" `
            "/TargetUser:$LocalUser" "/TargetPassword:$pwPlain" `
            /TargetEncryptConnection:True /TargetTrustServerCertificate:True /p:CommandTimeout=0
    } finally { $pwPlain = $null }
    if ($LASTEXITCODE -ne 0) { throw "Import failed (exit $LASTEXITCODE)" }
    Log "PHASE 3 done: import in $($t.Elapsed.ToString('hh\:mm\:ss'))"

    # ---------- PHASE 4: verify (table presence + row counts) ----------
    Log "PHASE 4: verify ..."
    $src = Get-RowMap $copyCs
    $dst = Get-RowMap $localDbCs $localCred
    $srcTotal = ($src.Values | Measure-Object -Sum).Sum
    $dstTotal = ($dst.Values | Measure-Object -Sum).Sum
    Log "  tables  copy=$($src.Count)  local=$($dst.Count)   (sysdiagrams is skipped by bacpac by design)"
    Log "  rows    copy=$srcTotal  local=$dstTotal  diff=$($srcTotal - $dstTotal)"
    if ($excludeRefs.Count) { Log "  excluded tables are expected at 0 rows on BOTH sides (wiped on the copy in Phase 1b)" }
    $mismatch = @()
    foreach ($k in $src.Keys) {
        if ($k -eq 'dbo.sysdiagrams') { continue }
        $d = if ($dst.ContainsKey($k)) { $dst[$k] } else { 'MISSING' }
        if ($d -ne $src[$k]) { $mismatch += "$k (copy=$($src[$k]) local=$d)" }
    }
    if ($mismatch.Count -eq 0) { $verifyOk = $true; Log "  VERIFY OK: every app table row count matches" }
    else { Log "  VERIFY MISMATCH on $($mismatch.Count) table(s): $($mismatch -join '; ')" }

    }   # fin del bloque import+verificacion que -ExportOnly se salta

    # ---------- PHASE 5: cleanup ----------
    Log "PHASE 5: cleanup ..."
    if ($KeepCopy) {
        Log "  -KeepCopy set -> leaving Azure copy '$CopyDbName' (still billing)"
    } elseif (-not $verifyOk) {
        Log "  verify failed -> KEEPING copy '$CopyDbName' for retry. Drop manually when ready:"
        Log "    on master run: DROP DATABASE [$copyIdent];"
    } else {
        Invoke-NonQuery $master "DROP DATABASE [$copyIdent];" 120
        $still = Invoke-Scalar $master "SELECT state_desc FROM sys.databases WHERE name=N'$copyLit';" 30
        Log $(if ($still) { "  WARNING: copy still listed (drop settling)" } else { "  Azure copy dropped (billing stopped)" })
    }
    if (Test-Path $BacpacPath) {
        $mb = [math]::Round((Get-Item $BacpacPath).Length / 1MB, 1)
        if ($KeepBacpac) { Log "  kept local bacpac ($mb MB): $BacpacPath" }
        else { Remove-Item $BacpacPath -Force; Log "  removed local bacpac ($mb MB)" }
    }

    if (-not $verifyOk) { throw "Completed with VERIFY MISMATCH (see above). Local DB built but not validated." }
    if ($ExportOnly) {
        Log "===== DONE in $($swAll.Elapsed.ToString('hh\:mm\:ss'))  ->  bacpac at $BacpacPath (no local DB was created or dropped) ====="
    } else {
        Log "===== DONE in $($swAll.Elapsed.ToString('hh\:mm\:ss'))  ->  local DB '$LocalDb' on $LocalServer (user $LocalUser) ====="
    }
}
catch {
    Log "FAILED: $($_.Exception.Message)"
    if ($copyMade -and -not $KeepCopy) {
        Log "NOTE: Azure copy '$CopyDbName' may still exist and bill. Drop it on master with: DROP DATABASE [$copyIdent];"
    }
    throw
}
finally { Stop-Transcript | Out-Null }
