# Collects the price charts and figures, locks them, and writes one file that only my app can open.
# Runs on GitHub (and on Windows PowerShell 5.1 for testing). STOCK_KEY: 64 random bytes in base64.
# A symbol that cannot be fetched keeps its last published answer, which carries its own date.
param([string]$Out = 'prices.bin', [string]$Live = '', [int]$Most = 999)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'
$secret = [Convert]::FromBase64String("$env:STOCK_KEY".Trim())
if ($secret.Length -ne 64) { throw 'STOCK_KEY is missing or has the wrong length' }
$key = [byte[]]$secret[0..31]
$macKey = [byte[]]$secret[32..63]
$web = @{ UseBasicParsing = $true; UserAgent = 'Mozilla/5.0'; TimeoutSec = 20 }

function Read-Body([string]$Url) {
    $answer = Invoke-WebRequest $Url @web
    [Text.Encoding]::UTF8.GetString($answer.RawContentStream.ToArray())
}
function Open-Box([byte[]]$Box) {
    $mac = New-Object Security.Cryptography.HMACSHA256 (, $macKey)
    $iv = [byte[]]$Box[0..15]
    $body = New-Object byte[] ($Box.Length - 48)
    [Array]::Copy($Box, 48, $body, 0, $body.Length)
    if ([Convert]::ToBase64String($mac.ComputeHash([byte[]]($iv + $body))) -ne [Convert]::ToBase64String([byte[]]$Box[16..47])) { throw 'the published file does not fit the key' }
    $aes = [Security.Cryptography.Aes]::Create()
    $aes.Key = $key; $aes.IV = $iv
    $zip = New-Object IO.Compression.GZipStream (New-Object IO.MemoryStream (, $aes.CreateDecryptor().TransformFinalBlock($body, 0, $body.Length))), ([IO.Compression.CompressionMode]::Decompress)
    (New-Object IO.StreamReader $zip, ([Text.Encoding]::UTF8)).ReadToEnd()
}
function Close-Box([string]$Text) {
    $memory = New-Object IO.MemoryStream
    $zip = New-Object IO.Compression.GZipStream $memory, ([IO.Compression.CompressionMode]::Compress)
    $plain = [Text.Encoding]::UTF8.GetBytes($Text)
    $zip.Write($plain, 0, $plain.Length)
    $zip.Dispose()
    $zipped = $memory.ToArray()
    $aes = [Security.Cryptography.Aes]::Create()
    $aes.Key = $key
    $aes.GenerateIV()
    $body = $aes.CreateEncryptor().TransformFinalBlock($zipped, 0, $zipped.Length)
    $mac = New-Object Security.Cryptography.HMACSHA256 (, $macKey)
    , [byte[]]($aes.IV + $mac.ComputeHash([byte[]]($aes.IV + $body)) + $body)
}
# Only what the page reads, so the file stays small
function Get-Short([string]$Raw) {
    $chart = ($Raw | ConvertFrom-Json).chart.result[0]
    if (-not $chart.meta.regularMarketPrice -or -not $chart.timestamp) { throw 'no price' }
    $quote = $chart.indicators.quote[0]
    $short = @{
        meta = $chart.meta | Select-Object shortName, regularMarketPrice, regularMarketTime, regularMarketChangePercent, regularMarketVolume, gmtoffset, fiftyTwoWeekHigh, fiftyTwoWeekLow
        timestamp = @($chart.timestamp)
        indicators = @{ quote = @(@{ close = @($quote.close | ForEach-Object { if ($null -eq $_) { $null } else { [Math]::Round([double]$_, 4) } }); volume = @($quote.volume) }) }
    }
    if ($chart.events.dividends) { $short.events = @{ dividends = $chart.events.dividends } }
    @{ chart = @{ result = @($short) } } | ConvertTo-Json -Depth 9 -Compress
}

# What is published now, as a starting point
$old = $null
if ($Live) { try { $old = Open-Box (Invoke-WebRequest "${Live}?t=$(Get-Random)" @web).RawContentStream.ToArray() | ConvertFrom-Json } catch { Write-Warning "nothing to start from: $($_.Exception.Message)" } }

$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$charts = New-Object Collections.Generic.List[string]
$fresh = 0
$stop = $false
foreach ($symbol in @(Get-Content (Join-Path $PSScriptRoot 'symbols.txt') | Where-Object { $_ } | Select-Object -First $Most)) {
    $body = $null
    if (-not $stop) {
        try {
            $body = Get-Short (Read-Body "https://query1.finance.yahoo.com/v8/finance/chart/$([Uri]::EscapeDataString($symbol))?range=1y&interval=1d&events=div")
            $fresh++
        }
        catch {
            Write-Warning "$symbol $($_.Exception.Message)"
            if ($_.Exception.Message -match '429') { $stop = $true } # asked too often: leave it alone until the next run
        }
        Start-Sleep -Milliseconds 250
    }
    if (-not $body -and $old.charts.$symbol) { $body = $old.charts.$symbol | ConvertTo-Json -Depth 9 -Compress }
    if ($body) { $charts.Add("`"$symbol`":$body") }
}
if (-not $fresh) { throw 'no price could be fetched; the published file stays' }

$korea = 'null'
try { $korea = Read-Body 'https://ylyh5091-commits.github.io/econ-news-10/data/figures.json'; $null = $korea | ConvertFrom-Json }
catch { Write-Warning "figures $($_.Exception.Message)"; $korea = if ($old.figures.korea) { $old.figures.korea | ConvertTo-Json -Depth 9 -Compress } else { 'null' } }
# The US price index comes out once a month: once a day is plenty
$us = 'null'; $usAt = 0
if ($old.figures.us) { $us = $old.figures.us | ConvertTo-Json -Depth 9 -Compress; $usAt = [long]$old.usAt }
if ($now - $usAt -gt 72000) {
    try { $new = Read-Body 'https://api.bls.gov/publicAPI/v1/timeseries/data/CUUR0000SA0'; if (($new | ConvertFrom-Json).Results.series[0].data.Count) { $us = $new; $usAt = $now } }
    catch { Write-Warning "us prices $($_.Exception.Message)" }
}
$box = Close-Box "{`"made`":$now,`"usAt`":$usAt,`"charts`":{$($charts -join ',')},`"figures`":{`"korea`":$korea,`"us`":$us}}"
$null = Open-Box $box | ConvertFrom-Json # it must open again before it goes out
[IO.File]::WriteAllBytes([IO.Path]::GetFullPath((Join-Path (Get-Location) $Out)), $box)
"$fresh fresh of $($charts.Count) charts, $([int]($box.Length / 1KB)) KB"
