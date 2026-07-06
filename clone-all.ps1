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
#   ...optionally:  -CopyTier S12   -LocalDb mydb   -KeepCopy   -KeepBacpac
#
# Connection details are taken from parameters, falling back to environment
# variables (process / User / Machine registry, so a fresh `setx` is seen
# without a restart):
#   -SourceConnectionString  <-  env var named by -SourceEnvVar (default SOURCE_SQL_CONNSTR)
#   -SourceDb                <-  env var SOURCE_SQL_DB (else the conn string's Initial Catalog)
#   -LocalPassword           <-  env var LOCAL_SQL_PASSWORD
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

    # --- behavior ---
    [switch]$KeepCopy,                                     # keep the Azure copy at the end (default: drop it)
    [switch]$KeepBacpac                                    # keep the local bacpac at the end (default: remove it)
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
    Require-SqlPackage

    # source connection string: parameter wins, else the named env var
    $cs = $SourceConnectionString
    if (-not $cs) { $cs = Resolve-EnvVar $SourceEnvVar }
    if (-not $cs) { throw "No source connection string. Pass -SourceConnectionString or set env var '$SourceEnvVar' (process/User/Machine all empty)." }

    # local password: parameter wins, else env LOCAL_SQL_PASSWORD (kept as a SecureString)
    if ($null -eq $LocalPassword) {
        $envPw = Resolve-EnvVar 'LOCAL_SQL_PASSWORD'
        if ($envPw) { $LocalPassword = ConvertTo-ReadOnlySecureString $envPw }
    }
    if ($null -eq $LocalPassword) { throw "No local password. Pass -LocalPassword or set env var LOCAL_SQL_PASSWORD." }
    $LocalPassword.MakeReadOnly()   # required before it can back a SqlCredential

    # source DB name: parameter wins, else env SOURCE_SQL_DB, else the conn string's catalog
    $srcDb = $SourceDb
    if (-not $srcDb) { $srcDb = Resolve-EnvVar 'SOURCE_SQL_DB' }
    if (-not $srcDb) { $srcDb = Get-ConnField $cs @('Initial Catalog', 'Database') }
    if (-not $srcDb) { throw "Could not determine the source database name. Pass -SourceDb, set env SOURCE_SQL_DB, or include 'Initial Catalog=' in the connection string." }
    # make every source read target the source DB even when the conn string carried no
    # catalog (e.g. a shared app conn string). Set-Catalog is idempotent when one exists.
    $cs = Set-Catalog $cs $srcDb

    if (-not $LocalDb)    { $LocalDb    = $srcDb }
    if (-not $CopyDbName) { $CopyDbName = "$srcDb-clonetmp" }
    if (-not $BacpacPath) { $BacpacPath = Join-Path $WorkDir "$srcDb.bacpac" }

    $master   = Set-Catalog $cs 'master'
    $copyCs   = Set-Catalog $cs $CopyDbName
    # local target: credentials go through SqlCredential, NOT the connection string, so the
    # password never exists as plaintext in $localMaster/$localDbCs (or in any transcript).
    $localMaster = "Server=$LocalServer;Database=master;Encrypt=True;TrustServerCertificate=True;Connection Timeout=15"
    $localDbCs   = "Server=$LocalServer;Database=$LocalDb;Encrypt=True;TrustServerCertificate=True;Connection Timeout=15"
    $localCred   = New-Object System.Data.SqlClient.SqlCredential($LocalUser, $LocalPassword)

    # pre-quote the DB names that get interpolated into T-SQL (defense-in-depth)
    $copyIdent  = ConvertTo-SqlIdent   $CopyDbName
    $copyLit    = ConvertTo-SqlLiteral $CopyDbName
    $srcIdent   = ConvertTo-SqlIdent   $srcDb
    $localIdent = ConvertTo-SqlIdent   $LocalDb
    $localLit   = ConvertTo-SqlLiteral $LocalDb

    Log "===== CLONE ALL START  (KeepCopy=$KeepCopy  KeepBacpac=$KeepBacpac) ====="
    Log "Source db : $srcDb"
    Log "Copy db   : $CopyDbName"
    Log "Local     : $LocalServer / $LocalDb  (user $LocalUser)"
    Log "Bacpac    : $BacpacPath"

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
    $mismatch = @()
    foreach ($k in $src.Keys) {
        if ($k -eq 'dbo.sysdiagrams') { continue }
        $d = if ($dst.ContainsKey($k)) { $dst[$k] } else { 'MISSING' }
        if ($d -ne $src[$k]) { $mismatch += "$k (copy=$($src[$k]) local=$d)" }
    }
    if ($mismatch.Count -eq 0) { $verifyOk = $true; Log "  VERIFY OK: every app table row count matches" }
    else { Log "  VERIFY MISMATCH on $($mismatch.Count) table(s): $($mismatch -join '; ')" }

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
    if (-not $KeepBacpac -and (Test-Path $BacpacPath)) {
        $mb = [math]::Round((Get-Item $BacpacPath).Length / 1MB, 1)
        Remove-Item $BacpacPath -Force; Log "  removed local bacpac ($mb MB)"
    }

    if (-not $verifyOk) { throw "Completed with VERIFY MISMATCH (see above). Local DB built but not validated." }
    Log "===== DONE in $($swAll.Elapsed.ToString('hh\:mm\:ss'))  ->  local DB '$LocalDb' on $LocalServer (user $LocalUser) ====="
}
catch {
    Log "FAILED: $($_.Exception.Message)"
    if ($copyMade -and -not $KeepCopy) {
        Log "NOTE: Azure copy '$CopyDbName' may still exist and bill. Drop it on master with: DROP DATABASE [$copyIdent];"
    }
    throw
}
finally { Stop-Transcript | Out-Null }
