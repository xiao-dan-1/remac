#Requires -Version 5.1
<#
.SYNOPSIS
    remac - MAC 地址修改工具（命令行版）
.EXAMPLE
    remac -Random
    remac -Mac 02-AB-CD-EF-12-34
    remac -Restore
    remac -Random -Adapter "Wi-Fi"
    remac -List
.NOTES
    需要管理员权限运行
#>

param(
    [switch]$Random,
    [string]$Mac,
    [switch]$Restore,
    [switch]$List,
    [string]$Adapter
)

# ============================================================
# 管理员权限检查与提权（仅修改操作需要）
# ============================================================
function Ensure-Admin {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        $argList = @()
        if ($Random)  { $argList += '-Random' }
        if ($Mac)     { $argList += "-Mac `"$Mac`"" }
        if ($Restore) { $argList += '-Restore' }
        if ($Adapter) { $argList += "-Adapter `"$Adapter`"" }
        $joined = $argList -join ' '
        $outFile = Join-Path $env:TEMP "remac_out_$PID.txt"
        if (Test-Path $outFile) { Remove-Item $outFile -Force }
        # 提权进程逐行写入（每行独立 open/close）
        $script = @"
Set-Location '$PSScriptRoot'
`$outPath = '$outFile'
function Log(`$msg) { `$msg | Out-File -FilePath `$outPath -Append -Encoding UTF8 }
# 重定向 Write-Host 到文件
`$PSDefaultParameterValues['Write-Host:ForegroundColor'] = `$null
function Write-Host {
    param([Parameter(Position=0)][object]`$Object='', [switch]`$NoNewline, [ConsoleColor]`$ForegroundColor)
    if (`$NoNewline) { [System.IO.File]::AppendAllText(`$outPath, [string]`$Object, [System.Text.Encoding]::UTF8) }
    else { [System.IO.File]::AppendAllText(`$outPath, [string]`$Object + [Environment]::NewLine, [System.Text.Encoding]::UTF8) }
}
& '$PSCommandPath' $joined
"@
        $proc = Start-Process powershell.exe -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $script
        ) -PassThru -WindowStyle Hidden
        # 流式尾随输出
        $lastLen = 0
        $bomSkipped = $false
        while (-not $proc.HasExited) {
            Start-Sleep -Milliseconds 300
            if (Test-Path $outFile) {
                try {
                    $fs = [System.IO.FileStream]::new($outFile, 'Open', 'Read', 'ReadWrite')
                    if ($fs.Length -gt $lastLen) {
                        $fs.Position = $lastLen
                        $buf = New-Object byte[] ($fs.Length - $lastLen)
                        $fs.Read($buf, 0, $buf.Length) | Out-Null
                        $lastLen = $fs.Length
                        $fs.Close()
                        # 跳过 BOM
                        if (-not $bomSkipped -and $buf.Length -ge 3 -and $buf[0] -eq 0xEF -and $buf[1] -eq 0xBB -and $buf[2] -eq 0xBF) {
                            $buf = $buf[3..($buf.Length - 1)]
                            $bomSkipped = $true
                        }
                        $text = [System.Text.Encoding]::UTF8.GetString($buf)
                        if ($text) { Write-Host $text -NoNewline }
                    } else { $fs.Close() }
                } catch {}
            }
        }
        # 读取剩余
        Start-Sleep -Milliseconds 300
        if (Test-Path $outFile) {
            try {
                $fs = [System.IO.FileStream]::new($outFile, 'Open', 'Read', 'ReadWrite')
                if ($fs.Length -gt $lastLen) {
                    $fs.Position = $lastLen
                    $buf = New-Object byte[] ($fs.Length - $lastLen)
                    $fs.Read($buf, 0, $buf.Length) | Out-Null
                    $fs.Close()
                    if (-not $bomSkipped -and $buf.Length -ge 3 -and $buf[0] -eq 0xEF -and $buf[1] -eq 0xBB -and $buf[2] -eq 0xBF) {
                        $buf = $buf[3..($buf.Length - 1)]
                    }
                    $text = [System.Text.Encoding]::UTF8.GetString($buf)
                    if ($text) { Write-Host $text -NoNewline }
                } else { $fs.Close() }
            } catch {}
            Remove-Item $outFile -Force -ErrorAction SilentlyContinue
        }
        exit $proc.ExitCode
    }
}

# ============================================================
# 网卡枚举与注册表定位
# ============================================================
function Get-PhysicalAdapters {
    Get-NetAdapter | Where-Object {
        $_.PhysicalMediaType -and $_.HardwareInterface -eq $true -and $_.Status -ne 'Not Present'
    } | Select-Object Name, InterfaceDescription, MacAddress, Status, InterfaceIndex, InterfaceGuid
}

function Find-AdapterRegistryKey([string]$InterfaceDescription) {
    $basePath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
    Get-ChildItem $basePath -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -match '\\\d{4}$'
    } | ForEach-Object {
        $desc = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DriverDesc
        if ($desc -eq $InterfaceDescription) { return $_.PSPath }
    }
}

function Test-WifiRandomSupport([string]$AdapterName) {
    $null -ne (Get-NetAdapterAdvancedProperty -Name $AdapterName -RegistryKeyword 'SupportMACRandom' -ErrorAction SilentlyContinue)
}

# ============================================================
# MAC 地址工具函数
# ============================================================
function New-RandomMac {
    $firstByte = (Get-Random -Minimum 0 -Maximum 256) -band 0xFC -bor 0x02
    $bytes = @($firstByte)
    1..5 | ForEach-Object { $bytes += Get-Random -Minimum 0 -Maximum 256 }
    return ($bytes | ForEach-Object { '{0:X2}' -f $_ }) -join '-'
}

function Test-MacAddress([string]$Mac) {
    $clean = $Mac -replace '[-:.]', ''
    if ($clean -notmatch '^[0-9A-Fa-f]{12}$') { return $false }
    $firstByte = [Convert]::ToByte($clean.Substring(0, 2), 16)
    return -not ($firstByte -band 0x01)
}

function Format-MacForRegistry([string]$Mac) {
    return ($Mac -replace '[-:.]', '').ToUpper()
}

function Format-MacForDisplay([string]$Mac) {
    $clean = ($Mac -replace '[-:.]', '').ToUpper()
    return ($clean -split '(.{2})' | Where-Object { $_ }) -join '-'
}

# ============================================================
# 有线网卡：注册表写入 + 网卡重启
# ============================================================
function Set-WiredMac([object]$Adapter, [string]$NewMac) {
    $targetMac = Format-MacForRegistry $NewMac
    $regKey = Find-AdapterRegistryKey $Adapter.InterfaceDescription

    if ($regKey) {
        try {
            Set-ItemProperty -Path $regKey -Name 'NetworkAddress' -Value $targetMac -ErrorAction Stop
            Write-Host "[*] 注册表写入: $targetMac" -ForegroundColor Gray
        }
        catch { Write-Host "[!] 注册表写入失败: $_" -ForegroundColor Yellow }
    }

    Write-Host '[*] 正在重启网卡...' -ForegroundColor Gray
    Disable-NetAdapter -Name $Adapter.Name -Confirm:$false -ErrorAction Stop
    Start-Sleep -Seconds 2
    Enable-NetAdapter -Name $Adapter.Name -Confirm:$false -ErrorAction Stop
    Start-Sleep -Seconds 3

    $current = (Get-NetAdapter -Name $Adapter.Name).MacAddress
    $currentClean = ($current -replace '[-:.]', '').ToUpper()

    if ($currentClean -eq $targetMac) {
        Write-Host "[+] 修改成功! 当前 MAC: $current" -ForegroundColor Green
        return $true
    }

    Write-Host '[!] 注册表未生效，尝试 Set-NetAdapter...' -ForegroundColor Yellow
    try {
        Set-NetAdapter -Name $Adapter.Name -MacAddress $NewMac -Confirm:$false -ErrorAction Stop
        Start-Sleep -Seconds 2
        $current = (Get-NetAdapter -Name $Adapter.Name).MacAddress
        $currentClean = ($current -replace '[-:.]', '').ToUpper()
        if ($currentClean -eq $targetMac) {
            Write-Host "[+] 修改成功! 当前 MAC: $current" -ForegroundColor Green
            return $true
        }
    }
    catch { Write-Host "[!] Set-NetAdapter 失败: $_" -ForegroundColor Yellow }

    if ($regKey) { Remove-ItemProperty -Path $regKey -Name 'NetworkAddress' -ErrorAction SilentlyContinue }
    return $false
}

# ============================================================
# Wi-Fi: 辅助函数
# ============================================================
function Get-CurrentSSID {
    $line = netsh wlan show interfaces | Select-String '^\s+SSID\s+:' | Select-Object -First 1
    if ($line) { return ($line -replace '.*:\s*', '').Trim() }
    return $null
}

function Update-WlanProfileSeed([string]$SSID) {
    $tempDir = Join-Path $env:TEMP "remac_$(Get-Random)"
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    try {
        netsh wlan export profile name="$SSID" folder="$tempDir" key=clear 2>$null | Out-Null
        $xmlFile = Get-ChildItem $tempDir -Filter '*.xml' | Select-Object -First 1
        if (-not $xmlFile) { return }

        [xml]$xml = Get-Content $xmlFile.FullName -Encoding UTF8
        $ns = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
        $ns.AddNamespace('v3', 'http://www.microsoft.com/networking/WLAN/profile/v3')
        $wlanNs = 'http://www.microsoft.com/networking/WLAN/profile/v3'
        $newSeed = (Get-Random -Minimum 1000000000 -Maximum 4294967295).ToString()

        $node = $xml.SelectSingleNode('//v3:MacRandomization', $ns)
        if ($node) {
            $seedNode = $node.SelectSingleNode('v3:randomizationSeed', $ns)
            if ($seedNode) { $seedNode.InnerText = $newSeed }
            $enableNode = $node.SelectSingleNode('v3:enableRandomization', $ns)
            if ($enableNode) { $enableNode.InnerText = 'true' }
        }
        else {
            $node = $xml.CreateElement('MacRandomization', $wlanNs)
            $e = $xml.CreateElement('enableRandomization', $wlanNs); $e.InnerText = 'true'
            $s = $xml.CreateElement('randomizationSeed', $wlanNs); $s.InnerText = $newSeed
            $node.AppendChild($e) | Out-Null
            $node.AppendChild($s) | Out-Null
            $xml.WLANProfile.AppendChild($node) | Out-Null
        }

        $xml.Save($xmlFile.FullName)
        netsh wlan delete profile name="$SSID" 2>$null | Out-Null
        netsh wlan add profile filename="$($xmlFile.FullName)" 2>$null | Out-Null
    }
    finally {
        Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Disable-WifiRandomization([string]$IfRegPath, [string]$SSID) {
    if (Test-Path $IfRegPath) {
        Set-ItemProperty -Path $IfRegPath -Name 'RandomMacState' -Value ([byte[]](0x00,0x00,0x00,0x00)) -Type Binary -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $IfRegPath -Name 'MacRandomization' -Value 0 -Type DWord -ErrorAction SilentlyContinue
    }
    if ($SSID) {
        netsh wlan set profileparameter name="$SSID" Randomization=no 2>$null | Out-Null
    }
}

function Set-WifiRandomMac([object]$Adapter) {
    $beforeMac = $Adapter.MacAddress
    $wlanGuid = $Adapter.InterfaceGuid
    $ifRegPath = "HKLM:\SOFTWARE\Microsoft\WlanSvc\Interfaces\$wlanGuid"
    $currentSSID = Get-CurrentSSID

    Write-Host '[*] 通过 Windows MAC 随机化修改' -ForegroundColor Cyan

    if (Test-Path $ifRegPath) {
        Set-ItemProperty -Path $ifRegPath -Name 'RandomMacState' -Value ([byte[]](0x03,0x00,0x00,0x00)) -Type Binary -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $ifRegPath -Name 'MacRandomization' -Value 1 -Type DWord -ErrorAction SilentlyContinue
    }

    if ($currentSSID) { Update-WlanProfileSeed $currentSSID }

    Write-Host '[*] 正在重启 WLAN 服务...' -ForegroundColor Gray
    Restart-Service WlanSvc -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 4

    if ($currentSSID) {
        Write-Host "[*] 正在重连 $currentSSID..." -ForegroundColor Gray
        netsh wlan connect name="$currentSSID" | Out-Null
        Start-Sleep -Seconds 5
    }

    $afterMac = (Get-NetAdapter -Name $Adapter.Name).MacAddress
    if ($afterMac -eq $beforeMac) {
        Write-Host '[!] 首次未生效，尝试断开重连...' -ForegroundColor Yellow
        netsh wlan disconnect | Out-Null
        Start-Sleep -Seconds 2
        if ($currentSSID) { netsh wlan connect name="$currentSSID" | Out-Null }
        Start-Sleep -Seconds 5
        $afterMac = (Get-NetAdapter -Name $Adapter.Name).MacAddress
    }

    if ($afterMac -ne $beforeMac) {
        Disable-WifiRandomization $ifRegPath $currentSSID
        Write-Host '[+] MAC 已变更!' -ForegroundColor Green
        Write-Host "    之前: $beforeMac" -ForegroundColor Gray
        Write-Host "    当前: $afterMac" -ForegroundColor Green
    }
    else {
        Write-Host "[x] MAC 未变化: $afterMac" -ForegroundColor Red
    }
}

# ============================================================
# 统一入口
# ============================================================
function Set-MacAddressValue([object]$Adapter, [string]$NewMac) {
    if (Test-WifiRandomSupport $Adapter.Name) {
        $regKey = Find-AdapterRegistryKey $Adapter.InterfaceDescription
        if ($regKey) {
            $targetMac = Format-MacForRegistry $NewMac
            Set-ItemProperty -Path $regKey -Name 'NetworkAddress' -Value $targetMac -ErrorAction SilentlyContinue
            $ssid = Get-CurrentSSID
            netsh wlan disconnect 2>$null | Out-Null
            Start-Sleep -Seconds 2
            if ($ssid) { netsh wlan connect name="$ssid" 2>$null | Out-Null }
            Start-Sleep -Seconds 3

            $current = (Get-NetAdapter -Name $Adapter.Name).MacAddress
            if (($current -replace '[-:.]', '').ToUpper() -eq $targetMac) {
                Write-Host "[+] 修改成功! 当前 MAC: $current" -ForegroundColor Green
                return
            }
            Remove-ItemProperty -Path $regKey -Name 'NetworkAddress' -ErrorAction SilentlyContinue
        }
        Write-Host "[!] 无法指定 MAC，回退到随机化" -ForegroundColor Yellow
        Set-WifiRandomMac $Adapter
    }
    else {
        $success = Set-WiredMac $Adapter $NewMac
        if (-not $success) {
            Write-Host '[x] 无法修改此网卡的 MAC 地址' -ForegroundColor Red
        }
    }
}

# ============================================================
# 还原
# ============================================================
function Restore-MacAddress([object]$Adapter) {
    $permAddr = Format-MacForDisplay (Get-NetAdapter -Name $Adapter.Name).PermanentAddress
    Write-Host "[*] 硬件 MAC: $permAddr" -ForegroundColor Gray

    if (Test-WifiRandomSupport $Adapter.Name) {
        $wlanGuid = $Adapter.InterfaceGuid
        $ifRegPath = "HKLM:\SOFTWARE\Microsoft\WlanSvc\Interfaces\$wlanGuid"
        $ssid = Get-CurrentSSID
        Disable-WifiRandomization $ifRegPath $ssid
        $regKey = Find-AdapterRegistryKey $Adapter.InterfaceDescription
        if ($regKey) { Remove-ItemProperty -Path $regKey -Name 'NetworkAddress' -ErrorAction SilentlyContinue }
        Restart-Service WlanSvc -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 4
        if ($ssid) { netsh wlan connect name="$ssid" | Out-Null; Start-Sleep -Seconds 5 }
    }
    else {
        $regKey = Find-AdapterRegistryKey $Adapter.InterfaceDescription
        if ($regKey) { Remove-ItemProperty -Path $regKey -Name 'NetworkAddress' -ErrorAction SilentlyContinue }
        Disable-NetAdapter -Name $Adapter.Name -Confirm:$false -ErrorAction Stop
        Start-Sleep -Seconds 2
        Enable-NetAdapter -Name $Adapter.Name -Confirm:$false -ErrorAction Stop
        Start-Sleep -Seconds 3
    }

    $current = (Get-NetAdapter -Name $Adapter.Name).MacAddress
    if (($current -replace '[-:.]', '').ToUpper() -eq ($permAddr -replace '[-:.]', '').ToUpper()) {
        Write-Host "[+] 已还原为硬件 MAC: $current" -ForegroundColor Green
    }
    else {
        Write-Host "[!] 当前 MAC: $current (可能需重启)" -ForegroundColor Yellow
    }
}

# ============================================================
# 选择网卡
# ============================================================
function Resolve-Adapter([string]$AdapterName) {
    $adapters = @(Get-PhysicalAdapters)
    if ($adapters.Count -eq 0) {
        Write-Host '[x] 未找到可修改的物理网卡' -ForegroundColor Red
        exit 1
    }
    if ($AdapterName) {
        $match = $adapters | Where-Object { $_.Name -eq $AdapterName }
        if (-not $match) {
            Write-Host "[x] 未找到网卡: $AdapterName" -ForegroundColor Red
            Write-Host "    可用: $($adapters.Name -join ', ')" -ForegroundColor Gray
            exit 1
        }
        return $match
    }
    $connected = $adapters | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1
    if ($connected) { return $connected }
    return $adapters[0]
}

# ============================================================
# 主逻辑
# ============================================================

if ($List) {
    $adapters = @(Get-PhysicalAdapters)
    if ($adapters.Count -eq 0) {
        Write-Host '[x] 未找到物理网卡' -ForegroundColor Red
        exit 1
    }
    # 计算网卡名最大显示宽度（中文占2列）
    $maxW = 4  # "网卡" 的显示宽度
    foreach ($a in $adapters) {
        $w = 0
        foreach ($c in $a.Name.ToCharArray()) {
            if ([int]$c -gt 127) { $w += 2 } else { $w += 1 }
        }
        if ($w -gt $maxW) { $maxW = $w }
    }
    $col1 = $maxW + 2  # 留点余量

    Write-Host ''
    $header = '  ' + '网卡'.PadRight($col1) + '当前 MAC            硬件 MAC            状态'
    # 用函数补齐
    $hName = '网卡'
    $hPad = $col1 - 4  # 4 = "网卡"显示宽度
    $headerLine = '  ' + $hName + (' ' * $hPad) + '当前 MAC            硬件 MAC            状态'
    Write-Host $headerLine -ForegroundColor White
    $ruleLine = '  ' + ('-' * 4) + (' ' * $hPad) + '-' * 17 + '   ' + '-' * 17 + '   ' + '-' * 4
    Write-Host $ruleLine -ForegroundColor DarkGray

    foreach ($a in $adapters) {
        $w = 0
        foreach ($c in $a.Name.ToCharArray()) {
            if ([int]$c -gt 127) { $w += 2 } else { $w += 1 }
        }
        $pad = $col1 - $w
        if ($pad -lt 0) { $pad = 0 }
        $perm = Format-MacForDisplay (Get-NetAdapter -Name $a.Name).PermanentAddress
        $changed = ''
        if ($a.MacAddress -ne $perm) { $changed = ' *' }
        $st = '已断开'
        $stColor = 'DarkGray'
        if ($a.Status -eq 'Up') { $st = '已连接'; $stColor = 'Green' }
        Write-Host "  $($a.Name)$(' ' * $pad)$($a.MacAddress)   $perm   " -NoNewline
        Write-Host $st -ForegroundColor $stColor -NoNewline
        Write-Host $changed -ForegroundColor Yellow
    }
    Write-Host ''
    if (($adapters | Where-Object { $_.MacAddress -ne (Format-MacForDisplay (Get-NetAdapter -Name $_.Name).PermanentAddress) })) {
        Write-Host '  * = 当前 MAC 与硬件不一致' -ForegroundColor DarkGray
        Write-Host ''
    }
    exit 0
}

if ($Random) {
    Ensure-Admin
    $selected = Resolve-Adapter $Adapter
    Write-Host "[*] 网卡: $($selected.Name) [$($selected.MacAddress)]" -ForegroundColor Cyan
    $newMac = New-RandomMac
    Write-Host "[*] 目标 MAC: $newMac" -ForegroundColor Cyan
    Set-MacAddressValue $selected $newMac
    exit 0
}

if ($Mac) {
    if (-not (Test-MacAddress $Mac)) {
        Write-Host '[x] MAC 格式无效或不是单播地址' -ForegroundColor Red
        exit 1
    }
    Ensure-Admin
    $selected = Resolve-Adapter $Adapter
    Write-Host "[*] 网卡: $($selected.Name) [$($selected.MacAddress)]" -ForegroundColor Cyan
    $newMac = Format-MacForDisplay $Mac
    Write-Host "[*] 目标 MAC: $newMac" -ForegroundColor Cyan
    Set-MacAddressValue $selected $newMac
    exit 0
}

if ($Restore) {
    Ensure-Admin
    $selected = Resolve-Adapter $Adapter
    Write-Host "[*] 网卡: $($selected.Name) [$($selected.MacAddress)]" -ForegroundColor Cyan
    Restore-MacAddress $selected
    exit 0
}

# 无参数: 帮助
Write-Host ''
Write-Host 'remac - MAC 地址修改工具' -ForegroundColor Cyan
Write-Host ''
Write-Host '用法:' -ForegroundColor White
Write-Host '  remac -List                       列出所有物理网卡'
Write-Host '  remac -Random                     随机生成 MAC (自动选网卡)'
Write-Host '  remac -Random -Adapter Wi-Fi      指定网卡随机 MAC'
Write-Host '  remac -Mac 02-AB-CD-EF-12-34      设置指定 MAC'
Write-Host '  remac -Restore                    还原为硬件原始 MAC'
Write-Host ''
