param()
$ErrorActionPreference = 'Continue'
$Port    = 5000
$BaseDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# TLS (main thread)
[System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
[System.Net.ServicePointManager]::SecurityProtocol =
    [System.Net.SecurityProtocolType]::Tls12 -bor
    [System.Net.SecurityProtocolType]::Tls11 -bor
    [System.Net.SecurityProtocolType]::Tls
try { [System.Net.ServicePointManager]::Expect100Continue = $false } catch {}

function Read-Ini {
    param([string]$Path)
    $cfg = @{}
    $sec = $null
    if (-not (Test-Path $Path)) { return $cfg }
    foreach ($raw in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        $line = $raw.Trim()
        if ((-not $line) -or $line.StartsWith('#')) { continue }
        if ($line -match '^\[(.+)\]$') {
            $sec = $Matches[1].Trim()
            $cfg[$sec] = [System.Collections.Generic.List[string]]::new()
        } elseif ($sec) {
            if ($line -match '=') {
                $val = ($line -split '=', 2)[1].Trim()
            } else {
                $val = $line
            }
            if ($val) { $cfg[$sec].Add($val) }
        }
    }
    return $cfg
}

function Get-IniFirst {
    param($Cfg, [string]$Key, [string]$Default = '')
    if ($Cfg.ContainsKey($Key) -and $Cfg[$Key].Count -gt 0) { return $Cfg[$Key][0] }
    return $Default
}

function Resolve-PkgProc {
    param($Cfg, [string]$PkgKey, [string]$ProcKey)
    $rp = Get-IniFirst $Cfg $PkgKey
    $rc = Get-IniFirst $Cfg $ProcKey
    if ($rc -match '\.') {
        $pts = $rc -split '\.', 2
        return @{ pkg = $pts[0].Trim(); proc = $pts[1].Trim() }
    }
    return @{ pkg = $rp; proc = $rc }
}

# ================================================================
#  Request handler - runs inside RunspacePool thread
# ================================================================
$HandlerScript = {
    param([System.Net.HttpListenerContext]$ctx, [string]$baseDir)

    # TLS per thread
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    [System.Net.ServicePointManager]::SecurityProtocol =
        [System.Net.SecurityProtocolType]::Tls12 -bor
        [System.Net.SecurityProtocolType]::Tls11 -bor
        [System.Net.SecurityProtocolType]::Tls
    try { [System.Net.ServicePointManager]::Expect100Continue = $false } catch {}

    $cfgPath = Join-Path $baseDir 'Config.ini'

    function hRead-Ini {
        param([string]$Path)
        $cfg = @{}
        $sec = $null
        if (-not (Test-Path $Path)) { return $cfg }
        foreach ($raw in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
            $line = $raw.Trim()
            if ((-not $line) -or $line.StartsWith('#')) { continue }
            if ($line -match '^\[(.+)\]$') {
                $sec = $Matches[1].Trim()
                $cfg[$sec] = [System.Collections.Generic.List[string]]::new()
            } elseif ($sec) {
                if ($line -match '=') {
                    $val = ($line -split '=', 2)[1].Trim()
                } else {
                    $val = $line
                }
                if ($val) { $cfg[$sec].Add($val) }
            }
        }
        return $cfg
    }

    function hGet-IniFirst {
        param($Cfg, [string]$Key, [string]$Default = '')
        if ($Cfg.ContainsKey($Key) -and $Cfg[$Key].Count -gt 0) { return $Cfg[$Key][0] }
        return $Default
    }

    function hGet-Headers {
        param($Cfg)
        $h = @{}
        foreach ($line in $Cfg['API KEY']) {
            $parts = $line -split '\s+', 2
            if ($parts.Count -eq 2) {
                $h[$parts[0].Trim()] = $parts[1].Trim()
            }
        }
        return $h
    }

    function hResolve-PkgProc {
        param($Cfg, [string]$PkgKey, [string]$ProcKey)
        $rp = hGet-IniFirst $Cfg $PkgKey
        $rc = hGet-IniFirst $Cfg $ProcKey
        if ($rc -match '\.') {
            $pts = $rc -split '\.', 2
            return @{ pkg = $pts[0].Trim(); proc = $pts[1].Trim() }
        }
        return @{ pkg = $rp; proc = $rc }
    }

    function hReset-ServicePoint {
        param([string]$Url)
        try {
            $sp = [System.Net.ServicePointManager]::FindServicePoint([System.Uri]::new($Url))
            if ($sp) {
                $sp.ConnectionLeaseTimeout = 5000
                $sp.MaxIdleTime = 3000
            }
        } catch {}
    }

    function hSend-Bytes {
        param($Res, [int]$Status, [string]$Ctype, [byte[]]$Bytes)
        try {
            $Res.StatusCode       = $Status
            $Res.ContentType      = $Ctype
            $Res.ContentLength64  = $Bytes.Length
            $Res.Headers.Add('Access-Control-Allow-Origin',  '*')
            $Res.Headers.Add('Access-Control-Allow-Methods', 'GET,POST,OPTIONS')
            $Res.Headers.Add('Access-Control-Allow-Headers', 'Content-Type')
            $Res.Headers.Add('Connection', 'close')
            $Res.OutputStream.Write($Bytes, 0, $Bytes.Length)
        } finally {
            try { $Res.Close() } catch {}
        }
    }

    function hSend-Json {
        param($Res, [int]$Status, $Obj)
        $j     = $Obj | ConvertTo-Json -Compress -Depth 10
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($j)
        hSend-Bytes $Res $Status 'application/json; charset=utf-8' $bytes
    }

    function hSend-File {
        param($Res, [string]$Name, [string]$Bd)
        $fp = Join-Path $Bd $Name
        if (Test-Path $fp) {
            hSend-Bytes $Res 200 'text/html; charset=utf-8' ([System.IO.File]::ReadAllBytes($fp))
        } else {
            $Res.StatusCode = 404
            try { $Res.Close() } catch {}
        }
    }

    # Invoke external API
    # Timeout: no retry (prevents 65s browser timeout collision)
    # ConnectionClosed / ReceiveFailure / SendFailure: 1 retry (recovers idle drops)
    function hInvoke-Api {
        param([string]$Url, $Hdrs, [string]$PayloadJson, [int]$TimeoutMs = 30000)
        $connRetry = 1
        while ($true) {
            hReset-ServicePoint $Url
            try {
                $wr = [System.Net.HttpWebRequest]::Create($Url)
                $wr.Method          = 'POST'
                $wr.ContentType     = 'application/json'
                $wr.Timeout         = $TimeoutMs
                $wr.ReadWriteTimeout = $TimeoutMs
                $wr.KeepAlive       = $false
                $wr.ConnectionGroupName = [System.Guid]::NewGuid().ToString()
                $wr.ServerCertificateValidationCallback = { $true }
                foreach ($kv in $Hdrs.GetEnumerator()) {
                    $wr.Headers.Add($kv.Key, $kv.Value)
                }
                $pb = [System.Text.Encoding]::UTF8.GetBytes($PayloadJson)
                $wr.ContentLength = $pb.Length
                $s = $wr.GetRequestStream()
                $s.Write($pb, 0, $pb.Length)
                $s.Close()
                $wresp = $wr.GetResponse()
                $rdr   = [System.IO.StreamReader]::new($wresp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $rb    = $rdr.ReadToEnd()
                $rdr.Close()
                $wresp.Close()
                return @{ ok = $true; body = $rb; status = 200 }
            } catch [System.Net.WebException] {
                $ex = $_.Exception
                $st = $ex.Status.ToString()
                if ($ex.Response) {
                    $sc  = [int]$ex.Response.StatusCode
                    $sr  = [System.IO.StreamReader]::new($ex.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                    $det = $sr.ReadToEnd()
                    $sr.Close()
                    $maxLen = [Math]::Min(500, $det.Length)
                    return @{ ok = $false; status = $sc; error = "HTTP $sc"; detail = $det.Substring(0, $maxLen) }
                } elseif (($st -eq 'ConnectionClosed' -or $st -eq 'ReceiveFailure' -or $st -eq 'SendFailure') -and $connRetry -gt 0) {
                    $connRetry--
                    [Console]::WriteLine("  [RETRY] $st")
                    Start-Sleep -Milliseconds 400
                } else {
                    if ($st -eq 'Timeout') {
                        $em = 'API 응답 없음 (30초 초과) - 네트워크/VPN 확인'
                    } else {
                        $em = "${st}: $($ex.Message)"
                        if ($ex.InnerException) {
                            $em = $em + ' | ' + $ex.InnerException.Message
                        }
                    }
                    return @{ ok = $false; status = 503; error = $em }
                }
            } catch {
                return @{ ok = $false; status = 500; error = $_.Exception.Message }
            }
        }
    }

    # ---- Request dispatch ----
    $req = $ctx.Request
    $res = $ctx.Response
    $m   = $req.HttpMethod
    $p   = $req.Url.AbsolutePath
    [Console]::WriteLine("  [$m] $p")

    try {
        # CORS preflight
        if ($m -eq 'OPTIONS') {
            $res.StatusCode = 204
            $res.Headers.Add('Access-Control-Allow-Origin',  '*')
            $res.Headers.Add('Access-Control-Allow-Methods', 'GET,POST,OPTIONS')
            $res.Headers.Add('Access-Control-Allow-Headers', 'Content-Type')
            $res.Headers.Add('Connection', 'close')
            try { $res.Close() } catch {}
            return
        }

        # GET
        if ($m -eq 'GET') {
            if ($p -eq '/' -or $p -eq '/index.html') {
                hSend-File $res 'index.html' $baseDir
                return
            }
            if ($p -eq '/api/ping') {
                hSend-Json $res 200 @{ ok = $true; time = (Get-Date -Format 'HH:mm:ss') }
                return
            }
            if ($p -eq '/api/config') {
                $c   = hRead-Ini $cfgPath
                $rr  = hResolve-PkgProc $c 'SEARCH PKG' 'SEARCH PROC'
                $h   = hGet-Headers $c
                $prms = @()
                if ($c.ContainsKey('SEARCH PARAM')) { $prms = @($c['SEARCH PARAM']) }
                hSend-Json $res 200 @{
                    pkg     = $rr.pkg
                    proc    = $rr.proc
                    params  = $prms
                    headers = @($h.Keys)
                }
                return
            }
            $res.StatusCode = 404
            try { $res.Close() } catch {}
            return
        }

        # POST
        if ($m -eq 'POST') {
            $body = [System.IO.StreamReader]::new($req.InputStream, [System.Text.Encoding]::UTF8).ReadToEnd()
            $prm  = $null
            try   { $prm = $body | ConvertFrom-Json } catch { $prm = @{} }
            $c    = hRead-Ini $cfgPath
            $url  = hGet-IniFirst $c 'API URL'
            $hdrs = hGet-Headers $c

            # /api/search
            if ($p -eq '/api/search') {
                if (-not $url) {
                    hSend-Json $res 500 @{ error = '[API URL] missing in Config.ini' }
                    return
                }
                $rr      = hResolve-PkgProc $c 'SEARCH PKG' 'SEARCH PROC'
                $payload = @{ user_name = 'API'; package_name = $rr.pkg; procedure_name = $rr.proc; params = $prm } | ConvertTo-Json -Compress -Depth 10
                [Console]::WriteLine("  [SEARCH] $($rr.pkg).$($rr.proc)")
                [Console]::WriteLine("  [PARAM ] $body")
                $r = hInvoke-Api $url $hdrs $payload 30000
                if ($r.ok) {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($r.body)
                    hSend-Bytes $res 200 'application/json; charset=utf-8' $bytes
                } else {
                    hSend-Json $res $r.status @{ error = $r.error; detail = $r.detail }
                }
                return
            }

            # /api/popup
            if ($p -eq '/api/popup') {
                $popType = $prm.type
                $secKey  = "POPUP $popType"
                if ((-not $c.ContainsKey($secKey)) -or $c[$secKey].Count -lt 1) {
                    hSend-Json $res 200 @{ error = "Config.ini: [$secKey] 섹션이 없습니다" }
                    return
                }
                $popVal = $c[$secKey][0]
                if ($c[$secKey].Count -ge 2) {
                    $popPkg  = $c[$secKey][0]
                    $popProc = $c[$secKey][1]
                } elseif ($popVal -match '\.') {
                    $pts     = $popVal -split '\.', 2
                    $popPkg  = $pts[0].Trim()
                    $popProc = $pts[1].Trim()
                } else {
                    $popPkg  = hGet-IniFirst $c 'SEARCH PKG'
                    $popProc = $popVal
                }
                $pCompcd = ''
                $pWord   = ''
                if ($prm.pcompcd) { $pCompcd = "$($prm.pcompcd)".Trim() }
                if ($prm.pword)   { $pWord   = "$($prm.pword)".Trim()   }
                $params4 = @{}
                if ($pCompcd) { $params4['PCOMPCD'] = $pCompcd }
                if ($pWord) {
                    $params4['PWORD'] = $pWord
                } else {
                    $params4['PWORD'] = '%'
                }
                $payload4 = @{ user_name = 'API'; package_name = $popPkg; procedure_name = $popProc; params = $params4 } | ConvertTo-Json -Compress -Depth 10
                [Console]::WriteLine("  [POPUP] $popType  $popPkg.$popProc")
                $r4 = hInvoke-Api $url $hdrs $payload4 30000
                if ($r4.ok) {
                    $bytes4 = [System.Text.Encoding]::UTF8.GetBytes($r4.body)
                    hSend-Bytes $res 200 'application/json; charset=utf-8' $bytes4
                } else {
                    hSend-Json $res $r4.status @{ error = $r4.error; detail = $r4.detail }
                }
                return
            }

            # /api/analyze  (Claude AI invoice analysis)
            if ($p -eq '/api/analyze') {
                $claudeKey   = hGet-IniFirst $c 'CLAUDE API'
                $claudeModel = hGet-IniFirst $c 'CLAUDE MODEL' 'claude-sonnet-4-6'
                if (-not $claudeKey) {
                    hSend-Json $res 500 @{ error = 'Config.ini [CLAUDE API] 키 없음' }
                    return
                }
                if (-not $prm.pdf) {
                    hSend-Json $res 400 @{ error = 'PDF 데이터 없음' }
                    return
                }
                $ptJson = '{"INVOICE_NO":null,"CONTRACT_NO":null,"SUPPLIER_NAME":null,"RECEIVER_NAME":null,"VESSEL_NAME":null,"IMO_NO":null,"PAYMENT_DATE":null,"SUPPLY_DATE":null,"PORT":null,"CURRENCY":"USD","items":[{"COST_CODE":"55111","DESCRIPTION":null,"QUANTITY":0,"UNIT":"MT","UNIT_PRICE":0,"AMOUNT":0}],"TOTAL_AMOUNT":0,"BANK_NAME":null,"ACCOUNT_NO":null,"SWIFT_CODE":null}'
                $ptText = "Analyze this bunker supply invoice PDF. Cost codes: 55111=HFO/VLSFO/IFO, 55122=MGO/MDO/LSMGO, 55199=Barging/PortDues/Surveyor. Return ONLY JSON: $ptJson"
                $msgContent = @(
                    @{ type = 'document'; source = @{ type = 'base64'; media_type = 'application/pdf'; data = $prm.pdf } },
                    @{ type = 'text'; text = $ptText }
                )
                $claudePayload = @{
                    model      = $claudeModel
                    max_tokens = 2048
                    messages   = @(@{ role = 'user'; content = $msgContent })
                } | ConvertTo-Json -Compress -Depth 20
                $hdrsA = @{
                    'x-api-key'         = $claudeKey
                    'anthropic-version' = '2023-06-01'
                    'anthropic-beta'    = 'pdfs-2024-09-25'
                }
                [Console]::WriteLine("  [ANALYZE] $claudeModel  pdfLen=$($prm.pdf.Length)")
                $rA = hInvoke-Api 'https://api.anthropic.com/v1/messages' $hdrsA $claudePayload 120000
                if (-not $rA.ok) {
                    hSend-Json $res $rA.status @{ error = "Claude error: $($rA.error)"; detail = $rA.detail }
                    return
                }
                try {
                    $cresp = $rA.body | ConvertFrom-Json
                    $txt   = $cresp.content[0].text
                    [Console]::WriteLine("  [ANALYZE OK] tokens=$($cresp.usage.output_tokens)")
                    $rx  = [System.Text.RegularExpressions.Regex]::new('(?s)\{.*\}')
                    $rxm = $rx.Match($txt)
                    if ($rxm.Success) {
                        $bytesA = [System.Text.Encoding]::UTF8.GetBytes($rxm.Value)
                        hSend-Bytes $res 200 'application/json; charset=utf-8' $bytesA
                    } else {
                        hSend-Json $res 200 @{ raw = $txt }
                    }
                } catch {
                    hSend-Json $res 500 @{ error = "응답 파싱 오류: $($_.Exception.Message)" }
                }
                return
            }

            $res.StatusCode = 404
            try { $res.Close() } catch {}
            return
        }

        $res.StatusCode = 405
        try { $res.Close() } catch {}

    } catch {
        [Console]::WriteLine("  [ERR] $($_.Exception.Message)")
        try { $ctx.Response.StatusCode = 500; $ctx.Response.Close() } catch {}
    }
}

# ================================================================
#  Main: HTTP listener + RunspacePool (max 10 concurrent)
# ================================================================
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://localhost:$Port/")
$listener.Prefixes.Add("http://127.0.0.1:$Port/")

try {
    $listener.Start()
} catch {
    Write-Host "[ERROR] Port $Port already in use. Close the existing window and restart."
    Read-Host 'Press Enter to exit'
    exit 1
}

$c0  = Read-Ini (Join-Path $BaseDir 'Config.ini')
$rr0 = Resolve-PkgProc $c0 'SEARCH PKG' 'SEARCH PROC'

Write-Host ('=' * 56)
Write-Host '  Bunker Supply Cost  (PowerShell HTTP Server)'
Write-Host ('=' * 56)
Write-Host ('  API  : ' + (Get-IniFirst $c0 'API URL'))
Write-Host ('  PKG  : ' + $rr0.pkg)
Write-Host ('  PROC : ' + $rr0.proc)
Write-Host ("  URL  : http://localhost:$Port  [multi-thread]")
Write-Host '  STOP : Ctrl+C or close this window'
Write-Host ('=' * 56)

$null = Start-Job -ScriptBlock { Start-Sleep 2; Start-Process 'http://localhost:5000' }

$pool = [runspacefactory]::CreateRunspacePool(1, 10)
$pool.Open()

Write-Host '  [READY] Waiting for requests...'

try {
    while ($listener.IsListening) {
        try { $ctx = $listener.GetContext() } catch { break }
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        $ps.AddScript($HandlerScript).AddArgument($ctx).AddArgument($BaseDir) | Out-Null
        $null = $ps.BeginInvoke()
    }
} finally {
    Write-Host "`n  Server stopped."
    try { $pool.Close(); $pool.Dispose() } catch {}
    try { $listener.Stop() } catch {}
}
