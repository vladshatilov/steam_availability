#Requires -Version 7.4
# Pester 5: Invoke-Pester .\tests
# Скрипт подключается через dot-source: определяет функции, но ничего не запускает (см. конец netmon.ps1)

BeforeAll {
    $script:TestOut = Join-Path ([IO.Path]::GetTempPath()) ('netmon-tests-' + [guid]::NewGuid())
    . (Join-Path $PSScriptRoot '..\netmon.ps1') -OutDir $script:TestOut

    function New-TestCheck([string]$Cat, [string]$Target = 'x', [bool]$Ok = $true, [string]$Err = '') {
        [pscustomobject]@{ Cat = $Cat; Target = $Target; Ok = $Ok; Err = $(if ($Ok) { '' } elseif ($Err) { $Err } else { 'timeout' }) }
    }

    function New-HealthyChecks {
        @(
            New-TestCheck 'GW' '192.168.1.254'
            New-TestCheck 'ISP' '100.89.0.1'
            New-TestCheck 'DNS' 'ya.ru'
            New-TestCheck 'RU_PING' '77.88.8.8'
            New-TestCheck 'RU_PING' '77.88.8.1'
            New-TestCheck 'INTL_PING' '1.1.1.1'
            New-TestCheck 'INTL_PING' '8.8.8.8'
            New-TestCheck 'RU_HTTP' 'https://ya.ru/'
            New-TestCheck 'INTL_HTTP' 'https://www.google.com/generate_204'
            New-TestCheck 'CF_HTTP' 'https://www.cloudflare.com/cdn-cgi/trace'
            New-TestCheck 'CF_BIG' 'https://speed.cloudflare.com/__down?bytes=262144'
            New-TestCheck 'STEAM_HTTP' 'https://store.steampowered.com/'
            New-TestCheck 'STEAM_HTTP' 'https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/'
            New-TestCheck 'STEAM_CM' 'cmp1-sto1.steamserver.net:27022'
        )
    }

    function Set-Failed($Checks, [string]$Cat, [string]$Err = 'timeout', [string]$Target = '') {
        foreach ($chk in $Checks | Where-Object { $_.Cat -eq $Cat -and (-not $Target -or $_.Target -eq $Target) }) {
            $chk.Ok = $false
            $chk.Err = $Err
        }
        return $Checks
    }
}

AfterAll {
    Remove-Item $script:TestOut -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-Verdict' {
    It 'всё прошло -> OK' {
        (Get-Verdict -Checks (New-HealthyChecks)).Verdict | Should -Be 'OK'
    }

    It 'линк не Up -> LINK_DOWN' {
        (Get-Verdict -Checks (New-HealthyChecks) -Link 'Disconnected').Verdict | Should -Be 'LINK_DOWN'
    }

    It 'нет маршрута -> LINK_DOWN' {
        (Get-Verdict -Checks (New-HealthyChecks) -HasRoute $false).Verdict | Should -Be 'LINK_DOWN'
    }

    It 'роутер молчит -> LAN_ROUTER' {
        (Get-Verdict -Checks (Set-Failed (New-HealthyChecks) 'GW')).Verdict | Should -Be 'LAN_ROUTER'
    }

    It 'РФ и зарубеж лежат, хоп провайдера жив -> PROVIDER_UPSTREAM' {
        $checks = New-HealthyChecks
        foreach ($cat in 'RU_PING', 'INTL_PING', 'RU_HTTP') { $checks = Set-Failed $checks $cat }
        (Get-Verdict -Checks $checks).Verdict | Should -Be 'PROVIDER_UPSTREAM'
    }

    It 'РФ и зарубеж лежат, хоп провайдера тоже -> PROVIDER_EDGE' {
        $checks = New-HealthyChecks
        foreach ($cat in 'ISP', 'RU_PING', 'INTL_PING', 'RU_HTTP') { $checks = Set-Failed $checks $cat }
        (Get-Verdict -Checks $checks).Verdict | Should -Be 'PROVIDER_EDGE'
    }

    It 'хоп провайдера не пингуется в принципе -> PROVIDER' {
        $checks = @(New-HealthyChecks | Where-Object Cat -NE 'ISP')
        foreach ($cat in 'RU_PING', 'INTL_PING', 'RU_HTTP') { $checks = Set-Failed $checks $cat }
        (Get-Verdict -Checks $checks -IspPingable $false).Verdict | Should -Be 'PROVIDER'
    }

    It 'DNS не резолвит, ping РФ идёт -> DNS' {
        (Get-Verdict -Checks (Set-Failed (New-HealthyChecks) 'DNS' 'dns:timeout')).Verdict | Should -Be 'DNS'
    }

    It 'зарубеж лежит, РФ работает -> INTL_DOWN' {
        $checks = Set-Failed (Set-Failed (New-HealthyChecks) 'INTL_PING') 'INTL_HTTP'
        (Get-Verdict -Checks $checks).Verdict | Should -Be 'INTL_DOWN'
    }

    It 'Cloudflare не открывается -> CF_DOWN без LOSS' {
        $checks = Set-Failed (Set-Failed (New-HealthyChecks) 'CF_HTTP' 'tls_reset') 'CF_BIG' 'tls_reset'
        (Get-Verdict -Checks $checks).Verdict | Should -Be 'CF_DOWN'
    }

    It '256 КБ зависли после 16 КБ -> CF_THROTTLE' {
        (Get-Verdict -Checks (Set-Failed (New-HealthyChecks) 'CF_BIG' 'timeout@16384')).Verdict | Should -Be 'CF_THROTTLE'
    }

    It '256 КБ упали с tls (не таймаут), разово -> не CF_THROTTLE и не LOSS' {
        (Get-Verdict -Checks (Set-Failed (New-HealthyChecks) 'CF_BIG' 'tls')).Verdict | Should -Be 'OK'
    }

    It 'CM недоступны + замедление CF -> CF_THROTTLE+STEAM_CM' {
        $checks = Set-Failed (Set-Failed (New-HealthyChecks) 'CF_BIG' 'timeout@16384') 'STEAM_CM' 'reset'
        (Get-Verdict -Checks $checks).Verdict | Should -Be 'CF_THROTTLE+STEAM_CM'
    }

    It 'весь Steam лежит -> STEAM_ALL' {
        $checks = Set-Failed (Set-Failed (New-HealthyChecks) 'STEAM_CM') 'STEAM_HTTP'
        (Get-Verdict -Checks $checks).Verdict | Should -Be 'STEAM_ALL'
    }

    It 'только web Steam -> STEAM_WEB' {
        (Get-Verdict -Checks (Set-Failed (New-HealthyChecks) 'STEAM_HTTP')).Verdict | Should -Be 'STEAM_WEB'
    }

    It 'IPv6 лежит при живом IPv4 -> OK: IPv6 дополнительный, в вердикт не входит' {
        $checks = @(New-HealthyChecks) + @(New-TestCheck 'IPV6' '2001:4860:4860::8888' $false) + @(New-TestCheck 'IPV6' '2606:4700:4700::1111' $false)
        $judged = Get-Verdict -Checks $checks -PrevUnexplained @('IPV6|2001:4860:4860::8888')
        $judged.Verdict | Should -Be 'OK'
        $judged.Unexplained | Should -BeNullOrEmpty
    }

    It 'Apple Music лежит -> OK и не LOSS: проверка дополнительная' {
        $checks = New-HealthyChecks
        $checks += New-TestCheck 'APPLE_MUSIC' 'https://music.apple.com/' $false
        $checks += New-TestCheck 'APPLE_MUSIC' 'https://play.itunes.apple.com/' $false
        $res = Get-Verdict -Checks $checks -PrevUnexplained @('APPLE_MUSIC|https://music.apple.com/')
        $res.Verdict | Should -Be 'OK'
        $res.Unexplained | Should -HaveCount 0
    }
    It 'IPv6 + одиночный сбой другой проверки -> не LOSS' {
        $checks = @(Set-Failed (New-HealthyChecks) 'INTL_PING' 'timedout' '8.8.8.8') + @(New-TestCheck 'IPV6' '2001:4860:4860::8888' $false)
        (Get-Verdict -Checks $checks).Verdict | Should -Be 'OK'
    }

    Context 'шум: LOSS' {
        It 'одиночный таймаут 8.8.8.8 -> OK, но запоминается' {
            $judged = Get-Verdict -Checks (Set-Failed (New-HealthyChecks) 'INTL_PING' 'timedout' '8.8.8.8')
            $judged.Verdict | Should -Be 'OK'
            $judged.Unexplained | Should -Be @('INTL_PING|8.8.8.8')
        }

        It 'тот же таймаут второй цикл подряд -> LOSS' {
            $checks = Set-Failed (New-HealthyChecks) 'INTL_PING' 'timedout' '8.8.8.8'
            (Get-Verdict -Checks $checks -PrevUnexplained @('INTL_PING|8.8.8.8')).Verdict | Should -Be 'LOSS'
        }

        It 'другая проверка во втором цикле -> не LOSS' {
            $checks = Set-Failed (New-HealthyChecks) 'INTL_PING' 'timedout' '8.8.8.8'
            (Get-Verdict -Checks $checks -PrevUnexplained @('INTL_PING|1.1.1.1')).Verdict | Should -Be 'OK'
        }

        It 'две разные проверки в одном цикле -> LOSS' {
            $checks = Set-Failed (Set-Failed (New-HealthyChecks) 'INTL_PING' 'timedout' '8.8.8.8') 'RU_HTTP' 'reset'
            (Get-Verdict -Checks $checks).Verdict | Should -Be 'LOSS'
        }

        It 'объяснённые флагом сбои в LOSS не идут' {
            $checks = Set-Failed (New-HealthyChecks) 'STEAM_CM' 'reset'
            $judged = Get-Verdict -Checks $checks -PrevUnexplained @('STEAM_CM|cmp1-sto1.steamserver.net:27022')
            $judged.Verdict | Should -Be 'STEAM_CM'
            $judged.Unexplained | Should -BeNullOrEmpty
        }
    }
}

Describe 'Get-Ipv6State' {
    It 'все ping прошли -> OK' {
        Get-Ipv6State ([pscustomobject]@{ IPV6 = '2/2 31ms'; Fails = '' }) | Should -Be 'OK'
    }

    It 'нет глобального адреса -> NO_ADDR' {
        Get-Ipv6State ([pscustomobject]@{ IPV6 = 'noaddr'; Fails = '' }) | Should -Be 'NO_ADDR'
    }

    It 'старые данные: destinationscopemismatch -> NO_ADDR, а не DOWN' {
        $row = [pscustomobject]@{ IPV6 = '0/2'; Fails = 'IPV6:2001:4860:4860::8888=destinationscopemismatch; IPV6:2606:4700:4700::1111=destinationscopemismatch' }
        Get-Ipv6State $row | Should -Be 'NO_ADDR'
    }

    It 'адрес есть, ping не прошёл -> DOWN' {
        Get-Ipv6State ([pscustomobject]@{ IPV6 = '0/2'; Fails = 'IPV6:2001:4860:4860::8888=timedout' }) | Should -Be 'DOWN'
    }

    It 'не проверялся -> пусто' {
        Get-Ipv6State ([pscustomobject]@{ IPV6 = '-'; Fails = '' }) | Should -Be ''
    }
}

Describe 'Apple Music' {
    It 'состояние по ячейке CSV' {
        Get-ServiceState ([pscustomobject]@{ APPLE_MUSIC = '4/4 150ms' }) 'APPLE_MUSIC' | Should -Be 'OK'
        Get-ServiceState ([pscustomobject]@{ APPLE_MUSIC = '0/4' }) 'APPLE_MUSIC' | Should -Be 'DOWN'
        Get-ServiceState ([pscustomobject]@{ APPLE_MUSIC = '3/4 200ms' }) 'APPLE_MUSIC' | Should -Be 'PARTIAL'
        Get-ServiceState ([pscustomobject]@{ APPLE_MUSIC = '-' }) 'APPLE_MUSIC' | Should -Be ''
        Get-ServiceState ([pscustomobject]@{ Verdict = 'OK' }) 'APPLE_MUSIC' | Should -Be ''      # данные старых версий
    }

    It 'событие только когда новое состояние держится 2 цикла; одиночный сбой - нет' {
        Mock Write-NetEvent { }
        Mock Invoke-Traces { }
        $ctx = [pscustomobject]@{ SideStates = @{} }
        $make = { param($cell) [pscustomobject]@{ Row = [pscustomobject]@{ Time = '2026-11-20 10:00:00'; APPLE_MUSIC = $cell; Fails = '' }; Checks = @() } }
        Update-ServiceState $ctx (& $make '4/4 150ms') 'APPLE_MUSIC'      # старт в норме - не событие
        Update-ServiceState $ctx (& $make '0/4') 'APPLE_MUSIC'            # один цикл - шум
        Update-ServiceState $ctx (& $make '4/4 150ms') 'APPLE_MUSIC'
        Should -Invoke Write-NetEvent -Times 0 -Exactly
        Update-ServiceState $ctx (& $make '0/4') 'APPLE_MUSIC'
        Update-ServiceState $ctx (& $make '0/4') 'APPLE_MUSIC'
        Should -Invoke Write-NetEvent -Times 1 -Exactly -ParameterFilter { $Text -like 'APPLE_MUSIC OK -> DOWN*' }
        Should -Invoke Invoke-Traces -Times 1 -Exactly
        $ctx.SideStates.APPLE_MUSIC.Last | Should -Be 'DOWN'
    }

    It 'сбой Apple Music не трассируется флагом LOSS' {
        $checks = @(New-TestCheck 'APPLE_MUSIC' 'https://music.apple.com/' $false; New-TestCheck 'RU_HTTP' 'https://vk.com/' $false)
        $targets = Get-TraceTargets 'LOSS' $checks ([pscustomobject]@{ Gateway = '192.168.1.1' })
        @($targets.Keys) | Should -Be @('vk.com')
    }

    It 'сервисы из SideServices: Apple Music включён, YouTube / Discord / Telegram по умолчанию выключены и не в CSV' {
        $EnabledServices | Should -Be @('APPLE_MUSIC')
        @($ServiceNames.Keys) | Should -Be @('APPLE_MUSIC', 'YOUTUBE', 'DISCORD', 'TELEGRAM')
        $RowCats | Should -Contain 'APPLE_MUSIC'
        $RowCats | Should -Not -Contain 'YOUTUBE'
        $SideCats | Should -Contain 'TELEGRAM'
    }

    It 'включённый вручную сервис - тоже только дополнительно: OK, не LOSS, не трассируется вердиктом' {
        $checks = New-HealthyChecks
        $checks += New-TestCheck 'DISCORD' 'https://discord.com/api/v9/gateway' $false
        $checks += New-TestCheck 'TELEGRAM' '149.154.167.51:443' $false
        $res = Get-Verdict -Checks $checks -PrevUnexplained @('DISCORD|https://discord.com/api/v9/gateway')
        $res.Verdict | Should -Be 'OK'
        $res.Unexplained | Should -HaveCount 0
        (Get-ServiceHelp 'DISCORD').DOWN | Should -BeLike '*Discord*'
    }
}

Describe 'STOP при выключении Windows' {
    It 'WM_ENDSESSION -> строка STOP с причиной, один раз; finally после этого STOP не дублирует' {
        $dir = Join-Path $script:TestOut 'shutdown-case'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $probe = Join-Path $dir 'probe.ps1'
        $script = Join-Path $PSScriptRoot '..\netmon.ps1'
        @"
. '$script' -OutDir '$dir'
Register-ShutdownStop
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class TestUser32 { [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam); }'
`$null = [TestUser32]::SendMessageW([NetmonShutdown]::Window, 0x16, [IntPtr]0, [IntPtr]0)
`$null = [TestUser32]::SendMessageW([NetmonShutdown]::Window, 0x16, [IntPtr]1, [IntPtr]0)
`$null = [TestUser32]::SendMessageW([NetmonShutdown]::Window, 0x16, [IntPtr]1, [IntPtr]0)
Test-StopPending
"@ | Set-Content $probe -Encoding utf8
        $pending = pwsh -NoProfile -File $probe 6>$null | Select-Object -Last 1
        $pending | Should -Be 'False'
        $lines = @(Get-Content (Join-Path $dir 'events.log') | Where-Object { $_ -match ' STOP' })
        $lines | Should -HaveCount 1
        $lines[0] | Should -Match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d STOP \(выключение или перезагрузка Windows\)$'
    }
}

Describe 'Хранение данных' {
    It 'возраст файлов и снапшотов - по имени, а не по LastWriteTime' {
        Get-DataStamp ([pscustomobject]@{ Name = 'cycles_20261120.csv'; LastWriteTime = Get-Date }) | Should -Be ([datetime]'2026-11-21')
        Get-DataStamp ([pscustomobject]@{ Name = 'cycles_20261120_old_101010.csv'; LastWriteTime = Get-Date }) | Should -Be ([datetime]'2026-11-21')
        Get-DataStamp ([pscustomobject]@{ Name = '20261120_101500'; LastWriteTime = Get-Date }) | Should -Be ([datetime]'2026-11-20 10:15:00')
        Get-DataStamp ([pscustomobject]@{ Name = '20261120_101500_LOSS_8.8.8.8.txt'; LastWriteTime = Get-Date }) | Should -Be ([datetime]'2026-11-20 10:15:00')
        Get-DataStamp ([pscustomobject]@{ Name = 'steam_cm.json'; LastWriteTime = [datetime]'2026-01-01' }) | Should -Be ([datetime]'2026-01-01')
    }

    It 'очистка: старые CSV, трассировки и снапшоты (кроме последних) удаляются, даже если папку скопировали' {
        $dir = Join-Path $script:TestOut 'cleanup-case'
        $script = Join-Path $PSScriptRoot '..\netmon.ps1'
        $old = (Get-Date).AddDays(-30)
        $fresh = Get-Date
        New-Item -ItemType Directory -Force -Path (Join-Path $dir 'traces') | Out-Null
        foreach ($day in $old, $fresh) {
            '"Time","Verdict"' | Set-Content (Join-Path $dir ('cycles_{0:yyyyMMdd}.csv' -f $day)) -Encoding utf8
            'x' | Set-Content (Join-Path $dir ('traces\{0:yyyyMMdd_HHmmss}_LOSS_1.1.1.1.txt' -f $day)) -Encoding utf8
        }
        foreach ($idx in 1..5) { New-Item -ItemType Directory -Force -Path (Join-Path $dir ('snapshots\{0:yyyyMMdd_HHmmss}' -f $old.AddMinutes($idx))) | Out-Null }
        # у всех файлов и папок "сегодняшний" LastWriteTime - как после копирования папки
        $null = pwsh -NoProfile -Command ". '$script' -OutDir '$dir'; Invoke-Cleanup 10" 6>$null
        @(Get-ChildItem $dir -Filter 'cycles_*.csv').Name | Should -Be @('cycles_{0:yyyyMMdd}.csv' -f $fresh)
        @(Get-ChildItem (Join-Path $dir 'traces')) | Should -HaveCount 1
        @(Get-ChildItem (Join-Path $dir 'snapshots')) | Should -HaveCount $Cfg.KeepSnapshots
    }
}

Describe 'ConvertTo-MainVerdict' {
    It 'убирает IPV6 из вердиктов старых версий' {
        ConvertTo-MainVerdict 'IPV6' | Should -Be 'OK'
        ConvertTo-MainVerdict 'CF_THROTTLE+IPV6+LOSS' | Should -Be 'CF_THROTTLE+LOSS'
        ConvertTo-MainVerdict 'STEAM_CM' | Should -Be 'STEAM_CM'
    }
}

Describe 'Get-VerdictClass' {
    It 'классы вердиктов' {
        Get-VerdictClass 'OK' | Should -Be 'OK'
        Get-VerdictClass 'LOSS' | Should -Be 'LOSS'
        Get-VerdictClass 'CF_THROTTLE+LOSS' | Should -Be 'SOFT'
        Get-VerdictClass 'STEAM_CM' | Should -Be 'SOFT'
        Get-VerdictClass 'PROVIDER_EDGE' | Should -Be 'HARD'
    }
}

Describe 'История: Get-DayStats / Update-History' {
    BeforeAll {
        function New-CycleRow([datetime]$Ts, [string]$Verdict = 'OK', [string]$Ipv6 = '2/2 30ms') {
            [pscustomobject]@{
                Time = $Ts.ToString('yyyy-MM-dd HH:mm:ss'); Ts = $Ts; Verdict = $Verdict; Fails = $(if ($Verdict -eq 'OK') { '' } else { 'X:y=timeout' })
                GW = '1/1 1ms'; ISP = '1/1 3ms'; DNS = '4/4 10ms'; RU_PING = '2/2 6ms'; RU_HTTP = '2/2 50ms'; INTL_PING = '3/3 30ms'
                INTL_HTTP = '2/2 90ms'; CF_HTTP = $(if ($Verdict -like 'CF_*') { '0/2' } else { '2/2 90ms' }); CF_BIG = '-'
                STEAM_HTTP = '3/3 400ms'; STEAM_CM = '5/5 60ms'; IPV6 = $Ipv6
            }
        }
        # 10:00-10:59:45 каждые 15 с, сбой CF_DOWN 10:10:00-10:11:00 (4 цикла), дыра 11:00-12:00, ещё 10 минут OK
        $script:Day = [datetime]'2026-11-20'
        $script:Rows = @(
            for ($sec = 0; $sec -lt 3600; $sec += 15) {
                $ts = $script:Day.AddHours(10).AddSeconds($sec)
                $verdict = if ($sec -ge 600 -and $sec -lt 660) { 'CF_DOWN' } else { 'OK' }
                New-CycleRow $ts $verdict $(if ($sec -lt 1800) { '2/2 30ms' } else { 'noaddr' })
            }
            for ($sec = 0; $sec -lt 600; $sec += 15) { New-CycleRow ($script:Day.AddHours(12).AddSeconds($sec)) }
        )
        Add-RowWeights $script:Rows 60
        $script:Stats = Get-DayStats $script:Rows 60
    }

    It 'daily: время мониторинга, доступность, минуты сбоя' {
        $daily = $script:Stats.Daily
        $daily.Date | Should -Be '2026-11-20'
        [double]$daily.MonitoredMin | Should -Be 70
        [double]$daily.SoftMin | Should -Be 1
        [double]$daily.UptimePct | Should -Be 98.6
        $daily.Incidents | Should -Be 1
        $daily.TopProblem | Should -Be 'CF_DOWN'
        [double]$daily.V6_OK | Should -BeGreaterThan 40
        [double]$daily.V6_NO_ADDR | Should -BeGreaterThan 40
    }

    It 'числа записываются с точкой, независимо от языка Windows' {
        $script:Stats.Daily.UptimePct | Should -Be '98.6'
    }

    It 'инцидент с началом, концом и длительностью' {
        $script:Stats.Incidents | Should -HaveCount 1
        $script:Stats.Incidents[0].Start | Should -Be '2026-11-20 10:10:00'
        $script:Stats.Incidents[0].End | Should -Be '2026-11-20 10:11:00'
        $script:Stats.Incidents[0].DurationSec | Should -Be 60
        $script:Stats.Incidents[0].Class | Should -Be 'SOFT'
    }

    It 'дыра в данных делит работу монитора на два периода' {
        $script:Stats.Spans | Should -HaveCount 2
        $script:Stats.Spans[0].End | Should -Be '2026-11-20 11:00:00'
        $script:Stats.Spans[1].Start | Should -Be '2026-11-20 12:00:00'
    }

    It 'hourly: строки по часам с днём недели' {
        @($script:Stats.Hourly.Hour) | Should -Be @(10, 12)
        $script:Stats.Hourly[0].Weekday | Should -Be 5      # 20.11.2026 - пятница
        [double]$script:Stats.Hourly[0].SoftMin | Should -Be 1
    }

    It 'Update-History сохраняет прошедший день один раз и не трогает сегодняшний' {
        # отдельный процесс со своей папкой данных: так же, как скрипт запускается на самом деле
        $dir = Join-Path $script:TestOut 'hist-case'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $script:Rows | Select-Object * -ExcludeProperty Ts, Sec | Export-Csv (Join-Path $dir 'cycles_20261120.csv') -NoTypeInformation -Encoding utf8
        $today = Get-Date
        @(New-CycleRow $today) | Select-Object * -ExcludeProperty Ts | Export-Csv (Join-Path $dir ('cycles_{0:yyyyMMdd}.csv' -f $today)) -NoTypeInformation -Encoding utf8
        $script = Join-Path $PSScriptRoot '..\netmon.ps1'
        $probe = ". '$script' -OutDir '$dir'; Update-History; Update-History; (Get-History ([datetime]'2026-11-01')).Daily.Date -join ','"
        $dates = pwsh -NoProfile -Command $probe 6>$null | Select-Object -Last 1

        @(Import-Csv (Join-Path $dir 'history\daily.csv')).Date | Should -Be @('2026-11-20')
        @(Import-Csv (Join-Path $dir 'history\incidents.csv')) | Should -HaveCount 1
        # сегодняшний день в отчёт попадает на лету, но в history\ не пишется
        $dates -split ',' | Should -Contain $today.ToString('yyyy-MM-dd')
    }

    It 'HTML-отчёт: данные подставлены в шаблон, метки не осталось' {
        $dir = Join-Path $script:TestOut 'hist-case'
        $script = Join-Path $PSScriptRoot '..\netmon.ps1'
        $path = pwsh -NoProfile -Command ". '$script' -OutDir '$dir'; Save-HtmlReport 3650" 6>$null | Select-Object -Last 1
        $html = Get-Content $path -Raw
        $html | Should -Not -Match '__NETMON_DATA__'
        $json = [regex]::Match($html, '(?s)<script id="netmon-data" type="application/json">(.*?)</script>').Groups[1].Value
        $data = $json | ConvertFrom-Json
        @($data.daily) | Should -HaveCount 2
        @($data.incidents)[0].Verdict | Should -Be 'CF_DOWN'
        # события - плоский список объектов, а не массив в массиве (иначе таблица событий в отчёте ломалась)
        $data.PSObject.Properties.Name | Should -Contain 'events'
        foreach ($evt in @($data.events)) { $evt.Time | Should -Not -BeNullOrEmpty }
    }

    It 'подробный HTML-отчёт за день: каждый цикл, без вложенных массивов событий' {
        $dir = Join-Path $script:TestOut 'hist-case'
        $script = Join-Path $PSScriptRoot '..\netmon.ps1'
        Add-Content (Join-Path $dir 'events.log') '2026-11-20 10:10:00 VERDICT OK -> CF_DOWN | X:y=timeout' -Encoding utf8
        $path = pwsh -NoProfile -Command ". '$script' -OutDir '$dir'; Save-DayHtmlReport ([datetime]'2026-11-20')" 6>$null | Select-Object -Last 1
        $json = [regex]::Match((Get-Content $path -Raw), '(?s)<script id="netmon-data" type="application/json">(.*?)</script>').Groups[1].Value
        $data = $json | ConvertFrom-Json
        $data.mode | Should -Be 'day'
        @($data.cycles) | Should -HaveCount $script:Rows.Count
        @($data.cycles)[0][0] | Should -Be 36000                     # 10:00:00 - секунда от полуночи
        @($data.cycles)[0].Count | Should -Be ($RowCats.Count + 3)   # время, вердикт, ячейки, ошибки
        @($data.events)[0].Type | Should -Be 'VERDICT'
    }

    It 'подробный отчёт за день без данных - понятная ошибка' {
        { Save-DayHtmlReport ([datetime]'2001-01-01') } | Should -Throw '*Нет данных мониторинга*'
    }

    It 'новая колонка в сводке: daily.csv переписывается с общим заголовком, старые строки сохраняются' {
        $hist = Join-Path $script:TestOut 'hist-migrate'
        New-Item -ItemType Directory -Force -Path $hist | Out-Null
        $HistoryDir = $hist
        '"Date","UptimePct"', '"2026-11-01","99"' | Set-Content (Join-Path $hist 'daily.csv') -Encoding utf8
        Save-HistoryRows 'daily.csv' @([pscustomobject][ordered]@{ Date = '2026-11-02'; UptimePct = '98'; AM_DownMin = '5' })
        $rows = @(Import-Csv (Join-Path $hist 'daily.csv'))
        $rows | Should -HaveCount 2
        $rows[0].Date | Should -Be '2026-11-01'
        $rows[0].AM_DownMin | Should -Be ''
        $rows[1].AM_DownMin | Should -Be '5'
        # следующий день с тем же набором колонок просто дописывается
        Save-HistoryRows 'daily.csv' @([pscustomobject][ordered]@{ Date = '2026-11-03'; UptimePct = '97'; AM_DownMin = '0' })
        @(Import-Csv (Join-Path $hist 'daily.csv')) | Should -HaveCount 3
    }

    It 'Apple Music: минуты без него в daily и периоды с классом SIDE, в основные сбои не входят' {
        $rows = @(for ($sec = 0; $sec -lt 600; $sec += 15) {
                $row = New-CycleRow ($script:Day.AddHours(15).AddSeconds($sec))
                $down = $sec -ge 120 -and $sec -lt 240
                $row | Add-Member APPLE_MUSIC $(if ($down) { '0/4' } else { '4/4 150ms' })
                if ($down) { $row.Fails = 'APPLE_MUSIC:music.apple.com=tls_reset' }
                $row
            })
        Add-RowWeights $rows 60
        $stats = Get-DayStats $rows 60
        $stats.Daily.APPLE_MUSIC_DownMin | Should -Be '2'
        $stats.Daily.APPLE_MUSIC_CheckedMin | Should -Be '10'
        $stats.Daily.PSObject.Properties.Name | Should -Not -Contain 'YOUTUBE_DownMin'      # выключен и нет данных
        $stats.Daily.UptimePct | Should -Be '100'
        $stats.Daily.Incidents | Should -Be 0
        $apple = @($stats.Incidents | Where-Object Class -EQ 'SIDE')
        $apple | Should -HaveCount 1
        $apple[0].Verdict | Should -Be 'APPLE_MUSIC_DOWN'
        $apple[0].DurationSec | Should -Be 120
        $apple[0].Sample | Should -Be 'APPLE_MUSIC:music.apple.com=tls_reset'
    }
}

Describe 'Трей и автозапуск' {
    It 'ярлык автозапуска: pwsh -Mode Tray, без conhost (его .lnk режет защита Windows)' {
        $arguments = Get-AutostartArgs
        $arguments | Should -Match '-Mode Tray'
        $arguments | Should -Match '-WindowStyle Hidden'
        $arguments | Should -Not -Match 'conhost'
        $arguments | Should -Match '-OutDir'      # в тестах папка данных не стандартная
    }

    It 'меню трея отвечает сразу, даже когда основной поток занят' {
        $trayUi = New-TrayIcon
        try {
            $trayUi.SetStartupStep('тест')
            $latency = $trayUi.MeasureLatencyAsync(300)
            Start-Sleep -Seconds 2          # основной поток "занят", как tracert на запуске
            $latency.Result | Should -BeLessThan 200
            $trayUi.Commands.Enqueue('exit')
            $command = $null
            $trayUi.Commands.TryDequeue([ref]$command) | Should -BeTrue
            $command | Should -Be 'exit'
        } finally {
            $trayUi.Dispose()
        }
    }

    It 'пауза и возобновление из меню прерывают ожидание, выход завершает его' {
        $trayUi = New-TrayIcon
        $script:TrayUi = $trayUi
        try {
            $trayUi.Commands.Enqueue('pause')
            $watch = [Diagnostics.Stopwatch]::StartNew()
            Wait-OrQuit 5000 $false | Should -BeFalse          # не выход, но ждать 5 с не стали
            $watch.ElapsedMilliseconds | Should -BeLessThan 1000
            $script:TrayPaused | Should -BeTrue
            $trayUi.Commands.Enqueue('resume')
            Wait-OrQuit 5000 $false | Should -BeFalse
            $script:TrayPaused | Should -BeFalse
            $trayUi.Commands.Enqueue('exit')
            Wait-OrQuit 5000 $false | Should -BeTrue
        } finally {
            $script:TrayStopRequested = $false
            $script:TrayUi = $null
            $trayUi.Dispose()
        }
    }
}

Describe 'Update-Notification' {
    BeforeEach {
        Mock Send-Notification { }
        Mock Clear-Notifications { }
        Mock Write-Host { }
        $script:Ctx = [pscustomobject]@{ BadStreak = 0; BadSince = ''; NotifiedVerdict = ''; Notifier = 'icon'; Quiet = $false }
        $script:Clock = [datetime]'2026-11-30 10:00:00'
        function Step([string]$Verdict, [bool]$Quiet = $false) {
            $script:Clock = $script:Clock.AddSeconds(15)
            Update-Notification $script:Ctx ([pscustomobject]@{ Time = '{0:yyyy-MM-dd HH:mm:ss}' -f $script:Clock; Verdict = $Verdict }) $Quiet
        }
    }

    It 'без блокировки: уведомление о сбое и о восстановлении' {
        Step 'PROVIDER_EDGE'; Step 'PROVIDER_EDGE'; Step 'OK'
        Should -Invoke Send-Notification -Times 2 -Exactly
    }

    It 'сбой и восстановление при заблокированном экране -> после разблокировки ничего не показывается' {
        Step 'PROVIDER_EDGE' $true; Step 'PROVIDER_EDGE' $true; Step 'OK' $true
        Step 'PROVIDER_EDGE' $true; Step 'PROVIDER_EDGE' $true; Step 'OK' $true
        Step 'OK'
        Should -Invoke Send-Notification -Times 0 -Exactly
        Should -Invoke Clear-Notifications -Times 1 -Exactly
    }

    It 'сбой идёт в момент разблокировки -> ровно одно уведомление "сейчас ..."' {
        Step 'PROVIDER_EDGE' $true; Step 'PROVIDER_EDGE' $true; Step 'PROVIDER_EDGE' $true
        Step 'PROVIDER_EDGE'; Step 'PROVIDER_EDGE'
        Should -Invoke Send-Notification -Times 1 -Exactly -ParameterFilter { $Title -eq 'netmon: сейчас PROVIDER_EDGE' }
    }
}

Describe 'Get-ShortError' {
    It 'SocketException ConnectionReset -> reset (независимо от языка текста)' {
        Get-ShortError ([System.Net.Sockets.SocketException]::new(10054)) | Should -Be 'reset'
    }

    It 'обрыв внутри TLS-рукопожатия -> tls_reset' {
        $inner = [IO.IOException]::new('Unable to read data', [System.Net.Sockets.SocketException]::new(10054))
        $ex = [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::SecureConnectionError, 'SSL failed', $inner)
        Get-ShortError $ex | Should -Be 'tls_reset'
    }

    It 'ошибка сертификата без сокета -> tls' {
        $inner = [System.Security.Authentication.AuthenticationException]::new('Ошибка проверки сертификата')
        $ex = [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::SecureConnectionError, 'SSL failed', $inner)
        Get-ShortError $ex | Should -Be 'tls'
    }

    It 'таймаут HttpClient -> timeout' {
        $ex = [System.Threading.Tasks.TaskCanceledException]::new('canceled', [TimeoutException]::new())
        Get-ShortError $ex | Should -Be 'timeout'
    }

    It 'ConnectionRefused -> refused' {
        Get-ShortError ([System.Net.Sockets.SocketException]::new(10061)) | Should -Be 'refused'
    }

    It 'NameResolutionError -> dns' {
        $ex = [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::NameResolutionError, 'Этот хост неизвестен')
        Get-ShortError $ex | Should -Be 'dns'
    }

    It 'неизвестная ошибка -> тип и обрезанный текст' {
        $result = Get-ShortError ([InvalidOperationException]::new('x' * 200))
        $result | Should -BeLike 'InvalidOperationException: x*'
        $result.Length | Should -Be 80
    }
}

Describe 'Select-SteamCmEndpoints' {
    BeforeAll {
        $script:FarOnly = @(
            [pscustomobject]@{ endpoint = 'cmp1-dfw2.steamserver.net:443'; type = 'websockets'; dc = 'dfw2' }
            [pscustomobject]@{ endpoint = 'cmp2-hkg1.steamserver.net:27025'; type = 'websockets'; dc = 'hkg1' }
            [pscustomobject]@{ endpoint = '103.10.124.122:27017'; type = 'netfilter'; dc = 'sgp1' }
        )
        $script:Mixed = @(
            [pscustomobject]@{ endpoint = 'cmp1-sto1.steamserver.net:27022'; type = 'websockets'; dc = 'sto2' }
            [pscustomobject]@{ endpoint = 'cmp2-sto1.steamserver.net:27022'; type = 'websockets'; dc = 'sto2' }
            [pscustomobject]@{ endpoint = 'cmp1-fra1.steamserver.net:443'; type = 'websockets'; dc = 'fra1' }
            [pscustomobject]@{ endpoint = 'cmp1-ams1.steamserver.net:443'; type = 'websockets'; dc = 'ams1' }
            [pscustomobject]@{ endpoint = 'cmp1-lhr1.steamserver.net:443'; type = 'websockets'; dc = 'lhr1' }
            [pscustomobject]@{ endpoint = 'cmp1-dfw2.steamserver.net:443'; type = 'websockets'; dc = 'dfw2' }
            [pscustomobject]@{ endpoint = '155.133.252.40:27017'; type = 'netfilter'; dc = 'fra1' }
            [pscustomobject]@{ endpoint = '155.133.252.41:27017'; type = 'netfilter'; dc = 'fra1' }
            [pscustomobject]@{ endpoint = '155.133.252.42:27017'; type = 'netfilter'; dc = 'fra1' }
        )
    }

    It 'только дальние DC -> пусто (уйдём в кэш/fallback)' {
        @(Select-SteamCmEndpoints $script:FarOnly $Cfg.SteamCmDcs) | Should -HaveCount 0
    }

    It 'берёт до 3 websockets из разных ближних DC и до 2 netfilter' {
        $selected = Select-SteamCmEndpoints $script:Mixed $Cfg.SteamCmDcs
        $selected | Should -HaveCount 5
        @($selected | Where-Object type -EQ 'websockets' | Select-Object -ExpandProperty dc -Unique) | Should -HaveCount 3
        $selected.endpoint | Should -Not -Contain 'cmp1-dfw2.steamserver.net:443'
    }

    It 'кэш старого формата (просто строки) отбрасывается' {
        @(Select-SteamCmEndpoints @('cmp1-dfw2.steamserver.net:443') $Cfg.SteamCmDcs) | Should -HaveCount 0
    }
}

Describe 'Get-TraceTargets' {
    BeforeAll {
        $script:Ctx = [pscustomobject]@{ Gateway = '192.168.1.254' }
    }

    It 'LOSS трассирует то, что не прошло, а не 8.8.8.8' {
        $checks = Set-Failed (Set-Failed (New-HealthyChecks) 'STEAM_HTTP' 'timeout' 'https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/') 'DNS' 'dns:timeout'
        $targets = Get-TraceTargets 'LOSS' $checks $script:Ctx
        @($targets.Keys) | Should -Be @('api.steampowered.com')
    }

    It 'CF_THROTTLE -> speed.cloudflare.com' {
        $targets = Get-TraceTargets 'CF_THROTTLE' (Set-Failed (New-HealthyChecks) 'CF_BIG' 'timeout@16384') $script:Ctx
        @($targets.Keys) | Should -Be @('speed.cloudflare.com')
    }

    It 'STEAM_CM -> хост CM без порта' {
        $targets = Get-TraceTargets 'STEAM_CM' (Set-Failed (New-HealthyChecks) 'STEAM_CM' 'reset') $script:Ctx
        @($targets.Keys) | Should -Be @('cmp1-sto1.steamserver.net')
    }

    It 'не больше TracesPerFlag целей на флаг' {
        $checks = Set-Failed (Set-Failed (New-HealthyChecks) 'STEAM_HTTP') 'STEAM_CM'
        $checks += New-TestCheck 'STEAM_HTTP' 'https://steamcommunity.com/' $false
        @((Get-TraceTargets 'STEAM_ALL' $checks $script:Ctx).Keys) | Should -HaveCount $Cfg.TracesPerFlag
    }

    It 'LAN_ROUTER -> шлюз, PROVIDER -> 77.88.8.8' {
        @((Get-TraceTargets 'LAN_ROUTER' @() $script:Ctx).Keys) | Should -Be @('192.168.1.254')
        @((Get-TraceTargets 'PROVIDER_EDGE' @() $script:Ctx).Keys) | Should -Be @('77.88.8.8')
    }
}

Describe 'Get-Incidents' {
    BeforeAll {
        function New-TestRow([string]$Time, [string]$Verdict) {
            [pscustomobject]@{ Ts = [datetime]::ParseExact($Time, 'HH:mm:ss', $null); Verdict = $Verdict; Fails = '' }
        }
    }

    It 'инцидент, прерванный дырой в данных, получает конец (не отрицательную длительность)' {
        $rows = @(
            New-TestRow '10:00:00' 'OK'
            New-TestRow '10:00:15' 'STEAM_CM'
            New-TestRow '10:00:30' 'STEAM_CM'
            New-TestRow '10:30:00' 'OK'
        )
        $incidents = Get-Incidents $rows 60
        $incidents | Should -HaveCount 2
        $incidents[0].Verdict | Should -Be 'STEAM_CM'
        $incidents[0].End | Should -Be $rows[2].Ts
        $incidents[0].Cycles | Should -Be 2
        $incidents[1].Verdict | Should -Be 'NO_DATA'
        foreach ($incident in $incidents) { ($incident.End - $incident.Start).TotalSeconds | Should -BeGreaterOrEqual 0 }
    }

    It 'смена вердикта закрывает предыдущий инцидент' {
        $rows = @(
            New-TestRow '10:00:00' 'CF_THROTTLE'
            New-TestRow '10:00:15' 'CF_THROTTLE+STEAM_CM'
            New-TestRow '10:00:30' 'OK'
        )
        $incidents = Get-Incidents $rows 60
        $incidents.Verdict | Should -Be @('CF_THROTTLE', 'CF_THROTTLE+STEAM_CM')
        $incidents[0].End | Should -Be $rows[1].Ts
        $incidents[1].End | Should -Be $rows[2].Ts
    }

    It 'незакрытый инцидент в конце заканчивается последним циклом' {
        $rows = @(New-TestRow '10:00:00' 'LOSS'; New-TestRow '10:00:15' 'LOSS')
        $incidents = Get-Incidents $rows 60
        $incidents | Should -HaveCount 1
        $incidents[0].End | Should -Be $rows[1].Ts
    }
}

Describe 'Test-RouteChanged' {
    It 'тот же адаптер и шлюз -> false' {
        $ctx = [pscustomobject]@{ IfIndex = 20; Gateway = '192.168.1.254' }
        Test-RouteChanged $ctx ([pscustomobject]@{ IfIndex = 20; Gateway = '192.168.1.254' }) | Should -BeFalse
    }

    It 'другой адаптер -> true' {
        $ctx = [pscustomobject]@{ IfIndex = 20; Gateway = '192.168.1.254' }
        Test-RouteChanged $ctx ([pscustomobject]@{ IfIndex = 7; Gateway = '192.168.1.254' }) | Should -BeTrue
    }

    It 'маршрута нет -> false (это LINK_DOWN, а не смена маршрута)' {
        Test-RouteChanged ([pscustomobject]@{ IfIndex = 20; Gateway = 'x' }) $null | Should -BeFalse
    }
}

Describe 'Save-CycleRow' {
    It 'при смене набора колонок откладывает старый файл, а не падает' {
        $csv = Join-Path $script:TestOut 'cycles_20261126.csv'
        Set-Content $csv '"Time","Verdict"' -Encoding utf8
        $row = [pscustomobject]@{ Time = '2026-11-26 12:00:00'; Verdict = 'OK'; IPV6 = '-' }
        Save-CycleRow $row
        (Get-Content $csv -TotalCount 1) | Should -Be '"Time","Verdict","IPV6"'
        @(Get-ChildItem $script:TestOut -Filter 'cycles_20261126_old_*.csv') | Should -HaveCount 1
    }

    It 'CSV открыт в Excel (запись запрещена): мониторинг не падает, строки дописываются, когда файл освободится' {
        Mock Write-NetEvent { }
        $csv = Join-Path $script:TestOut 'cycles_20261127.csv'
        $make = { param($sec) [pscustomobject]@{ Time = '2026-11-27 12:00:{0:00}' -f $sec; Verdict = 'OK'; IPV6 = '-' } }
        Save-CycleRow (& $make 0)
        $lock = [IO.File]::Open($csv, 'Open', 'ReadWrite', 'None')
        try {
            { Save-CycleRow (& $make 15) } | Should -Not -Throw
            { Save-CycleRow (& $make 30) } | Should -Not -Throw
        } finally { $lock.Dispose() }
        Save-CycleRow (& $make 45)
        @(Import-Csv $csv).Time | Should -Be @('2026-11-27 12:00:00', '2026-11-27 12:00:15', '2026-11-27 12:00:30', '2026-11-27 12:00:45')
        $PendingCycleRows.Count | Should -Be 0
    }
}
