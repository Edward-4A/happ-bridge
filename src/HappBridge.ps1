param([switch]$Restore)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;

public static class HappBridgeTaskbar
{
    [DllImport("shell32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
}
'@
[void][HappBridgeTaskbar]::SetCurrentProcessExplicitAppUserModelID('Edward4A.HappBridge')
[System.Windows.Forms.Application]::EnableVisualStyles()

$project = Split-Path -Parent $PSScriptRoot
$guard = Join-Path $project 'HappGuard.exe'
$engine = Join-Path $project 'engine\sing-box.exe'
$dataDir = Join-Path $env:LOCALAPPDATA 'Happ Bridge'
$configPath = Join-Path $dataDir 'tunnel.json'
$logPath = Join-Path $dataDir 'tunnel.log'
$curl = Join-Path $env:SystemRoot 'System32\curl.exe'

function Invoke-GuardCommand([string]$command) {
    $info = New-Object System.Diagnostics.ProcessStartInfo($guard, $command)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($info)
    try {
        $output = $process.StandardOutput.ReadToEndAsync()
        $failure = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(12000)) {
            $process.Kill()
            throw 'Windows не ответила на запрос к сетевым фильтрам.'
        }
        if ($process.ExitCode) { throw $failure.GetAwaiter().GetResult().Trim() }
        return $output.GetAwaiter().GetResult().Trim()
    } finally { $process.Dispose() }
}

function Show-Message([string]$message) {
    [void][System.Windows.Forms.MessageBox]::Show($message, 'Happ Bridge')
}

try {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Запусти Start-Happ-Bridge.cmd и подтверди запрос Windows.'
    }
    if (!(Test-Path -LiteralPath $guard -PathType Leaf)) { throw 'В папке приложения отсутствует HappGuard.exe.' }
    if ($Restore) {
        [void](Invoke-GuardCommand 'off')
        Show-Message 'Блокировка Happ Bridge снята.'
        return
    }
    if (!(Test-Path -LiteralPath $engine -PathType Leaf)) { throw 'В папке engine отсутствует sing-box.exe.' }
    [void][System.IO.Directory]::CreateDirectory($dataDir)
    $script:guardStatus = Invoke-GuardCommand 'status'
} catch {
    Show-Message ('Ошибка. ' + $_.Exception.Message + "`nЕсли приложение запущено, закрой его перед аварийным восстановлением.")
    return
}

$mutex = New-Object System.Threading.Mutex($false, 'Global\HappBridge.Controller')
try { $ownsMutex = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
if (!$ownsMutex) {
    $mutex.Dispose()
    Show-Message 'Happ Bridge уже запущен.'
    return
}

$script:worker = $null
$script:stopEvent = $null
$script:ready = $false
$script:https = $null
$script:proxyCheck = $null
$script:udp = $null
$script:nextProbe = [DateTime]::MinValue
$script:udpChecked = $false

function Start-HiddenProcess([string]$path, [string]$arguments, [switch]$Capture) {
    $info = New-Object System.Diagnostics.ProcessStartInfo($path, $arguments)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $Capture
    $info.RedirectStandardError = $Capture
    return [System.Diagnostics.Process]::Start($info)
}

function Stop-Child($process) {
    if (!$process) { return }
    try {
        if (!$process.HasExited) {
            $process.Kill()
            [void]$process.WaitForExit(3000)
        }
    } finally { $process.Dispose() }
}

function Stop-Workers {
    Stop-Child $script:https
    Stop-Child $script:proxyCheck
    Stop-Child $script:udp
    try {
        if ($script:worker -and $script:stopEvent -and !$script:worker.HasExited) {
            [void]$script:stopEvent.Set()
            [void]$script:worker.WaitForExit(6500)
        }
    } finally {
        Stop-Child $script:worker
        if ($script:stopEvent) { $script:stopEvent.Dispose() }
        $script:stopEvent = $null
    }
    $script:https = $null
    $script:proxyCheck = $null
    $script:udp = $null
    $script:worker = $null
    $script:ready = $false
}

function Refresh-Hotspots {
    $adapterList.Items.Clear()
    foreach ($network in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($network.NetworkInterfaceType -ne 'Wireless80211' -or $network.OperationalStatus -ne 'Up') { continue }
        $gateway = $network.GetIPProperties().GatewayAddresses | Where-Object {
            $_.Address.AddressFamily -eq 'InterNetwork' -and $_.Address -ne [System.Net.IPAddress]::Any
        } | Select-Object -First 1
        if ($gateway) {
            [void]$adapterList.Items.Add([pscustomobject]@{
                Name = $network.Name
                Gateway = $gateway.Address.IPAddressToString
                Display = ('{0}   ({1})' -f $network.Name, $gateway.Address.IPAddressToString)
            })
        }
    }
    if ($adapterList.Items.Count) { $adapterList.SelectedIndex = 0 }
}

function Update-Buttons {
    $active = $null -ne $script:worker
    $connect.Enabled = !$active -and $null -ne $adapterList.SelectedItem
    $adapterList.Enabled = !$active
    $refresh.Enabled = !$active
    $port.Enabled = !$active
    $videoMode.Enabled = !$active
    $restoreButton.Enabled = $active -or $script:guardStatus -ne '0'
    $protection.Text = switch ($script:guardStatus) {
        '1' { 'Прямой выход заблокирован. Блокировка действует и после закрытия окна.' }
        '0' { 'Прямой выход разрешён.' }
        default { 'Состояние блокировки неизвестно. Используй «Вернуть обычный интернет».' }
    }
}

function Set-UdpRoutes($configuration, [bool]$compatibility) {
    if ($compatibility) {
        $configuration.route.rules += [pscustomobject]@{
            network = 'udp'; port = 443; action = 'reject'; method = 'default'
        }
    }
    # Resolve fake-IP domains through Happ for SOCKS relays that need numeric UDP targets.
    $configuration.route.rules += [pscustomobject]@{
        network = 'udp'; action = 'resolve'; server = 'proxy-dns'; strategy = 'ipv4_only'
    }
}

function Start-Bridge {
    $selection = $adapterList.SelectedItem
    if (!$selection) { return }
    try {
        $sessionId = [guid]::NewGuid().ToString('N')
        $tunnelAlias = 'Happ Bridge TUN ' + $sessionId.Substring(0, 12)
        $stopEventName = 'Local\HappBridge.Stop.' + $sessionId
        $configuration = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Tunnel.json') -Raw | ConvertFrom-Json
        Set-UdpRoutes $configuration $videoMode.Checked
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        try {
            $listener.Start()
            $script:proxyPort = $listener.LocalEndpoint.Port
        } finally { $listener.Stop() }
        $configuration.inbounds[1].listen_port = $script:proxyPort
        $configuration.inbounds[0].interface_name = $tunnelAlias
        $configuration.inbounds[0].route_exclude_address = @($selection.Gateway + '/32')
        $configuration.outbounds[0].server = $selection.Gateway
        $configuration.outbounds[0].server_port = [int]$port.Value
        $configuration.outbounds[0].bind_interface = $selection.Name
        [IO.File]::WriteAllText($configPath, ($configuration | ConvertTo-Json -Depth 12))

        [void](Invoke-GuardCommand 'on')
        $script:guardStatus = '1'
        $script:stopEvent = New-Object System.Threading.EventWaitHandle($false, 'ManualReset', $stopEventName)
        $arguments = 'run "{0}" "{1}" "{2}" "{3}" "{4}" {5} {6} {7} "{8}"' -f $engine, $configPath, $logPath,
            $selection.Name, $tunnelAlias, $selection.Gateway, [int]$port.Value, $PID, $stopEventName
        $script:worker = Start-HiddenProcess $guard $arguments -Capture
        $script:readyLine = $script:worker.StandardOutput.ReadLineAsync()
        $script:workerError = $script:worker.StandardError.ReadToEndAsync()
        $script:ready = $false
        $script:udpChecked = $false
        $status.Text = 'Запуск виртуального адаптера…'
        $udpStatus.Text = 'UDP ещё не проверен.'
    } catch {
        Stop-Workers
        $status.Text = 'Не удалось подключиться.'
        try { $script:guardStatus = Invoke-GuardCommand 'status' } catch { $script:guardStatus = '?' }
        Show-Message $_.Exception.Message
    }
    Update-Buttons
}

function Restore-Bridge {
    try {
        Stop-Workers
        [void](Invoke-GuardCommand 'off')
        $script:guardStatus = '0'
        $status.Text = 'Туннель выключен. Обычная сеть восстановлена.'
        $udpStatus.Text = 'UDP ещё не проверен.'
    } catch {
        try { $script:guardStatus = Invoke-GuardCommand 'status' } catch { $script:guardStatus = '?' }
        Show-Message ('Не удалось снять блокировку. ' + $_.Exception.Message)
    }
    Refresh-Hotspots
    Update-Buttons
}

function Check-Bridge {
    if (!$script:worker) { return }
    if ($script:worker.HasExited) {
        $message = $script:workerError.GetAwaiter().GetResult().Trim()
        Stop-Workers
        $status.Text = 'Туннель остановился. Прямой выход остаётся заблокирован.'
        $udpStatus.Text = $message
        Update-Buttons
        return
    }
    if (!$script:ready) {
        if (!$script:readyLine.IsCompleted -or $script:readyLine.Result -ne 'READY') { return }
        $script:ready = $true
        $script:nextProbe = [DateTime]::UtcNow
    }

    $now = [DateTime]::UtcNow
    if ($script:proxyCheck -and $script:proxyCheck.HasExited) {
        $proxyCode = $script:proxyCheck.ExitCode
        Stop-Child $script:proxyCheck
        $script:proxyCheck = $null
        $udpStatus.Text = if ($proxyCode -eq 0) {
            'Прокси Happ отвечает. Сбой в системном туннеле или DNS Windows.'
        } else {
            'Проверка прокси Happ тоже не прошла (curl ' + $proxyCode + ').'
        }
    }
    if ($script:https -and $script:https.HasExited) {
        $httpsCode = $script:https.ExitCode
        Stop-Child $script:https
        $script:https = $null
        if ($httpsCode -eq 0) {
            Stop-Child $script:proxyCheck
            $script:proxyCheck = $null
            $status.Text = 'Happ доступен. HTTPS через туннель работает.'
            if (!$script:udp -and (!$script:udpChecked -or $now -ge $script:nextUdp)) {
                $script:udp = Start-HiddenProcess $guard 'probe-udp'
                $script:udpDeadline = $now.AddSeconds(7)
                $udpStatus.Text = 'Проверяем UDP…'
            }
        } else {
            $status.Text = 'HTTPS через туннель недоступен (curl ' + $httpsCode + ').'
            Stop-Child $script:udp
            $script:udp = $null
            if ($script:udpChecked -or $udpStatus.Text -eq 'UDP ещё не проверен.') {
                $udpStatus.Text = 'Проверяем прокси Happ отдельно…'
            }
            $script:udpChecked = $false
            if (!$script:proxyCheck) {
                $arguments = '-q --noproxy localhost.invalid --socks5-hostname 127.0.0.1:{0} --max-time 5 -fs -o NUL https://example.com/' -f $script:proxyPort
                $script:proxyCheck = Start-HiddenProcess $curl $arguments
            }
        }
    }
    if ($script:udp -and ($script:udp.HasExited -or $now -gt $script:udpDeadline)) {
        $works = $script:udp.HasExited -and $script:udp.ExitCode -eq 0
        Stop-Child $script:udp
        $script:udp = $null
        $script:nextUdp = if ($works) { $now.AddMinutes(5) } else { $now.AddSeconds(30) }
        $script:udpChecked = $true
        $udpStatus.Text = if ($works) { 'UDP через туннель подтверждён.' } else { 'UDP не подтверждён. Повтор через 30 секунд.' }
    }
    if (!$script:https -and $now -ge $script:nextProbe) {
        $script:https = Start-HiddenProcess $curl '-q --noproxy "*" --max-time 5 -fs -o NUL https://example.com/'
        $script:nextProbe = $now.AddSeconds(8)
    }
}

$form = New-Object System.Windows.Forms.Form
$appIcon = [System.Drawing.Icon]::new((Join-Path $PSScriptRoot 'HappBridge.ico'))
$form.Icon = $appIcon
$form.Text = 'Happ Bridge 1.4.1'
$form.ClientSize = New-Object Drawing.Size(525, 361)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.AutoScaleMode = 'Dpi'
$form.Font = New-Object Drawing.Font('Segoe UI', 10)

function Add-Control([string]$type, [string]$text, [int]$x, [int]$y, [int]$width, [int]$height) {
    $control = New-Object "System.Windows.Forms.$type"
    $control.Text = $text
    $control.SetBounds($x, $y, $width, $height)
    $form.Controls.Add($control)
    return $control
}

$null = Add-Control Label 'Подключись к точке доступа телефона и включи Happ.' 20 17 485 25
$adapterList = Add-Control ComboBox '' 20 52 370 30
$adapterList.DropDownStyle = 'DropDownList'
$adapterList.DisplayMember = 'Display'
$refresh = Add-Control Button 'Обновить' 400 51 105 28
$null = Add-Control Label 'Порт SOCKS5' 20 93 120 25
$port = Add-Control NumericUpDown '' 150 90 100 30
$port.Minimum = 1
$port.Maximum = 65535
$port.Value = 10808
$videoMode = Add-Control CheckBox 'Совместимость с YouTube (отключить UDP на порту 443)' 20 126 485 28
$videoMode.Checked = $true
$connect = Add-Control Button 'Подключить через Happ' 20 166 232 34
$restoreButton = Add-Control Button 'Вернуть обычный интернет' 264 166 241 34
$status = Add-Control Label 'Туннель выключен.' 20 218 485 25
$udpStatus = Add-Control Label 'UDP ещё не проверен.' 20 247 485 25
$protection = Add-Control Label '' 20 277 485 40
$openLog = Add-Control Button 'Открыть журнал' 20 318 165 29

$adapterList.Add_SelectedIndexChanged({ Update-Buttons })
$refresh.Add_Click({ Refresh-Hotspots; Update-Buttons })
$connect.Add_Click({ Start-Bridge })
$restoreButton.Add_Click({ Restore-Bridge })
$openLog.Add_Click({
    try {
        if (!(Test-Path -LiteralPath $logPath -PathType Leaf)) {
            Show-Message 'Журнал ещё не создан. Он появится после попытки подключения.'
            return
        }
        [void](Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\notepad.exe') -ArgumentList ('"' + $logPath + '"'))
    } catch { Show-Message $_.Exception.Message }
})
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    try { Check-Bridge } catch {
        Stop-Workers
        $status.Text = 'Туннель остановился. Прямой выход остаётся заблокирован.'
        $udpStatus.Text = $_.Exception.Message
        Update-Buttons
    }
})
try {
    Refresh-Hotspots
    Update-Buttons
    $timer.Start()
    [void]$form.ShowDialog()
} finally {
    $timer.Dispose()
    Stop-Workers
    $form.Dispose()
    $appIcon.Dispose()
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
