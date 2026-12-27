<#
.SYNOPSIS
    Signs a published koncreet release's koncreet-release.txt with an offline release key and uploads the signature.
.DESCRIPTION
    Run after the release workflow has published vX.Y.Z, on the machine holding the key. It downloads the release's
    statement, SHA256SUMS and tarball, checks that they agree and that both files were built by this tag's release
    workflow on a GitHub-hosted runner, signs the statement's exact bytes (ECDSA P-256 over SHA-256, DER encoded for
    openssl), verifies the new signature, and uploads koncreet-release.txt.sig. `koncreet upgrade` installs nothing
    from a release until that signature exists.
.EXAMPLE
    .\packaging\sign-release.ps1 -Version 0.3.0 -KeyPath E:\KoncreetKeys\koncreet-release-key-primary.pfx
#>
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9]+\.[0-9]+\.[0-9]+\z')][string]$Version,
    [Parameter(Mandatory)][string]$KeyPath,
    # Sign this local statement instead of downloading it, and do not upload (tests).
    [string]$StatementPath,
    # Do everything except the upload; the signature is left in the current folder.
    [switch]$NoUpload,
    [System.Security.SecureString]$Password
)
$ErrorActionPreference = 'Stop'
$repo = 'jimididit/koncreet'
$tag = "v$Version"
$keysFolder = Join-Path (Join-Path (Split-Path $PSScriptRoot) 'lib') 'release-keys'

# .NET signs as raw R || S (32 bytes each); openssl wants SEQUENCE { INTEGER r, INTEGER s }.
function ConvertTo-DerInteger([byte[]]$Value) {
    $start = 0
    while ($start -lt $Value.Length - 1 -and $Value[$start] -eq 0) { $start++ }
    $body = [byte[]]$Value[$start..($Value.Length - 1)]
    # A leading 1 bit would make the integer negative.
    if ($body[0] -ge 0x80) { $body = [byte[]](@([byte]0) + $body) }
    return [byte[]](@([byte]0x02, [byte]$body.Length) + $body)
}
function ConvertTo-DerSignature([byte[]]$Raw) {
    $r = ConvertTo-DerInteger ([byte[]]$Raw[0..31])
    $s = ConvertTo-DerInteger ([byte[]]$Raw[32..63])
    return [byte[]](@([byte]0x30, [byte]($r.Length + $s.Length)) + $r + $s)
}

$work = Join-Path ([IO.Path]::GetTempPath()) ("koncreet-sign-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    if ($StatementPath) { $statement = (Resolve-Path -LiteralPath $StatementPath).ProviderPath }
    else {
        gh release download $tag --repo $repo -p 'koncreet-release.txt' -p 'SHA256SUMS' -p 'koncreet.tar.gz' -D $work
        if ($LASTEXITCODE -ne 0) { throw "Could not download the files of $tag." }
        $statement = Join-Path $work 'koncreet-release.txt'
    }
    $bytes = [IO.File]::ReadAllBytes($statement)
    $text = [Text.Encoding]::ASCII.GetString($bytes)
    # Exactly what release.yml writes: LF line endings, these four lines, nothing after them. Clients ignore extra
    # lines, but nothing unexpected gets signed: a new field has to be added here as well.
    $layout = '\Aproduct=koncreet\nversion=([0-9]+\.[0-9]+\.[0-9]+)\nreleased=[0-9]{4}-[0-9]{2}-[0-9]{2}\nsha256=([0-9a-f]{64})\n\z'
    if ($text -cnotmatch $layout) { throw 'koncreet-release.txt does not have the expected layout; not signing.' }
    $statedVersion = $Matches[1]
    $statedHash = $Matches[2]
    if ($statedVersion -cne $Version) { throw "koncreet-release.txt is for $statedVersion, not $Version; not signing." }

    if (-not $StatementPath) {
        # What is signed has to be what this tag's release workflow built and published.
        $tarball = Join-Path $work 'koncreet.tar.gz'
        if ((Get-FileHash -LiteralPath $tarball -Algorithm SHA256).Hash.ToLowerInvariant() -cne $statedHash) { throw 'The published tarball does not match koncreet-release.txt; not signing.' }
        $listed = @(Get-Content -LiteralPath (Join-Path $work 'SHA256SUMS') | Where-Object { $_ -cmatch '^[0-9a-f]{64} [ *]koncreet\.tar\.gz\z' })
        if ($listed.Count -ne 1 -or $listed[0].Substring(0, 64) -cne $statedHash) { throw 'SHA256SUMS does not match koncreet-release.txt; not signing.' }
        foreach ($file in $tarball, $statement) {
            gh attestation verify $file --repo $repo --signer-workflow "$repo/.github/workflows/release.yml" --source-ref "refs/tags/$tag" --deny-self-hosted-runners | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "$(Split-Path $file -Leaf) has no valid build provenance from $tag's release workflow; not signing." }
        }
    }

    if (-not $Password) { $Password = Read-Host -AsSecureString "Password for $KeyPath" }
    $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
    $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2((Resolve-Path -LiteralPath $KeyPath).ProviderPath, $Password, $flags)
    try {
        $private = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($cert)
        $public = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($cert)
        if (-not $private) { throw "$KeyPath holds no ECDSA private key." }
        # The certificate's DER-encoded curve OID (1.2.840.10045.3.1.7) reads the same on .NET Framework and .NET.
        if ([BitConverter]::ToString($cert.GetKeyAlgorithmParameters()) -ne '06-08-2A-86-48-CE-3D-03-01-07') { throw "$KeyPath is not a P-256 key." }

        # Refuse a key the clients do not know: its signature would only look like an attack to them.
        $q = $public.ExportParameters($false).Q
        $header = [byte[]](0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04)
        $mine = [Convert]::ToBase64String([byte[]]($header + $q.X + $q.Y))
        $role = $null
        foreach ($pem in Get-ChildItem -LiteralPath $keysFolder -Filter '*.pem' -ErrorAction SilentlyContinue) {
            $pinned = ([IO.File]::ReadAllText($pem.FullName) -replace '-----[A-Z ]+-----', '') -replace '\s', ''
            if ($pinned -ceq $mine) { $role = $pem.BaseName }
        }
        if (-not $role) { throw "$KeyPath is not one of the keys in lib/release-keys; not signing." }

        $sha256 = [System.Security.Cryptography.HashAlgorithmName]::SHA256
        $raw = $private.SignData($bytes, $sha256)
        if ($raw.Length -ne 64 -or -not $public.VerifyData($bytes, $raw, $sha256)) { throw 'The new signature does not verify; nothing written.' }
    }
    finally { $cert.Dispose() }

    # A downloaded statement lives in the work folder, which is deleted below: -NoUpload keeps the signature here.
    $sigFolder = if ($StatementPath) { Split-Path $statement } elseif ($NoUpload) { (Get-Location).ProviderPath } else { $work }
    $sigPath = Join-Path $sigFolder 'koncreet-release.txt.sig'
    [IO.File]::WriteAllBytes($sigPath, (ConvertTo-DerSignature $raw))
    Write-Host "Signed koncreet $Version with the $role key"
    if (-not $NoUpload -and -not $StatementPath) {
        gh release upload $tag $sigPath --repo $repo --clobber
        if ($LASTEXITCODE -ne 0) { throw "Upload of koncreet-release.txt.sig to $tag failed." }
        Write-Host "Uploaded koncreet-release.txt.sig to $tag."
    }
    else { Write-Host "Wrote $sigPath (not uploaded)." }
}
finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
