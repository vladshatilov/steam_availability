#Requires -Version 7.4
<#
.SYNOPSIS
    netmon: показывает, кто именно сломался: сетевая карта/роутер, провайдер, зарубежный канал/РКН,
    Cloudflare (замедление ТСПУ), Steam (web или CM-серверы подключения).
    Подробности в README.md рядом со скриптом.

.EXAMPLE
    pwsh -File netmon.ps1                          # интерактивное меню (по умолчанию)
    pwsh -File netmon.ps1 -Mode Check              # быстрая проверка: 3 цикла + итог "что работает, что нет"
    pwsh -File netmon.ps1 -Mode Snapshot [-Deep]   # сохранить маршруты/конфиг сети (+ pathping)
    pwsh -File netmon.ps1 -Mode Monitor [-DurationMin 60]
    pwsh -File netmon.ps1 -Mode Report -Hours 24 [-Out report.txt]
    pwsh -File netmon.ps1 -Mode Diff
    pwsh -File netmon.ps1 -Mode Html -Days 30      # HTML-отчёт: лента времени, графики, когда чаще ломается
    pwsh -File netmon.ps1 -Mode HtmlDay [-Date 2026-12-01]   # подробный HTML-отчёт за день (по умолчанию сегодня)
    pwsh -File netmon.ps1 -Mode Tray               # мониторинг в трее, без окна
    pwsh -File netmon.ps1 -Mode AutostartOn        # запускать мониторинг в трее при входе в Windows (AutostartOff - выключить)
#>
[CmdletBinding()]
param(
    [ValidateSet('Menu', 'Check', 'Monitor', 'Tray', 'Snapshot', 'Report', 'Html', 'HtmlDay', 'Diff', 'AutostartOn', 'AutostartOff', 'Cleanup')]
    [string]$Mode = 'Menu',
    [string]$OutDir = (Join-Path $PSScriptRoot 'data'),
    [ValidateRange(5, 3600)]
    [int]$IntervalSec = 15,
    [int]$CfBigEvery = -1,            # качать 256 КБ с Cloudflare раз в N циклов; -1 = из $Cfg
    [int]$DurationMin = 0,
    [int]$Hours = 0,                  # для Report: за сколько последних часов (0 = 7 дней или -Since)
    [datetime]$Since = (Get-Date).AddDays(-7),
    [string]$Out = '',                # для Report: сохранить отчёт в файл
    [ValidateRange(1, 3650)]
    [int]$Days = 30,                  # для Html: за сколько последних дней
    [datetime]$Date = (Get-Date).Date,  # для HtmlDay: за какой день подробный отчёт (пока есть сырые cycles_*.csv)
    [switch]$Tray,                    # для Monitor: работать в трее со скрытым окном (так запускает -Mode Tray и автозапуск)
    [int]$RetentionDays = -1,         # хранить данные N дней; -1 = из $Cfg, 0 = не чистить
    [switch]$Deep,
    [switch]$NoNotify,                # не показывать уведомления Windows при сбоях
    [switch]$NoPause                  # не ждать Enter в конце (для запуска из планировщика)
)

$ErrorActionPreference = 'Stop'

# ----------------------------------------------------------------------------------------------------------------
# Настройки
# ----------------------------------------------------------------------------------------------------------------
$Cfg = @{
    RuPing          = @('77.88.8.8', '77.88.8.1')                     # Яндекс DNS: точно внутри РФ
    IntlPing        = @('1.1.1.1', '8.8.8.8', '9.9.9.9')              # Cloudflare, Google, Quad9
    Ipv6Ping        = @('2001:4860:4860::8888', '2606:4700:4700::1111')   # проверяется, только если есть глобальный IPv6
    DnsNames        = @('ya.ru', 'store.steampowered.com', 'api.steampowered.com', 'steamcommunity.com')
    RuHttp          = @('https://ya.ru/', 'https://vk.com/')
    IntlHttp        = @('https://www.google.com/generate_204', 'https://github.com/')
    CfHttp          = @('https://www.cloudflare.com/cdn-cgi/trace', 'https://1.1.1.1/cdn-cgi/trace')
    CfBig           = 'https://speed.cloudflare.com/__down?bytes=262144'   # 256 КБ; ТСПУ режет CF после ~16 КБ
    CfBigTimeoutMs  = 6000
    CfBigEvery      = 10        # качать 256 КБ раз в N циклов (1 = каждый цикл). При 15 с: 1 -> ~1.5 ГБ/сутки, 10 -> ~150 МБ/сутки.
                                # Пока Cloudflare в состоянии CF_* (сбой), качается каждый цикл, чтобы точно поймать конец сбоя
    SteamHttp       = @(
        'https://store.steampowered.com/',
        'https://api.steampowered.com/ISteamWebAPIUtil/GetServerInfo/v1/',
        'https://steamcommunity.com/'
    )
    # Steam иногда отдаёт CM в Далласе/Гонконге; клиент из РФ к ним не ходит. Берём только эти дата-центры (префикс поля dc)
    SteamCmDcs      = @('sto', 'fra', 'ams', 'waw', 'hel', 'vie', 'lhr', 'par', 'mad')
    SteamCmFallback = @('cmp1-fra1.steamserver.net:27018', 'cmp1-fra2.steamserver.net:27020', 'cmp2-sto1.steamserver.net:27022')
    # Дополнительные сервисы, как IPv6: проверяются каждый цикл, но в вердикт, LOSS, значок трея и уведомления
    # не входят - их сбой не считается проблемой сети. Включить / выключить - Enabled. Http - адреса, которые
    # должны ответить (любым HTTP-кодом), Tcp - хост:порт, к которым должно открыться TCP-соединение.
    # Ключ - имя колонки в CSV: только латиница A-Z, цифры и _. Свой сервис добавляется так же
    SideServices    = [ordered]@{
        APPLE_MUSIC = @{
            Name = 'Apple Music'; Enabled = $true
            Http = @(
                'https://music.apple.com/',               # веб-плеер и страницы
                'https://amp-api.music.apple.com/',       # API каталога и медиатеки (им пользуется приложение)
                'https://play.itunes.apple.com/',         # выдача прав на воспроизведение
                'https://aod-ssl.itunes.apple.com/'       # CDN, с которого идёт сам звук
            )
        }
        YOUTUBE     = @{
            Name = 'YouTube'; Enabled = $false
            Http = @(
                'https://www.youtube.com/generate_204',   # сайт и приложение
                'https://i.ytimg.com/generate_204',       # превью и картинки
                'https://redirector.googlevideo.com/report_mapping'   # CDN видео
            )
        }
        DISCORD     = @{
            Name = 'Discord'; Enabled = $false
            Http = @(
                'https://discord.com/api/v9/gateway',     # API
                'https://gateway.discord.gg/',            # сервер чата и голосовых (websocket)
                'https://cdn.discordapp.com/'             # картинки и файлы
            )
        }
        TELEGRAM    = @{
            Name = 'Telegram'; Enabled = $false
            Http = @('https://web.telegram.org/', 'https://api.telegram.org/')
            Tcp  = @('149.154.167.51:443', '149.154.175.53:443')   # серверы приложения (DC2, DC1)
        }
    }
    IspHop          = ''        # IP первого хопа провайдера; пусто = определить автоматически через tracert
    PublicIpEvery   = 20        # проверять внешний IP каждые N циклов (и после восстановления от серьёзного сбоя)
    TraceCooldownS  = 300       # не чаще одного tracert на цель за N секунд
    TracesPerFlag   = 2         # сколько целей трассировать на один флаг вердикта
    LossMinFails    = 2         # LOSS: столько разных проверок не прошло в одном цикле, или одна и та же два цикла подряд
    ReprobeEvery    = 40        # раз в N циклов заново проверять, не начали ли роутер/хоп провайдера отвечать на ping
    Notify          = $true     # уведомления Windows о сбое и восстановлении
    NotifyHardAfter = 2         # серьёзный сбой (провайдер, роутер, DNS, зарубеж): уведомить после N циклов подряд
    NotifySoftAfter = 4         # Cloudflare / Steam: после N циклов подряд (~1 мин)
    NotifyResumeGrace = 4       # после выхода из сна N циклов не уведомлять: сеть поднимается не сразу
    ReportMinLoss   = 2         # в отчёте не показывать инциденты LOSS короче N циклов
    RetentionDays   = 10        # удалять CSV, трассировки, снапшоты, отчёты и строки events.log старше N дней (0 = не удалять)
    KeepSnapshots   = 3         # сколько последних снапшотов хранить всегда, независимо от возраста
}

$ScriptPath = $PSCommandPath
$StartupLink = Join-Path ([Environment]::GetFolderPath('Startup')) 'netmon-monitor.lnk'
$Retention = if ($RetentionDays -ge 0) { $RetentionDays } else { $Cfg.RetentionDays }
$CfBigStep = [Math]::Max(1, $(if ($CfBigEvery -gt 0) { $CfBigEvery } else { $Cfg.CfBigEvery }))

$VerdictHelp = [ordered]@{
    'OK'                = 'всё работает'
    'LINK_DOWN'         = 'пропал линк на сетевой карте / нет маршрута по умолчанию: кабель, порт роутера, драйвер, перезагрузка роутера'
    'LAN_ROUTER'        = 'линк есть, но роутер не отвечает на ping: роутер завис/перегружен'
    'PROVIDER_EDGE'     = 'роутер жив, но не отвечает даже первый хоп провайдера: участок до провайдера (WAN/PPPoE роутера, линия, оборудование провайдера). Смотрите лог роутера'
    'PROVIDER_UPSTREAM' = 'роутер и первый хоп провайдера живы, но ни РФ, ни зарубеж не доступны: сессия цела, ломается сеть провайдера дальше'
    'PROVIDER'          = 'роутер жив, ни РФ, ни зарубеж не доступны (первый хоп провайдера не пингуется, уточнить нельзя)'
    'DNS'               = 'IP-адреса пингуются, но DNS не резолвит: DNS провайдера/роутера'
    'INTL_DOWN'         = 'РФ работает, зарубеж нет: внешний канал провайдера или ограничения ТСПУ/РКН'
    'CF_DOWN'           = 'зарубеж работает, Cloudflare нет'
    'CF_THROTTLE'       = 'Cloudflare отвечает, но 256 КБ не качаются за 6 с (зависание после части данных): типичное замедление ТСПУ'
    'STEAM_ALL'         = 'зарубеж работает, а Steam целиком (web + CM) нет: Steam лежит или блокировка'
    'STEAM_CM'          = 'CM-серверы Steam недоступны по TCP: клиент Steam уходит в "нет соединения", магазин может работать'
    'STEAM_WEB'         = 'store/community/api не открываются, CM-серверы доступны'
    'LOSS'             = 'не прошло несколько проверок или одна и та же два цикла подряд (потери/таймауты)'
    'NO_DATA'           = 'монитор не работал (сон ПК, закрыт скрипт)'
}

$CatNames = [ordered]@{
    GW         = 'Роутер (шлюз)'
    ISP        = 'Первый хоп провайдера'
    DNS        = 'DNS'
    RU_PING    = 'РФ: ping (Яндекс)'
    RU_HTTP    = 'РФ: сайты (ya.ru, vk.com)'
    INTL_PING  = 'Зарубеж: ping (1.1.1.1, 8.8.8.8, 9.9.9.9)'
    INTL_HTTP  = 'Зарубеж: сайты (google, github)'
    CF_HTTP    = 'Cloudflare'
    CF_BIG     = 'Cloudflare 256 КБ (замедление ТСПУ)'
    STEAM_HTTP = 'Steam: магазин / community / API'
    STEAM_CM   = 'Steam: серверы подключения клиента (CM)'
    IPV6       = 'IPv6 (доп., на вердикт не влияет)'
}

# Дополнительные сервисы ($Cfg.SideServices): имена всех (в данных прошлых дней могут быть и выключенные сейчас)
# и список включённых - их проверяет мониторинг и пишет колонками в CSV
$ServiceNames = [ordered]@{}
$EnabledServices = @()
foreach ($key in $Cfg.SideServices.Keys) {
    $svc = $Cfg.SideServices[$key]
    if ($key -cnotmatch '^[A-Z][A-Z0-9_]*$' -or $key -in $CatNames.Keys) {
        Write-Host "SideServices: ключ '$key' пропущен - нужны латиница A-Z, цифры и _, и не имя основной проверки" -ForegroundColor Yellow
        continue
    }
    $ServiceNames[$key] = if ($svc.Name) { "$($svc.Name)" } else { $key }
    $CatNames[$key] = '{0} (доп., на вердикт не влияет)' -f $ServiceNames[$key]
    if ($svc.Enabled -and @(@($svc.Http) + @($svc.Tcp) | Where-Object { $_ }).Count) { $EnabledServices += $key }
}

# Дополнительные проверки: в вердикт и LOSS не входят, уведомлений не вызывают, в отчётах - отдельные разделы
$SideCats = @('IPV6') + @($ServiceNames.Keys)
# все колонки категорий в cycles_*.csv, в порядке колонок
$RowCats = @('GW', 'ISP', 'DNS', 'RU_PING', 'INTL_PING', 'RU_HTTP', 'INTL_HTTP', 'CF_HTTP', 'CF_BIG', 'STEAM_HTTP', 'STEAM_CM', 'IPV6') + $EnabledServices

# IPv6 - дополнительная проверка: в вердикт не входит, уведомлений не вызывает, в отчёте отдельный раздел
$Ipv6Help = [ordered]@{
    'OK'      = 'IPv6 работает'
    'NO_ADDR' = 'нет глобального IPv6-адреса: Windows всё отправляет по IPv4, на работу не влияет'
    'DOWN'    = 'IPv6-адрес есть, но IPv6 не работает: программы без быстрого отката на IPv4 могут подвисать на сайтах с IPv6 (ya.ru, google, youtube, cloudflare). Браузеры и Steam почти не страдают'
    'PARTIAL' = 'часть IPv6-проверок не прошла'
}

# Пояснения к состояниям доп. сервисов; для сервисов без своих текстов - общие (Get-ServiceHelp)
$ServiceHelpText = @{
    APPLE_MUSIC = [ordered]@{
        'OK'      = 'Apple Music доступен'
        'DOWN'    = 'не отвечает ни один адрес Apple Music: музыка не играет, каталог и медиатека не грузятся'
        'PARTIAL' = 'часть адресов Apple Music не отвечает: может не грузиться каталог или обрываться воспроизведение (что именно - по адресу в строке ошибок)'
    }
}

function Get-ServiceHelp([string]$Key) {
    if ($ServiceHelpText[$Key]) { return $ServiceHelpText[$Key] }
    $name = if ($ServiceNames[$Key]) { $ServiceNames[$Key] } else { $Key }
    return [ordered]@{
        'OK'      = "$name доступен"
        'DOWN'    = "не отвечает ни один адрес $name"
        'PARTIAL' = "часть адресов $name не отвечает (какие - в строке ошибок)"
    }
}

$HardVerdicts = @('LINK_DOWN', 'LAN_ROUTER', 'PROVIDER_EDGE', 'PROVIDER_UPSTREAM', 'PROVIDER', 'DNS', 'INTL_DOWN')

# Какие категории проверок объясняет каждый флаг вердикта (для трассировок и LOSS)
$FlagCats = @{
    CF_DOWN     = @('CF_HTTP', 'CF_BIG')
    CF_THROTTLE = @('CF_BIG')
    STEAM_ALL   = @('STEAM_HTTP', 'STEAM_CM')
    STEAM_CM    = @('STEAM_CM')
    STEAM_WEB   = @('STEAM_HTTP')
}

$SocketErrorCodes = @{
    ConnectionReset    = 'reset'
    ConnectionAborted  = 'reset'
    TimedOut           = 'timeout'
    ConnectionRefused  = 'refused'
    HostNotFound       = 'dns'
    NoData             = 'dns'
    TryAgain           = 'dns'
    NetworkUnreachable = 'unreachable'
    HostUnreachable    = 'unreachable'
    NetworkDown        = 'unreachable'
}

$HttpRequestErrors = @{
    NameResolutionError   = 'dns'
    SecureConnectionError = 'tls'
    ResponseEnded         = 'eof'
    ProxyTunnelError      = 'proxy'
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$EventsFile = Join-Path $OutDir 'events.log'
$TracesDir = Join-Path $OutDir 'traces'
$ReportsDir = Join-Path $OutDir 'reports'
$HistoryDir = Join-Path $OutDir 'history'          # сводки по дням/часам и инциденты: не чистятся, хранятся бессрочно
$ReportTemplate = Join-Path $PSScriptRoot 'report_template.html'
$TrayStopRequested = $false       # "Выход" в меню трея
$TrayPaused = $false              # "Приостановить мониторинг" в меню трея

# HTTP-проверки ходят только по IPv4. IPv6 у многих провайдеров/роутеров работает урывками: адрес есть, а трафик
# не идёт. .NET в таком случае сначала ждёт IPv6 и ловит таймаут на сайтах с IPv6 (ya.ru, google, cloudflare),
# и сбой IPv6 выглядел бы как сбой РФ/зарубежа/Cloudflare. IPv6 проверяется отдельно (ping, категория IPV6)
if (-not ('NetmonHttp' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
public static class NetmonHttp {
    public static SocketsHttpHandler CreateIpv4Handler() {
        var handler = new SocketsHttpHandler { UseProxy = false, AllowAutoRedirect = false };
        handler.ConnectCallback = async (context, token) => {
            var addresses = await Dns.GetHostAddressesAsync(context.DnsEndPoint.Host, AddressFamily.InterNetwork, token).ConfigureAwait(false);
            if (addresses.Length == 0) { throw new SocketException((int)SocketError.HostNotFound); }
            var socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp) { NoDelay = true };
            try {
                await socket.ConnectAsync(addresses, context.DnsEndPoint.Port, token).ConfigureAwait(false);
                return new NetworkStream(socket, true);
            } catch {
                socket.Dispose();
                throw;
            }
        };
        return handler;
    }
}
'@
}

# HttpClient без прокси (проверяем реальный путь) и без keep-alive (каждый раз новый TCP+TLS, чтобы DPI был виден)
$Handler = [NetmonHttp]::CreateIpv4Handler()
$Http = [System.Net.Http.HttpClient]::new($Handler)
$Http.Timeout = [TimeSpan]::FromSeconds(8)
$Http.DefaultRequestHeaders.ConnectionClose = $true
$Http.DefaultRequestHeaders.UserAgent.ParseAdd('Mozilla/5.0 (Windows NT 10.0; Win64; x64) netmon/1.1')
$Http.DefaultRequestHeaders.CacheControl = [System.Net.Http.Headers.CacheControlHeaderValue]::new()
$Http.DefaultRequestHeaders.CacheControl.NoCache = $true

# Загрузка с подсчётом полученных байт: при замедлении ТСПУ видно, на каком объёме соединение "замёрзло"
if (-not ('NetmonDownload' -as [type])) {
    Add-Type -TypeDefinition @'
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
public static class NetmonDownload {
    public static async Task<long> Run(HttpClient client, string url, long[] progress, CancellationToken token) {
        using var resp = await client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
        resp.EnsureSuccessStatusCode();
        using var stream = await resp.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
        var buffer = new byte[16384];
        int read;
        while ((read = await stream.ReadAsync(buffer, 0, buffer.Length, token).ConfigureAwait(false)) > 0) {
            Interlocked.Add(ref progress[0], read);
        }
        return Interlocked.Read(ref progress[0]);
    }
}
'@
}

# Запуск консольной утилиты с сохранением вывода в UTF-8 файл.
# Утилиты Windows пишут кто в UTF-8, кто в OEM (cp866), кто в ANSI (cp1251) - берём сырые байты и определяем сами.
# Это scriptblock, а не функция, чтобы его можно было отдать в ThreadJob.
$SaveNativeOutput = {
    param([string]$FilePath, [string]$Exe, [string[]]$ArgList)
    $psi = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($arg in $ArgList) { $psi.ArgumentList.Add($arg) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::Latin1      # Latin1 = байты 1:1
    $psi.StandardErrorEncoding = [Text.Encoding]::Latin1
    $proc = [Diagnostics.Process]::Start($psi)
    $errTask = $proc.StandardError.ReadToEndAsync()
    $raw = $proc.StandardOutput.ReadToEnd() + $errTask.GetAwaiter().GetResult()
    $proc.WaitForExit()
    $bytes = [Text.Encoding]::Latin1.GetBytes($raw)
    try {
        $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    } catch {
        $best = ''
        $bestScore = -1
        foreach ($cp in 866, 1251) {
            $candidate = [Text.Encoding]::GetEncoding($cp).GetString($bytes)
            $score = [regex]::Matches($candidate, '[А-Яа-яЁё]').Count
            if ($score -gt $bestScore) { $best = $candidate; $bestScore = $score }
        }
        $text = $best
    }
    [IO.File]::WriteAllText($FilePath, $text, [Text.UTF8Encoding]::new($true))
}

# ----------------------------------------------------------------------------------------------------------------
# Утилиты
# ----------------------------------------------------------------------------------------------------------------
function Write-NetEvent([string]$Text, [string]$Color = 'Cyan', [string]$Time = '') {
    # $Time: время цикла из строки CSV, чтобы события совпадали со строками cycles_*.csv
    $stamp = if ($Time) { $Time } else { '{0:yyyy-MM-dd HH:mm:ss}' -f (Get-Date) }
    $line = '{0} {1}' -f $stamp, $Text
    # файл может быть занят (антивирус, ручная очистка из меню во время мониторинга): пара попыток,
    # а если не вышло - мониторинг не роняем, строка остаётся только на экране
    foreach ($attempt in 1..3) {
        try {
            [IO.File]::AppendAllText($EventsFile, $line + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
            break
        } catch {
            if ($attempt -lt 3) { Start-Sleep -Milliseconds 200 }
            else { Write-Host "  (не удалось записать в events.log: $($_.Exception.Message))" -ForegroundColor DarkGray }
        }
    }
    Write-Host "  >> $line" -ForegroundColor $Color
}

function Get-ShortError([Exception]$Ex) {
    # Классификация по типам и кодам ошибок, а не по тексту: на русской Windows тексты локализованы
    $chain = [System.Collections.Generic.List[Exception]]::new()
    for ($cur = $Ex; $cur; $cur = $cur.InnerException) { $chain.Add($cur) }

    $inTls = [bool]($chain | Where-Object {
        $_ -is [System.Security.Authentication.AuthenticationException] -or
        ($_ -is [System.Net.Http.HttpRequestException] -and "$($_.HttpRequestError)" -eq 'SecureConnectionError')
    })
    foreach ($item in $chain) {
        if ($item -is [System.Net.Sockets.SocketException] -and ($code = $SocketErrorCodes["$($item.SocketErrorCode)"])) {
            if ($code -eq 'reset' -and $inTls) { return 'tls_reset' }     # обрыв во время TLS-рукопожатия: типичный DPI по SNI
            return $code
        }
    }
    foreach ($item in $chain) {
        if ($item -is [System.OperationCanceledException] -or $item -is [System.TimeoutException]) { return 'timeout' }
    }
    foreach ($item in $chain) {
        if ($item -is [System.Net.Http.HttpRequestException] -and ($code = $HttpRequestErrors["$($item.HttpRequestError)"])) { return $code }
    }
    if ($inTls) { return 'tls' }

    # запасной вариант для английских текстов (PingException и прочее без кодов)
    $text = ($chain | ForEach-Object { "$($_.GetType().Name): $($_.Message)" }) -join ' | '
    switch -Regex ($text) {
        'timed? ?out|Timeout' { return 'timeout' }
        'forcibly closed|reset by peer|10054' { return 'reset' }
        'refused|10061' { return 'refused' }
        'No such host|11001|nodename' { return 'dns' }
        'unreachable|10051|10065' { return 'unreachable' }
        'unexpected EOF|0 bytes from the transport' { return 'eof' }
    }
    $last = $chain[$chain.Count - 1]
    $msg = ('{0}: {1}' -f $last.GetType().Name, $last.Message) -replace '\s+', ' '
    if ($msg.Length -gt 80) { $msg = $msg.Substring(0, 80) }
    return $msg
}

function Test-PrivateIp([string]$Ip) {
    return $Ip -match '^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.|127\.)'
}

function Get-ActiveRoute {
    $best = $null
    $bestMetric = [int]::MaxValue
    foreach ($route in @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
        $ifMetric = (Get-NetIPInterface -InterfaceIndex $route.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).InterfaceMetric
        if (($route.RouteMetric + $ifMetric) -lt $bestMetric) { $best = $route; $bestMetric = $route.RouteMetric + $ifMetric }
    }
    if (-not $best) { return $null }
    $adapter = Get-NetAdapter -InterfaceIndex $best.ifIndex -ErrorAction SilentlyContinue
    $dns = (Get-DnsClientServerAddress -InterfaceIndex $best.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses |
        Select-Object -First 1
    return [pscustomobject]@{
        IfIndex     = $best.ifIndex
        Alias       = $best.InterfaceAlias
        Description = $adapter.InterfaceDescription
        Gateway     = $best.NextHop
        Dns         = $dns
    }
}

function Test-RouteChanged($Ctx, $Route) {
    return [bool]($Route -and ($Route.IfIndex -ne $Ctx.IfIndex -or "$($Route.Gateway)" -ne "$($Ctx.Gateway)"))
}

function Test-Ipv6Available {
    # маршрут ::/0 бывает и без глобального адреса (как сейчас у многих провайдеров) - тогда IPv6 не проверяем
    $routes = @(Get-NetRoute -DestinationPrefix '::/0' -AddressFamily IPv6 -ErrorAction SilentlyContinue | Where-Object NextHop -NE '::')
    foreach ($route in $routes) {
        $global = Get-NetIPAddress -InterfaceIndex $route.ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -match '^[23][0-9a-f]{3}:' -and $_.AddressState -eq 'Preferred' }
        if ($global) { return $true }
    }
    return $false
}

function ConvertFrom-Tracert([string[]]$Lines) {
    $hops = foreach ($line in $Lines) {
        if ($line -match '^\s*(\d+)\s+\S') {
            $hopNo = [int]$Matches[1]
            $ipMatch = [regex]::Match($line, '(\d{1,3}(?:\.\d{1,3}){3})\]?\s*$')
            [pscustomobject]@{ Hop = $hopNo; Ip = $(if ($ipMatch.Success) { $ipMatch.Groups[1].Value } else { '*' }) }
        }
    }
    return , @($hops)
}

function Find-IspHop([string[]]$TraceLines, [string]$Gateway) {
    if ($Cfg.IspHop) { return $Cfg.IspHop }
    $hops = ConvertFrom-Tracert $TraceLines
    return ($hops | Where-Object { $_.Ip -ne '*' -and $_.Ip -ne $Gateway -and -not (Test-PrivateIp $_.Ip) } | Select-Object -First 1).Ip
}

function Resolve-IspHop([string]$Gateway) {
    # короткий tracert (6 хопов), чтобы найти первый хоп провайдера за несколько секунд
    if ($Cfg.IspHop) { return $Cfg.IspHop }
    $traceLines = & tracert.exe -d -w 700 -h 6 '77.88.8.8'
    return Find-IspHop $traceLines $Gateway
}

function Test-Pingable([string]$Target) {
    $pinger = [System.Net.NetworkInformation.Ping]::new()
    try {
        foreach ($attempt in 1..3) {
            try { if ($pinger.Send($Target, 1000).Status -eq 'Success') { return $true } } catch { }
        }
        return $false
    } finally {
        $pinger.Dispose()
    }
}

function Get-PublicIp {
    foreach ($url in 'https://api.ipify.org', 'https://www.cloudflare.com/cdn-cgi/trace', 'https://ifconfig.me/ip') {
        $cts = [Threading.CancellationTokenSource]::new(5000)
        try {
            $text = $Http.GetStringAsync($url, $cts.Token).GetAwaiter().GetResult()
            if ($text -match '(?m)^(?:ip=)?(\d{1,3}(?:\.\d{1,3}){3})\s*$') { return $Matches[1] }
        } catch { } finally { $cts.Dispose() }
    }
    return ''
}

function Select-SteamCmEndpoints($ServerList, [string[]]$DcPrefixes) {
    # до 3 websockets-CM из разных ближних дата-центров + до 2 netfilter (UDP/TCP 27017+)
    $near = @($ServerList | Where-Object { $_.endpoint -and $_.dc -and (($_.dc -replace '\d+$', '') -in $DcPrefixes) })
    $ws = @($near | Where-Object type -EQ 'websockets' | Group-Object dc | ForEach-Object { $_.Group[0] } | Select-Object -First 3)
    $nf = @($near | Where-Object type -EQ 'netfilter' | Select-Object -First 2)
    return @(@($ws) + @($nf) | ForEach-Object { [pscustomobject]@{ endpoint = $_.endpoint; dc = $_.dc; type = $_.type } })
}

function Get-SteamCmEndpoints {
    $cache = Join-Path $OutDir 'steam_cm.json'
    $cts = [Threading.CancellationTokenSource]::new(8000)
    try {
        $raw = $Http.GetStringAsync('https://api.steampowered.com/ISteamDirectory/GetCMListForConnect/v1/?cellid=0', $cts.Token).GetAwaiter().GetResult()
        $list = @(($raw | ConvertFrom-Json).response.serverlist)
        $selected = @(Select-SteamCmEndpoints $list $Cfg.SteamCmDcs)
        if ($selected.Count) {
            ConvertTo-Json -InputObject $selected | Set-Content -Path $cache -Encoding utf8
            return @($selected.endpoint)
        }
        $dcs = ($list.dc | Select-Object -Unique) -join ','
        Write-Host "  Steam отдал CM только в дальних дата-центрах ($dcs), беру кэш/fallback" -ForegroundColor Yellow
    } catch {
        Write-Host "  Не удалось получить список CM Steam ($(Get-ShortError $_.Exception)), беру кэш/fallback" -ForegroundColor Yellow
    } finally {
        $cts.Dispose()
    }
    if (Test-Path $cache) {
        # старый формат кэша (просто строки без dc) отбрасывается фильтром
        $cached = @(Select-SteamCmEndpoints @(Get-Content $cache -Raw | ConvertFrom-Json) $Cfg.SteamCmDcs)
        if ($cached.Count) { return @($cached.endpoint) }
    }
    return $Cfg.SteamCmFallback
}

function Get-CheckHost($Check) {
    return $Check.Target -replace '^https?://', '' -replace '/.*$', '' -replace ':\d+$', ''
}

function Start-Trace([string]$Target, [string]$Reason) {
    New-Item -ItemType Directory -Force -Path $TracesDir | Out-Null
    $safe = $Target -replace '[^\w\.-]', '_'
    $file = Join-Path $TracesDir ('{0:yyyyMMdd_HHmmss}_{1}_{2}.txt' -f (Get-Date), $Reason, $safe)
    $job = Start-ThreadJob -ScriptBlock $SaveNativeOutput -ArgumentList $file, 'tracert.exe', @('-d', '-w', '800', '-h', '25', $Target)
    return [pscustomobject]@{ File = $file; Job = $job }
}

function Read-Number([string]$Prompt, [int]$Default) {
    $answer = Read-Host "$Prompt [$Default]"
    $number = 0
    if ([int]::TryParse($answer, [ref]$number) -and $number -gt 0) { return $number }
    return $Default
}

function Read-Day {
    # дата для подробного отчёта: пусто = сегодня, число N = N дней назад, или ГГГГ-ММ-ДД / ДД.ММ.ГГГГ
    $answer = (Read-Host 'За какой день: Enter - сегодня, 1 - вчера, N - N дней назад или дата ГГГГ-ММ-ДД').Trim()
    $parsed = [datetime]::MinValue
    $back = 0
    if (-not $answer) { return (Get-Date).Date }
    if ([int]::TryParse($answer, [ref]$back) -and $back -ge 0) { return (Get-Date).Date.AddDays(-$back) }
    if ([datetime]::TryParseExact($answer, [string[]]@('yyyy-MM-dd', 'dd.MM.yyyy'), $null, 'None', [ref]$parsed)) { return $parsed.Date }
    throw "Не понял дату: $answer"
}

function Test-OwnConsole {
    # true, если окно консоли создано именно для этого процесса (запуск через Win+R, ярлык, автозагрузку)
    # и закроется сразу после выхода. Из открытого терминала или .bat к консоли подключено >= 2 процессов.
    try {
        if (-not ('NetmonConsole' -as [type])) {
            Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class NetmonConsole {
    [DllImport("kernel32.dll")]
    public static extern uint GetConsoleProcessList(uint[] processList, uint processCount);
}
'@
        }
        $buffer = [uint32[]]::new(16)
        return [NetmonConsole]::GetConsoleProcessList($buffer, 16) -le 1
    } catch {
        return $false
    }
}

function Get-DataStamp($Item) {
    # Время файла или папки данных по имени (cycles_ГГГГММДД - конец того дня, остальные - ГГГГММДД_ЧЧММСС в имени),
    # а не по LastWriteTime: оно меняется при копировании папки или сохранении CSV из Excel
    $stamp = [datetime]::MinValue
    if ($Item.Name -match '^cycles_(\d{8})' -and [datetime]::TryParseExact($Matches[1], 'yyyyMMdd', $null, 'None', [ref]$stamp)) { return $stamp.AddDays(1) }
    if ($Item.Name -match '(\d{8}_\d{6})' -and [datetime]::TryParseExact($Matches[1], 'yyyyMMdd_HHmmss', $null, 'None', [ref]$stamp)) { return $stamp }
    return $Item.LastWriteTime
}

function Invoke-Cleanup([int]$Days, [switch]$Loud) {
    # сначала сводки в history\ за прошедшие дни: после удаления cycles_*.csv посчитать их будет не из чего
    Update-History
    if ($Days -le 0) { if ($Loud) { Write-Host 'Очистка отключена (RetentionDays = 0)' }; return }
    $border = (Get-Date).AddDays(-$Days)
    $removed = 0
    $oldFiles = @(Get-ChildItem $OutDir -Filter 'cycles_*.csv' -File -ErrorAction SilentlyContinue)
    foreach ($dir in $TracesDir, $ReportsDir) {
        if (Test-Path $dir) { $oldFiles += Get-ChildItem $dir -File }
    }
    foreach ($file in $oldFiles | Where-Object { (Get-DataStamp $_) -lt $border }) {
        try { Remove-Item $file.FullName -Force; $removed++ } catch { Write-Host "  не удалось удалить $($file.Name): $($_.Exception.Message)" -ForegroundColor DarkGray }
    }

    $snapRoot = Join-Path $OutDir 'snapshots'
    if (Test-Path $snapRoot) {
        $oldSnaps = Get-ChildItem $snapRoot -Directory | Sort-Object Name -Descending |
            Select-Object -Skip $Cfg.KeepSnapshots | Where-Object { (Get-DataStamp $_) -lt $border }
        foreach ($snap in $oldSnaps) {
            try { Remove-Item $snap.FullName -Recurse -Force; $removed++ } catch { Write-Host "  не удалось удалить $($snap.Name): $($_.Exception.Message)" -ForegroundColor DarkGray }
        }
    }

    $trimmed = 0
    if (Test-Path $EventsFile) {
        $lines = @(Get-Content $EventsFile)
        $kept = @($lines | Where-Object {
            -not ($_ -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)') -or
            [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $null) -ge $border
        })
        if ($kept.Count -lt $lines.Count) {
            $trimmed = $lines.Count - $kept.Count
            Set-Content -Path $EventsFile -Value $kept -Encoding utf8
        }
    }
    if ($removed -or $trimmed) {
        Write-NetEvent ("CLEANUP старше {0} дн.: удалено файлов/папок {1}, строк events.log {2}" -f $Days, $removed, $trimmed) 'DarkGray'
    } elseif ($Loud) {
        Write-Host "Нечего удалять: всё моложе $Days дн."
    }
}

function Get-AutostartState {
    return Test-Path $StartupLink
}

function Get-TrayLaunch {
    # Мониторинг в трее запускается в классической консоли conhost.exe: в Windows 11 обычный запуск открывает
    # Windows Terminal, окно которого скрипт спрятать не может. Окно conhost скрипт прячет сам (Hide-ConsoleWindow)
    $pwshPath = (Get-Command pwsh -ErrorAction Stop).Source
    return [pscustomobject]@{
        Exe  = Join-Path $env:SystemRoot 'System32\conhost.exe'
        Args = '"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" -Mode Monitor -Tray -NoPause -OutDir "{2}"' -f $pwshPath, $ScriptPath, $OutDir
    }
}

function Start-TrayMonitor {
    $probe = Enter-MonitorLock
    if (-not $probe) {
        Write-Host "Мониторинг для $OutDir уже запущен (в трее или в окне). Второй экземпляр не стартует." -ForegroundColor Yellow
        return
    }
    $probe.ReleaseMutex()
    $probe.Dispose()
    $launch = Get-TrayLaunch
    Start-Process -FilePath $launch.Exe -ArgumentList $launch.Args -WindowStyle Hidden -WorkingDirectory (Split-Path $ScriptPath)
    Write-Host 'Мониторинг запущен в трее (значок netmon возле часов, может быть спрятан под стрелкой ^).' -ForegroundColor Green
    Write-Host 'Правая кнопка по значку - меню: отчёты, папка с данными, окно с логом, остановка. Левая - показать/скрыть окно.'
}

function Get-AutostartArgs {
    # Ярлык запускает pwsh скрыто с -Mode Tray, а скрипт уже сам поднимает скрытую консоль conhost (Start-TrayMonitor).
    # Ярлык прямо на conhost.exe не годится: защита Windows считает такие .lnk подозрительными и сохраняет их пустыми.
    # -OutDir только если папка данных не стандартная: чем короче аргументы ярлыка, тем меньше вопросов у антивируса
    $defaultOut = Join-Path (Split-Path $ScriptPath) 'data'
    $outArg = if ([IO.Path]::GetFullPath($OutDir).TrimEnd('\') -ieq [IO.Path]::GetFullPath($defaultOut).TrimEnd('\')) { '' } else { ' -OutDir "{0}"' -f $OutDir }
    return '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Tray{1}' -f $ScriptPath, $outArg
}

function Set-AutostartLink([string]$Target, [string]$Arguments, [string]$WorkDir, [int]$Style, [string]$Description) {
    # true, если ярлык сохранился и читается обратно таким, каким его записали
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($StartupLink)
    $link.TargetPath = $Target
    $link.Arguments = $Arguments
    $link.WorkingDirectory = $WorkDir
    $link.WindowStyle = $Style
    $link.Description = $Description
    $link.Save()
    $check = $shell.CreateShortcut($StartupLink)
    return $check.TargetPath -ieq $Target -and $check.Arguments -eq $Arguments
}

function Enable-Autostart([switch]$Quiet) {
    $pwshPath = (Get-Command pwsh -ErrorAction Stop).Source
    $saved = Set-AutostartLink $pwshPath (Get-AutostartArgs) (Split-Path $ScriptPath) 7 'netmon: мониторинг сети, Steam и Cloudflare (в трее)'
    if (-not $saved) { throw "Ярлык автозапуска не сохранился как нужно ($StartupLink): похоже, его блокирует антивирус" }
    if ($Quiet) { return }
    Write-Host "Автозапуск включён: $StartupLink" -ForegroundColor Green
    Write-Host 'При входе в Windows мониторинг стартует в трее, без окна. Управление - правой кнопкой по значку netmon.'
}

function Update-AutostartLink {
    # Ярлык автозапуска прошлых версий запускал мониторинг в свёрнутом окне. Переводим его на трей сами,
    # чтобы не нужно было выключать и включать автозапуск. Только ярлык этой же папки данных.
    # Если новый ярлык не сохранился, возвращаем старый: рабочий автозапуск в окне лучше сломанного
    if (-not (Test-Path $StartupLink)) { return }
    try {
        $link = (New-Object -ComObject WScript.Shell).CreateShortcut($StartupLink)
        $oldArgs = "$($link.Arguments)"
        if ($oldArgs -match '-Mode Tray\b' -or $oldArgs.IndexOf($OutDir, [StringComparison]::OrdinalIgnoreCase) -lt 0) { return }
        $old = @{ Target = $link.TargetPath; Args = $oldArgs; WorkDir = $link.WorkingDirectory; Style = $link.WindowStyle; Description = $link.Description }
        try {
            Enable-Autostart -Quiet
            Write-NetEvent 'AUTOSTART ярлык автозапуска переведён на запуск в трее (со следующего входа в Windows)' 'DarkCyan'
        } catch {
            $null = Set-AutostartLink $old.Target $old.Args $old.WorkDir $old.Style $old.Description
            Write-NetEvent "AUTOSTART не удалось перевести ярлык на трей, оставлен прежний: $($_.Exception.Message)" 'Yellow'
        }
    } catch {
        Write-Host "Не удалось обновить ярлык автозапуска: $($_.Exception.Message)" -ForegroundColor DarkGray
    }
}

function Disable-Autostart {
    if (Test-Path $StartupLink) { Remove-Item $StartupLink -Force; Write-Host 'Автозапуск выключен' -ForegroundColor Green }
    else { Write-Host 'Автозапуск и так выключен' }
}

function Wait-OrQuit([int]$Ms, [bool]$CanReadKeys) {
    # true = пользователь нажал Q / Esc / Ctrl+C или "Выход" в меню трея.
    # Пауза / возобновление из трея прерывают ожидание (false), чтобы цикл сразу отреагировал
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $pausedAtStart = $script:TrayPaused
    do {
        Invoke-TrayCommands
        if ($script:TrayStopRequested) { return $true }
        if ($script:TrayPaused -ne $pausedAtStart) { return $false }
        if ($CanReadKeys) {
            while ([Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                $isCtrlC = $key.Key -eq 'C' -and ($key.Modifiers -band [ConsoleModifiers]::Control)
                if ($key.Key -in 'Q', 'Escape' -or $isCtrlC) { return $true }
            }
        }
        if ($sw.ElapsedMilliseconds -ge $Ms) { break }
        Start-Sleep -Milliseconds 100
    } while ($true)
    return $false
}

function Enter-MonitorLock {
    # один мониторинг на папку данных: второй экземпляр писал бы в те же CSV и events.log
    $fullPath = [IO.Path]::GetFullPath($OutDir).TrimEnd('\').ToLowerInvariant()
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($fullPath))).Substring(0, 16)
    $mutex = [Threading.Mutex]::new($false, "Local\netmon-monitor-$hash")
    try {
        $acquired = $mutex.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
        $acquired = $true      # прошлый экземпляр упал, не освободив блокировку
    }
    if ($acquired) { return $mutex }
    $mutex.Dispose()
    return $null
}

function New-Notifier {
    if ($NoNotify -or -not $Cfg.Notify) { return $null }
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $icon = [System.Windows.Forms.NotifyIcon]::new()
        $icon.Icon = [System.Drawing.SystemIcons]::Information
        $icon.Text = 'netmon'
        $icon.Visible = $true
        return $icon
    } catch {
        Write-Host "  Уведомления Windows недоступны: $($_.Exception.Message)" -ForegroundColor DarkGray
        return $null
    }
}

function Clear-Notifications($Notifier) {
    # Windows убирает уведомления значка из Центра уведомлений, когда значок удаляют из трея:
    # пересоздаём значок, чтобы там оставалось только последнее уведомление, а не вся история
    if (-not $Notifier) { return }
    try { $Notifier.Visible = $false; $Notifier.Visible = $true } catch { }
}

function Send-Notification($Notifier, [string]$Title, [string]$Text, [string]$Kind = 'Warning') {
    if (-not $Notifier) { return }
    Clear-Notifications $Notifier
    try { $Notifier.ShowBalloonTip(10000, $Title, $Text, [System.Windows.Forms.ToolTipIcon]::$Kind) } catch { }
}

function Test-SessionLocked {
    # true, если экран заблокирован (Win+L, блокировка по таймауту). Уведомления в это время копятся
    # в очереди и вываливаются пачкой после разблокировки, поэтому на блокировке их не показываем
    try {
        if (-not ('NetmonSession' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NetmonSession {
    [DllImport("wtsapi32.dll", SetLastError = true)]
    static extern bool WTSQuerySessionInformationW(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytes);
    [DllImport("wtsapi32.dll")]
    static extern void WTSFreeMemory(IntPtr memory);
    // WTSSessionInfoEx (25) -> WTSINFOEXW: Level (4 байта) + выравнивание до 8 (в union есть LARGE_INTEGER),
    // дальше SessionId (8), SessionState (12), SessionFlags (16): 0 = заблокирован, 1 = разблокирован, -1 = неизвестно
    public static bool IsLocked() {
        IntPtr buffer;
        int bytes;
        if (!WTSQuerySessionInformationW(IntPtr.Zero, -1, 25, out buffer, out bytes)) { return false; }
        try { return Marshal.ReadInt32(buffer, 0) == 1 && Marshal.ReadInt32(buffer, 16) == 0; }
        finally { WTSFreeMemory(buffer); }
    }
}
'@
        }
        return [NetmonSession]::IsLocked()
    } catch {
        return $false
    }
}

# STOP при выключении / перезагрузке / выходе из Windows и при закрытии окна крестиком. Windows в этих случаях
# не даёт скрипту доработать до finally: процесс убивается через несколько секунд. Поэтому строку STOP пишет сам
# обработчик (C#), прямо в момент события, а основной поток PowerShell для этого не нужен:
#   - WM_ENDSESSION приходит только обычным окнам (не message-only), поэтому есть своё невидимое окно в своём потоке;
#   - закрытие консоли (CTRL_CLOSE_EVENT) ловит SetConsoleCtrlHandler.
# STOP пишется один раз: кто первым вызвал ClaimStop (обработчик или finally в Start-Monitor), тот и пишет
$ShutdownTypeSource = @'
using System;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class NetmonShutdown {
    delegate bool CtrlHandler(int ctrlType);
    delegate IntPtr WndProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct WndClass {
        public uint Style; public WndProc Proc; public int ClsExtra; public int WndExtra; public IntPtr Instance;
        public IntPtr Icon; public IntPtr Cursor; public IntPtr Background; public string MenuName; public string ClassName;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Msg { public IntPtr Hwnd; public uint Message; public IntPtr WParam; public IntPtr LParam; public uint Time; public int X; public int Y; }

    [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(CtrlHandler handler, bool add);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandleW(string name);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern ushort RegisterClassW(ref WndClass wc);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr CreateWindowExW(uint exStyle, string cls, string title, uint style, int x, int y, int width, int height,
        IntPtr parent, IntPtr menu, IntPtr instance, IntPtr param);
    [DllImport("user32.dll")] static extern IntPtr DefWindowProcW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern int GetMessageW(out Msg msg, IntPtr hwnd, uint min, uint max);
    [DllImport("user32.dll")] static extern bool TranslateMessage(ref Msg msg);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessageW(ref Msg msg);

    const uint WM_QUERYENDSESSION = 0x11, WM_ENDSESSION = 0x16;
    const long ENDSESSION_LOGOFF = 0x80000000L;

    static string logPath;
    static int stopped;
    static CtrlHandler ctrlHandler;      // делегаты в полях: иначе сборщик мусора уберёт их, пока Windows их вызывает
    static WndProc wndProc;
    static readonly ManualResetEventSlim ready = new ManualResetEventSlim(false);

    // невидимое окно, которому Windows шлёт WM_ENDSESSION (для тестов)
    public static IntPtr Window { get; private set; }

    public static void Install(string eventsFile) {
        logPath = eventsFile;
        if (ctrlHandler != null) { return; }
        ctrlHandler = OnConsoleEvent;
        SetConsoleCtrlHandler(ctrlHandler, true);
        new Thread(Pump) { IsBackground = true, Name = "netmon-shutdown" }.Start();
        ready.Wait(5000);
    }

    // true только у первого вызвавшего: строка STOP пишется один раз
    public static bool ClaimStop() { return Interlocked.Exchange(ref stopped, 1) == 0; }

    static bool OnConsoleEvent(int ctrlType) {
        // 2 - закрыли окно консоли, 5 - выход из Windows, 6 - выключение (5 и 6 приходят, только если нет окон)
        if (ctrlType == 2) { WriteStop("закрыто окно"); }
        else if (ctrlType == 5) { WriteStop("выход из Windows"); }
        else if (ctrlType == 6) { WriteStop("выключение или перезагрузка Windows"); }
        return false;
    }

    static IntPtr OnMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam) {
        if (msg == WM_QUERYENDSESSION) { return new IntPtr(1); }      // выключению не мешаем
        // wParam = 0: выключение отменили (другая программа не дала), STOP не пишем
        if (msg == WM_ENDSESSION && wParam != IntPtr.Zero) {
            WriteStop((lParam.ToInt64() & ENDSESSION_LOGOFF) != 0 ? "выход из Windows" : "выключение или перезагрузка Windows");
            return IntPtr.Zero;
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    static void Pump() {
        try {
            wndProc = OnMessage;
            var wc = new WndClass { Proc = wndProc, Instance = GetModuleHandleW(null), ClassName = "netmon-shutdown-" + Environment.ProcessId };
            if (RegisterClassW(ref wc) == 0) { return; }
            Window = CreateWindowExW(0, wc.ClassName, "netmon", 0, 0, 0, 0, 0, IntPtr.Zero, IntPtr.Zero, wc.Instance, IntPtr.Zero);
            if (Window == IntPtr.Zero) { return; }
        } finally {
            ready.Set();
        }
        Msg msg;
        while (GetMessageW(out msg, IntPtr.Zero, 0, 0) > 0) { TranslateMessage(ref msg); DispatchMessageW(ref msg); }
    }

    static void WriteStop(string reason) {
        if (logPath == null || !ClaimStop()) { return; }
        var line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture) + " STOP (" + reason + ")" + Environment.NewLine;
        for (int attempt = 0; attempt < 3; attempt++) {
            try { File.AppendAllText(logPath, line, new UTF8Encoding(false)); return; }
            catch { Thread.Sleep(100); }
        }
    }
}
'@

function Register-ShutdownStop {
    # после START: при выключении Windows / закрытии окна в events.log всё равно появится STOP
    try {
        if (-not ('NetmonShutdown' -as [type])) { Add-Type -TypeDefinition $ShutdownTypeSource }
        [NetmonShutdown]::Install($EventsFile)
    } catch {
        Write-Host "  STOP при выключении Windows записываться не будет: $($_.Exception.Message)" -ForegroundColor DarkGray
    }
}

function Test-StopPending {
    # true, если STOP ещё никто не записал (обработчик выключения / закрытия окна мог успеть первым)
    if (-not ('NetmonShutdown' -as [type])) { return $true }
    return [NetmonShutdown]::ClaimStop()
}

# ----------------------------------------------------------------------------------------------------------------
# Трей
# ----------------------------------------------------------------------------------------------------------------
$StatusColors = [ordered]@{ OK = '#0aac23'; LOSS = '#fbb315'; SOFT = '#f18a59'; HARD = '#dc3c3d'; START = '#8a8a8a' }

function Initialize-WindowApi {
    if ('NetmonWindow' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NetmonWindow {
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hwnd, int command);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] static extern IntPtr GetSystemMenu(IntPtr hwnd, bool revert);
    [DllImport("user32.dll")] static extern bool DeleteMenu(IntPtr menu, uint position, uint flags);
    // убрать крестик: закрытие окна убило бы мониторинг, а значок остался бы "призраком" в трее
    public static void DisableClose(IntPtr hwnd) {
        var menu = GetSystemMenu(hwnd, false);
        if (menu != IntPtr.Zero) { DeleteMenu(menu, 0xF060, 0); }
    }
}
'@
}

function Set-ConsoleVisible([bool]$Visible) {
    Initialize-WindowApi
    $hwnd = [NetmonWindow]::GetConsoleWindow()
    if ($hwnd -eq [IntPtr]::Zero) { return }
    if ($Visible) {
        $null = [NetmonWindow]::ShowWindow($hwnd, 9)      # SW_RESTORE: показать и развернуть из свёрнутого
        $null = [NetmonWindow]::SetForegroundWindow($hwnd)
    } else {
        $null = [NetmonWindow]::ShowWindow($hwnd, 0)      # SW_HIDE
    }
}

# Значок и меню трея живут в своём потоке со своим циклом сообщений: меню открывается сразу, даже пока основной
# поток занят проверками, трассировкой или запуском. PowerShell с этим потоком общается так:
#   - вызывает SetStartupStep / SetStatus / ShowBalloonTip / ReportDone (они передаются в поток трея);
#   - забирает команды пунктов меню из очереди Commands (Invoke-TrayCommands): отчёты и остановку.
# "Папка с данными" и "окно с логом" выполняются прямо в потоке трея и доступны всегда.
$TrayTypeSource = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

public sealed class NetmonTray : IDisposable {
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hwnd, int command);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr handle);

    public readonly ConcurrentQueue<string> Commands = new ConcurrentQueue<string>();
    readonly string dataDir;
    readonly Dictionary<string, Color> colors = new Dictionary<string, Color>();
    readonly Dictionary<string, Icon> icons = new Dictionary<string, Icon>();
    readonly List<ToolStripMenuItem> reportItems = new List<ToolStripMenuItem>();
    readonly ManualResetEventSlim created = new ManualResetEventSlim(false);
    Thread thread;
    SynchronizationContext ui;
    NotifyIcon notify;
    ContextMenuStrip menu;
    ToolStripMenuItem statusItem, windowItem, pauseItem, exitItem;
    bool started, busy, paused;

    public NetmonTray(string dataDir, string[] colorPairs) {
        this.dataDir = dataDir;
        foreach (var pair in colorPairs) {
            var parts = pair.Split('=');
            colors[parts[0]] = ColorTranslator.FromHtml(parts[1]);
        }
    }

    public void Start() {
        thread = new Thread(Run) { IsBackground = true, Name = "netmon-tray" };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        created.Wait(10000);
    }

    void Run() {
        var context = new WindowsFormsSynchronizationContext();
        SynchronizationContext.SetSynchronizationContext(context);
        ui = context;
        foreach (var pair in colors) { icons[pair.Key] = MakeIcon(pair.Value); }

        menu = new ContextMenuStrip();
        statusItem = new ToolStripMenuItem("Запуск мониторинга...") { Enabled = false };
        menu.Items.Add(statusItem);
        menu.Items.Add(new ToolStripSeparator());
        AddReport("Подробный отчёт HTML за сегодня", "htmlday");
        AddReport("Отчёт HTML за 7 дней", "html7");
        AddReport("Отчёт HTML за 30 дней", "html30");
        AddReport("Текстовый отчёт за 24 часа", "text24");
        menu.Items.Add(new ToolStripMenuItem("Открыть папку с данными", null, (sender, args) => OpenFolder()));
        windowItem = new ToolStripMenuItem("Показать окно с логом", null, (sender, args) => ToggleWindow());
        menu.Items.Add(windowItem);
        menu.Items.Add(new ToolStripSeparator());
        // пауза / возобновление: до подтверждения от PowerShell (SetPaused) пункт неактивен и подписан "...ю"
        pauseItem = new ToolStripMenuItem("Приостановить мониторинг", null, (sender, args) => {
            pauseItem.Enabled = false;
            pauseItem.Text = paused ? "Возобновляю..." : "Приостанавливаю...";
            Commands.Enqueue(paused ? "resume" : "pause");
        });
        menu.Items.Add(pauseItem);
        menu.Items.Add(new ToolStripSeparator());
        exitItem = new ToolStripMenuItem("Выход", null, (sender, args) => {
            foreach (ToolStripItem item in menu.Items) { item.Enabled = false; }
            exitItem.Text = "Выхожу...";
            Commands.Enqueue("exit");
        });
        menu.Items.Add(exitItem);
        menu.Opening += (sender, args) => { windowItem.Text = IsConsoleVisible() ? "Скрыть окно с логом" : "Показать окно с логом"; };
        UpdateReportItems();

        notify = new NotifyIcon { Icon = icons["START"], Text = "netmon: запуск...", ContextMenuStrip = menu, Visible = true };
        notify.MouseClick += (sender, args) => { if (args.Button == MouseButtons.Left) { ToggleWindow(); } };
        created.Set();
        Application.Run();

        notify.Visible = false;
        notify.Dispose();
        menu.Dispose();
        foreach (var icon in icons.Values) { icon.Dispose(); }
    }

    static Icon MakeIcon(Color color) {
        // круглый значок нужного цвета: состояние видно в трее без наведения
        using (var bitmap = new Bitmap(32, 32))
        using (var gfx = Graphics.FromImage(bitmap))
        using (var brush = new SolidBrush(color))
        using (var pen = new Pen(Color.FromArgb(220, 255, 255, 255), 2)) {
            gfx.SmoothingMode = SmoothingMode.AntiAlias;
            gfx.Clear(Color.Transparent);
            gfx.FillEllipse(brush, 3, 3, 26, 26);
            gfx.DrawEllipse(pen, 3, 3, 26, 26);
            var handle = bitmap.GetHicon();
            try { using (var temp = Icon.FromHandle(handle)) { return (Icon)temp.Clone(); } }
            finally { DestroyIcon(handle); }
        }
    }

    void AddReport(string text, string command) {
        var item = new ToolStripMenuItem(text) { Tag = text };
        item.Click += (sender, args) => {
            busy = true;
            item.Text = text + " - готовлю, откроется сам...";
            UpdateReportItems();
            Commands.Enqueue(command);
        };
        reportItems.Add(item);
        menu.Items.Add(item);
    }

    void UpdateReportItems() {
        foreach (var item in reportItems) {
            item.Enabled = started && !busy;
            if (!busy) { item.Text = (string)item.Tag + (started ? "" : " (после запуска)"); }
        }
    }

    void OpenFolder() {
        try { Process.Start(new ProcessStartInfo("explorer.exe", "\"" + dataDir + "\"") { UseShellExecute = true }); } catch { }
    }

    static bool IsConsoleVisible() {
        var hwnd = GetConsoleWindow();
        return hwnd != IntPtr.Zero && IsWindowVisible(hwnd);
    }

    static void ToggleWindow() {
        var hwnd = GetConsoleWindow();
        if (hwnd == IntPtr.Zero) { return; }
        if (IsConsoleVisible()) { ShowWindow(hwnd, 0); }
        else { ShowWindow(hwnd, 9); SetForegroundWindow(hwnd); }
    }

    static string Clip(string text, int max) { return text.Length > max ? text.Substring(0, max) : text; }

    void Post(Action action) {
        var context = ui;
        if (context == null) { return; }
        context.Post(state => { try { action(); } catch { } }, null);
    }

    // ---- вызовы из PowerShell (любой поток) ----
    public void SetStartupStep(string text) {
        Post(() => {
            statusItem.Text = "Запуск: " + text;
            notify.Text = Clip("netmon: запуск - " + text, 63);
        });
    }

    public void SetStatus(string statusClass, string tooltip, string text) {
        Post(() => {
            Icon icon;
            if (icons.TryGetValue(statusClass, out icon)) { notify.Icon = icon; }
            notify.Text = Clip(tooltip, 63);
            statusItem.Text = text;
            if (!started) { started = true; UpdateReportItems(); }
        });
    }

    // PowerShell подтверждает паузу / возобновление: меняем пункт, значок (серый) и строку состояния
    public void SetPaused(bool isPaused, string text) {
        Post(() => {
            paused = isPaused;
            pauseItem.Text = isPaused ? "Возобновить мониторинг" : "Приостановить мониторинг";
            pauseItem.Enabled = true;
            statusItem.Text = text;
            Icon icon;
            if (icons.TryGetValue("START", out icon)) { notify.Icon = icon; }
            notify.Text = Clip(isPaused ? "netmon: пауза, мониторинг не идёт" : "netmon: возобновлено, жду проверки", 63);
        });
    }

    public void ReportDone() {
        Post(() => { busy = false; UpdateReportItems(); });
    }

    public void ShowBalloonTip(int timeout, string title, string text, ToolTipIcon kind) {
        Post(() => notify.ShowBalloonTip(timeout, title, text, kind));
    }

    // Visible = false + true: Windows убирает уведомления значка из Центра уведомлений (см. Clear-Notifications)
    public bool Visible { set { Post(() => notify.Visible = value); } }

    // для тестов: за сколько мс поток трея отвечает, пока основной поток чем-то занят
    public Task<long> MeasureLatencyAsync(int delayMs) {
        return Task.Run(async () => {
            await Task.Delay(delayMs);
            var watch = Stopwatch.StartNew();
            var done = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            ui.Post(state => done.SetResult(true), null);
            await done.Task;
            return watch.ElapsedMilliseconds;
        });
    }

    public void Dispose() {
        Post(() => Application.ExitThread());
        if (thread != null) { thread.Join(5000); }
    }
}
'@

function Initialize-TrayType {
    if ('NetmonTray' -as [type]) { return }
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $refs = @(
        [System.Windows.Forms.Form].Assembly.Location
        [System.Drawing.Bitmap].Assembly.Location
        [System.Drawing.Color].Assembly.Location
        [System.ComponentModel.Component].Assembly.Location
        [System.ComponentModel.CancelEventHandler].Assembly.Location
        [System.ComponentModel.CancelEventArgs].Assembly.Location
        'System.Collections.Concurrent', 'System.Threading', 'System.Threading.Thread', 'System.Diagnostics.Process',
        'System.ComponentModel.Primitives', 'System.Drawing.Primitives', 'System.Runtime.InteropServices', 'System.Collections'
    )
    # WinForms в .NET разнесён по нескольким сборкам (Primitives, Private.Windows.Core и т.д.), состав меняется
    # от версии к версии: берём все сборки WinForms/Drawing из папки рантайма, где лежит System.Windows.Forms
    $desktopDir = Split-Path ([System.Windows.Forms.Form].Assembly.Location)
    $refs += @(Get-ChildItem $desktopDir -Filter '*.dll' | Where-Object Name -Match '^System\.(Windows\.Forms|Drawing|Private\.Windows)' |
            ForEach-Object FullName)
    $refs = @($refs | Select-Object -Unique)
    Add-Type -TypeDefinition $TrayTypeSource -ReferencedAssemblies $refs
}

function New-TrayIcon {
    Initialize-TrayType
    $pairs = [string[]]@($StatusColors.Keys | ForEach-Object { '{0}={1}' -f $_, $StatusColors[$_] })
    $trayUi = [NetmonTray]::new($OutDir, $pairs)
    $trayUi.Start()
    return $trayUi
}

function Set-TrayStartup([string]$Text) {
    # шаг запуска в меню трея: видно, чем занят мониторинг, пока отчёты ещё недоступны
    if ($script:TrayUi) { $script:TrayUi.SetStartupStep($Text) }
}

function Invoke-TrayReport([scriptblock]$Action) {
    # пункт меню "отчёт": ошибку показываем уведомлением, а не роняем мониторинг
    try {
        $null = & $Action
    } catch {
        Write-Host "Ошибка пункта меню: $($_.Exception.Message)" -ForegroundColor Red
        $script:TrayUi.ShowBalloonTip(10000, 'netmon: ошибка', $_.Exception.Message, [System.Windows.Forms.ToolTipIcon]::Error)
    } finally {
        $script:TrayUi.ReportDone()
    }
}

function Invoke-TrayCommands {
    # команды из меню трея (очередь заполняет поток трея). Вызывается в паузах между циклами
    $trayUi = $script:TrayUi
    if (-not $trayUi) { return }
    $command = $null
    while ($trayUi.Commands.TryDequeue([ref]$command)) {
        switch ($command) {
            'exit' { $script:TrayStopRequested = $true }
            'pause' { $script:TrayPaused = $true }
            'resume' { $script:TrayPaused = $false }
            'htmlday' { Invoke-TrayReport { Save-DayHtmlReport (Get-Date).Date -Open } }
            'html7' { Invoke-TrayReport { Save-HtmlReport 7 -Open } }
            'html30' { Invoke-TrayReport { Save-HtmlReport 30 -Open } }
            'text24' { Invoke-TrayReport { Invoke-Item (Save-Report (Get-Date).AddHours(-24)) } }
        }
    }
}

function Update-TrayStatus($TrayUi, $Row) {
    if (-not $TrayUi) { return }
    $sideText = ''
    if ($ipv6State = Get-Ipv6State $Row) { $sideText += ", IPv6: $ipv6State" }
    # доп. сервисы в вердикт и цвет значка не входят, но их сбой виден и в подсказке значка
    $sideTip = ''
    foreach ($key in $EnabledServices) {
        if (-not ($state = Get-ServiceState $Row $key)) { continue }
        $sideText += ", $($ServiceNames[$key]): $state"
        if ($state -in 'DOWN', 'PARTIAL') { $sideTip += ", $($ServiceNames[$key]) $state" }
    }
    $TrayUi.SetStatus((Get-VerdictClass $Row.Verdict), ('netmon: {0} ({1}){2}' -f $Row.Verdict, $Row.Time.Substring(11, 5), $sideTip),
        ('Сейчас: {0}, проверено в {1}{2}' -f $Row.Verdict, $Row.Time.Substring(11), $sideText))
}

function Remove-TrayIcon($TrayUi) {
    if (-not $TrayUi) { return }
    $TrayUi.Dispose()
    $script:TrayUi = $null
}

# ----------------------------------------------------------------------------------------------------------------
# Snapshot / Diff
# ----------------------------------------------------------------------------------------------------------------
function Start-Snapshot([switch]$WithPathping) {
    # Быстрая часть (конфиг) синхронно, трассировки - в фоновых ThreadJob. Дописывает Complete-Snapshot
    $dir = Join-Path $OutDir ('snapshots\{0:yyyyMMdd_HHmmss}' -f (Get-Date))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Write-Host "Снапшот сети -> $dir" -ForegroundColor Cyan

    & $SaveNativeOutput (Join-Path $dir 'route_print.txt') 'route.exe' @('print')
    & $SaveNativeOutput (Join-Path $dir 'ipconfig_all.txt') 'ipconfig.exe' @('/all')
    & $SaveNativeOutput (Join-Path $dir 'mtu.txt') 'netsh.exe' @('interface', 'ipv4', 'show', 'subinterfaces')
    & $SaveNativeOutput (Join-Path $dir 'winhttp_proxy.txt') 'netsh.exe' @('winhttp', 'show', 'proxy')
    Get-NetIPConfiguration -Detailed | Out-String -Width 250 | Set-Content (Join-Path $dir 'netipconfiguration.txt') -Encoding utf8BOM
    Get-NetAdapter | Format-Table -AutoSize ifIndex, Name, InterfaceDescription, Status, LinkSpeed, MacAddress |
        Out-String -Width 250 | Set-Content (Join-Path $dir 'adapters.txt') -Encoding utf8BOM
    Get-DnsClientServerAddress | Format-Table -AutoSize | Out-String -Width 250 | Set-Content (Join-Path $dir 'dns_servers.txt') -Encoding utf8BOM

    $route = Get-ActiveRoute
    $cms = Get-SteamCmEndpoints
    $cmHost = ($cms | Select-Object -First 1) -replace ':\d+$', ''
    # имя файла -> цель; CM пишется в постоянный tracert_steam_cm.txt, чтобы Diff мог сравнить снапшоты
    $targets = [ordered]@{
        '77.88.8.8'              = '77.88.8.8'
        '1.1.1.1'                = '1.1.1.1'
        '8.8.8.8'                = '8.8.8.8'
        'store.steampowered.com' = 'store.steampowered.com'
        'speed.cloudflare.com'   = 'speed.cloudflare.com'
    }
    if ($cmHost) { $targets['steam_cm'] = $cmHost }

    Write-Host "  tracert к $($targets.Values -join ', ') (параллельно, до ~1.5 мин)..."
    $jobs = @(foreach ($name in $targets.Keys) {
        Start-ThreadJob -ScriptBlock $SaveNativeOutput -ArgumentList (Join-Path $dir "tracert_$name.txt"), 'tracert.exe', @('-d', '-w', '800', '-h', '25', $targets[$name])
    })
    if ($WithPathping) {
        Write-Host '  pathping к 1.1.1.1 и Steam CM (несколько минут)...'
        $pathTargets = [ordered]@{ '1.1.1.1' = '1.1.1.1' }
        if ($cmHost) { $pathTargets['steam_cm'] = $cmHost }
        $jobs += foreach ($name in $pathTargets.Keys) {
            Start-ThreadJob -ScriptBlock $SaveNativeOutput -ArgumentList (Join-Path $dir "pathping_$name.txt"), 'pathping.exe', @('-n', '-q', '50', '-w', '500', $pathTargets[$name])
        }
    }
    return [pscustomobject]@{ Dir = $dir; Jobs = $jobs; Route = $route; SteamCm = $cms; PublicIp = '' }
}

function Complete-Snapshot($Pending, [switch]$Wait) {
    # без -Wait: $null, пока трассировки ещё идут
    if (-not $Wait -and ($Pending.Jobs | Where-Object { $_.State -in 'NotStarted', 'Running' })) { return $null }
    $Pending.Jobs | Wait-Job | Remove-Job -Force
    if (-not $Pending.PublicIp) { $Pending.PublicIp = Get-PublicIp }
    $route = $Pending.Route
    $traceFile = Join-Path $Pending.Dir 'tracert_77.88.8.8.txt'
    $summary = [ordered]@{
        Time      = '{0:yyyy-MM-dd HH:mm:ss}' -f (Get-Date)
        Interface = $route.Alias
        Adapter   = $route.Description
        Gateway   = $route.Gateway
        Dns       = $route.Dns
        IspHop    = $(if (Test-Path $traceFile) { Find-IspHop (Get-Content $traceFile) $route.Gateway } else { $Cfg.IspHop })
        PublicIp  = $Pending.PublicIp
        SteamCm   = $Pending.SteamCm
    }
    $summary | ConvertTo-Json | Set-Content (Join-Path $Pending.Dir 'summary.json') -Encoding utf8
    if ($Wait) {
        Write-Host ''
        foreach ($key in $summary.Keys) { Write-Host ('  {0,-10} {1}' -f $key, ($summary[$key] -join ', ')) }
    }
    return [pscustomobject]$summary
}

function Stop-Snapshot($Pending) {
    # мониторинг остановили раньше, чем закончились трассировки: недоделанный снапшот не оставляем
    $Pending.Jobs | Stop-Job -ErrorAction SilentlyContinue
    $Pending.Jobs | Remove-Job -Force -ErrorAction SilentlyContinue
    Remove-Item $Pending.Dir -Recurse -Force -ErrorAction SilentlyContinue
}

function Save-Snapshot([switch]$WithPathping) {
    $pending = Start-Snapshot -WithPathping:$WithPathping
    $pending.PublicIp = Get-PublicIp       # пока идут трассировки
    return Complete-Snapshot $pending -Wait
}

function Compare-Snapshots {
    # только завершённые снапшоты (с summary.json)
    $snaps = @(Get-ChildItem (Join-Path $OutDir 'snapshots') -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'summary.json') } | Sort-Object Name | Select-Object -Last 2)
    if ($snaps.Count -lt 2) { Write-Host 'Нужно минимум 2 снапшота (пункт "Снапшот" в меню)'; return }
    $old, $new = $snaps
    Write-Host "Сравнение $($old.Name) -> $($new.Name)" -ForegroundColor Cyan

    $sumOld = Get-Content (Join-Path $old.FullName 'summary.json') -Raw | ConvertFrom-Json
    $sumNew = Get-Content (Join-Path $new.FullName 'summary.json') -Raw | ConvertFrom-Json
    foreach ($field in 'Interface', 'Gateway', 'Dns', 'IspHop', 'PublicIp') {
        $changed = "$($sumOld.$field)" -ne "$($sumNew.$field)"
        $mark = if ($changed) { '  <-- изменилось' } else { '' }
        Write-Host ('  {0,-10} {1,-18} -> {2}{3}' -f $field, $sumOld.$field, $sumNew.$field, $mark) -ForegroundColor $(if ($changed) { 'Yellow' } else { 'Gray' })
    }
    foreach ($file in Get-ChildItem $new.FullName -Filter 'tracert_*.txt') {
        $oldFile = Join-Path $old.FullName $file.Name
        if ($file.Name -eq 'tracert_steam_cm.txt') {
            if (-not (Test-Path $oldFile)) {
                # снапшоты старой версии: файл назывался по имени CM-хоста
                $oldFile = (Get-ChildItem $old.FullName -Filter 'tracert_cmp*.txt' | Select-Object -First 1).FullName
            }
            $cmOld = ($sumOld.SteamCm | Select-Object -First 1) -replace ':\d+$', ''
            $cmNew = ($sumNew.SteamCm | Select-Object -First 1) -replace ':\d+$', ''
            if ($cmOld -ne $cmNew) { Write-Host "  Steam CM: цель трассировки сменилась $cmOld -> $cmNew, маршруты сравнимы условно" -ForegroundColor DarkYellow }
        }
        if (-not $oldFile -or -not (Test-Path $oldFile)) { continue }
        $hopsOld = ConvertFrom-Tracert (Get-Content $oldFile)
        $hopsNew = ConvertFrom-Tracert (Get-Content $file.FullName)
        $maxHop = [Math]::Max($hopsOld.Count, $hopsNew.Count)
        $diff = foreach ($idx in 0..($maxHop - 1)) {
            $ipOld = if ($idx -lt $hopsOld.Count) { $hopsOld[$idx].Ip } else { '' }
            $ipNew = if ($idx -lt $hopsNew.Count) { $hopsNew[$idx].Ip } else { '' }
            if ($ipOld -ne $ipNew) { '    hop {0,2}: {1,-16} -> {2}' -f ($idx + 1), $ipOld, $ipNew }
        }
        if ($diff) { Write-Host "  $($file.Name): маршрут изменился" -ForegroundColor Yellow; $diff | Write-Host }
        else { Write-Host "  $($file.Name): без изменений ($($hopsNew.Count) хопов)" }
    }
}

# ----------------------------------------------------------------------------------------------------------------
# Проверки
# ----------------------------------------------------------------------------------------------------------------
function Initialize-Context($Summary, [string]$Label = 'START') {
    $route = Get-ActiveRoute
    if (-not $route) { throw 'Нет маршрута по умолчанию: сетевой линк отсутствует (кабель/Wi-Fi/роутер). Подключитесь к сети и запустите снова' }
    if ($route.Description -match 'VPN|TAP|WireGuard|Wintun|Tunnel|Fortinet|Cisco|Proton|Outline|sing-box|Clash') {
        Write-Host "ВНИМАНИЕ: маршрут по умолчанию идёт через '$($route.Description)' - проверки пойдут через VPN, а не напрямую" -ForegroundColor Red
    }
    $ispHop = if ($Summary.IspHop) { $Summary.IspHop } else { $Cfg.IspHop }
    $ctx = [pscustomobject]@{
        IfIndex         = $route.IfIndex
        Alias           = $route.Alias
        Gateway         = $route.Gateway
        Dns             = $route.Dns
        GwPingable      = Test-Pingable $route.Gateway
        IspHop          = $ispHop
        IspPingable     = [bool]($ispHop -and (Test-Pingable $ispHop))
        HasIpv6         = Test-Ipv6Available
        SteamCm         = @($Summary.SteamCm)
        PublicIp        = $Summary.PublicIp
        Cycle           = 0
        LastVerdict     = 'START'
        LastLink        = 'Up'
        LastTrace       = @{}
        TraceJobs       = [System.Collections.Generic.List[object]]::new()
        PrevUnexplained = @()
        BadStreak       = 0
        BadSince        = ''
        NotifiedVerdict = ''
        Notifier        = $null
        LastIpv6        = ''
        SideStates      = @{}      # доп. сервисы: ключ -> @{ Last = состояние; Candidate = новое, ждёт второго цикла }
        Quiet           = $false
        QuietUntil      = 0
    }
    if (-not $ctx.GwPingable) { Write-Host "Роутер $($ctx.Gateway) не отвечает на ping: проверка роутера отключена (перепроверка раз в $($Cfg.ReprobeEvery) циклов)" -ForegroundColor Yellow }
    if ($ispHop -and -not $ctx.IspPingable) { Write-Host "Первый хоп провайдера $ispHop не отвечает на ping: PROVIDER_EDGE/UPSTREAM различать не будем" -ForegroundColor Yellow }
    Write-NetEvent ("{0} iface='{1}' gw={2} dns={3} isp_hop={4} ipv6={5} public_ip={6} steam_cm={7}" -f
        $Label, $ctx.Alias, $ctx.Gateway, $ctx.Dns, $ispHop, $ctx.HasIpv6, $ctx.PublicIp, ($ctx.SteamCm -join ','))
    return $ctx
}

function Update-Context($Ctx, $Route) {
    # Сменился маршрут по умолчанию (кабель <-> Wi-Fi, VPN, другой роутер): всё, что привязано к старому, пересчитываем
    Write-NetEvent ("ROUTE_CHANGE '{0}' gw {1} -> '{2}' gw {3}" -f $Ctx.Alias, $Ctx.Gateway, $Route.Alias, $Route.Gateway) 'Magenta'
    $summary = [pscustomobject]@{ IspHop = Resolve-IspHop $Route.Gateway; SteamCm = $Ctx.SteamCm; PublicIp = $Ctx.PublicIp }
    $new = Initialize-Context $summary 'ROUTE'
    foreach ($field in 'Cycle', 'LastVerdict', 'LastLink', 'LastTrace', 'TraceJobs', 'PrevUnexplained', 'BadStreak', 'BadSince', 'NotifiedVerdict', 'Notifier', 'LastIpv6', 'SideStates', 'Quiet', 'QuietUntil') {
        $new.$field = $Ctx.$field
    }
    return $new
}

function Update-Reachability($Ctx) {
    # роутер/хоп провайдера могли не ответить на ping при старте случайно
    if (-not $Ctx.GwPingable -and (Test-Pingable $Ctx.Gateway)) {
        $Ctx.GwPingable = $true
        Write-NetEvent "PROBE роутер $($Ctx.Gateway) отвечает на ping: проверка роутера включена" 'DarkCyan'
    }
    if ($Ctx.IspHop -and -not $Ctx.IspPingable -and (Test-Pingable $Ctx.IspHop)) {
        $Ctx.IspPingable = $true
        Write-NetEvent "PROBE хоп провайдера $($Ctx.IspHop) отвечает на ping: PROVIDER_EDGE/UPSTREAM различаются" 'DarkCyan'
    }
}

function Start-Check([string]$Cat, [string]$Kind, [string]$Target) {
    $chk = [pscustomobject]@{
        Cat = $Cat; Kind = $Kind; Target = $Target; Task = $null; Client = $null; Cts = $null; Progress = $null
        Sw = [Diagnostics.Stopwatch]::StartNew(); DoneMs = $null; Ok = $false; Ms = $null; Err = ''
    }
    try {
        switch ($Kind) {
            'ping' {
                $chk.Client = [System.Net.NetworkInformation.Ping]::new()
                $chk.Task = $chk.Client.SendPingAsync($Target, 1500)
            }
            'tcp' {
                $hostName, $port = $Target -split ':(?=\d+$)'
                $chk.Client = [System.Net.Sockets.TcpClient]::new()
                $chk.Task = $chk.Client.ConnectAsync($hostName, [int]$port)
            }
            'http' { $chk.Task = $Http.GetAsync($Target, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead) }
            'big' {
                $chk.Cts = [Threading.CancellationTokenSource]::new($Cfg.CfBigTimeoutMs)
                $chk.Progress = [long[]]::new(1)
                $chk.Task = [NetmonDownload]::Run($Http, $Target, $chk.Progress, $chk.Cts.Token)
            }
        }
    } catch { $chk.Err = Get-ShortError $_.Exception }
    return $chk
}

function Complete-Check($Chk) {
    if (-not $Chk.Task) { return }
    try {
        if (-not $Chk.Task.IsCompleted) { $Chk.Err = 'timeout'; return }
        $value = $Chk.Task.GetAwaiter().GetResult()
        switch ($Chk.Kind) {
            'ping' {
                if ("$($value.Status)" -eq 'Success') { $Chk.Ok = $true; $Chk.Ms = [int]$value.RoundtripTime }
                else { $Chk.Err = "$($value.Status)".ToLower() }
            }
            'http' {
                $code = [int]$value.StatusCode
                $value.Dispose()
                if ($code -lt 500) { $Chk.Ok = $true } else { $Chk.Err = "http$code" }
            }
            default { $Chk.Ok = $true }
        }
    } catch {
        $Chk.Err = Get-ShortError $_.Exception
    } finally {
        if ($Chk.Client) { $Chk.Client.Dispose() }
        if ($Chk.Cts) { $Chk.Cts.Dispose() }
    }
    # 256 КБ: сколько успело прийти до обрыва/таймаута. timeout@16384 = классическое "замерзание" ТСПУ
    if (-not $Chk.Ok -and $Chk.Kind -eq 'big' -and $Chk.Progress -and $Chk.Progress[0] -gt 0) { $Chk.Err += "@$($Chk.Progress[0])" }
    if ($Chk.Ok -and $null -eq $Chk.Ms) { $Chk.Ms = $Chk.DoneMs }
}

function Invoke-DnsChecks([string]$Server) {
    foreach ($name in $Cfg.DnsNames) {
        $chk = [pscustomobject]@{ Cat = 'DNS'; Kind = 'dns'; Target = $name; Ok = $false; Ms = $null; Err = '' }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            $params = @{ Name = $name; Type = 'A'; DnsOnly = $true; QuickTimeout = $true; ErrorAction = 'Stop' }
            if ($Server) { $params.Server = $Server }      # явный сервер = мимо кэша Windows
            $answer = Resolve-DnsName @params
            if ($answer | Where-Object { $_.IP4Address }) { $chk.Ok = $true; $chk.Ms = [int]$sw.ElapsedMilliseconds }
            else { $chk.Err = 'noanswer' }
        } catch {
            $chk.Err = 'dns:' + (Get-ShortError $_.Exception)
        }
        $chk
    }
}

function Format-Cat($Checks) {
    $items = @($Checks | Where-Object { $_ })     # @($null) дал бы массив из одного элемента
    if (-not $items.Count) { return '-' }
    $okItems = @($items | Where-Object Ok)
    $text = '{0}/{1}' -f $okItems.Count, $items.Count
    $msList = @($okItems | Where-Object { $null -ne $_.Ms } | ForEach-Object Ms)
    if ($msList.Count) { $text += ' {0}ms' -f [int](($msList | Measure-Object -Average).Average) }
    return $text
}

function Get-Verdict {
    # Чистая функция: по результатам проверок одного цикла -> вердикт. Покрыта тестами в tests\
    param(
        $Checks,
        [string]$Link = 'Up',
        [bool]$HasRoute = $true,
        [bool]$IspPingable = $true,
        [string[]]$PrevUnexplained = @(),
        [int]$LossMinFails = $Cfg.LossMinFails
    )
    $byCat = @{}
    foreach ($grp in @($Checks) | Where-Object { $_ } | Group-Object Cat) { $byCat[$grp.Name] = @($grp.Group) }
    $noneOk = { param($cat) $byCat.ContainsKey($cat) -and -not ($byCat[$cat] | Where-Object Ok) }
    $someOk = { param($cat) $byCat.ContainsKey($cat) -and [bool]($byCat[$cat] | Where-Object Ok) }
    $result = { param($verdict, $unexplained) [pscustomobject]@{ Verdict = $verdict; Unexplained = @($unexplained) } }

    if ($Link -ne 'Up' -or -not $HasRoute) { return & $result 'LINK_DOWN' @() }
    if (& $noneOk 'GW') { return & $result 'LAN_ROUTER' @() }
    if ((& $noneOk 'RU_PING') -and (& $noneOk 'INTL_PING') -and (& $noneOk 'RU_HTTP')) {
        $provider = if (-not $IspPingable) { 'PROVIDER' } elseif (& $someOk 'ISP') { 'PROVIDER_UPSTREAM' } else { 'PROVIDER_EDGE' }
        return & $result $provider @()
    }
    if ((& $noneOk 'DNS') -and (& $someOk 'RU_PING')) { return & $result 'DNS' @() }
    if (((& $someOk 'RU_PING') -or (& $someOk 'RU_HTTP')) -and (& $noneOk 'INTL_PING') -and (& $noneOk 'INTL_HTTP')) {
        return & $result 'INTL_DOWN' @()
    }

    $flags = [System.Collections.Generic.List[string]]::new()
    if (& $noneOk 'CF_HTTP') { $flags.Add('CF_DOWN') }
    elseif ((& $noneOk 'CF_BIG') -and ($byCat['CF_BIG'] | Where-Object { $_.Err -like 'timeout*' })) { $flags.Add('CF_THROTTLE') }
    if ((& $noneOk 'STEAM_HTTP') -and (& $noneOk 'STEAM_CM')) { $flags.Add('STEAM_ALL') }
    elseif (& $noneOk 'STEAM_CM') { $flags.Add('STEAM_CM') }
    elseif (& $noneOk 'STEAM_HTTP') { $flags.Add('STEAM_WEB') }

    # IPv6 и доп. сервисы (Apple Music и т.д.) - дополнительные проверки (см. $SideCats): ни флага, ни LOSS
    $explained = @(@($flags | ForEach-Object { $FlagCats[$_] }) + $SideCats)
    $unexplained = @(@($Checks) | Where-Object { $_ -and -not $_.Ok -and $_.Cat -notin $explained } |
        ForEach-Object { '{0}|{1}' -f $_.Cat, $_.Target } | Select-Object -Unique)
    # одиночный сбой одной проверки (8.8.8.8 режет ICMP, api.steampowered.com иногда медлит) - не LOSS
    $repeated = @($unexplained | Where-Object { $_ -in $PrevUnexplained })
    if ($unexplained.Count -ge $LossMinFails -or $repeated.Count) { $flags.Add('LOSS') }

    $verdict = if ($flags.Count) { $flags -join '+' } else { 'OK' }
    return & $result $verdict $unexplained
}

function Get-Ipv6State($Row) {
    # Состояние IPv6 по строке CSV: OK / NO_ADDR / DOWN / PARTIAL, '' = не проверялось.
    # destinationscopemismatch в старых данных = ping пытался уйти без глобального адреса, то же, что NO_ADDR
    $cell = "$($Row.IPV6)"
    if ($cell -eq 'noaddr' -or "$($Row.Fails)" -match 'IPV6:[^;]*=destinationscopemismatch') { return 'NO_ADDR' }
    if ($cell -notmatch '^(\d+)/(\d+)') { return '' }
    if ($Matches[1] -eq $Matches[2]) { return 'OK' }
    if ($Matches[1] -eq '0') { return 'DOWN' }
    return 'PARTIAL'
}

function Get-ServiceState($Row, [string]$Key) {
    # Состояние доп. сервиса по строке CSV: OK / DOWN / PARTIAL, '' = не проверялся (выключен или данные старых версий)
    if ("$($Row.$Key)" -notmatch '^(\d+)/(\d+)') { return '' }
    if ($Matches[1] -eq $Matches[2]) { return 'OK' }
    if ($Matches[1] -eq '0') { return 'DOWN' }
    return 'PARTIAL'
}

function Get-CatFails([string]$Fails, [string]$Cat) {
    # из строки ошибок цикла - только ошибки одной категории
    return (@($Fails -split '; ' | Where-Object { $_ -like "${Cat}:*" }) -join '; ')
}

function ConvertTo-MainVerdict([string]$Verdict) {
    # данные старых версий: IPv6 был флагом вердикта (IPV6, CF_THROTTLE+IPV6+LOSS). Теперь он отдельно
    $flags = @($Verdict -split '\+' | Where-Object { $_ -and $_ -ne 'IPV6' })
    if ($flags.Count) { return $flags -join '+' }
    return 'OK'
}

function Invoke-Cycle($Ctx, $Route) {
    $now = Get-Date
    if ($null -eq $Route) { $Route = Get-ActiveRoute }
    # линк смотрим у адаптера текущего маршрута: при переходе кабель -> Wi-Fi старый адаптер Disconnected, а сеть есть
    $ifIndex = if ($Route) { $Route.IfIndex } else { $Ctx.IfIndex }
    $adapter = Get-NetAdapter -InterfaceIndex $ifIndex -ErrorAction SilentlyContinue
    $link = if ($adapter) { "$($adapter.Status)" } else { 'Missing' }
    $dnsServer = if ($Route -and $Route.Dns) { $Route.Dns } else { $Ctx.Dns }

    $async = [System.Collections.Generic.List[object]]::new()
    if ($Ctx.GwPingable) { $async.Add((Start-Check 'GW' 'ping' $Ctx.Gateway)) }
    if ($Ctx.IspPingable) { $async.Add((Start-Check 'ISP' 'ping' $Ctx.IspHop)) }
    foreach ($tgt in $Cfg.RuPing) { $async.Add((Start-Check 'RU_PING' 'ping' $tgt)) }
    foreach ($tgt in $Cfg.IntlPing) { $async.Add((Start-Check 'INTL_PING' 'ping' $tgt)) }
    # глобальный IPv6-адрес у многих то появляется, то пропадает (роутер раздаёт короткоживущий префикс): смотрим каждый цикл
    $Ctx.HasIpv6 = Test-Ipv6Available
    if ($Ctx.HasIpv6) { foreach ($tgt in $Cfg.Ipv6Ping) { $async.Add((Start-Check 'IPV6' 'ping' $tgt)) } }
    foreach ($tgt in $Cfg.RuHttp) { $async.Add((Start-Check 'RU_HTTP' 'http' $tgt)) }
    foreach ($tgt in $Cfg.IntlHttp) { $async.Add((Start-Check 'INTL_HTTP' 'http' $tgt)) }
    foreach ($tgt in $Cfg.CfHttp) { $async.Add((Start-Check 'CF_HTTP' 'http' $tgt)) }
    # Прореживание: первый цикл, каждый N-й и все циклы, пока длится сбой Cloudflare
    $cfBigDue = $Ctx.Cycle -le 1 -or (($Ctx.Cycle - 1) % $CfBigStep) -eq 0 -or $Ctx.LastVerdict -match 'CF_'
    if ($cfBigDue) { $async.Add((Start-Check 'CF_BIG' 'big' $Cfg.CfBig)) }
    foreach ($tgt in $Cfg.SteamHttp) { $async.Add((Start-Check 'STEAM_HTTP' 'http' $tgt)) }
    foreach ($tgt in $Ctx.SteamCm) { $async.Add((Start-Check 'STEAM_CM' 'tcp' $tgt)) }
    foreach ($key in $EnabledServices) {
        foreach ($tgt in @($Cfg.SideServices[$key].Http) | Where-Object { $_ }) { $async.Add((Start-Check $key 'http' $tgt)) }
        foreach ($tgt in @($Cfg.SideServices[$key].Tcp) | Where-Object { $_ }) { $async.Add((Start-Check $key 'tcp' $tgt)) }
    }

    # DNS синхронный, поэтому после запуска асинхронных проверок: его таймауты не задерживают остальные
    $checks = [System.Collections.Generic.List[object]]::new()
    foreach ($chk in Invoke-DnsChecks $dnsServer) { $checks.Add($chk) }

    # ждём завершения всех (максимум ~9 с от старта), фиксируя время ответа каждой проверки
    do {
        $pending = 0
        foreach ($chk in $async) {
            if (-not $chk.Task -or $null -ne $chk.DoneMs) { continue }
            if ($chk.Task.IsCompleted) { $chk.DoneMs = [int]$chk.Sw.ElapsedMilliseconds } else { $pending++ }
        }
        if ($pending -eq 0) { break }
        Start-Sleep -Milliseconds 25
    } while (((Get-Date) - $now).TotalMilliseconds -lt 9000)
    foreach ($chk in $async) { Complete-Check $chk; $checks.Add($chk) }

    $judged = Get-Verdict -Checks $checks -Link $link -HasRoute ([bool]$Route) -IspPingable $Ctx.IspPingable -PrevUnexplained $Ctx.PrevUnexplained
    $Ctx.PrevUnexplained = $judged.Unexplained

    $byCat = @{}
    foreach ($grp in $checks | Group-Object Cat) { $byCat[$grp.Name] = @($grp.Group) }
    $fails = ($checks | Where-Object { -not $_.Ok } | ForEach-Object {
        $short = $_.Target -replace '^https?://', '' -replace '/.*$', ''
        '{0}:{1}={2}' -f $_.Cat, $short, $_.Err
    }) -join '; '

    $row = [ordered]@{
        Time  = '{0:yyyy-MM-dd HH:mm:ss}' -f $now
        Iface = $(if ($Route) { $Route.Alias } else { '' })
        Link  = $link
    }
    foreach ($cat in $RowCats) {
        $row[$cat] = Format-Cat $byCat[$cat]
    }
    if (-not $Ctx.HasIpv6) { $row.IPV6 = 'noaddr' }
    $row.Verdict = $judged.Verdict
    $row.Fails = $fails
    return [pscustomobject]@{ Row = [pscustomobject]$row; Checks = $checks.ToArray() }
}

$PendingCycleRows = [System.Collections.Generic.List[object]]::new()

function Save-CycleRow($Row) {
    # CSV за сегодня может быть открыт в Excel: Excel запрещает запись в открытый файл. Тогда строки копятся
    # в памяти (до суток) и дописываются, когда файл освободится, а мониторинг продолжает работать
    $PendingCycleRows.Add($Row)
    $wasPending = $PendingCycleRows.Count
    try {
        while ($PendingCycleRows.Count) {
            Write-CycleRowFile $PendingCycleRows[0]
            $PendingCycleRows.RemoveAt(0)
        }
        if ($wasPending -gt 1) { Write-NetEvent "CSV файл освободился, дописано отложенных циклов: $wasPending" 'DarkGray' }
    } catch {
        $count = $PendingCycleRows.Count
        if ($count -eq 1) { Write-NetEvent "CSV не удалось записать цикл (файл открыт в Excel?), строки копятся в памяти: $($_.Exception.Message)" 'Yellow' }
        if ($count -gt 6000) { $PendingCycleRows.RemoveAt(0) }
    }
}

function Write-CycleRowFile($Row) {
    # файл по дате цикла (а не текущей), чтобы цикл в 23:59:59 не уехал в завтрашний файл
    $csv = Join-Path $OutDir ('cycles_{0}.csv' -f ($Row.Time.Substring(0, 10) -replace '-', ''))
    if (Test-Path $csv) {
        # сменился набор колонок (новая версия скрипта): старый файл откладываем, иначе Export-Csv -Append упадёт
        $expected = ($Row.PSObject.Properties.Name | ForEach-Object { '"{0}"' -f $_ }) -join ','
        if ((Get-Content $csv -TotalCount 1) -ne $expected) {
            Rename-Item $csv ('{0}_old_{1:HHmmss}.csv' -f [IO.Path]::GetFileNameWithoutExtension($csv), (Get-Date))
        }
    }
    $Row | Export-Csv -Path $csv -Append -NoTypeInformation -Encoding utf8
}

function Get-TraceTargets([string]$Verdict, $Checks, $Ctx) {
    # цель -> причина. Для мягких флагов трассируем то, что реально не прошло, а не фиксированный 8.8.8.8
    $targets = [ordered]@{}
    foreach ($flag in $Verdict -split '\+') {
        switch -Regex ($flag) {
            '^LAN_ROUTER$' { $targets[$Ctx.Gateway] = $flag }
            '^PROVIDER' { $targets['77.88.8.8'] = $flag }
            '^INTL_DOWN$' { $targets['8.8.8.8'] = $flag }
            '^(CF_|STEAM_|LOSS$)' {
                $cats = if ($flag -eq 'LOSS') { $null } else { $FlagCats[$flag] }
                $hosts = @($Checks | Where-Object { -not $_.Ok -and $_.Cat -notin @('DNS') + $SideCats -and (-not $cats -or $_.Cat -in $cats) } |
                    ForEach-Object { Get-CheckHost $_ } | Where-Object { $_ } | Select-Object -Unique -First $Cfg.TracesPerFlag)
                foreach ($hostName in $hosts) { if (-not $targets.Contains($hostName)) { $targets[$hostName] = $flag } }
            }
        }
    }
    return $targets
}

function Send-ProblemNotification($Ctx, [string]$Prefix = '') {
    # уведомление о текущем сбое $Ctx.NotifiedVerdict, который идёт с $Ctx.BadSince
    $flag = ($Ctx.NotifiedVerdict -split '\+')[0]
    $isHard = $flag -in $HardVerdicts
    Send-Notification $Ctx.Notifier "netmon: $Prefix$($Ctx.NotifiedVerdict)" ("с {0}: {1}" -f $Ctx.BadSince.Substring(11), $VerdictHelp[$flag]) $(if ($isHard) { 'Error' } else { 'Warning' })
}

function Update-Notification($Ctx, $Row, [bool]$Quiet = $false) {
    # Уведомление, когда сбой держится N циклов подряд, и когда он закончился. Одиночный LOSS не считается.
    # $Quiet (экран заблокирован / только что вышли из сна): состояние ведём как обычно, но ничего не показываем.
    # После разблокировки - одно уведомление, если сбой идёт прямо сейчас; если всё в порядке - ничего
    $wasQuiet = $Ctx.Quiet
    $Ctx.Quiet = $Quiet
    $hiddenNote = if ($Quiet) { ' (не показано: экран заблокирован или выход из сна)' } else { '' }
    $isProblem = $Row.Verdict -ne 'OK' -and $Row.Verdict -ne 'LOSS'
    if (-not $isProblem) {
        if ($Ctx.NotifiedVerdict) {
            $since = [datetime]::ParseExact($Ctx.BadSince, 'yyyy-MM-dd HH:mm:ss', $null)
            $duration = [datetime]::ParseExact($Row.Time, 'yyyy-MM-dd HH:mm:ss', $null) - $since
            if (-not $Quiet) {
                Send-Notification $Ctx.Notifier 'netmon: восстановилось' ("{0} длился {1:hh\:mm\:ss}" -f $Ctx.NotifiedVerdict, $duration) 'Info'
            }
            Write-NetEvent "NOTIFY восстановилось после $($Ctx.NotifiedVerdict), $('{0:hh\:mm\:ss}' -f $duration)$hiddenNote" 'DarkGray' $Row.Time
        }
        $Ctx.BadStreak = 0
        $Ctx.BadSince = ''
        $Ctx.NotifiedVerdict = ''
        # разблокировали, а проблем нет: убираем всё, что могло остаться в Центре уведомлений с прошлого раза
        if ($wasQuiet -and -not $Quiet) { Clear-Notifications $Ctx.Notifier }
        return
    }
    if ($Ctx.BadStreak -eq 0) { $Ctx.BadSince = $Row.Time }
    $Ctx.BadStreak++
    $isHard = ($Row.Verdict -split '\+')[0] -in $HardVerdicts
    $threshold = if ($isHard) { $Cfg.NotifyHardAfter } else { $Cfg.NotifySoftAfter }
    if (-not $Ctx.NotifiedVerdict -and $Ctx.BadStreak -ge $threshold) {
        $Ctx.NotifiedVerdict = $Row.Verdict
        if (-not $Quiet) { Send-ProblemNotification $Ctx }
        Write-NetEvent "NOTIFY $($Row.Verdict)$hiddenNote" 'DarkGray' $Row.Time
    } elseif ($wasQuiet -and -not $Quiet) {
        # разблокировали посреди сбоя: одно уведомление о текущем состоянии вместо накопленной пачки
        if ($Ctx.NotifiedVerdict) {
            Send-ProblemNotification $Ctx 'сейчас '
            Write-NetEvent "NOTIFY после разблокировки: сейчас $($Ctx.NotifiedVerdict)" 'DarkGray' $Row.Time
        } else {
            Clear-Notifications $Ctx.Notifier
        }
    }
}

function Suspend-Monitoring($Ctx, $TrayUi) {
    # пауза из меню трея. Незакрытый сбой "до паузы" молча сбрасываем: что было после, монитор не видел
    $since = Get-Date -Format 'HH:mm'
    Write-NetEvent 'PAUSE мониторинг приостановлен из меню трея' 'Yellow'
    Write-Host "Мониторинг на паузе с $since. Возобновить - через меню значка в трее" -ForegroundColor Yellow
    Clear-Notifications $Ctx.Notifier
    $Ctx.BadStreak = 0
    $Ctx.BadSince = ''
    $Ctx.NotifiedVerdict = ''
    $Ctx.PrevUnexplained = @()
    if ($TrayUi) { $TrayUi.SetPaused($true, "Пауза с $since - мониторинг не идёт") }
}

function Resume-Monitoring($Ctx, $TrayUi) {
    Write-NetEvent 'CONTINUE мониторинг возобновлён из меню трея' 'Cyan'
    Write-Host 'Мониторинг возобновлён' -ForegroundColor Cyan
    if ($TrayUi) { $TrayUi.SetPaused($false, 'Возобновлено, первая проверка...') }
}

function Reset-AfterResume($Ctx, [double]$GapSec) {
    # ПК спал / был в гибернации: сбой "до сна" и сбой "после" - разные события, длительность через сон бессмысленна.
    # Состояние уведомлений сбрасываем молча, старые уведомления убираем, первые циклы после сна не уведомляем
    Write-NetEvent ('RESUME монитор не работал {0:N0} мин (сон/гибернация), уведомления приглушены на {1} цикла' -f ($GapSec / 60), $Cfg.NotifyResumeGrace) 'DarkCyan'
    Clear-Notifications $Ctx.Notifier
    $Ctx.BadStreak = 0
    $Ctx.BadSince = ''
    $Ctx.NotifiedVerdict = ''
    $Ctx.PrevUnexplained = @()
    $Ctx.QuietUntil = $Ctx.Cycle + $Cfg.NotifyResumeGrace
}

function Invoke-Traces($Ctx, $Targets, [string]$Time) {
    # трассировки до целей (цель -> причина), не чаще раза в TraceCooldownS на цель
    foreach ($tgt in $Targets.Keys) {
        $last = $Ctx.LastTrace[$tgt]
        if ($last -and ((Get-Date) - $last).TotalSeconds -lt $Cfg.TraceCooldownS) { continue }
        $Ctx.LastTrace[$tgt] = Get-Date
        $trace = Start-Trace $tgt $Targets[$tgt]
        $Ctx.TraceJobs.Add($trace.Job)
        Write-NetEvent "TRACE $tgt -> $($trace.File)" 'DarkCyan' $Time
    }
}

function Update-ServiceState($Ctx, $Result, [string]$Key) {
    # Событие <ключ сервиса> (APPLE_MUSIC и т.д.) и трассировка не ответивших адресов - когда новое состояние
    # держится 2 цикла подряд: одиночный таймаут одного адреса - шум, как одиночный сбой в LOSS
    $row = $Result.Row
    if (-not ($state = Get-ServiceState $row $Key)) { return }
    if (-not $Ctx.SideStates[$Key]) { $Ctx.SideStates[$Key] = @{ Last = ''; Candidate = '' } }
    $side = $Ctx.SideStates[$Key]
    if ($state -eq $side.Last) { $side.Candidate = ''; return }
    if ($side.Last -and $state -ne $side.Candidate) { $side.Candidate = $state; return }
    $prev = if ($side.Last) { $side.Last } else { 'START' }
    $side.Last = $state
    $side.Candidate = ''
    if ($prev -eq 'START' -and $state -eq 'OK') { return }      # старт в норме - не событие
    $fails = Get-CatFails $row.Fails $Key
    $color = if ($state -eq 'OK') { 'DarkGreen' } else { 'Yellow' }
    Write-NetEvent ('{0} {1} -> {2} ({3}){4}' -f $Key, $prev, $state, (Get-ServiceHelp $Key)[$state], $(if ($fails) { " | $fails" } else { '' })) $color $row.Time
    if ($state -eq 'OK') { return }
    $targets = [ordered]@{}
    $Result.Checks | Where-Object { $_.Cat -eq $Key -and -not $_.Ok } | ForEach-Object { Get-CheckHost $_ } |
        Select-Object -Unique -First $Cfg.TracesPerFlag | ForEach-Object { $targets[$_] = $Key }
    Invoke-Traces $Ctx $targets $row.Time
}

function Update-State($Ctx, $Result, [bool]$Quiet = $false) {
    $row = $Result.Row
    if ($row.Link -ne $Ctx.LastLink) {
        Write-NetEvent "LINK $($Ctx.LastLink) -> $($row.Link) (адаптер '$($Ctx.Alias)')" 'Magenta' $row.Time
        $Ctx.LastLink = $row.Link
    }
    $ipv6State = Get-Ipv6State $row
    if ($ipv6State -and $ipv6State -ne $Ctx.LastIpv6) {
        $prevIpv6 = if ($Ctx.LastIpv6) { $Ctx.LastIpv6 } else { 'START' }
        Write-NetEvent "IPV6 $prevIpv6 -> $ipv6State ($($Ipv6Help[$ipv6State]))" 'DarkGray' $row.Time
        $Ctx.LastIpv6 = $ipv6State
    }
    $prevBase = ($Ctx.LastVerdict -split '\+')[0]
    $recovered = $prevBase -in $HardVerdicts -and $row.Verdict -eq 'OK'
    if ($row.Verdict -ne $Ctx.LastVerdict) {
        $color = if ($row.Verdict -eq 'OK') { 'Green' } else { 'Red' }
        Write-NetEvent "VERDICT $($Ctx.LastVerdict) -> $($row.Verdict) | $($row.Fails)" $color $row.Time
        if ($row.Verdict -ne 'OK' -and $row.Verdict -ne 'LINK_DOWN') {
            Invoke-Traces $Ctx (Get-TraceTargets $row.Verdict $Result.Checks $Ctx) $row.Time
        }
        $Ctx.LastVerdict = $row.Verdict
    }
    foreach ($key in $EnabledServices) { Update-ServiceState $Ctx $Result $key }
    Update-Notification $Ctx $row $Quiet
    if ($recovered -or ($Ctx.Cycle % $Cfg.PublicIpEvery -eq 0)) {
        $ip = Get-PublicIp
        if ($ip -and $ip -ne $Ctx.PublicIp) {
            Write-NetEvent "PUBLIC_IP $($Ctx.PublicIp) -> $ip (переподнялась сессия/NAT у провайдера или роутера)" 'Magenta'
            $Ctx.PublicIp = $ip
        }
    }
    # убираем только свои завершившиеся трассировки (включая упавшие)
    foreach ($job in @($Ctx.TraceJobs | Where-Object { $_.State -notin 'NotStarted', 'Running' })) {
        Remove-Job $job -Force
        $null = $Ctx.TraceJobs.Remove($job)
    }
}

function Write-CycleLine($Row) {
    $color = if ($Row.Verdict -eq 'OK') { 'Green' } elseif (($Row.Verdict -split '\+')[0] -in $HardVerdicts) { 'Red' } else { 'Yellow' }
    $line = '{0} {1,-20} gw {2,-9} ru {3,-9} intl {4,-9} dns {5,-5} cf {6,-9} cf256k {7,-9} steam {8,-9} cm {9}' -f
        $Row.Time.Substring(11), $Row.Verdict, $Row.GW, $Row.RU_PING, $Row.INTL_PING, $Row.DNS.Split(' ')[0],
        $Row.CF_HTTP, $Row.CF_BIG, $Row.STEAM_HTTP, $Row.STEAM_CM
    # дополнительные проверки (на вердикт не влияют) - после черты
    if ($Row.IPV6 -and $Row.IPV6 -ne '-') { $line += " | IPv6 $($Row.IPV6)" }
    foreach ($key in $ServiceNames.Keys) {
        if ($Row.$key -and $Row.$key -ne '-') { $line += " | $($ServiceNames[$key]) $($Row.$key)" }
    }
    Write-Host $line -ForegroundColor $color
    if ($Row.Fails) { Write-Host "         $($Row.Fails)" -ForegroundColor DarkGray }
}

function Show-Status($Rows, [string]$Title) {
    # Итоговая таблица "что работает, что нет" по набору циклов
    $items = @($Rows)
    if (-not $items.Count) { return }
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor Cyan
    Write-Host " $Title (циклов: $($items.Count), $($items[0].Time) .. $($items[-1].Time))" -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor Cyan

    $linkDown = @($items | Where-Object { $_.Link -ne 'Up' }).Count
    $linkState, $linkColor = if ($linkDown -eq 0) { 'РАБОТАЕТ', 'Green' } elseif ($linkDown -eq $items.Count) { 'НЕ РАБОТАЕТ', 'Red' } else { 'ЧАСТИЧНО', 'Yellow' }
    Write-Host ('  {0,-42} {1,-12} {2,4}/{3,-4}' -f 'Сетевая карта (линк)', $linkState, ($items.Count - $linkDown), $items.Count) -ForegroundColor $linkColor

    foreach ($cat in $CatNames.Keys) {
        $okSum = 0
        $totalSum = 0
        $msList = @()
        foreach ($row in $items) {
            if ("$($row.$cat)" -match '^(\d+)/(\d+)(?: (\d+)ms)?') {
                $okSum += [int]$Matches[1]
                $totalSum += [int]$Matches[2]
                if ($Matches[3]) { $msList += [int]$Matches[3] }
            }
        }
        if (-not $totalSum) {
            Write-Host ('  {0,-42} {1}' -f $CatNames[$cat], 'не проверялось') -ForegroundColor DarkGray
            continue
        }
        $state, $color = if ($okSum -eq $totalSum) { 'РАБОТАЕТ', 'Green' } elseif ($okSum -eq 0) { 'НЕ РАБОТАЕТ', 'Red' } else { 'ЧАСТИЧНО', 'Yellow' }
        $avg = if ($msList.Count) { '~{0} ms' -f [int](($msList | Measure-Object -Average).Average) } else { '' }
        Write-Host ('  {0,-42} {1,-12} {2,4}/{3,-4} {4}' -f $CatNames[$cat], $state, $okSum, $totalSum, $avg) -ForegroundColor $color
    }

    Write-Host "`n  Вердикты:" -ForegroundColor Cyan
    foreach ($grp in $items | Group-Object Verdict | Sort-Object Count -Descending) {
        $color = if ($grp.Name -eq 'OK') { 'Green' } elseif (($grp.Name -split '\+')[0] -in $HardVerdicts) { 'Red' } else { 'Yellow' }
        Write-Host ('    {0} - {1} из {2} циклов' -f $grp.Name, $grp.Count, $items.Count) -ForegroundColor $color
        foreach ($flag in $grp.Name -split '\+') {
            if ($flag -ne 'OK' -and $VerdictHelp.Contains($flag)) { Write-Host "        $flag`: $($VerdictHelp[$flag])" }
        }
    }
    $failSamples = $items | Where-Object { $_.Fails } | Select-Object -Last 3
    if ($failSamples) {
        Write-Host "`n  Последние ошибки:" -ForegroundColor Cyan
        foreach ($row in $failSamples) { Write-Host "    $($row.Time.Substring(11)) $($row.Fails)" -ForegroundColor DarkGray }
    }
}

function Invoke-QuickCheck([int]$Cycles = 3) {
    $route = Get-ActiveRoute
    if (-not $route) {
        Write-Host 'Нет маршрута по умолчанию: сетевой линк отсутствует (LINK_DOWN). Кабель / Wi-Fi / роутер' -ForegroundColor Red
        return
    }
    Write-Host 'Подготовка: поиск первого хопа провайдера, список серверов Steam, внешний IP...' -ForegroundColor Cyan
    $summary = [pscustomobject]@{
        IspHop   = Resolve-IspHop $route.Gateway
        SteamCm  = Get-SteamCmEndpoints
        PublicIp = Get-PublicIp
    }
    $ctx = Initialize-Context $summary 'CHECK'
    Write-Host 'Прогревочный цикл...'
    $null = Invoke-Cycle $ctx
    $ctx.PrevUnexplained = @()
    $rows = foreach ($num in 1..$Cycles) {
        $result = Invoke-Cycle $ctx
        Save-CycleRow $result.Row
        Write-CycleLine $result.Row
        $result.Row
        if ($num -lt $Cycles) { Start-Sleep -Seconds 5 }
    }
    Show-Status $rows 'Итог быстрой проверки'
}

function Start-Monitor([int]$Minutes = 0) {
    $lock = Enter-MonitorLock
    if (-not $lock) {
        Write-Host "Мониторинг для $OutDir уже запущен (в трее, автозапуском или в другом окне). Второй экземпляр не стартует." -ForegroundColor Yellow
        Write-Host 'Посмотреть, что он насобирал: пункт 8 (отчёт за N часов) или 12 (HTML-отчёт).'
        return
    }
    $startTime = Get-Date
    $canReadKeys = -not [Console]::IsInputRedirected
    $snapshot = $null
    $ctx = $null
    $trayUi = $null
    $notifyOn = -not $NoNotify -and $Cfg.Notify
    try {
        if ($Tray) {
            Initialize-WindowApi
            $hwnd = [NetmonWindow]::GetConsoleWindow()
            if ($hwnd -ne [IntPtr]::Zero) { [NetmonWindow]::DisableClose($hwnd) }
            Set-ConsoleVisible $false
            # значок появляется первым делом: меню доступно сразу, пока идёт запуск
            $script:TrayUi = $trayUi = New-TrayIcon
        }
        # "Остановить" из меню трея во время запуска: проверяем между шагами, а не ждём первого цикла
        $stopAsked = { Invoke-TrayCommands; $script:TrayStopRequested }
        Update-AutostartLink
        Set-TrayStartup 'сводки по дням и очистка старых данных...'
        Invoke-Cleanup $Retention      # сначала дописывает сводки по дням (data\history), потом чистит
        if (& $stopAsked) { return }
        # при автозапуске сеть может ещё не подняться: ждём маршрут по умолчанию
        if (-not (Get-ActiveRoute)) {
            Set-TrayStartup 'жду подключения к сети...'
            Write-Host 'Нет сети (маршрута по умолчанию), жду подключения... (Q - выход)' -ForegroundColor Yellow
            Write-NetEvent 'WAIT нет маршрута по умолчанию при старте' 'Yellow'
            while (-not (Get-ActiveRoute)) {
                if (Wait-OrQuit 10000 $canReadKeys) { return }
            }
            Start-Sleep -Seconds 5
        }
        # снапшот дописывается в фоне, мониторинг стартует сразу
        Set-TrayStartup 'снапшот сети и список серверов Steam...'
        $snapshot = Start-Snapshot
        if (& $stopAsked) { return }
        $route = Get-ActiveRoute
        Set-TrayStartup 'ищу первый узел провайдера (tracert)...'
        $ispHop = Resolve-IspHop $route.Gateway
        if (& $stopAsked) { return }
        Set-TrayStartup 'внешний IP, роутер, провайдер...'
        $summary = [pscustomobject]@{ IspHop = $ispHop; SteamCm = $snapshot.SteamCm; PublicIp = Get-PublicIp }
        $snapshot.PublicIp = $summary.PublicIp
        $ctx = Initialize-Context $summary
        Register-ShutdownStop
        # в трее уведомления показывает сам значок трея, второй значок не нужен
        $ctx.Notifier = if (-not $Tray) { New-Notifier } elseif ($notifyOn) { $trayUi } else { $null }
        if (& $stopAsked) { return }
        Set-TrayStartup 'прогревочный цикл проверок...'
        Write-Host 'Прогревочный цикл (не пишется в лог: первый запуск HttpClient/TLS даёт ложные таймауты)...'
        $null = Invoke-Cycle $ctx
        Set-TrayStartup 'первый цикл проверок...'
        $ctx.PrevUnexplained = @()
        $limitText = if ($Minutes) { "$Minutes мин" } else { 'до остановки' }
        Write-Host "Мониторинг каждые $IntervalSec с ($limitText), Cloudflare 256 КБ - раз в $CfBigStep цикл(ов). Данные: $OutDir" -ForegroundColor Cyan
        if ($Tray) { Write-Host 'Режим трея: окно можно скрыть/показать левой кнопкой по значку, остановить - через меню значка' -ForegroundColor Cyan }
        else { Write-Host 'Остановить: Q, Esc или Ctrl+C - в конце будет итоговый отчёт' -ForegroundColor Cyan }

        $sessionRows = [System.Collections.Generic.List[object]]::new()
        $monitorStart = Get-Date
        $dailyDay = (Get-Date).Date
        $lastCycleAt = $null
        $resumeGapSec = [Math]::Max(60, $IntervalSec * 4)
        $pausedNow = $false
        if ($canReadKeys) { [Console]::TreatControlCAsInput = $true }
        while ($true) {
            # пауза из меню трея: проверок нет (и трафика тоже), значок и меню работают, отчёты строятся
            if ($script:TrayPaused) {
                if (-not $pausedNow) {
                    Suspend-Monitoring $ctx $trayUi
                    $pausedNow = $true
                }
                if (Wait-OrQuit 1000 $canReadKeys) { break }
                continue
            }
            if ($pausedNow) {
                Resume-Monitoring $ctx $trayUi
                $pausedNow = $false
                $lastCycleAt = $null      # пауза - не сон: RESUME и сброс по разрыву не нужны
            }
            $loopSw = [Diagnostics.Stopwatch]::StartNew()
            # циклы идут каждые $IntervalSec; большой разрыв = ПК спал (во сне скрипт не выполняется)
            if ($lastCycleAt -and ($gapSec = ((Get-Date) - $lastCycleAt).TotalSeconds) -gt $resumeGapSec) { Reset-AfterResume $ctx $gapSec }
            $lastCycleAt = Get-Date
            if ((Get-Date).Date -ne $dailyDay) {
                # раз в сутки: сводка за вчера, чистка и свежий список CM (Steam перераспределяет нагрузку)
                Invoke-Cleanup $Retention
                $freshCm = @(Get-SteamCmEndpoints)
                if (($freshCm -join ',') -ne ($ctx.SteamCm -join ',')) {
                    Write-NetEvent "STEAM_CM список обновлён: $($freshCm -join ',')" 'DarkGray'
                    $ctx.SteamCm = $freshCm
                }
                $dailyDay = (Get-Date).Date
            }
            $route = Get-ActiveRoute
            if (Test-RouteChanged $ctx $route) { $ctx = Update-Context $ctx $route }
            $ctx.Cycle++
            if ($ctx.Cycle % $Cfg.ReprobeEvery -eq 0) { Update-Reachability $ctx }
            $result = Invoke-Cycle $ctx $route
            Save-CycleRow $result.Row
            # итог сеанса нужен только в окне; в трее мониторинг идёт неделями - не копим строки в памяти
            if (-not $Tray) { $sessionRows.Add($result.Row) }
            Write-CycleLine $result.Row
            $quiet = $ctx.Notifier -and ($ctx.Cycle -le $ctx.QuietUntil -or (Test-SessionLocked))
            Update-State $ctx $result $quiet
            Update-TrayStatus $trayUi $result.Row
            if ($snapshot -and (Complete-Snapshot $snapshot)) {
                Write-NetEvent "SNAPSHOT готов: $($snapshot.Dir)" 'DarkGray'
                $snapshot = $null
            }
            if ($Minutes -and ((Get-Date) - $monitorStart).TotalMinutes -ge $Minutes) { break }
            if (Wait-OrQuit ($IntervalSec * 1000 - $loopSw.ElapsedMilliseconds) $canReadKeys) { break }
        }
    } finally {
        if ($canReadKeys) { [Console]::TreatControlCAsInput = $false }
        if ($snapshot) { Stop-Snapshot $snapshot }
        if ($ctx -and $ctx.Notifier -and -not $Tray) { $ctx.Notifier.Visible = $false; $ctx.Notifier.Dispose() }
        Remove-TrayIcon $trayUi
        if ($ctx -and (Test-StopPending)) { Write-NetEvent 'STOP' 'Cyan' }
        $lock.ReleaseMutex()
        $lock.Dispose()
    }
    if ($Tray) { return }      # окно скрыто, итоговый отчёт некому показывать
    Show-Report $startTime -Brief
    Show-Status $sessionRows 'Итог за сеанс мониторинга'
}

# ----------------------------------------------------------------------------------------------------------------
# Report
# ----------------------------------------------------------------------------------------------------------------
function Get-Incidents($Rows, [int]$GapSec) {
    # Rows: отсортированные по Ts строки CSV. Подряд идущие одинаковые не-OK вердикты = один инцидент
    $incidents = [System.Collections.Generic.List[object]]::new()
    $current = $null
    $prevTs = $null
    foreach ($row in $Rows) {
        if ($prevTs -and ($row.Ts - $prevTs).TotalSeconds -gt $GapSec) {
            if ($current) { $current.End = $prevTs; $incidents.Add($current); $current = $null }
            $incidents.Add([pscustomobject]@{ Start = $prevTs; End = $row.Ts; Verdict = 'NO_DATA'; Cycles = 0; Sample = '' })
        }
        if ($row.Verdict -eq 'OK') {
            if ($current) { $current.End = $row.Ts; $incidents.Add($current); $current = $null }
        } elseif ($current -and $current.Verdict -eq $row.Verdict) {
            $current.Cycles++
        } else {
            if ($current) { $current.End = $row.Ts; $incidents.Add($current) }
            $current = [pscustomobject]@{ Start = $row.Ts; End = $null; Verdict = $row.Verdict; Cycles = 1; Sample = $row.Fails }
        }
        $prevTs = $row.Ts
    }
    if ($current) { $current.End = $prevTs; $incidents.Add($current) }
    return , $incidents.ToArray()
}

function Show-Ipv6Report($Rows) {
    # Раздел отчёта про IPv6: на вердикт не влияет, но видно, как он себя вёл и когда мог мешать
    $states = @($Rows | ForEach-Object { Get-Ipv6State $_ } | Where-Object { $_ })
    if (-not $states.Count) { return }
    Write-Host "`nIPv6 (дополнительно, на вердикт и уведомления не влияет):" -ForegroundColor Cyan
    foreach ($grp in $states | Group-Object | Sort-Object Count -Descending) {
        $color = switch ($grp.Name) { 'OK' { 'Green' } 'NO_ADDR' { 'Gray' } default { 'Yellow' } }
        Write-Host ('  {0,-8} {1,6:P1}  {2}' -f $grp.Name, ($grp.Count / $states.Count), $Ipv6Help[$grp.Name]) -ForegroundColor $color
    }
    # периоды DOWN - единственные, когда IPv6 реально может мешать
    $v6Rows = @($Rows | ForEach-Object {
        $state = Get-Ipv6State $_
        [pscustomobject]@{ Ts = $_.Ts; Verdict = $(if ($state -in 'DOWN', 'PARTIAL') { "IPV6_$state" } else { 'OK' }); Fails = '' }
    })
    $periods = Get-Incidents $v6Rows ([Math]::Max(60, $IntervalSec * 4))
    $periods = @($periods | Where-Object Verdict -NE 'NO_DATA')
    $addrChanges = 0
    for ($idx = 1; $idx -lt $states.Count; $idx++) {
        if (($states[$idx] -eq 'NO_ADDR') -ne ($states[$idx - 1] -eq 'NO_ADDR')) { $addrChanges++ }
    }
    Write-Host "  Глобальный IPv6-адрес появлялся/пропадал: $addrChanges раз; периодов, когда адрес был, а IPv6 не работал: $($periods.Count)"
    foreach ($period in $periods | Select-Object -Last 20) {
        Write-Host ('    {0:MM-dd HH:mm:ss} - {1:HH:mm:ss}  {2,10}  {3}' -f $period.Start, $period.End, ($period.End - $period.Start).ToString('d\.hh\:mm\:ss'), $period.Verdict) -ForegroundColor Yellow
    }
}

function Get-RowServices($Rows) {
    # доп. сервисы для сводки / отчёта: включённые сейчас и те, что есть в данных (могли выключить позже)
    $keys = [Collections.Generic.List[string]]::new()
    foreach ($key in $ServiceNames.Keys) {
        if ($key -in $EnabledServices) { $keys.Add($key); continue }
        foreach ($row in $Rows) {
            if ("$($row.$key)" -match '^\d+/\d+') { $keys.Add($key); break }
        }
    }
    return , $keys.ToArray()
}

function Get-ServicePeriods($Rows, [int]$GapSec, [string]$Key) {
    # Периоды, когда доп. сервис не работал (DOWN) или работал частично (PARTIAL от ReportMinLoss циклов подряд),
    # в формате инцидентов history\incidents.csv с классом SIDE и вердиктом <ключ>_DOWN / <ключ>_PARTIAL
    # (в основные сбои и доступность не входят)
    $svcRows = @(foreach ($row in $Rows) {
            $state = Get-ServiceState $row $Key
            [pscustomobject]@{ Ts = $row.Ts; Verdict = $(if ($state -in 'DOWN', 'PARTIAL') { "${Key}_$state" } else { 'OK' }); Fails = Get-CatFails $row.Fails $Key }
        })
    $rawPeriods = Get-Incidents $svcRows $GapSec      # массив целиком (return , ...): сначала в переменную, потом перебор
    $periods = @(foreach ($inc in $rawPeriods) {
            if ($inc.Verdict -eq 'NO_DATA' -or ($inc.Verdict -eq "${Key}_PARTIAL" -and $inc.Cycles -lt $Cfg.ReportMinLoss)) { continue }
            $end = if ($inc.End -gt $inc.Start) { $inc.End } else { $inc.Start.AddSeconds($IntervalSec) }
            [pscustomobject][ordered]@{
                Start       = $inc.Start.ToString('yyyy-MM-dd HH:mm:ss')
                End         = $end.ToString('yyyy-MM-dd HH:mm:ss')
                DurationSec = [int]($end - $inc.Start).TotalSeconds
                Verdict     = $inc.Verdict
                Class       = 'SIDE'
                Cycles      = $inc.Cycles
                Sample      = $inc.Sample
            }
        })
    return , $periods
}

function Show-ServiceReport($Rows, [string]$Key) {
    # Раздел отчёта про доп. сервис: на вердикт не влияет, но видно, когда он не работал и что именно не отвечало
    $states = @($Rows | ForEach-Object { Get-ServiceState $_ $Key } | Where-Object { $_ })
    if (-not $states.Count) { return }
    $help = Get-ServiceHelp $Key
    Write-Host "`n$($ServiceNames[$Key]) (дополнительно, на вердикт и уведомления не влияет):" -ForegroundColor Cyan
    foreach ($grp in $states | Group-Object | Sort-Object Count -Descending) {
        $color = if ($grp.Name -eq 'OK') { 'Green' } else { 'Yellow' }
        Write-Host ('  {0,-8} {1,6:P1}  {2}' -f $grp.Name, ($grp.Count / $states.Count), $help[$grp.Name]) -ForegroundColor $color
    }
    $periods = Get-ServicePeriods $Rows ([Math]::Max(60, $IntervalSec * 4)) $Key
    Write-Host "  Периодов, когда не работал (DOWN) или работал частично (PARTIAL, от $($Cfg.ReportMinLoss) циклов): $($periods.Count)"
    foreach ($period in $periods | Select-Object -Last 20) {
        Write-Host ('    {0} - {1}  {2,10}  {3,-20} {4}' -f $period.Start.Substring(5), $period.End.Substring(11), [timespan]::FromSeconds($period.DurationSec).ToString('d\.hh\:mm\:ss'),
            $period.Verdict, $period.Sample) -ForegroundColor Yellow
    }
}

function Read-CycleRows([datetime]$From, [string[]]$Paths = @()) {
    # строки cycles_*.csv с $From, по времени, с полем Ts и вердиктом без IPV6 (данные старых версий)
    if (-not $Paths.Count) {
        # файлы раньше $From не читаем: дата - в имени файла
        $fromKey = $From.ToString('yyyyMMdd')
        $Paths = @(Get-ChildItem $OutDir -Filter 'cycles_*.csv' -File | Where-Object { $_.Name -notmatch '^cycles_(\d{8})' -or $Matches[1] -ge $fromKey } |
                Sort-Object Name | ForEach-Object FullName)
    }
    $rows = @($Paths | ForEach-Object { Import-Csv $_ } | ForEach-Object {
            $_ | Add-Member -NotePropertyName Ts -NotePropertyValue ([datetime]::ParseExact($_.Time, 'yyyy-MM-dd HH:mm:ss', $null)) -Force
            $_.Verdict = ConvertTo-MainVerdict $_.Verdict
            $_
        } | Where-Object { $_.Ts -ge $From } | Sort-Object Ts)
    return , $rows
}

function Show-Report([datetime]$From, [switch]$Brief) {
    $rows = Read-CycleRows $From
    if (-not $rows.Count) { Write-Host "Нет данных мониторинга с $From в $OutDir"; return }

    $incidents = Get-Incidents $rows ([Math]::Max(60, $IntervalSec * 4))
    $stats = @{}
    foreach ($row in $rows) { $stats[$row.Verdict] = 1 + [int]$stats[$row.Verdict] }

    Write-Host ("`nПериод: {0:yyyy-MM-dd HH:mm} .. {1:yyyy-MM-dd HH:mm}, циклов: {2}" -f $rows[0].Ts, $rows[-1].Ts, $rows.Count) -ForegroundColor Cyan
    Write-Host "`nРаспределение вердиктов:" -ForegroundColor Cyan
    $stats.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object {
        '  {0,-28} {1,6} циклов  {2,6:P1}' -f $_.Key, $_.Value, ($_.Value / $rows.Count)
    } | Write-Host

    $shown = @($incidents | Where-Object { -not ($_.Verdict -eq 'LOSS' -and $_.Cycles -lt $Cfg.ReportMinLoss) })
    $hidden = $incidents.Count - $shown.Count
    $hiddenText = if ($hidden) { ", скрыто коротких LOSS (< $($Cfg.ReportMinLoss) циклов): $hidden" } else { '' }
    Write-Host "`nИнциденты (последние 60$hiddenText):" -ForegroundColor Cyan
    if (-not $shown.Count) { Write-Host '  нет' -ForegroundColor Green }
    $shown | Select-Object -Last 60 | ForEach-Object {
        $dur = $_.End - $_.Start
        $color = if ($_.Verdict -eq 'NO_DATA') { 'DarkGray' } elseif (($_.Verdict -split '\+')[0] -in $HardVerdicts) { 'Red' } else { 'Yellow' }
        Write-Host ('  {0:MM-dd HH:mm:ss} - {1:HH:mm:ss}  {2,10}  {3,-24} {4}' -f $_.Start, $_.End, $dur.ToString('d\.hh\:mm\:ss'), $_.Verdict, $_.Sample) -ForegroundColor $color
    }

    Show-Ipv6Report $rows
    foreach ($key in $ServiceNames.Keys) { Show-ServiceReport $rows $key }

    Write-Host "`nСобытия монитора (линк, маршрут, внешний IP, сон, старт/стоп):" -ForegroundColor Cyan
    if (Test-Path $EventsFile) {
        Get-Content $EventsFile | Where-Object {
            $_ -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)' -and [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $null) -ge $From -and
            $_ -match '^\S+ \S+ (LINK|ROUTE_CHANGE|ROUTE|PUBLIC_IP|START|CHECK|STOP|WAIT|PROBE|RESUME|PAUSE|CONTINUE|ERROR)\b'
        } | ForEach-Object { "  $_" } | Write-Host
    }

    Write-Host "`nWindows: подключения/отключения сети (NetworkProfile 10000/10001):" -ForegroundColor Cyan
    try {
        Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-NetworkProfile/Operational'; Id = 10000, 10001; StartTime = $From } -ErrorAction Stop |
            Sort-Object TimeCreated | ForEach-Object {
                $state = if ($_.Id -eq 10001) { 'ОТКЛЮЧЕНА' } else { 'подключена' }
                '  {0:yyyy-MM-dd HH:mm:ss} {1,-10} {2}' -f $_.TimeCreated, $state, $_.Properties[0].Value
            } | Write-Host
    } catch { Write-Host '  нет событий' }

    if (-not $Brief) {
        Show-Status @($rows[-1]) 'Последнее зафиксированное состояние'
        Show-Status $rows 'Сводка за весь период'
    }
}

function Save-Report([datetime]$From, [string]$Path = '') {
    # Отчёт и на экран, и в текстовый файл (для провайдера). Write-Host попадает в transcript
    if (-not $Path) { $Path = Join-Path $ReportsDir ('report_{0:yyyyMMdd_HHmmss}.txt' -f (Get-Date)) }
    $Path = [IO.Path]::GetFullPath($Path)
    New-Item -ItemType Directory -Force -Path (Split-Path $Path) | Out-Null
    $tmp = [IO.Path]::GetTempFileName()
    Start-Transcript -Path $tmp -UseMinimalHeader -Force | Out-Null
    try { Show-Report $From } finally { Stop-Transcript | Out-Null }
    $lines = @(Get-Content $tmp)
    Remove-Item $tmp -Force
    # transcript обрамляет вывод блоками из звёздочек: шапка (2 линии) и подвал (2 линии)
    $marks = @(for ($idx = 0; $idx -lt $lines.Count; $idx++) { if ($lines[$idx] -match '^\*{10,}$') { $idx } })
    $body = if ($marks.Count -ge 3 -and $marks[2] - $marks[1] -gt 1) { $lines[($marks[1] + 1)..($marks[2] - 1)] } else { $lines }
    Set-Content -Path $Path -Value $body -Encoding utf8BOM
    Write-Host "`nОтчёт сохранён: $Path" -ForegroundColor Green
    return $Path
}

# ----------------------------------------------------------------------------------------------------------------
# История (data\history) и HTML-отчёт
# ----------------------------------------------------------------------------------------------------------------
# Сырые cycles_*.csv хранятся RetentionDays, а сводки в history\ - бессрочно (единицы КБ в день):
#   daily.csv     - строка на день: время мониторинга, доступность, минуты сбоев, доступность каждого участка, IPv6
#   hourly.csv    - строка на час: сколько минут мониторинг работал и сколько из них были сбои ("когда чаще ломается")
#   incidents.csv - строка на сбой: начало, конец, длительность, вердикт, пример ошибок
#   spans.csv     - когда мониторинг работал (для ленты времени: всё остальное - "нет данных")
# основные участки; доп. сервисы добавляются в сводку свои (Get-RowServices): <ключ>_Pct, _CheckedMin, _DownMin, _PartialMin
$HistoryCats = @('GW', 'ISP', 'DNS', 'RU_PING', 'RU_HTTP', 'INTL_PING', 'INTL_HTTP', 'CF_HTTP', 'CF_BIG', 'STEAM_HTTP', 'STEAM_CM')
$ReportEventTypes = (@('LINK', 'ROUTE_CHANGE', 'PUBLIC_IP', 'START', 'STOP', 'WAIT', 'RESUME', 'PAUSE', 'CONTINUE', 'ERROR', 'CSV') + @($ServiceNames.Keys)) -join '|'

function Get-VerdictClass([string]$Verdict) {
    # OK / LOSS (потери, шум) / SOFT (Cloudflare, Steam) / HARD (сеть, роутер, провайдер, DNS, зарубеж) / NO_DATA
    if ($Verdict -in 'OK', 'NO_DATA', 'START') { return $Verdict }
    $flags = @($Verdict -split '\+')
    if ($flags[0] -in $HardVerdicts) { return 'HARD' }
    if (@($flags | Where-Object { $_ -ne 'LOSS' }).Count) { return 'SOFT' }
    return 'LOSS'
}

function Format-Num([double]$Value) {
    # числа в history\*.csv - с точкой, независимо от языка Windows
    return [Math]::Round($Value, 1).ToString([cultureinfo]::InvariantCulture)
}

function Add-RowWeights($Rows, [int]$GapSec) {
    # Sec: сколько секунд "покрывает" цикл - до следующего цикла, а перед дырой в данных - один интервал
    for ($idx = 0; $idx -lt $Rows.Count; $idx++) {
        $weight = $IntervalSec
        if ($idx + 1 -lt $Rows.Count) {
            $delta = ($Rows[$idx + 1].Ts - $Rows[$idx].Ts).TotalSeconds
            if ($delta -ge 0 -and $delta -le $GapSec) { $weight = $delta }
        }
        $Rows[$idx] | Add-Member -NotePropertyName Sec -NotePropertyValue $weight -Force
    }
}

function Get-DayStats($Rows, [int]$GapSec) {
    # Сводка одного дня по строкам cycles (с Ts и Sec): строка daily, строки hourly, инциденты, периоды работы монитора
    $date = $Rows[0].Ts.ToString('yyyy-MM-dd')
    $total = @{ OK = 0.0; LOSS = 0.0; SOFT = 0.0; HARD = 0.0 }
    $hours = @{}
    $catOk = @{}
    $catAll = @{}
    $ipv6Count = [ordered]@{ OK = 0; NO_ADDR = 0; DOWN = 0; PARTIAL = 0 }
    $services = Get-RowServices $Rows
    $sideSec = @{}
    foreach ($key in $services) { $sideSec[$key] = @{ OK = 0.0; DOWN = 0.0; PARTIAL = 0.0 } }
    foreach ($row in $Rows) {
        $cls = Get-VerdictClass $row.Verdict
        if (-not $total.ContainsKey($cls)) { continue }
        $total[$cls] += $row.Sec
        $hour = $row.Ts.Hour
        if (-not $hours.ContainsKey($hour)) { $hours[$hour] = @{ OK = 0.0; LOSS = 0.0; SOFT = 0.0; HARD = 0.0 } }
        $hours[$hour][$cls] += $row.Sec
        foreach ($cat in @($HistoryCats) + $services) {
            if ("$($row.$cat)" -match '^(\d+)/(\d+)') { $catOk[$cat] += [int]$Matches[1]; $catAll[$cat] += [int]$Matches[2] }
        }
        if ($state = Get-Ipv6State $row) { $ipv6Count[$state]++ }
        foreach ($key in $services) {
            if ($sideState = Get-ServiceState $row $key) { $sideSec[$key][$sideState] += $row.Sec }
        }
    }

    $rawIncidents = Get-Incidents $Rows $GapSec
    $incidents = @(foreach ($inc in $rawIncidents) {
            $cls = Get-VerdictClass $inc.Verdict
            if ($cls -eq 'NO_DATA' -or ($cls -eq 'LOSS' -and $inc.Cycles -lt $Cfg.ReportMinLoss)) { continue }
            # сбой из одного цикла перед дырой в данных: длительность - хотя бы один интервал
            $end = if ($inc.End -gt $inc.Start) { $inc.End } else { $inc.Start.AddSeconds($IntervalSec) }
            [pscustomobject][ordered]@{
                Start       = $inc.Start.ToString('yyyy-MM-dd HH:mm:ss')
                End         = $end.ToString('yyyy-MM-dd HH:mm:ss')
                DurationSec = [int]($end - $inc.Start).TotalSeconds
                Verdict     = $inc.Verdict
                Class       = $cls
                Cycles      = $inc.Cycles
                Sample      = $inc.Sample
            }
        })

    $spans = [System.Collections.Generic.List[object]]::new()
    $spanStart = $Rows[0].Ts
    for ($idx = 1; $idx -le $Rows.Count; $idx++) {
        $prev = $Rows[$idx - 1]
        if ($idx -eq $Rows.Count -or ($Rows[$idx].Ts - $prev.Ts).TotalSeconds -gt $GapSec) {
            $spans.Add([pscustomobject][ordered]@{
                    Start = $spanStart.ToString('yyyy-MM-dd HH:mm:ss')
                    End   = $prev.Ts.AddSeconds($prev.Sec).ToString('yyyy-MM-dd HH:mm:ss')
                })
            if ($idx -lt $Rows.Count) { $spanStart = $Rows[$idx].Ts }
        }
    }

    $monitored = $total.OK + $total.LOSS + $total.SOFT + $total.HARD
    $problems = @($incidents | Where-Object Class -In 'HARD', 'SOFT')
    $top = $problems | Group-Object Verdict | Sort-Object { ($_.Group | Measure-Object DurationSec -Sum).Sum } -Descending | Select-Object -First 1
    $longest = if ($problems.Count) { ($problems | Measure-Object DurationSec -Maximum).Maximum } else { 0 }
    $ipv6Total = $ipv6Count.OK + $ipv6Count.NO_ADDR + $ipv6Count.DOWN + $ipv6Count.PARTIAL
    $daily = [ordered]@{
        Date         = $date
        MonitoredMin = Format-Num ($monitored / 60)
        UptimePct    = Format-Num (100 * ($total.OK + $total.LOSS) / [Math]::Max(1, $monitored))
        HardMin      = Format-Num ($total.HARD / 60)
        SoftMin      = Format-Num ($total.SOFT / 60)
        LossMin      = Format-Num ($total.LOSS / 60)
        Incidents    = $problems.Count
        LongestMin   = Format-Num ($longest / 60)
        TopProblem   = $(if ($top) { $top.Name } else { '' })
    }
    foreach ($cat in $HistoryCats) {
        $daily["${cat}_Pct"] = if ($catAll[$cat]) { Format-Num (100 * $catOk[$cat] / $catAll[$cat]) } else { '' }
    }
    foreach ($state in $ipv6Count.Keys) {
        $daily["V6_$state"] = if ($ipv6Total) { Format-Num (100 * $ipv6Count[$state] / $ipv6Total) } else { '' }
    }
    # доп. сервисы: доля успешных проверок, сколько минут проверялся, сколько из них не работал / работал частично;
    # периоды без них - в общий список инцидентов с классом SIDE (основные сбои и доступность их не учитывают)
    foreach ($key in $services) {
        $sec = $sideSec[$key]
        $daily["${key}_Pct"] = if ($catAll[$key]) { Format-Num (100 * $catOk[$key] / $catAll[$key]) } else { '' }
        $daily["${key}_CheckedMin"] = Format-Num (($sec.OK + $sec.DOWN + $sec.PARTIAL) / 60)
        $daily["${key}_DownMin"] = Format-Num ($sec.DOWN / 60)
        $daily["${key}_PartialMin"] = Format-Num ($sec.PARTIAL / 60)
        $incidents = @(@($incidents) + (Get-ServicePeriods $Rows $GapSec $key))
    }
    $incidents = @($incidents | Sort-Object Start)

    $weekday = (([int]$Rows[0].Ts.DayOfWeek + 6) % 7) + 1      # 1 = понедельник ... 7 = воскресенье
    $hourly = @(foreach ($hour in $hours.Keys | Sort-Object) {
            $bucket = $hours[$hour]
            [pscustomobject][ordered]@{
                Date         = $date
                Hour         = $hour
                Weekday      = $weekday
                MonitoredMin = Format-Num (($bucket.OK + $bucket.LOSS + $bucket.SOFT + $bucket.HARD) / 60)
                HardMin      = Format-Num ($bucket.HARD / 60)
                SoftMin      = Format-Num ($bucket.SOFT / 60)
                LossMin      = Format-Num ($bucket.LOSS / 60)
            }
        })
    return [pscustomobject]@{ Daily = [pscustomobject]$daily; Hourly = $hourly; Incidents = $incidents; Spans = $spans.ToArray() }
}

function Save-HistoryRows([string]$Name, $Rows) {
    $items = @($Rows)
    if (-not $items.Count) { return }
    $path = Join-Path $HistoryDir $Name
    if (Test-Path $path) {
        $header = @(((Get-Content $path -TotalCount 1) -split ',') | ForEach-Object { $_.Trim('"') })
        $newColumns = @($items[0].PSObject.Properties.Name | Where-Object { $_ -notin $header })
        if ($newColumns.Count) {
            # новая версия добавила колонки (например, Apple Music): переписываем файл с общим заголовком,
            # у старых строк новые колонки пустые. Через временный файл, чтобы не потерять историю при сбое
            $tmp = "$path.tmp"
            @(Import-Csv $path) + $items | Select-Object (@($header) + $newColumns) | Export-Csv -Path $tmp -NoTypeInformation -Encoding utf8
            Move-Item $tmp $path -Force
            return
        }
        $items = @($items | Select-Object $header)
    }
    $items | Export-Csv -Path $path -Append -NoTypeInformation -Encoding utf8
}

function Update-History {
    # Дописывает в history\ сводки за завершённые дни, которых там ещё нет (сегодняшний день считается на лету в отчёте)
    $dailyFile = Join-Path $HistoryDir 'daily.csv'
    $done = if (Test-Path $dailyFile) { @(Import-Csv $dailyFile | ForEach-Object Date) } else { @() }
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $byDate = @{}
    foreach ($file in Get-ChildItem $OutDir -Filter 'cycles_*.csv' -File) {
        if ($file.Name -notmatch '^cycles_(\d{4})(\d\d)(\d\d)') { continue }
        $iso = '{0}-{1}-{2}' -f $Matches[1], $Matches[2], $Matches[3]
        if ($iso -ge $today -or $iso -in $done) { continue }
        if (-not $byDate.ContainsKey($iso)) { $byDate[$iso] = [System.Collections.Generic.List[string]]::new() }
        $byDate[$iso].Add($file.FullName)
    }
    if (-not $byDate.Count) { return }
    New-Item -ItemType Directory -Force -Path $HistoryDir | Out-Null
    $gapSec = [Math]::Max(60, $IntervalSec * 4)
    foreach ($iso in $byDate.Keys | Sort-Object) {
        $rows = Read-CycleRows ([datetime]::MinValue) $byDate[$iso].ToArray()
        if (-not $rows.Count) { continue }
        Add-RowWeights $rows $gapSec
        $stats = Get-DayStats $rows $gapSec
        Save-HistoryRows 'hourly.csv' $stats.Hourly
        Save-HistoryRows 'incidents.csv' $stats.Incidents
        Save-HistoryRows 'spans.csv' $stats.Spans
        Save-HistoryRows 'daily.csv' @($stats.Daily)      # последним: день считается сохранённым, только когда всё записано
    }
    Write-NetEvent ('HISTORY сводки за {0} дн. сохранены в {1}' -f $byDate.Count, $HistoryDir) 'DarkGray'
}

function Import-HistoryRows([string]$Name, [string]$KeyField, [string]$FromKey, [string[]]$UniqueBy) {
    # строки history\$Name с даты $FromKey; дубли (два экземпляра дописали один день) отбрасываются
    $path = Join-Path $HistoryDir $Name
    if (-not (Test-Path $path)) { return , @() }
    $rows = @(Import-Csv $path | Where-Object { $_.$KeyField.Substring(0, 10) -ge $FromKey } |
            Group-Object $UniqueBy | ForEach-Object { $_.Group[0] })
    return , $rows
}

function Get-History([datetime]$From) {
    # история за период: сохранённые дни + сегодняшний день, посчитанный на лету
    $fromKey = $From.ToString('yyyy-MM-dd')
    $daily = [System.Collections.Generic.List[object]](Import-HistoryRows 'daily.csv' 'Date' $fromKey @('Date'))
    $hourly = [System.Collections.Generic.List[object]](Import-HistoryRows 'hourly.csv' 'Date' $fromKey @('Date', 'Hour'))
    $incidents = [System.Collections.Generic.List[object]](Import-HistoryRows 'incidents.csv' 'Start' $fromKey @('Start', 'Verdict'))
    $spans = [System.Collections.Generic.List[object]](Import-HistoryRows 'spans.csv' 'Start' $fromKey @('Start'))

    $todayFiles = @(Get-ChildItem $OutDir -Filter ('cycles_{0:yyyyMMdd}*.csv' -f (Get-Date)) -File | ForEach-Object FullName)
    $todayKey = (Get-Date).ToString('yyyy-MM-dd')
    if ($todayFiles.Count -and $todayKey -notin $daily.Date) {
        $rows = Read-CycleRows (Get-Date).Date $todayFiles
        if ($rows.Count) {
            $gapSec = [Math]::Max(60, $IntervalSec * 4)
            Add-RowWeights $rows $gapSec
            $stats = Get-DayStats $rows $gapSec
            $daily.Add($stats.Daily)
            foreach ($item in $stats.Hourly) { $hourly.Add($item) }
            foreach ($item in $stats.Incidents) { $incidents.Add($item) }
            foreach ($item in $stats.Spans) { $spans.Add($item) }
        }
    }
    return [pscustomobject]@{
        Daily     = @($daily | Sort-Object Date)
        Hourly    = @($hourly)
        Incidents = @($incidents | Sort-Object Start)
        Spans     = @($spans | Sort-Object Start)
    }
}

function Get-ReportEvents([datetime]$From, [datetime]$To = [datetime]::MaxValue, [string]$Types = $ReportEventTypes) {
    # события events.log для HTML-отчёта: по умолчанию старт/стоп, сон, линк, маршрут, внешний IP, доп. сервисы;
    # подробный отчёт за день берёт все типы (вердикты, трассировки, уведомления)
    if (-not (Test-Path $EventsFile)) { return , @() }
    $fromKey = $From.ToString('yyyy-MM-dd HH:mm:ss')
    $toKey = $To.ToString('yyyy-MM-dd HH:mm:ss')
    $events = @(Get-Content $EventsFile | ForEach-Object {
            if ($_ -match "^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) ($Types)\b ?(.*)$" -and $Matches[1] -ge $fromKey -and $Matches[1] -lt $toKey) {
                [pscustomobject]@{ Time = $Matches[1]; Type = $Matches[2]; Text = $Matches[3] }
            }
        })
    return , $events
}

function Get-LatestRow {
    # последний записанный цикл (для "сейчас" в HTML-отчёте)
    $file = Get-ChildItem $OutDir -Filter 'cycles_*.csv' -File | Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $file) { return $null }
    $row = Import-Csv $file.FullName | Select-Object -Last 1
    if (-not $row) { return $null }
    $verdict = ConvertTo-MainVerdict $row.Verdict
    return [pscustomobject]@{
        Time = $row.Time; Verdict = $verdict; Class = Get-VerdictClass $verdict; Fails = $row.Fails
        Ipv6 = Get-Ipv6State $row
        Side = @(foreach ($key in $ServiceNames.Keys) {
                if ($state = Get-ServiceState $row $key) { [pscustomobject]@{ Name = $ServiceNames[$key]; State = $state } }
            })
    }
}

function Save-HtmlReport([int]$Period = 30, [switch]$Open) {
    # HTML-отчёт одним файлом (без интернета): лента времени, сбои по дням, когда чаще ломается, IPv6, инциденты
    Update-History
    $from = (Get-Date).Date.AddDays(1 - $Period)
    $history = Get-History $from
    if (-not $history.Daily.Count) { Write-Host "Нет данных мониторинга за последние $Period дн. в $OutDir" -ForegroundColor Yellow; return $null }

    $data = New-ReportData 'period' $from (Get-Date).Date $Period
    $data.current = Get-LatestRow
    $data.daily = @($history.Daily)
    $data.hourly = @($history.Hourly)
    $data.incidents = @($history.Incidents)
    $data.spans = @($history.Spans)
    $data.events = Get-ReportEvents $from      # функция отдаёт массив целиком (return , ...): без @(), иначе он вложится
    $path = Write-HtmlReport $data ('report_{0:yyyyMMdd_HHmmss}.html' -f (Get-Date))
    Write-Host "HTML-отчёт за $Period дн.: $path" -ForegroundColor Green
    if ($Open) { Invoke-Item $path }
    return $path
}

function New-ReportData([string]$Kind, [datetime]$From, [datetime]$To, [int]$Period) {
    # общая часть данных HTML-отчёта: период, справочники, названия участков
    $catNames = [ordered]@{}
    foreach ($cat in @($HistoryCats) + @($ServiceNames.Keys)) { $catNames[$cat] = $CatNames[$cat] }
    return [ordered]@{
        mode        = $Kind
        generated   = '{0:yyyy-MM-dd HH:mm:ss}' -f (Get-Date)
        from        = $From.ToString('yyyy-MM-dd')
        to          = $To.ToString('yyyy-MM-dd')
        period      = $Period
        interval    = $IntervalSec
        verdictHelp = $VerdictHelp
        ipv6Help    = $Ipv6Help
        services    = @(foreach ($key in $ServiceNames.Keys) { [ordered]@{ key = $key; name = $ServiceNames[$key]; help = Get-ServiceHelp $key } })
        catNames    = $catNames
        current     = $null
        daily       = @()
        hourly      = @()
        incidents   = @()
        spans       = @()
        events      = @()
    }
}

function Write-HtmlReport($Data, [string]$FileName) {
    # данные -> шаблон -> data\reports\$FileName; возвращает путь
    if (-not (Test-Path $ReportTemplate)) { throw "Нет шаблона отчёта: $ReportTemplate (должен лежать рядом с netmon.ps1)" }
    $json = (ConvertTo-Json -InputObject $Data -Depth 8 -Compress).Replace('</', '<\/')
    $html = (Get-Content $ReportTemplate -Raw -Encoding utf8).Replace('__NETMON_DATA__', $json)
    New-Item -ItemType Directory -Force -Path $ReportsDir | Out-Null
    $path = Join-Path $ReportsDir $FileName
    Set-Content -Path $path -Value $html -Encoding utf8
    return $path
}

function Get-DayTraces($Events) {
    # трассировки дня по событиям TRACE: время, цель, причина (флаг вердикта), имя файла и сам текст tracert
    $flagPattern = (@($VerdictHelp.Keys) + @($ServiceNames.Keys) | Sort-Object Length -Descending) -join '|'
    $traces = @(foreach ($evt in $Events | Where-Object Type -EQ 'TRACE' | Select-Object -Last 100) {
            if ($evt.Text -notmatch '^(\S+) -> (.+)$') { continue }
            $target = $Matches[1]
            $file = $Matches[2].Trim()
            $name = Split-Path $file -Leaf
            $reason = if ($name -match "^\d{8}_\d{6}_($flagPattern)_") { $Matches[1] } else { '' }
            $localFile = Join-Path $TracesDir $name      # папку данных могли перенести: ищем по имени в текущей
            $text = if (Test-Path $localFile) { Get-Content $localFile -Raw -Encoding utf8 } else { '' }
            if ($text.Length -gt 6000) { $text = $text.Substring(0, 6000) }
            [pscustomobject]@{ Time = $evt.Time; Target = $target; Reason = $reason; Name = $name; Text = "$text".Trim() }
        })
    return , $traces
}

function Save-DayHtmlReport([datetime]$Day = (Get-Date).Date, [switch]$Open) {
    # Подробный HTML-отчёт за один день по сырым cycles_*.csv (есть RetentionDays дней): каждая проверка
    # по участкам, задержки, все события дня, трассировки с текстом
    $Day = $Day.Date
    $files = @(Get-ChildItem $OutDir -Filter ('cycles_{0:yyyyMMdd}*.csv' -f $Day) -File | Sort-Object Name | ForEach-Object FullName)
    $rows = if ($files.Count) { Read-CycleRows $Day $files } else { @() }
    $rows = @($rows | Where-Object { $_.Ts -lt $Day.AddDays(1) })
    if (-not $rows.Count) { throw ('Нет данных мониторинга за {0:yyyy-MM-dd} в {1} (сырые данные хранятся {2} дн.)' -f $Day, $OutDir, $Retention) }
    $gapSec = [Math]::Max(60, $IntervalSec * 4)
    Add-RowWeights $rows $gapSec
    $stats = Get-DayStats $rows $gapSec

    $data = New-ReportData 'day' $Day $Day 1
    if ($Day -eq (Get-Date).Date) { $data.current = Get-LatestRow }
    $data.daily = @($stats.Daily)
    $data.hourly = @($stats.Hourly)
    $data.incidents = @($stats.Incidents)
    $data.spans = @($stats.Spans)
    $allEvents = Get-ReportEvents $Day $Day.AddDays(1) '[A-Z_]+'
    $data.events = $allEvents
    $data.traces = Get-DayTraces $allEvents
    # полосы: основные участки, IPv6 и доп. сервисы, которые есть в данных дня или включены сейчас
    $laneCats = @($RowCats | Where-Object { $_ -notin $ServiceNames.Keys }) + (Get-RowServices $rows)
    $laneNames = [ordered]@{}
    foreach ($cat in $laneCats) { $laneNames[$cat] = $CatNames[$cat] }
    $data.laneNames = $laneNames
    $data.gapSec = $gapSec
    # цикл: [секунда от полуночи, вердикт, ячейки категорий в порядке $laneCats..., ошибки]
    $data.cycles = @(foreach ($row in $rows) {
            , (@([int]$row.Ts.TimeOfDay.TotalSeconds, $row.Verdict) + @(foreach ($cat in $laneCats) { "$($row.$cat)" }) + @("$($row.Fails)"))
        })
    $path = Write-HtmlReport $data ('report_day_{0:yyyyMMdd}_{1:yyyyMMdd_HHmmss}.html' -f $Day, (Get-Date))
    Write-Host ('Подробный HTML-отчёт за {0:yyyy-MM-dd}: {1}' -f $Day, $path) -ForegroundColor Green
    if ($Open) { Invoke-Item $path }
    return $path
}

# ----------------------------------------------------------------------------------------------------------------
# Menu
# ----------------------------------------------------------------------------------------------------------------
function Show-Menu {
    Update-AutostartLink
    while ($true) {
        Write-Host ''
        Write-Host '================ netmon: диагностика сети / Steam / РКН ================' -ForegroundColor Cyan
        # главное - наверху (проверка, автозапуск, трей), остальное - под чертой
        Write-Host '  1  Быстрая проверка (~1 мин): что работает, что нет'
        $autostartText = if (Get-AutostartState) { 'ВКЛЮЧЁН - выбрать, чтобы выключить' } else { 'выключен - выбрать, чтобы включить' }
        Write-Host "  2  Автозапуск мониторинга в трее при входе в Windows (сейчас: $autostartText)"
        Write-Host '  3  Запустить мониторинг в трее (без окна, управление - правой кнопкой по значку)'
        Write-Host '  ______________________________ дополнительно ______________________________' -ForegroundColor DarkGray
        Write-Host '  4  Снапшот сети: сохранить маршруты и конфиг (~1.5 мин)'
        Write-Host '  5  Снапшот + pathping: потери на каждом хопе (~5-7 мин)'
        Write-Host '  6  Мониторинг в этом окне до остановки (Q / Esc / Ctrl+C), в конце отчёт'
        Write-Host '  7  Мониторинг в этом окне на N минут, в конце отчёт'
        Write-Host '  8  Отчёт за последние N часов (+ сохраняется в data\reports)'
        Write-Host '  9  Сравнить маршруты двух последних снапшотов'
        Write-Host '  10 Открыть папку с данными'
        $retentionText = if ($Retention -gt 0) { "старше $Retention дн." } else { 'отключена' }
        Write-Host "  11 Очистить старые данные ($retentionText; при мониторинге - автоматически раз в сутки)"
        Write-Host '  12 HTML-отчёт за N дней: лента времени, графики, когда чаще ломается (откроется в браузере)'
        Write-Host '  13 Подробный HTML-отчёт за день: каждая проверка по участкам, задержки, трассировки'
        Write-Host '  0  Выход'
        $choice = (Read-Host 'Выберите пункт').Trim()
        try {
            switch ($choice) {
                '1' { Invoke-QuickCheck 3 }
                '2' { if (Get-AutostartState) { Disable-Autostart } else { Enable-Autostart } }
                '3' { Start-TrayMonitor }
                '4' { $null = Save-Snapshot }
                '5' { $null = Save-Snapshot -WithPathping }
                '6' { Start-Monitor 0 }
                '7' { Start-Monitor (Read-Number 'Сколько минут мониторить' 30) }
                '8' { $null = Save-Report (Get-Date).AddHours(-(Read-Number 'За сколько последних часов' 24)) }
                '9' { Compare-Snapshots }
                '10' { Invoke-Item $OutDir }
                '11' { Invoke-Cleanup $Retention -Loud }
                '12' { $null = Save-HtmlReport (Read-Number 'За сколько последних дней' 30) -Open }
                '13' { $null = Save-DayHtmlReport (Read-Day) -Open }
                '0' { return }
                default { Write-Host 'Нет такого пункта' -ForegroundColor Yellow; continue }
            }
        } catch {
            Write-Host "Ошибка: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
        }
        $null = Read-Host "`nEnter - вернуться в меню"
    }
}

# Подключение через dot-source (тесты: . .\netmon.ps1 -OutDir ...) - только определения функций, без запуска
if ($MyInvocation.InvocationName -eq '.') { return }

$failed = $false
try {
    switch ($Mode) {
        'Menu' { Show-Menu }
        'Check' { Invoke-QuickCheck 3 }
        'Snapshot' { $null = Save-Snapshot -WithPathping:$Deep }
        'Diff' { Compare-Snapshots }
        'Report' {
            $from = if ($Hours -gt 0) { (Get-Date).AddHours(-$Hours) } else { $Since }
            if ($Out) { $null = Save-Report $from $Out } else { Show-Report $from }
        }
        'Html' { $null = Save-HtmlReport $Days -Open }
        'HtmlDay' { $null = Save-DayHtmlReport $Date -Open }
        'Monitor' { Start-Monitor $DurationMin }
        'Tray' { Start-TrayMonitor }
        'AutostartOn' { Enable-Autostart }
        'AutostartOff' { Disable-Autostart }
        'Cleanup' { Invoke-Cleanup $Retention -Loud }
    }
} catch {
    $failed = $true
    Write-Host "Ошибка: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    # в трее окно скрыто: без записи в журнал причина падения потерялась бы
    if ($Tray -or $Mode -eq 'Tray') { try { Write-NetEvent "ERROR $($_.Exception.Message) | $($_.ScriptStackTrace -replace '\s+', ' ')" 'Red' } catch { } }
} finally {
    # окно, открытое только под этот скрипт, иначе закроется сразу и результат не будет виден
    # -Mode Tray запускается из автозапуска со скрытым окном: ждать Enter там некому
    $needPause = ($Mode -ne 'Menu' -or $failed) -and $Mode -ne 'Tray' -and -not $NoPause -and -not [Console]::IsInputRedirected
    if ($needPause -and (Test-OwnConsole)) { $null = Read-Host "`nEnter - закрыть окно" }
}
if ($failed) { exit 1 }
