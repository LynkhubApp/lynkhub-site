param([string] $Address)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$script:Package = 'dev.varakin.lynkhub'
$script:Mirror = 'https://reports.lynkhub.ru:8443/dl'
$script:ToolsVersion = '37.0.3'
$script:ToolsHash = '89d108360a3bf2924d3bea837239edaccc22fd6ff5befd3787c4348a9fe4f09d'
$script:Adb = $null
$script:Server = $null
$script:ServerPort = 0
$script:Work = $null
$script:Failure = $null

function Stop-Installer([string] $Message) {
    $script:Failure = $Message
    throw $Message
}

function Confirm-Action([string] $Question) {
    Write-Host ''
    return (Read-Host "$Question [y/N]") -in @('y', 'yes', 'д', 'да')
}

function ConvertTo-Target([string] $Value) {
    $parts = $Value.Trim().Split(':')
    if ($parts.Count -gt 2 -or $parts[0] -notmatch '^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$') {
        return
    }

    $octets = [int[]] $parts[0].Split('.')
    if ($octets.Where({ $_ -gt 255 }).Count -gt 0) { return }
    if ($octets[0] -ne 10 -and
        -not ($octets[0] -eq 172 -and $octets[1] -ge 16 -and $octets[1] -le 31) -and
        -not ($octets[0] -eq 192 -and $octets[1] -eq 168)) { return }

    $port = 5555
    if ($parts.Count -eq 2) {
        if ($parts[1] -notin @('5555', '5556')) { return }
        $port = [int] $parts[1]
    }
    return [pscustomobject] @{ IP = $parts[0]; Port = $port; Endpoint = "$($parts[0]):$port" }
}

function Read-Target {
    Write-Host ''
    Write-Host 'Введите IP-адрес экрана машины' -ForegroundColor Cyan
    Write-Host 'Порт подберётся автоматически. Enter без адреса — отмена.'
    while ($true) {
        $value = Read-Host '>'
        if ([string]::IsNullOrWhiteSpace($value)) { return }
        $target = ConvertTo-Target $value
        if ($target) { return $target }
        Write-Host 'Проверьте адрес и введите его ещё раз. Например, 192.168.1.25'
    }
}

function Find-Targets {
    $indexes = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
        Where-Object Status -eq 'Up' | ForEach-Object ifIndex)
    if ($indexes.Count -eq 0) { return }
    $networks = @(Get-NetIPAddress -AddressFamily IPv4 -InterfaceIndex $indexes -ErrorAction SilentlyContinue |
        Where-Object { ConvertTo-Target $_.IPAddress } | Sort-Object InterfaceIndex |
        Select-Object -First 2)

    # A standard ADB greeting can identify the protocol without requesting authorization.
    $banner = [Text.Encoding]::ASCII.GetBytes("host::`0")
    $greeting = [byte[]] (0x43, 0x4e, 0x58, 0x4e, 0, 0, 0, 1, 0, 16, 0, 0,
        7, 0, 0, 0, 50, 2, 0, 0, 188, 177, 167, 177) + $banner
    $seen = @{}
    foreach ($network in $networks) {
        $ip = [int[]] $network.IPAddress.Split('.')
        $prefix = $ip[0..2] -join '.'
        $size = [int] [Math]::Pow(2, 32 - [Math]::Max(24, $network.PrefixLength))
        if ($size -le 2) { continue }
        $first = $ip[3] - ($ip[3] % $size)
        for ($offset = 1; $offset -lt $size - 1; $offset += 16) {
            $probes = @()
            try {
                for ($candidate = $offset; $candidate -lt [Math]::Min($offset + 16, $size - 1); $candidate++) {
                    $hostIp = "$prefix.$($first + $candidate)"
                    if ($hostIp -eq $network.IPAddress) { continue }
                    foreach ($port in @(5555, 5556)) {
                        $socket = [Net.Sockets.TcpClient]::new()
                        $probes += [pscustomobject] @{
                            IP = $hostIp; Port = $port; Socket = $socket
                            Task = $socket.ConnectAsync($hostIp, $port)
                        }
                    }
                }
                if ($probes.Count -eq 0) { continue }
                try { [void] [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]] $probes.Task, 500) } catch {}
                foreach ($probe in $probes) {
                    if ($seen.ContainsKey($probe.IP) -or $probe.Task.Status -ne 'RanToCompletion') { continue }
                    try {
                        $stream = $probe.Socket.GetStream()
                        $stream.ReadTimeout = 400
                        $stream.WriteTimeout = 400
                        $stream.Write($greeting, 0, $greeting.Length)
                        $reply = [byte[]]::new(4)
                        $read = 0
                        while ($read -lt $reply.Length) {
                            $length = $stream.Read($reply, $read, $reply.Length - $read)
                            if ($length -eq 0) { break }
                            $read += $length
                        }
                        if ($read -eq 4 -and [Text.Encoding]::ASCII.GetString($reply) -cin @('CNXN', 'AUTH', 'STLS')) {
                            $seen[$probe.IP] = $true
                            ConvertTo-Target "$($probe.IP):$($probe.Port)"
                        }
                    } catch [System.IO.IOException] {}
                }
            } finally {
                foreach ($probe in $probes) { $probe.Socket.Dispose() }
            }
        }
    }
}

function Select-Target([string] $InitialAddress) {
    if ($InitialAddress) {
        $target = ConvertTo-Target $InitialAddress
        if ($target) { return $target }
        Write-Host 'В команде указан некорректный адрес.'
        return (Read-Target)
    }

    Write-Host ''
    Write-Host 'Ищу экран машины в локальной сети…'
    try { $candidates = @(Find-Targets) } catch { $candidates = @() }
    if ($candidates.Count -eq 1) { return $candidates[0] }
    if ($candidates.Count -eq 0) {
        Write-Host 'Экран машины не найден. Проверьте, что компьютер и экран подключены к одной сети.'
    } else {
        Write-Host 'Найдено несколько экранов. Выберите водительский.'
        for ($index = 0; $index -lt $candidates.Count; $index++) {
            Write-Host "  $($index + 1). $($candidates[$index].Endpoint)"
        }
        while ($true) {
            $selection = (Read-Host 'Номер экрана или Enter для ввода IP').Trim()
            if (!$selection) { break }
            if ($selection -match '^[1-9][0-9]{0,2}$' -and [int] $selection -le $candidates.Count) {
                return $candidates[([int] $selection - 1)]
            }
            Write-Host 'Выберите номер из списка или нажмите Enter.'
        }
    }
    return (Read-Target)
}

function Get-Download([string] $Url, [string] $File) {
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $File -TimeoutSec 120 -ErrorAction Stop
}

function Get-Adb([string] $Cache) {
    $cached = Join-Path $Cache "platform-tools-$script:ToolsVersion"
    if (Test-Path -LiteralPath (Join-Path $cached 'adb.exe') -PathType Leaf) {
        return (Join-Path $cached 'adb.exe')
    }

    $existing = Get-Command adb.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($existing) {
        $version = (& $existing.Source version 2>$null | Out-String)
        if ($version -match '(?m)^Version (\d+)\.' -and [int] $Matches[1] -ge 37) {
            return $existing.Source
        }
    }

    Write-Host ''
    Write-Host 'Скачиваю необходимые инструменты Google…'
    $archive = Join-Path $script:Work 'platform-tools.zip'
    try {
        Get-Download "https://dl.google.com/android/repository/platform-tools_r$script:ToolsVersion-win.zip" $archive
    } catch { Stop-Installer 'Не удалось скачать инструменты Google. Проверьте интернет.' }
    if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $script:ToolsHash) {
        Stop-Installer 'Не удалось проверить скачанные инструменты.'
    }

    $extracted = Join-Path $script:Work 'extracted'
    Expand-Archive -LiteralPath $archive -DestinationPath $extracted
    try {
        # Directory.Move fails if a simultaneous run has already published the tools.
        [IO.Directory]::Move((Join-Path $extracted 'platform-tools'), $cached)
    } catch {
        if (!(Test-Path -LiteralPath (Join-Path $cached 'adb.exe') -PathType Leaf)) { throw }
    }
    return (Join-Path $cached 'adb.exe')
}

function New-AdbProcess([string[]] $Arguments) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $script:Adb
    $info.Arguments = ($Arguments | ForEach-Object {
        if ($_ -match '[\s"]') {
            # Quote paths as arguments using the Windows CRT command-line rules.
            '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
        } else { $_ }
    }) -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($key in @($info.EnvironmentVariables.Keys)) {
        if ($key -match '^ADB_|^ANDROID_(ADB_|SERIAL$)') { $info.EnvironmentVariables.Remove($key) }
    }
    $info.EnvironmentVariables['ADB_USB'] = '0'
    $info.EnvironmentVariables['ADB_EMU'] = '0'
    $info.EnvironmentVariables['ADB_MDNS_AUTO_CONNECT'] = '0'
    $info.EnvironmentVariables['ANDROID_ADB_LOG_PATH'] = Join-Path $script:Work 'adb.log'
    return [Diagnostics.Process]::Start($info)
}

function Start-AdbServer {
    $reservation = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    try {
        $reservation.Start()
        $script:ServerPort = $reservation.LocalEndpoint.Port
    } finally { $reservation.Stop() }

    $script:Server = New-AdbProcess @('-L', "tcp:127.0.0.1:$script:ServerPort", '--one-device',
        'lynkhub-network-only', 'server', 'nodaemon')
    $script:Server.BeginOutputReadLine()
    $script:Server.BeginErrorReadLine()
    for ($attempt = 0; $attempt -lt 50; $attempt++) {
        if ($script:Server.HasExited) { break }
        $socket = [Net.Sockets.TcpClient]::new()
        try {
            $socket.Connect([Net.IPAddress]::Loopback, $script:ServerPort)
            if (!$script:Server.HasExited) { return }
        } catch [Net.Sockets.SocketException] {
            Start-Sleep -Milliseconds 100
        } finally { $socket.Dispose() }
    }
    Stop-Installer 'Не удалось запустить инструмент подключения.'
}

function Invoke-Adb([int] $Seconds, [string[]] $Arguments) {
    if (!$script:Server -or $script:Server.HasExited) {
        Stop-Installer 'Инструмент подключения завершился. Запустите команду ещё раз.'
    }
    $process = New-AdbProcess (@('-H', '127.0.0.1', '-P', "$script:ServerPort") + $Arguments)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit($Seconds * 1000)) {
            if (!$process.HasExited) { $process.Kill() }
            [void] $process.WaitForExit(2000)
            return [pscustomobject] @{ Code = -1; Text = '' }
        }
        return [pscustomobject] @{
            Code = $process.ExitCode
            Text = ("$($stdout.GetAwaiter().GetResult())`n$($stderr.GetAwaiter().GetResult())").Trim()
        }
    } finally { $process.Dispose() }
}

function Connect-Target($Target) {
    Write-Host ''
    Write-Host "Подключаюсь к экрану машины ($($Target.IP))."
    Write-Host 'Если появится запрос на экране машины, нажмите «Разрешить».'
    $ports = if ($Target.Port -eq 5555) { @(5555, 5556) } else { @(5556) }
    foreach ($port in $ports) {
        $endpoint = "$($Target.IP):$port"
        $attempt = Invoke-Adb 12 @('connect', $endpoint)
        if ($attempt.Text -notmatch '^(connected to |already connected to |failed to authenticate to )') { continue }
        $ready = Invoke-Adb 45 @('-s', $endpoint, 'wait-for-device')
        if ($ready.Code -eq 0) { return $endpoint }
        $null = Invoke-Adb 5 @('disconnect', $endpoint)
        Write-Host 'Экран машины не подтвердил подключение.'
        Write-Host 'При повторной попытке нажмите «Разрешить», если экран покажет запрос.'
        return
    }
    Write-Host 'Не удалось подключиться к экрану машины.'
    Write-Host 'Проверьте, что компьютер и экран в одной сети, а на экране включена отладка по сети.'
}

function Connect-WithRetry($Target) {
    while ($Target) {
        $endpoint = Connect-Target $Target
        if ($endpoint) { return $endpoint }

        Write-Host ''
        Write-Host 'Что дальше?' -ForegroundColor Cyan
        Write-Host "  1. Попробовать снова ($($Target.IP))"
        Write-Host '  2. Ввести другой IP-адрес'
        Write-Host '  0. Выйти'
        do {
            $choice = (Read-Host '>').Trim()
            if ($choice -notin @('0', '1', '2', '')) { Write-Host 'Введите 1, 2 или 0.' }
        } until ($choice -in @('0', '1', '2', ''))
        if ($choice -in @('0', '')) { return }
        if ($choice -eq '2') { $Target = Read-Target }
    }
}

function Get-Release {
    $metadata = Join-Path $script:Work 'release.json'
    try {
        Get-Download "$script:Mirror/latest.json" $metadata
        $candidate = (Get-Content -LiteralPath $metadata -Raw | ConvertFrom-Json).hub
        if ($candidate.url -ceq "$script:Mirror/LynkHub.apk" -and
            $candidate.versionName -cmatch '^\d+\.\d+\.\d+([.-][A-Za-z0-9.-]+)?$' -and
            "$($candidate.versionCode)" -match '^[1-9]\d{0,8}$' -and
            $candidate.sha256 -match '^[a-f0-9]{64}$') {
            return [pscustomobject] @{
                Name = $candidate.versionName; Code = [int] $candidate.versionCode
                Hash = $candidate.sha256; Url = $candidate.url
            }
        }
    } catch {}

    try {
        $github = 'https://api.github.com/repos/LynkhubApp/lynk-hub-releases/releases/latest'
        Get-Download $github $metadata
        $release = Get-Content -LiteralPath $metadata -Raw | ConvertFrom-Json
        $asset = $release.assets | Where-Object name -CEQ 'LynkHub.apk' | Select-Object -First 1
        if ($asset -and $release.tag_name -cmatch '^v(\d+\.\d+\.\d+([.-][A-Za-z0-9.-]+)?)$') {
            $name = $Matches[1]
            if ($release.body -match '^versionCode: ([1-9]\d{0,8})\r?(\n|$)') {
                $code = [int] $Matches[1]
                if ($asset.digest -match '^sha256:([a-f0-9]{64})$' -and
                    $asset.browser_download_url -ceq "https://github.com/LynkhubApp/lynk-hub-releases/releases/download/v$name/LynkHub.apk") {
                    return [pscustomobject] @{ Name = $name; Code = $code; Hash = $Matches[1]; Url = $asset.browser_download_url }
                }
            }
        }
    } catch {}
    Stop-Installer 'Не удалось получить сведения об официальном релизе Lynk Hub.'
}

function Invoke-Screen([int] $Seconds, [string[]] $Arguments) {
    return (Invoke-Adb $Seconds (@('-s', $Endpoint) + $Arguments))
}

function Get-InstalledCode {
    $state = Invoke-Screen 15 @('shell', 'dumpsys', 'package', $script:Package)
    if ($state.Code -ne 0) { Stop-Installer 'Не удалось проверить установленную версию Lynk Hub.' }
    if ($state.Text -match '(?m)^\s*versionCode=([1-9]\d{0,8})\b') { return [int] $Matches[1] }
    return 0
}

function Test-Installation {
    if ((Get-InstalledCode) -ne $Release.Code) { return $false }
    $path = Invoke-Screen 10 @('shell', 'pm', 'path', '--user', $Profile, $script:Package)
    if ($path.Code -ne 0 -or $path.Text -cnotmatch '^package:(/[A-Za-z0-9._/=~+-]+\.apk)$') { return $false }
    $installed = Join-Path $script:Work 'installed.apk'
    $copy = Invoke-Screen 90 @('pull', $Matches[1], $installed)
    return ($copy.Code -eq 0 -and (Get-FileHash -LiteralPath $installed -Algorithm SHA256).Hash -eq $Release.Hash)
}

function Install-Release([string] $Endpoint) {
    $model = Invoke-Screen 10 @('shell', 'getprop', 'ro.product.model')
    $role = Invoke-Screen 10 @('shell', 'getprop', 'ro.vendor.dhu')
    if ($model.Code -ne 0 -or $role.Code -ne 0 -or $model.Text -cne 'L946' -or $role.Text -ne '1') {
        Stop-Installer 'Выберите водительский экран L946.'
    }
    $user = Invoke-Screen 10 @('shell', 'am', 'get-current-user')
    if ($user.Code -ne 0 -or $user.Text -notmatch '^(0|[1-9]\d{0,5})$') {
        Stop-Installer 'Не удалось определить активный профиль на экране машины.'
    }
    $profile = $user.Text
    $release = Get-Release
    $current = Get-InstalledCode
    if ($current -gt $release.Code) { Stop-Installer 'На экране машины уже стоит более новая версия Lynk Hub.' }
    if ($current -eq $release.Code -and (Test-Installation)) {
        Write-Host "Lynk Hub $($release.Name) ($($release.Code)) уже установлен." -ForegroundColor Green
        return
    }

    Write-Host ''
    Write-Host 'Проверьте экран перед установкой' -ForegroundColor Cyan
    Write-Host "Экран машины    $($model.Text) ($Endpoint)"
    Write-Host "Версия Lynk Hub  $($release.Name) ($($release.Code))"
    if (!(Confirm-Action 'Установить Lynk Hub на этот экран?')) {
        Write-Host 'Установка отменена.'
        return
    }
    Write-Host ''
    Write-Host 'Скачиваю и проверяю Lynk Hub…'
    $apk = Join-Path $script:Work 'LynkHub.apk'
    try { Get-Download $release.Url $apk } catch { Stop-Installer 'Не удалось скачать Lynk Hub.' }
    if ((Get-FileHash -LiteralPath $apk -Algorithm SHA256).Hash -ne $release.Hash) {
        Stop-Installer 'Не удалось проверить скачанный Lynk Hub.'
    }
    $active = Invoke-Screen 10 @('shell', 'am', 'get-current-user')
    if ($active.Code -ne 0 -or $active.Text -ne $profile) {
        Stop-Installer 'Активный профиль сменился. Запустите установку заново.'
    }
    $result = Invoke-Screen 180 @('install', '--user', $profile, '-r', $apk)
    if ($result.Code -ne 0 -or $result.Text -notmatch '(?m)^Success\r?$') {
        Stop-Installer 'Экран машины не подтвердил установку Lynk Hub.'
    }
    if (!(Test-Installation)) { Stop-Installer 'Не удалось подтвердить установленную версию Lynk Hub.' }
    $launch = Invoke-Screen 15 @('shell', 'am', 'start', '--user', $profile, '-n', "$script:Package/.MainActivity")
    if ($launch.Code -eq 0 -and $launch.Text -match '(?m)^Starting: Intent' -and $launch.Text -notmatch '(?m)^Error') {
        Write-Host "Lynk Hub $($release.Name) ($($release.Code)) установлен и запущен." -ForegroundColor Green
    } else {
        Write-Host "Lynk Hub $($release.Name) ($($release.Code)) установлен. Откройте его на экране машины." -ForegroundColor Green
    }
}

function Start-Installer([string] $InitialAddress) {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or
        $PSVersionTable.PSVersion -lt [version] '5.1') {
        Stop-Installer 'Откройте Windows PowerShell на компьютере с Windows 10 или новее.'
    }
    $cache = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'LynkHubInstaller'
    Write-Host ''
    Write-Host 'Установка Lynk Hub с Windows' -ForegroundColor Cyan
    Write-Host ''
    if ($InitialAddress) {
        Write-Host '• Подключусь к экрану машины по указанному адресу.'
    } else {
        Write-Host '• Поищу экран машины в локальной сети.'
    }
    Write-Host '• При необходимости скачаю инструменты Google.'
    Write-Host "  Папка для файлов — $cache"
    Write-Host '• Перед установкой покажу выбранный экран.'
    if (!(Confirm-Action 'Продолжить?')) {
        Write-Host 'Запуск отменён.'
        return
    }
    $target = Select-Target $InitialAddress
    if (!$target) {
        Write-Host 'Запуск отменён.'
        return
    }

    $null = [IO.Directory]::CreateDirectory($cache)
    $script:Work = Join-Path $cache ('run-' + [Guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($script:Work)
    $script:Adb = Get-Adb $cache
    Start-AdbServer
    $endpoint = Connect-WithRetry $target
    if (!$endpoint) {
        Write-Host 'Подключение отменено.'
        return
    }
    Install-Release $endpoint
}

try {
    Start-Installer $Address
} catch {
    $message = if ($script:Failure) { $script:Failure } else { 'Установщик остановился из-за ошибки. Попробуйте запустить команду ещё раз.' }
    Write-Host ''
    Write-Host "Ошибка. $message" -ForegroundColor Red
    exit 1
} finally {
    if ($script:Server) {
        try {
            if (!$script:Server.HasExited) {
                $script:Server.Kill()
                [void] $script:Server.WaitForExit(2000)
            }
        } catch {} finally { $script:Server.Dispose() }
    }
    if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
}
