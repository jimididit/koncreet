<#
.SYNOPSIS
    Makes the two koncreet release signing keys (primary and backup), each in its own password-protected .pfx.
.DESCRIPTION
    Run once, on the offline machine or media that will hold the keys. The keys are ECDSA P-256, made in memory and
    written only to the .pfx files: nothing goes into the Windows certificate store. Keep the two .pfx files apart
    (two offline media), each with its own strong password. primary.pem and backup.pem are the public halves: they
    go into lib/release-keys/ in the repository. The .pfx files and their passwords never leave your hands.
.EXAMPLE
    .\packaging\new-release-key.ps1 -OutputFolder E:\KoncreetKeys
#>
param(
    [Parameter(Mandatory)][string]$OutputFolder,
    # For automated tests only; interactive use prompts (twice) for each key's password.
    [System.Security.SecureString]$PrimaryPassword,
    [System.Security.SecureString]$BackupPassword
)
$ErrorActionPreference = 'Stop'

$MinimumPassword = 16

# Compares two SecureStrings in their unmanaged copies, zeroed afterwards, so no plaintext string is left on the heap.
function Test-SamePassword([System.Security.SecureString]$A, [System.Security.SecureString]$B) {
    if ($A.Length -ne $B.Length) { return $false }
    $marshal = [Runtime.InteropServices.Marshal]
    $pa = $marshal::SecureStringToBSTR($A); $pb = $marshal::SecureStringToBSTR($B)
    try {
        $same = $true
        for ($i = 0; $i -lt $A.Length * 2; $i += 2) { if ($marshal::ReadInt16($pa, $i) -ne $marshal::ReadInt16($pb, $i)) { $same = $false } }
        return $same
    }
    finally { $marshal::ZeroFreeBSTR($pa); $marshal::ZeroFreeBSTR($pb) }
}

function Read-NewPassword([string]$Role) {
    while ($true) {
        $a = Read-Host -AsSecureString "Password for the $Role key (at least $MinimumPassword characters)"
        $b = Read-Host -AsSecureString "Repeat it"
        if (-not (Test-SamePassword $a $b)) { Write-Host 'The two entries differ; try again.'; continue }
        if ($a.Length -lt $MinimumPassword) { Write-Host "Too short; use at least $MinimumPassword characters."; continue }
        return $a
    }
}

# The public key as SubjectPublicKeyInfo DER, which is what openssl reads. Built by hand because Windows
# PowerShell 5.1 has no ExportSubjectPublicKeyInfo: a fixed P-256 header, then the point as 04 || X || Y.
function Get-PublicDer([System.Security.Cryptography.ECDsa]$Key) {
    $q = $Key.ExportParameters($false).Q
    $header = [byte[]](0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04)
    return [byte[]]($header + $q.X + $q.Y)
}

function Write-NewFile([string]$Path, [byte[]]$Bytes) {
    # CreateNew: the write itself refuses a file that appeared since the check below.
    $stream = New-Object IO.FileStream($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try { $stream.Write($Bytes, 0, $Bytes.Length) } finally { $stream.Dispose() }
}

$folder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputFolder)
$roles = 'primary', 'backup'
# Check everything before writing anything, so a refusal or a bad password never leaves half a key set behind.
foreach ($role in $roles) {
    foreach ($name in "koncreet-release-key-$role.pfx", "$role.pem") {
        $path = Join-Path $folder $name
        if (Test-Path -LiteralPath $path) { throw "$path already exists; refusing to overwrite a key." }
    }
}
$passwords = @{}
foreach ($role in $roles) {
    $given = if ($role -eq 'primary') { $PrimaryPassword } else { $BackupPassword }
    if ($given -and $given.Length -lt $MinimumPassword) { throw "The $role password is shorter than $MinimumPassword characters." }
    $passwords[$role] = if ($given) { $given } else { Read-NewPassword $role }
}
if (Test-SamePassword $passwords['primary'] $passwords['backup']) { throw 'The primary and backup keys need different passwords. Nothing was written.' }

New-Item -ItemType Directory -Force -Path $folder | Out-Null
$written = @()
$done = $false
try {
    foreach ($role in $roles) {
        $pfx = Join-Path $folder "koncreet-release-key-$role.pfx"
        $pem = Join-Path $folder "$role.pem"
        $key = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
        try {
            $request = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest("CN=koncreet release key ($role)", $key, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
            $now = [DateTimeOffset]::UtcNow
            $cert = $request.CreateSelfSigned($now.AddMinutes(-5), $now.AddYears(20))
            try { $bytes = $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $passwords[$role]) }
            finally { $cert.Dispose() }
            $written += $pfx
            Write-NewFile $pfx $bytes

            $der = Get-PublicDer $key
            $base64 = [Convert]::ToBase64String($der) -replace '(.{64})', "`$1`n"
            $text = "-----BEGIN PUBLIC KEY-----`n$($base64.TrimEnd("`n"))`n-----END PUBLIC KEY-----`n"
            $written += $pem
            Write-NewFile $pem ([Text.Encoding]::ASCII.GetBytes($text))

            $sha = [System.Security.Cryptography.SHA256]::Create()
            $fingerprint = ([BitConverter]::ToString($sha.ComputeHash($der)) -replace '-', '').ToLowerInvariant()
            $sha.Dispose()
            Write-Host "Wrote $pfx and $role.pem (fingerprint $fingerprint)"
        }
        finally { $key.Dispose() }
    }
    $done = $true
}
finally {
    # A key without its recorded public half (or the reverse) is useless and confusing: remove this run's files.
    if (-not $done) { foreach ($path in $written) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } }
}
Write-Host "Copy primary.pem and backup.pem into lib/release-keys/. Keep the two .pfx files offline and apart, with their passwords."
