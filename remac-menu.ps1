#Requires -Version 5.1
<#
.SYNOPSIS
    remac - MAC 地址修改工具（交互菜单版）
.DESCRIPTION
    支持有线网卡（注册表写入）和 Wi-Fi 网卡（Windows MAC 随机化）。
    自动检测网卡类型，选择最优路径。
.NOTES
    需要管理员权限运行
#>

# ============================================================
# 管理员权限检查与提权
# ============================================================
function Ensure-Admin {
    $current = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $current.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        # 静默提权：直接拉起管理员窗口，当前窗口退出
        Start-Process powershell.exe -Verb RunAs -ArgumentList @(
            "-NoProfile"
            "-ExecutionPolicy", "Bypass"
            "-Command"
            "Set-Location '$PSScriptRoot'; & '$PSCommandPath'; pause"
        ) -WindowStyle Normal
        exit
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
    $basePath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}"
    Get-ChildItem $basePath -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -match '\\\d{4}$'
    } | ForEach-Object {
        $desc = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DriverDesc
        if ($desc -eq $InterfaceDescription) { return $_.PSPath }
    }
}

function Test-WifiRandomSupport([string]$AdapterName) {
    $null -ne (Get-NetAdapterAdvancedProperty -Name $AdapterName -RegistryKeyword "SupportMACRandom" -ErrorAction SilentlyContinue)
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
            Set-ItemProperty -Path $regKey -Name "NetworkAddress" -Value $targetMac -ErrorAction Stop
            Write-Host "[*] 注册表写入: $targetMac" -ForegroundColor Gray
        }
        catch { Write-Host "[!] 注册表写入失败: $_" -ForegroundColor Yellow }
    }

    Write-Host "[*] 正在重启网卡..." -ForegroundColor Gray
    Disable-NetAdapter -Name $Adapter.Name -Confirm:$false -ErrorAction Stop
    Start-Sleep -Seconds 2
    Enable-NetAdapter -Name $Adapter.Name -Confirm:$false -ErrorAction Stop
    Start-Sleep -Seconds 3

    $current = (Get-NetAdapter -Name $Adapter.Name).MacAddress
    $currentClean = ($current -replace '[-:.]', '').ToUpper()

    if ($currentClean -eq $targetMac) {
        Write-Host "[+] 修改成功！当前 MAC: $current" -ForegroundColor Green
        return $true
    }

    # fallback: Set-NetAdapter
    Write-Host "[!] 注册表未生效，尝试 Set-NetAdapter..." -ForegroundColor Yellow
    try {
        Set-NetAdapter -Name $Adapter.Name -MacAddress $NewMac -Confirm:$false -ErrorAction Stop
        Start-Sleep -Seconds 2
        $current = (Get-NetAdapter -Name $Adapter.Name).MacAddress
        $currentClean = ($current -replace '[-:.]', '').ToUpper()
        if ($currentClean -eq $targetMac) {
            Write-Host "[+] 修改成功！当前 MAC: $current" -ForegroundColor Green
            return $true
        }
    }
    catch { Write-Host "[!] Set-NetAdapter 失败: $_" -ForegroundColor Yellow }

    # 清除脏数据
    if ($regKey) { Remove-ItemProperty -Path $regKey -Name "NetworkAddress" -ErrorAction SilentlyContinue }
    return $false
}

# ============================================================
# Wi-Fi 网卡：通过 Windows MAC 随机化
# ============================================================
function Set-WifiRandomMac([object]$Adapter) {
    $beforeMac = $Adapter.MacAddress
    $wlanGuid = $Adapter.InterfaceGuid
    $ifRegPath = "HKLM:\SOFTWARE\Microsoft\WlanSvc\Interfaces\$wlanGuid"
    $currentSSID = Get-CurrentSSID

    Write-Host "[*] 通过 Windows MAC 随机化修改" -ForegroundColor Cyan

    # 启用接口级随机化
    if (Test-Path $ifRegPath) {
        Set-ItemProperty -Path $ifRegPath -Name "RandomMacState" -Value ([byte[]](0x03,0x00,0x00,0x00)) -Type Binary -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $ifRegPath -Name "MacRandomization" -Value 1 -Type DWord -ErrorAction SilentlyContinue
    }

    # 更新配置文件 seed
    if ($currentSSID) { Update-WlanProfileSeed $currentSSID }

    # 重启 WlanSvc + 重连
    Write-Host "[*] 正在重启 WLAN 服务..." -ForegroundColor Gray
    Restart-Service WlanSvc -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 4

    if ($currentSSID) {
        Write-Host "[*] 正在重连 $currentSSID..." -ForegroundColor Gray
        netsh wlan connect name="$currentSSID" | Out-Null
        Start-Sleep -Seconds 5
    }

    # 验证（两次机会）
    $afterMac = (Get-NetAdapter -Name $Adapter.Name).MacAddress
    if ($afterMac -eq $beforeMac) {
        Write-Host "[!] 首次未生效，尝试断开重连..." -ForegroundColor Yellow
        netsh wlan disconnect | Out-Null
        Start-Sleep -Seconds 2
        if ($currentSSID) { netsh wlan connect name="$currentSSID" | Out-Null }
        Start-Sleep -Seconds 5
        $afterMac = (Get-NetAdapter -Name $Adapter.Name).MacAddress
    }

    if ($afterMac -ne $beforeMac) {
        Disable-WifiRandomization $ifRegPath $currentSSID
        Write-Host "[+] MAC 已变更！" -ForegroundColor Green
        Write-Host "    之前: $beforeMac" -ForegroundColor Gray
        Write-Host "    当前: $afterMac" -ForegroundColor Green
        Write-Host "[*] 已关闭系统随机 MAC（当前地址已锁定）" -ForegroundColor Gray
    }
    else {
        Write-Host "[x] MAC 未变化: $afterMac" -ForegroundColor Red
        Write-Host "    建议：设置 -> 网络 -> WLAN -> $currentSSID -> 随机硬件地址 -> 开启" -ForegroundColor Cyan
    }
}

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
        $xmlFile = Get-ChildItem $tempDir -Filter "*.xml" | Select-Object -First 1
        if (-not $xmlFile) { return }

        [xml]$xml = Get-Content $xmlFile.FullName -Encoding UTF8
        $ns = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
        $ns.AddNamespace("v3", "http://www.microsoft.com/networking/WLAN/profile/v3")
        $wlanNs = "http://www.microsoft.com/networking/WLAN/profile/v3"
        $newSeed = (Get-Random -Minimum 1000000000 -Maximum 4294967295).ToString()

        $node = $xml.SelectSingleNode("//v3:MacRandomization", $ns)
        if ($node) {
            $seedNode = $node.SelectSingleNode("v3:randomizationSeed", $ns)
            if ($seedNode) { $seedNode.InnerText = $newSeed }
            $enableNode = $node.SelectSingleNode("v3:enableRandomization", $ns)
            if ($enableNode) { $enableNode.InnerText = "true" }
        }
        else {
            $node = $xml.CreateElement("MacRandomization", $wlanNs)
            $e = $xml.CreateElement("enableRandomization", $wlanNs); $e.InnerText = "true"
            $s = $xml.CreateElement("randomizationSeed", $wlanNs); $s.InnerText = $newSeed
            $node.AppendChild($e) | Out-Null
            $node.AppendChild($s) | Out-Null
            $xml.WLANProfile.AppendChild($node) | Out-Null
        }

        $xml.Save($xmlFile.FullName)
        netsh wlan delete profile name="$SSID" 2>$null | Out-Null
        netsh wlan add profile filename="$($xmlFile.FullName)" 2>$null | Out-Null
        Write-Host "[*] 已更新配置文件（新随机种子）" -ForegroundColor Gray
    }
    finally {
        Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Disable-WifiRandomization([string]$IfRegPath, [string]$SSID) {
    if (Test-Path $IfRegPath) {
        Set-ItemProperty -Path $IfRegPath -Name "RandomMacState" -Value ([byte[]](0x00,0x00,0x00,0x00)) -Type Binary -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $IfRegPath -Name "MacRandomization" -Value 0 -Type DWord -ErrorAction SilentlyContinue
    }
    if ($SSID) {
        netsh wlan set profileparameter name="$SSID" Randomization=no 2>$null | Out-Null
    }
}

# ============================================================
# 统一入口：自动选择路径
# ============================================================
function Set-MacAddressValue([object]$Adapter, [string]$NewMac) {
    if (Test-WifiRandomSupport $Adapter.Name) {
        # Wi-Fi：先尝试指定 MAC（快速探测），失败则走随机化
        $regKey = Find-AdapterRegistryKey $Adapter.InterfaceDescription
        if ($regKey) {
            $targetMac = Format-MacForRegistry $NewMac
            Set-ItemProperty -Path $regKey -Name "NetworkAddress" -Value $targetMac -ErrorAction SilentlyContinue
            # 用 netsh 断开重连（不 Disable 网卡，不破坏随机化状态）
            $ssid = Get-CurrentSSID
            netsh wlan disconnect 2>$null | Out-Null
            Start-Sleep -Seconds 2
            if ($ssid) { netsh wlan connect name="$ssid" 2>$null | Out-Null }
            Start-Sleep -Seconds 3

            $current = (Get-NetAdapter -Name $Adapter.Name).MacAddress
            if (($current -replace '[-:.]', '').ToUpper() -eq $targetMac) {
                Write-Host "[+] 修改成功！当前 MAC: $current" -ForegroundColor Green
                return
            }
            # 探测失败，清除脏数据
            Remove-ItemProperty -Path $regKey -Name "NetworkAddress" -ErrorAction SilentlyContinue
        }
        Write-Host "[!] 无法指定 MAC 为 $NewMac，回退到 Windows 随机化" -ForegroundColor Yellow
        Set-WifiRandomMac $Adapter
    }
    else {
        # 有线网卡
        $success = Set-WiredMac $Adapter $NewMac
        if (-not $success) {
            Write-Host "[x] 无法修改此网卡的 MAC 地址" -ForegroundColor Red
        }
    }
}

# ============================================================
# 还原 MAC 地址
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
        if ($regKey) { Remove-ItemProperty -Path $regKey -Name "NetworkAddress" -ErrorAction SilentlyContinue }
        Restart-Service WlanSvc -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 4
        if ($ssid) { netsh wlan connect name="$ssid" | Out-Null; Start-Sleep -Seconds 5 }
    }
    else {
        $regKey = Find-AdapterRegistryKey $Adapter.InterfaceDescription
        if ($regKey) { Remove-ItemProperty -Path $regKey -Name "NetworkAddress" -ErrorAction SilentlyContinue }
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
        Write-Host "[!] 当前 MAC: $current（与硬件 MAC 不一致，可能需重启）" -ForegroundColor Yellow
    }
}

# ============================================================
# 显示宽度计算（中文字符占2列）
# ============================================================
function Get-DisplayWidth([string]$Text) {
    $w = 0
    foreach ($c in $Text.ToCharArray()) {
        if ([int]$c -gt 127) { $w += 2 } else { $w += 1 }
    }
    return $w
}

function Pad-ToWidth([string]$Text, [int]$Width) {
    $pad = $Width - (Get-DisplayWidth $Text)
    if ($pad -lt 0) { $pad = 0 }
    return $Text + (' ' * $pad)
}

# ============================================================
# 主程序
# ============================================================
function Main {
    Ensure-Admin
    Clear-Host

    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "            remac v1.0" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host ""

    $adapters = @(Get-PhysicalAdapters)
    if ($adapters.Count -eq 0) {
        Write-Host "[x] 未找到可修改的物理网卡" -ForegroundColor Red
        pause; return
    }

    # 网卡列表
    Write-Host "可用网卡:" -ForegroundColor White
    Write-Host ""
    for ($i = 0; $i -lt $adapters.Count; $i++) {
        $a = $adapters[$i]
        $status = $(if ($a.Status -eq 'Up') { '已连接' } else { '已断开' })
        $name = Pad-ToWidth $a.Name 10
        Write-Host ("  [{0}] {1} {2,-20} {3}" -f ($i + 1), $name, $a.MacAddress, $status)
    }
    Write-Host ""

    # 选择网卡
    do {
        $choice = Read-Host "选择网卡 (1-$($adapters.Count))"
    } while ($choice -notmatch '^\d+$' -or [int]$choice -lt 1 -or [int]$choice -gt $adapters.Count)

    $selected = $adapters[[int]$choice - 1]
    Write-Host "已选择: $($selected.Name) [$($selected.MacAddress)]" -ForegroundColor Yellow
    Write-Host ""

    # 操作菜单
    Write-Host "  1) 随机生成新 MAC" -ForegroundColor White
    Write-Host "  2) 手动输入 MAC" -ForegroundColor White
    Write-Host "  3) 还原为原始 MAC" -ForegroundColor White
    Write-Host "  0) 退出" -ForegroundColor White
    Write-Host ""

    switch (Read-Host "选择操作") {
        '1' {
            $newMac = New-RandomMac
            Write-Host "[*] 生成目标 MAC: $newMac" -ForegroundColor Cyan
            Set-MacAddressValue $selected $newMac
        }
        '2' {
            $inputMac = Read-Host "输入 MAC 地址 (如 02-AB-CD-EF-12-34)"
            if (-not (Test-MacAddress $inputMac)) {
                Write-Host "[x] MAC 格式无效或不是单播地址" -ForegroundColor Red
                pause; return
            }
            $newMac = Format-MacForDisplay $inputMac
            Write-Host "[*] 目标 MAC: $newMac" -ForegroundColor Cyan
            Set-MacAddressValue $selected $newMac
        }
        '3' { Restore-MacAddress $selected }
        '0' { return }
        default { Write-Host "[x] 无效选择" -ForegroundColor Red }
    }

    pause
}

Main
