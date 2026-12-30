[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SourceRoot,

    [Parameter(Mandatory = $true)]
    [string]$CustomZapretArchive
)

$ErrorActionPreference = "Stop"
$SourceRoot = (Resolve-Path -LiteralPath $SourceRoot).Path
$CustomZapretArchive = (Resolve-Path -LiteralPath $CustomZapretArchive).Path

function Get-SourcePath([string]$RelativePath) {
    return Join-Path $SourceRoot $RelativePath
}

function Write-Utf8NoBom([string]$Path, [string]$Content) {
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function Replace-TextOnce([string]$RelativePath, [string]$OldText, [string]$NewText) {
    $path = Get-SourcePath $RelativePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Required source file is missing: $RelativePath"
    }

    $content = [System.IO.File]::ReadAllText($path).Replace("`r`n", "`n").Replace("`r", "`n")
    $old = $OldText.Replace("`r`n", "`n").Replace("`r", "`n")
    $new = $NewText.Replace("`r`n", "`n").Replace("`r", "`n")
    $count = [regex]::Matches($content, [regex]::Escape($old)).Count
    if ($count -ne 1) {
        throw "Patch precondition failed in $RelativePath. Expected one match, found $count."
    }

    $content = $content.Replace($old, $new)
    Write-Utf8NoBom $path $content
}

function Replace-TextIfPresent([string]$RelativePath, [string]$OldText, [string]$NewText) {
    $path = Get-SourcePath $RelativePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }

    $content = [System.IO.File]::ReadAllText($path).Replace("`r`n", "`n").Replace("`r", "`n")
    $old = $OldText.Replace("`r`n", "`n").Replace("`r", "`n")
    $new = $NewText.Replace("`r`n", "`n").Replace("`r", "`n")
    if ($content.Contains($old)) {
        $content = $content.Replace($old, $new)
        Write-Utf8NoBom $path $content
    }
}

function Replace-ProductNameInStringLiterals([string]$RelativePath) {
    $path = Get-SourcePath $RelativePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }

    $content = [System.IO.File]::ReadAllText($path)
    $pattern = '"(?:[^"\\]|\\.)*"'
    $updated = [regex]::Replace($content, $pattern, {
        param($match)
        $match.Value.Replace("NetFix", "BreinDPI")
    })
    if ($updated -cne $content) {
        Write-Utf8NoBom $path $updated
    }
}

Write-Host "Validating custom Zapret archive..."
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [System.IO.Compression.ZipFile]::OpenRead($CustomZapretArchive)
try {
    $entryNames = @($archive.Entries | ForEach-Object { $_.FullName.Replace("\", "/").TrimStart("/") })
    foreach ($required in @("service.bat", "bin/winws2.exe", "general.bat", "utils/test zapret.ps1")) {
        if ($entryNames -notcontains $required) {
            throw "Zapret archive is missing required path: $required"
        }
    }

    $strategyCount = @($entryNames | Where-Object { $_ -match '^general.*\.bat$' }).Count
    if ($strategyCount -lt 20) {
        throw "Expected a full strategy collection; only $strategyCount general*.bat files were found."
    }
    Write-Host "Archive contains $strategyCount general*.bat strategies."

    $serviceEntry = $archive.GetEntry("service.bat")
    if ($null -eq $serviceEntry) { throw "Zapret service.bat was not found." }
    $serviceReader = [System.IO.StreamReader]::new($serviceEntry.Open())
    try { $serviceText = $serviceReader.ReadToEnd() } finally { $serviceReader.Dispose() }
    if ($serviceText.Contains("GITHUB_VERSION_URL=") -or $serviceText.Contains("GITHUB_DOWNLOAD_URL=")) {
        throw "The custom Zapret service.bat still contains Flowseal's package updater. Disable it before embedding this archive."
    }
    if (-not $serviceText.Contains('set "LOCAL_VERSION=2.0.0.1"')) { throw "The custom Zapret package must use the BreinDPI revision version 2.0.0.1." }
    if (-not $serviceText.Contains("Updates for this BreinDPI Zapret package are managed by the BreinDPI application.")) {
        throw "The custom service.bat must show that Zapret package updates are managed by BreinDPI."
    }
}
finally {
    $archive.Dispose()
}
$fallbackDir = Get-SourcePath "Assets/Fallback"
New-Item -ItemType Directory -Force -Path $fallbackDir | Out-Null
$embeddedArchive = Join-Path $fallbackDir "zapret2-fallback.zip"

# Add the maintained NVIDIA domain set to the engine's hostlist-exclude file.
# Zapret hostlist entries also match all subdomains of each listed root domain.
$nvidiaDomainFile = Get-SourcePath "build-config/nvidia-exclude.txt"
if (-not (Test-Path -LiteralPath $nvidiaDomainFile -PathType Leaf)) {
    throw "NVIDIA exclusion list is missing: build-config/nvidia-exclude.txt"
}

$tempWork = Join-Path ([System.IO.Path]::GetTempPath()) ("BreinDPI-Zapret-" + [Guid]::NewGuid().ToString("N"))
$stagingDir = Join-Path $tempWork "payload"
$patchedArchive = Join-Path $tempWork "zapret2-breindpi-2.0.0.2.zip"
New-Item -ItemType Directory -Force -Path $stagingDir | Out-Null
try {
    [System.IO.Compression.ZipFile]::ExtractToDirectory($CustomZapretArchive, $stagingDir)

    $excludePath = Join-Path $stagingDir "lists/list-exclude.txt"
    if (-not (Test-Path -LiteralPath $excludePath -PathType Leaf)) {
        throw "Zapret list-exclude.txt was not found inside the custom archive."
    }

    $excludeLines = [System.Collections.Generic.List[string]]::new()
    $seenDomains = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in [System.IO.File]::ReadAllLines($excludePath)) {
        $domain = $line.Trim()
        if ($domain.Length -gt 0) {
            $excludeLines.Add($domain)
            [void]$seenDomains.Add($domain)
        }
    }

    $nvidiaAdded = 0
    foreach ($line in [System.IO.File]::ReadAllLines($nvidiaDomainFile)) {
        $domain = $line.Trim()
        if ($domain.Length -eq 0) { continue }
        if ($domain -notmatch '^(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Assets/Fallback/metadata.json was not found."
}
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
if ($null -eq $manifest.Zapret2) {
    $manifest | Add-Member -NotePropertyName Zapret2 -NotePropertyValue ([pscustomobject]@{
        Version = "2.0.0.2"
        ReleaseDate = "2026-12-30"
        Sha256 = $zapretHash
    })
}
else {
    $manifest.Zapret2.Version = "2.0.0.2"
    $manifest.Zapret2.ReleaseDate = "2026-12-30"
    $manifest.Zapret2.Sha256 = $zapretHash
}
Write-Utf8NoBom $manifestPath ($manifest | ConvertTo-Json -Depth 10)
Write-Host "Embedded BreinDPI Zapret package 2.0.0.2 SHA-256: $zapretHash"

# Include the custom fallback in source control while retaining the other upstream ignore rules.
$gitIgnorePath = Get-SourcePath ".gitignore"
$gitIgnore = [System.IO.File]::ReadAllText($gitIgnorePath)
$gitIgnore = [regex]::Replace($gitIgnore, '(?m)^Assets/Fallback/zapret2-fallback\.zip\r?\n', '')

# The upstream Visual Studio ignore rule Backup*/ also matches the source-code folder MainWindow/Backups.
# Explicitly unignore this application source folder so its partial classes are committed and compiled.
if (-not $gitIgnore.Contains('!MainWindow/Backups/')) {
    $gitIgnore += @"

# Keep the application's backup UI source files; this is not a generated backup folder.
!MainWindow/Backups/
!MainWindow/Backups/**
"@
}
Write-Utf8NoBom $gitIgnorePath $gitIgnore

# The app's Zapret 2 version picker now exposes only the bundled BreinDPI build.
$nl = [string][char]10
$oldGetAvailable = '    {' + $nl + '        var cache = LoadReleaseCache(generation);'
$newGetAvailable = '    {' + $nl + '        if (generation == ZapretPaths.GenerationV2)' + $nl + '            return WithEmbedded([], null, generation);' + $nl + $nl + '        var cache = LoadReleaseCache(generation);'
Replace-TextOnce "Services/ZapretVersionService.cs" $oldGetAvailable $newGetAvailable

$oldGetLatest = '        var releases = await GetAvailableAsync(false, generation, ct);' + $nl + '        return releases.Releases.FirstOrDefault(r => !r.IsEmbedded)?.Version;'
$newGetLatest = '        var releases = await GetAvailableAsync(false, generation, ct);' + $nl + '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded) ?? releases.Releases.FirstOrDefault();' + $nl + '        return latest?.Version;'
Replace-TextOnce "Services/ZapretVersionService.cs" $oldGetLatest $newGetLatest
Replace-TextOnce "Services/ZapretVersionService.cs" '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded);' '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded) ?? releases.Releases.FirstOrDefault();'

# A clean install defaults to Zapret 2. Existing users with an installed Zapret 1 keep their saved choice.
Replace-TextOnce "Models/DiagModels.cs" '    public int ZapretGeneration { get; set; } = 1;' '    public int ZapretGeneration { get; set; } = 2;'
Replace-TextOnce "Services/ZapretPaths.cs" '    public static int Active { get; set; } = GenerationV1;' '    public static int Active { get; set; } = GenerationV2;'

$oldReconcile = @'
        if (settings.ZapretGeneration == GenerationV2 && !v2Ready && V2FolderLooksDamaged())
        {
            QueueNotice($"В Zapret 2 не хватает {BinaryNameFor(GenerationV2)}. Скорее всего, его удалил антивирус. Добавьте {RootV1} в исключения антивируса и переустановите Zapret 2: настройки → «Zapret».");
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready)
        {
            settings.ZapretGeneration = GenerationV1;
            settings.ZapretPath = v1Ready ? ServiceBatFor(GenerationV1) : settings.ZapretPath;
            notice = v1Ready
                ? "Zapret 2 не найден на компьютере, включён Zapret 1. Установить Zapret 2 можно в настройках."
                : "Zapret 2 не найден на компьютере. Установите Zapret в настройках.";
            QueueNotice(notice);
        }
'@
$newReconcile = @'
        if (settings.ZapretGeneration == GenerationV2 && !v2Ready && v1Ready)
        {
            settings.ZapretGeneration = GenerationV1;
            settings.ZapretPath = ServiceBatFor(GenerationV1);
            notice = "Zapret 2 не найден или повреждён, включён резервный Zapret 1. Переустановить основной Zapret 2 можно в настройках.";
            QueueNotice(notice);
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready && V2FolderLooksDamaged())
        {
            notice = $"В Zapret 2 не хватает {BinaryNameFor(GenerationV2)}. Скорее всего, его удалил антивирус. Добавьте {RootV1} в исключения антивируса и переустановите Zapret 2: настройки → «Zapret».";
            QueueNotice(notice);
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready)
        {
            settings.ZapretPath = ServiceBatFor(GenerationV2);
            notice = "Основной BreinDPI Zapret 2.0.0.1 ещё не установлен. Установите его в настройках → «Zapret».";
            QueueNotice(notice);
        }
'@
Replace-TextOnce "Services/ZapretPaths.cs" $oldReconcile $newReconcile

# Rename the app's public identity without changing internal namespaces or existing NetFix data paths.
$projectPath = Get-SourcePath "NetFix.csproj"
Replace-TextOnce "NetFix.csproj" "<AssemblyName>NetFix</AssemblyName>" "<AssemblyName>BreinDPI</AssemblyName>"
Replace-TextOnce "NetFix.csproj" "<Product>NetFix</Product>" "<Product>BreinDPI</Product>"
Replace-TextOnce "NetFix.csproj" "<Description>NetFix - GUI приложение для обхода блокировок Telegram и Discord</Description>" "<Description>BreinDPI - unofficial NetFix fork with a custom Zapret 2 build</Description>"
Replace-TextOnce "NetFix.csproj" "<Version>1.2.1</Version>" "<Version>1.0.0</Version>"
Replace-TextOnce "NetFix.csproj" "<AssemblyVersion>1.2.1.0</AssemblyVersion>" "<AssemblyVersion>1.0.0.0</AssemblyVersion>"
Replace-TextOnce "NetFix.csproj" "<FileVersion>1.2.1.0</FileVersion>" "<FileVersion>1.0.0.0</FileVersion>"
Replace-TextOnce "NetFix.csproj" "<Copyright>© 2024-2026 rupleide</Copyright>" "<Copyright>BreinDPI modifications; original NetFix copyright remains with rupleide</Copyright>"
$hdPhotoCopyBlock = @'
    <None Include="Assets\Screenshots\hd_phototv.png">
      <CopyToOutputDirectory>PreserveNewest</CopyToOutputDirectory>
    </None>
'@
Replace-TextOnce "NetFix.csproj" $hdPhotoCopyBlock ""
Replace-TextOnce "NetFix.csproj" '    <Resource Include="Assets\Screenshots\hd_phototv.png" />' ""
Replace-TextOnce "NetFix.csproj" '    <Resource Include="Assets\Screenshots\netfix_mobile_banner.jpg" />' ""

# The Screenshots folder contained only upstream promotional/readme images. Runtime code
# no longer references it after removing the mobile banner and its loader.
$screenshotsDir = Get-SourcePath "Assets/Screenshots"
if (Test-Path -LiteralPath $screenshotsDir) {
    Remove-Item -LiteralPath $screenshotsDir -Recurse -Force
}
$projectTarget = Get-SourcePath "BreinDPI.csproj"
if (Test-Path -LiteralPath $projectTarget) {
    Remove-Item -LiteralPath $projectTarget -Force
}
Rename-Item -LiteralPath $projectPath -NewName "BreinDPI.csproj"

$solutionPath = Get-SourcePath "NetFix.sln"
$solution = [System.IO.File]::ReadAllText($solutionPath)
$solution = $solution.Replace('"NetFix", "NetFix.csproj", "{65B277D8-D082-5EE5-A355-CA00026A6535}"', '"BreinDPI", "BreinDPI.csproj", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}"')
$solution = $solution.Replace("{65B277D8-D082-5EE5-A355-CA00026A6535}", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}")
$solution = $solution.Replace("{8793CE6E-4405-4C15-A21F-8703B1B92AD9}", "{B09DA6FC-2B62-48C8-88C9-2DB150B8B8A1}")
if (-not $solution.Contains('"BreinDPI", "BreinDPI.csproj"')) {
    throw "Could not update the solution project identity."
}
Write-Utf8NoBom $solutionPath $solution
$solutionTarget = Get-SourcePath "BreinDPI.sln"
if (Test-Path -LiteralPath $solutionTarget) {
    Remove-Item -LiteralPath $solutionTarget -Force
}
Rename-Item -LiteralPath $solutionPath -NewName "BreinDPI.sln"

# Set a new assembly GUID/Application identity.
$propertiesDir = Get-SourcePath "Properties"
New-Item -ItemType Directory -Force -Path $propertiesDir | Out-Null
Write-Utf8NoBom (Join-Path $propertiesDir "AssemblyInfo.cs") @'
using System.Runtime.InteropServices;

[assembly: Guid("7A0E6F93-CC48-41CF-91D8-8ADACB7B8DA1")]
'@

Replace-TextOnce "app.manifest" 'name="NetFix"' 'name="BreinDPI"'
Replace-TextOnce "MainWindow.xaml" 'Title="NetFix"' 'Title="BreinDPI (fork of NetFix by rupleide)"'

# One-time GPL additional-term notice on first launch.
Replace-TextOnce "App.xaml.cs" '    private const string MutexName = "NetFix_SingleInstance_Mutex";' '    private const string MutexName = "BreinDPI_SingleInstance_Mutex";'
Replace-TextOnce "App.xaml.cs" '    private const string PipeName = "NetFix_SingleInstance_Pipe";' '    private const string PipeName = "BreinDPI_SingleInstance_Pipe";'

$startupAnchor = @'
        if (!isNewInstance)
        {
            if (!e.Args.Contains("--autostart")) SignalExistingInstance();
            Shutdown();
            return;
        }

        System.Windows.Media.Animation.Timeline.DesiredFrameRateProperty.OverrideMetadata(
'@
$startupReplacement = @'
        if (!isNewInstance)
        {
            if (!e.Args.Contains("--autostart")) SignalExistingInstance();
            Shutdown();
            return;
        }

        ShowForkNoticeOnce();

        System.Windows.Media.Animation.Timeline.DesiredFrameRateProperty.OverrideMetadata(
'@
Replace-TextOnce "App.xaml.cs" $startupAnchor $startupReplacement

$noticeMethod = @'
    private static void ShowForkNoticeOnce()
    {
        const string markerName = ".breindpi-fork-notice";
        string appData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "NetFix");
        string markerPath = Path.Combine(appData, markerName);

        try
        {
            if (File.Exists(markerPath)) return;
        }
        catch
        {
        }

        System.Windows.MessageBox.Show(
            "ВНИМАНИЕ! Вы запускаете неофициальный форк программы NetFix. Оригинальный автор (rupleide) не имеет отношения к этой сборке, не гарантирует её безопасность и не оказывает поддержку. Оригинальный чистый NetFix доступен по адресу: github.com/rupleide/NetFix",
            "BreinDPI — уведомление о производной сборке",
            System.Windows.MessageBoxButton.OK,
            System.Windows.MessageBoxImage.Warning);

        try
        {
            Directory.CreateDirectory(appData);
            File.WriteAllText(markerPath, DateTime.UtcNow.ToString("O"));
        }
        catch
        {
        }
    }

'@
$dispatcherAnchor = '    private void OnDispatcherUnhandledException(object sender, System.Windows.Threading.DispatcherUnhandledExceptionEventArgs e)' + $nl + '    {'
Replace-TextOnce "App.xaml.cs" $dispatcherAnchor ($noticeMethod + $dispatcherAnchor)

# Application updates now use this fork's releases, not the original NetFix repository.
Replace-TextOnce "Services/UpdateService.cs" 'private const string GitHubRepo = "rupleide/NetFix";' 'private const string GitHubRepo = "h00042842-rgb/breindpi";'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix/1.0' 'BreinDPI/1.0'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix_Setup.exe' 'BreinDPI_Setup.exe'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix_Setup_{latestTag}.exe' 'BreinDPI_Setup_{latestTag}.exe'

# Translate visible product references in relevant UI files only; code namespaces and data paths stay intact.
foreach ($file in @(
    "MainWindow/Interface/MainWindow.Faq.cs",
    "MainWindow/Interface/MainWindow.Settings.cs",
    "MainWindow/Backups/MainWindow.DataExport.cs",
    "MainWindow/Network/MainWindow.Report.cs",
    "TrayPopup.xaml.cs",
    "Views/UpdateWindow.xaml.cs",
    "MainWindow/Interface/MainWindow.Onboarding.cs",
    "Services/AdminRights.cs",
    "Services/SiteProbe.cs"
)) {
    Replace-ProductNameInStringLiterals $file
}

# Replace original NetFix Telegram-channel promotions in the Mods area with this fork's GitHub support.
$oldModsHomeHelp = @'
        help.Children.Add(FaqLinkRow("TelegramLogoIcon", "Ещё моды - в Telegram-канале NetFix", "Пользователи делятся рабочими стратегиями и списками",
            () => OpenTelegramChannel_Click(this, new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent))));
'@
$newModsHomeHelp = @'
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Предложить мод или стратегию", "Сообщить о рабочем варианте в BreinDPI",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
Replace-TextOnce "MainWindow/Mods/MainWindow.Mods.cs" $oldModsHomeHelp $newModsHomeHelp

$oldModsMore = @'
        more.Children.Add(FaqLinkRow("TelegramLogoIcon", $"{moreTitle} - в Telegram-канале NetFix", "В комментариях пользователи делятся модами",
            () => OpenTelegramChannel_Click(this, new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent))));
'@
$newModsMore = @'
        more.Children.Add(FaqLinkRow("GitHubMarkIcon", $"Предложить: {moreTitle.ToLowerInvariant()}", "Сообщить о новых вариантах в репозитории BreinDPI",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
Replace-TextOnce "MainWindow/Mods/MainWindow.Mods.cs" $oldModsMore $newModsMore

# About panel carries the required permanent fork marker.
Replace-TextOnce "MainWindow/Interface/MainWindow.Settings.cs" '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}";' '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}\n(fork of NetFix by rupleide)";'

# The companion mobile app is an original NetFix promotion and is not part of this fork.
$faqPath = Get-SourcePath "MainWindow/Interface/MainWindow.Faq.cs"
$faq = [System.IO.File]::ReadAllText($faqPath).Replace("`r`n", "`n").Replace("`r", "`n")
$mobilePattern = '(?m)^        FaqContainer\.Children\.Add\(FaqGroupHeader\("NETFIX MOBILE"\)\);\n        FaqContainer\.Children\.Add\(FaqMobileCard\(\)\);\n'
$mobileCount = [regex]::Matches($faq, $mobilePattern).Count
if ($mobileCount -ne 1) {
    throw "Could not locate exactly one original NetFix Mobile promotion in the FAQ. Found $mobileCount."
}
$faq = [regex]::Replace($faq, $mobilePattern, "")
$faq = $faq.Replace("    private enum FaqView { Home, Section, Search, Mobile }", "    private enum FaqView { Home, Section, Search }")

$oldHelp = @'
        help.Children.Add(FaqLinkRow("TelegramLogoIcon", "Написать в поддержку в Telegram", "Поможем разобраться с проблемой", OpenSupportTelegram));
        help.Children.Add(FaqSeparator());
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Создать обращение на GitHub BreinDPI", "Опишите проблему или предложите идею",
            () => OpenUrl("https://github.com/rupleide/BreinDPI/issues")));
'@
$oldHelp = $oldHelp.Replace("`r`n", "`n").Replace("`r", "`n")
$newHelp = @'
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Сообщить о проблеме в BreinDPI", "Опишите проблему или предложите улучшение",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
if (-not $faq.Contains($oldHelp)) {
    throw "Could not locate the original support links in the FAQ."
}
$faq = $faq.Replace($oldHelp, $newHelp)

$startMobile = $faq.IndexOf("    private const double FaqBannerAspect")
$endMobile = $faq.IndexOf("    private Grid FaqInfoRow", $startMobile)
if ($startMobile -lt 0 -or $endMobile -lt 0) {
    throw "Could not locate the unused mobile-promotion implementation in the FAQ."
}
$faq = $faq.Remove($startMobile, $endMobile - $startMobile)

$openTelegram = @'
    private void OpenSupportTelegram()
    {
        try
        {
            NetFix.Services.UserLauncher.Open("tg://resolve?domain=sofirka_hanabi");
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"tg:// не открылся: {ex.Message}");
            OpenUrl("https://t.me/sofirka_hanabi");
        }
    }

'@
$openTelegram = $openTelegram.Replace("`r`n", "`n").Replace("`r", "`n")
$faq = $faq.Replace($openTelegram, "")
Write-Utf8NoBom $faqPath $faq

$mobileBanner = Get-SourcePath "Assets/Screenshots/netfix_mobile_banner.jpg"
if (Test-Path -LiteralPath $mobileBanner) {
    Remove-Item -LiteralPath $mobileBanner -Force
}

# Use this fork's own release page in the update dialog.
Replace-TextOnce "Views/UpdateWindow.xaml.cs" '    private const string ReleasesUrl = "https://github.com/rupleide/BreinDPI/releases";' '    private const string ReleasesUrl = "https://github.com/h00042842-rgb/breindpi/releases";'

# Generate a small original BreinDPI icon; do not ship the original NetFix shield.
Add-Type -AssemblyName System.Drawing
$bitmap = [System.Drawing.Bitmap]::new(256, 256)
$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
$graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$graphics.Clear([System.Drawing.Color]::FromArgb(20, 28, 43))
$borderPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(85, 166, 255), 10)
$graphics.DrawEllipse($borderPen, 18, 18, 220, 220)
$font = [System.Drawing.Font]::new("Segoe UI", 132, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
$brush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::White)
$format = [System.Drawing.StringFormat]::new()
$format.Alignment = [System.Drawing.StringAlignment]::Center
$format.LineAlignment = [System.Drawing.StringAlignment]::Center
$graphics.DrawString("B", $font, $brush, [System.Drawing.RectangleF]::new(20, 18, 216, 220), $format)
$pngStream = [System.IO.MemoryStream]::new()
$bitmap.Save($pngStream, [System.Drawing.Imaging.ImageFormat]::Png)
$pngBytes = $pngStream.ToArray()
$icoStream = [System.IO.MemoryStream]::new()
$writer = [System.IO.BinaryWriter]::new($icoStream)
$writer.Write([UInt16]0)
$writer.Write([UInt16]1)
$writer.Write([UInt16]1)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([UInt16]1)
$writer.Write([UInt16]32)
$writer.Write([UInt32]$pngBytes.Length)
$writer.Write([UInt32]22)
$writer.Write($pngBytes)
[System.IO.File]::WriteAllBytes((Get-SourcePath "Assets/icon.ico"), $icoStream.ToArray())
$writer.Dispose()
$icoStream.Dispose()
$pngStream.Dispose()
$format.Dispose()
$brush.Dispose()
$font.Dispose()
$borderPen.Dispose()
$graphics.Dispose()
$bitmap.Dispose()

# Correctly brand the tray popup without changing its WPF namespace declarations.
Replace-TextOnce "TrayPopup.xaml" '<Run Text="NetFix" FontSize="15"' '<Run Text="BreinDPI" FontSize="15"'
Replace-TextOnce "TrayPopup.xaml" 'Text="Открыть NetFix"' 'Text="Открыть BreinDPI"'
Replace-TextOnce "TrayPopup.xaml" 'Text="Выйти из NetFix"' 'Text="Выйти из BreinDPI"'

# Preserve upstream attribution links, but remove NetFix Mobile promotional UI.

$mainXamlPath = Get-SourcePath "MainWindow.xaml"
$mainXaml = [System.IO.File]::ReadAllText($mainXamlPath).Replace("`r`n", "`n").Replace("`r", "`n")
$mainXaml = $mainXaml.Replace('Text="О NETFIX"', 'Text="О BREINDPI"')
$mainXaml = $mainXaml.Replace('Text="NetFix"', 'Text="BreinDPI"')
$mainXaml = $mainXaml.Replace('Content="NetFix"', 'Content="BreinDPI"')
$mainXaml = $mainXaml.Replace('Text="  by rupleide"', 'Text="  (fork of NetFix by rupleide)"')
$mainXaml = $mainXaml.Replace('Выбери встроенный трек NetFix или свой уровень', 'Выбери встроенный трек BreinDPI или свой уровень')
$mainXaml = $mainXaml.Replace('ТРЕКИ NETFIX', 'ТРЕКИ BREINDPI')
$mainXaml = $mainXaml.Replace('В NetFix нет встроенного VPN!', 'В BreinDPI нет встроенного VPN!')
$mainXaml = $mainXaml.Replace('Играй карты osu!mania в NetFix', 'Играй карты osu!mania в BreinDPI')
$mainXaml = $mainXaml.Replace('NetFix работает только с режимом ', 'BreinDPI работает только с режимом ')
$mainXaml = $mainXaml.Replace('Запускать NetFix вместе с Windows', 'Запускать BreinDPI вместе с Windows')
$mainXaml = $mainXaml.Replace('Для смены NetFix перезапустится', 'Для смены BreinDPI перезапустится')
$mainXaml = $mainXaml.Replace('Обновлять NetFix автоматически', 'Обновлять BreinDPI автоматически')
$mainXaml = $mainXaml.Replace('NetFix откроется того же размера и на том же месте', 'BreinDPI откроется того же размера и на том же месте')
$mainXaml = $mainXaml.Replace('Показывает в профиле, что вы в NetFix или в игре', 'Показывает в профиле, что вы в BreinDPI или в игре')
$mainXaml = $mainXaml.Replace('Выйти из NetFix', 'Выйти из BreinDPI')
$mainXaml = $mainXaml.Replace('В копии: Zapret 1 и 2, TgWsProxy, hosts, DNS и настройки NetFix.', 'В копии: Zapret 1 и 2, TgWsProxy, hosts, DNS и настройки BreinDPI.')

# Redirect legacy promotional Hyperlinks to this fork's GitHub discussions.
$mainXaml = $mainXaml.Replace('Ещё больше .bat стратегий вы можете найти в Telegram-канале ', 'Ещё больше .bat стратегий и обсуждение: ')
$mainXaml = $mainXaml.Replace('Ещё больше готовых списков доменов вы можете найти в Telegram-канале ', 'Готовые списки доменов и обсуждение: ')
$mainXaml = $mainXaml.Replace('Не обнаружено ни одного мода. Добавьте мод или скачайте уже существующие в Telegram-канале ', 'Не обнаружено ни одного мода. Предложите мод или найдите обсуждение: ')
$mainXaml = $mainXaml.Replace('<Hyperlink Click="OpenTelegramChannel_Click"', '<Hyperlink NavigateUri="https://github.com/h00042842-rgb/breindpi/issues" RequestNavigate="Hyperlink_RequestNavigate"')
$mainXaml = $mainXaml.Replace('- в комментариях пользователи делятся своими стратегиями.', '- предложения и обсуждения в репозитории.')
$mainXaml = $mainXaml.Replace('- в комментариях пользователи делятся своими наработками.', '- обсуждайте изменения в репозитории.')
$mainXaml = $mainXaml.Replace('Text="NetFix на GitHub"', 'Text="Исходный проект NetFix"')
$mainXaml = $mainXaml.Replace('Text="Поддержать проект"', 'Text="Поддержать rupleide"')
$mainXaml = $mainXaml.Replace('Content="NetFix"', 'Content="BreinDPI"')
$mainXaml = $mainXaml.Replace('TextBlock x:Name="SettingsAppVersionText" Text="NetFix"', 'TextBlock x:Name="SettingsAppVersionText" Text="BreinDPI"')

$mobileRowPattern = '(?s)<Button[^>]*Click="LinkNetFixMobile_Click">.*?</Button>\s*<Border Height="1" Background="\{DynamicResource Nb_14FFFFFF\}" Margin="10,0,10,0"/>'
$mobileRowMatches = [regex]::Matches($mainXaml, $mobileRowPattern)
if ($mobileRowMatches.Count -ne 1) {
    throw "Expected one NetFix Mobile settings row, found $($mobileRowMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $mobileRowPattern, "", 1)

$oldAboutOriginal = '<TextBlock Text="NetFix сделал rupleide, чтобы обход блокировок на Windows настраивался в пару нажатий. Интерфейс, логика и дизайн - авторская работа."'
$newAboutOriginal = '<TextBlock Text="Оригинальный NetFix разработан rupleide. BreinDPI является неофициальной производной сборкой; изменения и исходный код опубликованы в отдельном репозитории."'
if (-not $mainXaml.Contains($oldAboutOriginal)) { throw "Original NetFix attribution text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutOriginal, $newAboutOriginal)

$oldAboutZapret = '<TextBlock Text="Zapret и TgWsProxy - инструменты разработчика Flowseal. NetFix не претендует на их авторство и использует их как основу: заслуга обхода блокировок принадлежит ему."'
$newAboutZapret = '<TextBlock Text="Zapret и TgWsProxy - сторонние инструменты разработчика Flowseal. Основной движок BreinDPI - пользовательская сборка Zapret 2.0.0; исходный Zapret 1 сохранён как резервный вариант."'
if (-not $mainXaml.Contains($oldAboutZapret)) { throw "Original third-party attribution text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutZapret, $newAboutZapret)

$oldAboutChannel = '<TextBlock Text="В Telegram-канале @NetFixRuBi выходят новые обходы и новости об обновлениях Zapret, TgWsProxy и NetFix."'
$newAboutChannel = '<TextBlock Text="BreinDPI поддерживается отдельно от оригинального NetFix. Исходный код и обновления этой сборки публикуются в репозитории GitHub."'
if (-not $mainXaml.Contains($oldAboutChannel)) { throw "Original NetFix channel promotion was not found." }
$mainXaml = $mainXaml.Replace($oldAboutChannel, $newAboutChannel)

$oldAboutMobile = '<TextBlock Text="Есть и NetFix Mobile, для телефонов и Smart TV на Android." FontFamily="{StaticResource FontText}" FontSize="12.5" Foreground="{StaticResource BrushTextSecondary}" TextWrapping="Wrap" LineHeight="17" Margin="0"/>'
if (-not $mainXaml.Contains($oldAboutMobile)) { throw "Original NetFix Mobile about text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutMobile, "")

# Replace the original NetFix Telegram promotion in the music game with neutral import guidance.
$gameSharePattern = '(?s)<Border Background="\{DynamicResource Nb_FF0F1419\}" CornerRadius="6" Padding="10,8"\s+BorderBrush="\{DynamicResource Nb_FF3B82F6\}" BorderThickness="1" Opacity="0.8">\s*<Grid>.*?</Grid>\s*</Border>'
$gameShareReplacement = @'
                                                     <Border Background="{DynamicResource Nb_FF0F1419}" CornerRadius="6" Padding="10,8"
                                                             BorderBrush="{DynamicResource Nb_FF3B82F6}" BorderThickness="1" Opacity="0.8">
                                                         <Grid>
                                                             <Grid.ColumnDefinitions>
                                                                 <ColumnDefinition Width="Auto"/>
                                                                 <ColumnDefinition Width="*"/>
                                                             </Grid.ColumnDefinitions>
                                                             <Path Grid.Column="0" Data="{StaticResource LucideInfo}"
                                                                   Stroke="{DynamicResource Nb_FF3B82F6}" StrokeThickness="2" Width="14" Height="14"
                                                                   Stretch="Uniform" Margin="0,2,8,0" VerticalAlignment="Top"/>
                                                             <TextBlock Grid.Column="1" FontFamily="Segoe UI" FontSize="11" Foreground="{DynamicResource Nb_FFAAAAAA}"
                                                                        TextWrapping="Wrap" LineHeight="16"
                                                                        Text="Обменивайтесь ZIP/RAR-архивами с пользовательскими уровнями с друзьями. Для загрузки полученного архива используйте кнопку «Загрузить трек»."/>
                                                         </Grid>
                                                     </Border>
'@
$gameShareMatches = [regex]::Matches($mainXaml, $gameSharePattern)
if ($gameShareMatches.Count -ne 1) {
    throw "Expected one original NetFix music-game Telegram promotion, found $($gameShareMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $gameSharePattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $gameShareReplacement }, 1)

# Remove the original NetFix Telegram-channel promotion from settings.
$telegramSettingsPattern = '(?s)<Border Margin="0,14,0,0" Background="\{StaticResource BrushSurface\}" CornerRadius="20" BorderBrush="\{StaticResource BrushBorder\}" BorderThickness="1" Padding="4">\s*<Grid Margin="10,0,10,0" Height="56">.*?Click="OpenTelegramChannel_Click".*?</Grid>\s*</Border>'
$telegramSettingsMatches = [regex]::Matches($mainXaml, $telegramSettingsPattern)
if ($telegramSettingsMatches.Count -ne 1) {
    throw "Expected one original NetFix Telegram channel settings row, found $($telegramSettingsMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $telegramSettingsPattern, "", 1)

Write-Utf8NoBom $mainXamlPath $mainXaml

# Remove the now-unused handler for the original NetFix Telegram channel.
$oldTelegramHandler = @'
    private void OpenTelegramChannel_Click(object s, RoutedEventArgs e)
    {
        try {
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo {
                FileName = "https://t.me/NetFixRuBi",
                UseShellExecute = true
            });
        } catch { }
    }

'@
Replace-TextOnce "MainWindow.xaml.cs" $oldTelegramHandler ""

# Rich Presence buttons now direct users to BreinDPI, not the upstream Telegram channel.
Replace-TextOnce "Services/DiscordRpcService.cs" 'new DiscordRPC.Button { Label = "Открыть GitHub", Url = "https://github.com/rupleide/NetFix" },' 'new DiscordRPC.Button { Label = "Открыть BreinDPI", Url = "https://github.com/h00042842-rgb/breindpi" },'
Replace-TextOnce "Services/DiscordRpcService.cs" 'new DiscordRPC.Button { Label = "Telegram канал", Url = "https://t.me/NetFixRuBi" }' 'new DiscordRPC.Button { Label = "Обсудить BreinDPI", Url = "https://github.com/h00042842-rgb/breindpi/issues" }'

# Keep the built-in DNS preset feed independent from the upstream app repository.
Replace-TextOnce "Services/DnsCatalogService.cs" 'https://cdn.jsdelivr.net/gh/rupleide/NetFix@main/dns-presets.json' 'https://cdn.jsdelivr.net/gh/h00042842-rgb/breindpi@main/dns-presets.json'
Replace-TextOnce "Services/DnsCatalogService.cs" 'https://raw.githubusercontent.com/rupleide/NetFix/main/dns-presets.json' 'https://raw.githubusercontent.com/h00042842-rgb/breindpi/main/dns-presets.json'

# Keep the original NetFix source URL as attribution in the onboarding screen.
Replace-TextOnce "MainWindow/Interface/MainWindow.Onboarding.cs" 'https://github.com/rupleide/BreinDPI"' 'https://github.com/rupleide/NetFix"'

$onboardingPath = Get-SourcePath "MainWindow/Interface/MainWindow.Onboarding.cs"
$onboarding = [System.IO.File]::ReadAllText($onboardingPath).Replace("`r`n", "`n").Replace("`r", "`n")
$oldMobileOnboarding = @'
        var mobile = new Button
        {
            Style = (Style)FindResource("TextLinkButton"),
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 8, 0, 0),
            Content = "BreinDPI Mobile для Android на GitHub"
        };
        mobile.Click += (_, _) => OpenUrl("https://github.com/rupleide/BreinDPIMobile");
        p.Children.Add(mobile);

'@
$oldMobileOnboarding = $oldMobileOnboarding.Replace("`r`n", "`n").Replace("`r", "`n")
if (-not $onboarding.Contains($oldMobileOnboarding)) {
    throw "Original NetFix Mobile onboarding promotion was not found."
}
$onboarding = $onboarding.Replace($oldMobileOnboarding, "")
Write-Utf8NoBom $onboardingPath $onboarding

# Preserve upstream notices and the additional fork terms in the repository.
Copy-Item -LiteralPath (Get-SourcePath "build-config/README.md") -Destination (Get-SourcePath "README.md") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/NOTICE") -Destination (Get-SourcePath "NOTICE") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/UPSTREAM-TERMS.md") -Destination (Get-SourcePath "UPSTREAM-TERMS.md") -Force
$installerDir = Get-SourcePath "installer"
New-Item -ItemType Directory -Force -Path $installerDir | Out-Null
Copy-Item -LiteralPath (Get-SourcePath "build-config/BreinDPI.iss") -Destination (Join-Path $installerDir "BreinDPI.iss") -Force

Write-Host "BreinDPI source patch completed."
Write-Host "Zapret 2.0.0 payload is embedded as BreinDPI package revision 2.0.0.2 with NVIDIA exclusions."
Write-Host "Zapret 1 remains available as the fallback generation."
) {
            throw "Invalid NVIDIA domain in build-config/nvidia-exclude.txt: $domain"
        }
        if ($seenDomains.Add($domain)) {
            $excludeLines.Add($domain)
            $nvidiaAdded++
        }
    }
    [System.IO.File]::WriteAllLines($excludePath, $excludeLines, [System.Text.UTF8Encoding]::new($false))
    Write-Host "NVIDIA exclusions added: $nvidiaAdded; total hostlist-exclude entries: $($excludeLines.Count)."

    # Bump the embedded package revision so installations with the previous 2.0.0.1
    # payload replace it with this updated exclusion list.
    $servicePath = Join-Path $stagingDir "service.bat"
    $serviceText = [System.IO.File]::ReadAllText($servicePath)
    $versionMarker = 'set "LOCAL_VERSION=2.0.0.1"'
    if ([regex]::Matches($serviceText, [regex]::Escape($versionMarker)).Count -ne 1) {
        throw "Expected exactly one Zapret LOCAL_VERSION=2.0.0.1 marker before creating revision 2.0.0.2."
    }
    $serviceText = $serviceText.Replace($versionMarker, 'set "LOCAL_VERSION=2.0.0.2"')
    Write-Utf8NoBom $servicePath $serviceText

    [System.IO.Compression.ZipFile]::CreateFromDirectory(
        $stagingDir,
        $patchedArchive,
        [System.IO.Compression.CompressionLevel]::Optimal,
        $false
    )

    $verifyArchive = [System.IO.Compression.ZipFile]::OpenRead($patchedArchive)
    try {
        $verifyNames = @($verifyArchive.Entries | ForEach-Object { $_.FullName.Replace("\", "/").TrimStart("/") })
        foreach ($required in @("service.bat", "bin/winws2.exe", "general.bat", "lists/list-exclude.txt", "utils/test zapret.ps1")) {
            if ($verifyNames -notcontains $required) {
                throw "Patched Zapret archive is missing required path: $required"
            }
        }
        $verifyServiceEntry = $verifyArchive.GetEntry("service.bat")
        $verifyReader = [System.IO.StreamReader]::new($verifyServiceEntry.Open())
        try { $verifyServiceText = $verifyReader.ReadToEnd() } finally { $verifyReader.Dispose() }
        if (-not $verifyServiceText.Contains('set "LOCAL_VERSION=2.0.0.2"')) {
            throw "Patched Zapret archive does not contain LOCAL_VERSION=2.0.0.2."
        }
        if ($verifyServiceText.Contains("GITHUB_VERSION_URL=") -or $verifyServiceText.Contains("GITHUB_DOWNLOAD_URL=")) {
            throw "Patched Zapret archive unexpectedly contains Flowseal auto-update URLs."
        }
    }
    finally {
        $verifyArchive.Dispose()
    }

    Copy-Item -LiteralPath $patchedArchive -Destination $embeddedArchive -Force
}
finally {
    if (Test-Path -LiteralPath $tempWork) {
        Remove-Item -LiteralPath $tempWork -Recurse -Force
    }
}
$zapretHash = (Get-FileHash -LiteralPath $embeddedArchive -Algorithm SHA256).Hash.ToLowerInvariant()

$manifestPath = Get-SourcePath "Assets/Fallback/metadata.json"
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Assets/Fallback/metadata.json was not found."
}
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
if ($null -eq $manifest.Zapret2) {
    $manifest | Add-Member -NotePropertyName Zapret2 -NotePropertyValue ([pscustomobject]@{
        Version = "2.0.0.2"
        ReleaseDate = "2026-12-30"
        Sha256 = $zapretHash
    })
}
else {
    $manifest.Zapret2.Version = "2.0.0.2"
    $manifest.Zapret2.ReleaseDate = "2026-12-30"
    $manifest.Zapret2.Sha256 = $zapretHash
}
Write-Utf8NoBom $manifestPath ($manifest | ConvertTo-Json -Depth 10)
Write-Host "Embedded BreinDPI Zapret package 2.0.0.2 SHA-256: $zapretHash"

# Include the custom fallback in source control while retaining the other upstream ignore rules.
$gitIgnorePath = Get-SourcePath ".gitignore"
$gitIgnore = [System.IO.File]::ReadAllText($gitIgnorePath)
$gitIgnore = [regex]::Replace($gitIgnore, '(?m)^Assets/Fallback/zapret2-fallback\.zip\r?\n', '')

# The upstream Visual Studio ignore rule Backup*/ also matches the source-code folder MainWindow/Backups.
# Explicitly unignore this application source folder so its partial classes are committed and compiled.
if (-not $gitIgnore.Contains('!MainWindow/Backups/')) {
    $gitIgnore += @"

# Keep the application's backup UI source files; this is not a generated backup folder.
!MainWindow/Backups/
!MainWindow/Backups/**
"@
}
Write-Utf8NoBom $gitIgnorePath $gitIgnore

# The app's Zapret 2 version picker now exposes only the bundled BreinDPI build.
$nl = [string][char]10
$oldGetAvailable = '    {' + $nl + '        var cache = LoadReleaseCache(generation);'
$newGetAvailable = '    {' + $nl + '        if (generation == ZapretPaths.GenerationV2)' + $nl + '            return WithEmbedded([], null, generation);' + $nl + $nl + '        var cache = LoadReleaseCache(generation);'
Replace-TextOnce "Services/ZapretVersionService.cs" $oldGetAvailable $newGetAvailable

$oldGetLatest = '        var releases = await GetAvailableAsync(false, generation, ct);' + $nl + '        return releases.Releases.FirstOrDefault(r => !r.IsEmbedded)?.Version;'
$newGetLatest = '        var releases = await GetAvailableAsync(false, generation, ct);' + $nl + '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded) ?? releases.Releases.FirstOrDefault();' + $nl + '        return latest?.Version;'
Replace-TextOnce "Services/ZapretVersionService.cs" $oldGetLatest $newGetLatest
Replace-TextOnce "Services/ZapretVersionService.cs" '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded);' '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded) ?? releases.Releases.FirstOrDefault();'

# A clean install defaults to Zapret 2. Existing users with an installed Zapret 1 keep their saved choice.
Replace-TextOnce "Models/DiagModels.cs" '    public int ZapretGeneration { get; set; } = 1;' '    public int ZapretGeneration { get; set; } = 2;'
Replace-TextOnce "Services/ZapretPaths.cs" '    public static int Active { get; set; } = GenerationV1;' '    public static int Active { get; set; } = GenerationV2;'

$oldReconcile = @'
        if (settings.ZapretGeneration == GenerationV2 && !v2Ready && V2FolderLooksDamaged())
        {
            QueueNotice($"В Zapret 2 не хватает {BinaryNameFor(GenerationV2)}. Скорее всего, его удалил антивирус. Добавьте {RootV1} в исключения антивируса и переустановите Zapret 2: настройки → «Zapret».");
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready)
        {
            settings.ZapretGeneration = GenerationV1;
            settings.ZapretPath = v1Ready ? ServiceBatFor(GenerationV1) : settings.ZapretPath;
            notice = v1Ready
                ? "Zapret 2 не найден на компьютере, включён Zapret 1. Установить Zapret 2 можно в настройках."
                : "Zapret 2 не найден на компьютере. Установите Zapret в настройках.";
            QueueNotice(notice);
        }
'@
$newReconcile = @'
        if (settings.ZapretGeneration == GenerationV2 && !v2Ready && v1Ready)
        {
            settings.ZapretGeneration = GenerationV1;
            settings.ZapretPath = ServiceBatFor(GenerationV1);
            notice = "Zapret 2 не найден или повреждён, включён резервный Zapret 1. Переустановить основной Zapret 2 можно в настройках.";
            QueueNotice(notice);
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready && V2FolderLooksDamaged())
        {
            notice = $"В Zapret 2 не хватает {BinaryNameFor(GenerationV2)}. Скорее всего, его удалил антивирус. Добавьте {RootV1} в исключения антивируса и переустановите Zapret 2: настройки → «Zapret».";
            QueueNotice(notice);
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready)
        {
            settings.ZapretPath = ServiceBatFor(GenerationV2);
            notice = "Основной BreinDPI Zapret 2.0.0.1 ещё не установлен. Установите его в настройках → «Zapret».";
            QueueNotice(notice);
        }
'@
Replace-TextOnce "Services/ZapretPaths.cs" $oldReconcile $newReconcile

# Rename the app's public identity without changing internal namespaces or existing NetFix data paths.
$projectPath = Get-SourcePath "NetFix.csproj"
Replace-TextOnce "NetFix.csproj" "<AssemblyName>NetFix</AssemblyName>" "<AssemblyName>BreinDPI</AssemblyName>"
Replace-TextOnce "NetFix.csproj" "<Product>NetFix</Product>" "<Product>BreinDPI</Product>"
Replace-TextOnce "NetFix.csproj" "<Description>NetFix - GUI приложение для обхода блокировок Telegram и Discord</Description>" "<Description>BreinDPI - unofficial NetFix fork with a custom Zapret 2 build</Description>"
Replace-TextOnce "NetFix.csproj" "<Version>1.2.1</Version>" "<Version>1.0.0</Version>"
Replace-TextOnce "NetFix.csproj" "<AssemblyVersion>1.2.1.0</AssemblyVersion>" "<AssemblyVersion>1.0.0.0</AssemblyVersion>"
Replace-TextOnce "NetFix.csproj" "<FileVersion>1.2.1.0</FileVersion>" "<FileVersion>1.0.0.0</FileVersion>"
Replace-TextOnce "NetFix.csproj" "<Copyright>© 2024-2026 rupleide</Copyright>" "<Copyright>BreinDPI modifications; original NetFix copyright remains with rupleide</Copyright>"
$hdPhotoCopyBlock = @'
    <None Include="Assets\Screenshots\hd_phototv.png">
      <CopyToOutputDirectory>PreserveNewest</CopyToOutputDirectory>
    </None>
'@
Replace-TextOnce "NetFix.csproj" $hdPhotoCopyBlock ""
Replace-TextOnce "NetFix.csproj" '    <Resource Include="Assets\Screenshots\hd_phototv.png" />' ""
Replace-TextOnce "NetFix.csproj" '    <Resource Include="Assets\Screenshots\netfix_mobile_banner.jpg" />' ""

# The Screenshots folder contained only upstream promotional/readme images. Runtime code
# no longer references it after removing the mobile banner and its loader.
$screenshotsDir = Get-SourcePath "Assets/Screenshots"
if (Test-Path -LiteralPath $screenshotsDir) {
    Remove-Item -LiteralPath $screenshotsDir -Recurse -Force
}
$projectTarget = Get-SourcePath "BreinDPI.csproj"
if (Test-Path -LiteralPath $projectTarget) {
    Remove-Item -LiteralPath $projectTarget -Force
}
Rename-Item -LiteralPath $projectPath -NewName "BreinDPI.csproj"

$solutionPath = Get-SourcePath "NetFix.sln"
$solution = [System.IO.File]::ReadAllText($solutionPath)
$solution = $solution.Replace('"NetFix", "NetFix.csproj", "{65B277D8-D082-5EE5-A355-CA00026A6535}"', '"BreinDPI", "BreinDPI.csproj", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}"')
$solution = $solution.Replace("{65B277D8-D082-5EE5-A355-CA00026A6535}", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}")
$solution = $solution.Replace("{8793CE6E-4405-4C15-A21F-8703B1B92AD9}", "{B09DA6FC-2B62-48C8-88C9-2DB150B8B8A1}")
if (-not $solution.Contains('"BreinDPI", "BreinDPI.csproj"')) {
    throw "Could not update the solution project identity."
}
Write-Utf8NoBom $solutionPath $solution
$solutionTarget = Get-SourcePath "BreinDPI.sln"
if (Test-Path -LiteralPath $solutionTarget) {
    Remove-Item -LiteralPath $solutionTarget -Force
}
Rename-Item -LiteralPath $solutionPath -NewName "BreinDPI.sln"

# Set a new assembly GUID/Application identity.
$propertiesDir = Get-SourcePath "Properties"
New-Item -ItemType Directory -Force -Path $propertiesDir | Out-Null
Write-Utf8NoBom (Join-Path $propertiesDir "AssemblyInfo.cs") @'
using System.Runtime.InteropServices;

[assembly: Guid("7A0E6F93-CC48-41CF-91D8-8ADACB7B8DA1")]
'@

Replace-TextOnce "app.manifest" 'name="NetFix"' 'name="BreinDPI"'
Replace-TextOnce "MainWindow.xaml" 'Title="NetFix"' 'Title="BreinDPI (fork of NetFix by rupleide)"'

# One-time GPL additional-term notice on first launch.
Replace-TextOnce "App.xaml.cs" '    private const string MutexName = "NetFix_SingleInstance_Mutex";' '    private const string MutexName = "BreinDPI_SingleInstance_Mutex";'
Replace-TextOnce "App.xaml.cs" '    private const string PipeName = "NetFix_SingleInstance_Pipe";' '    private const string PipeName = "BreinDPI_SingleInstance_Pipe";'

$startupAnchor = @'
        if (!isNewInstance)
        {
            if (!e.Args.Contains("--autostart")) SignalExistingInstance();
            Shutdown();
            return;
        }

        System.Windows.Media.Animation.Timeline.DesiredFrameRateProperty.OverrideMetadata(
'@
$startupReplacement = @'
        if (!isNewInstance)
        {
            if (!e.Args.Contains("--autostart")) SignalExistingInstance();
            Shutdown();
            return;
        }

        ShowForkNoticeOnce();

        System.Windows.Media.Animation.Timeline.DesiredFrameRateProperty.OverrideMetadata(
'@
Replace-TextOnce "App.xaml.cs" $startupAnchor $startupReplacement

$noticeMethod = @'
    private static void ShowForkNoticeOnce()
    {
        const string markerName = ".breindpi-fork-notice";
        string appData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "NetFix");
        string markerPath = Path.Combine(appData, markerName);

        try
        {
            if (File.Exists(markerPath)) return;
        }
        catch
        {
        }

        System.Windows.MessageBox.Show(
            "ВНИМАНИЕ! Вы запускаете неофициальный форк программы NetFix. Оригинальный автор (rupleide) не имеет отношения к этой сборке, не гарантирует её безопасность и не оказывает поддержку. Оригинальный чистый NetFix доступен по адресу: github.com/rupleide/NetFix",
            "BreinDPI — уведомление о производной сборке",
            System.Windows.MessageBoxButton.OK,
            System.Windows.MessageBoxImage.Warning);

        try
        {
            Directory.CreateDirectory(appData);
            File.WriteAllText(markerPath, DateTime.UtcNow.ToString("O"));
        }
        catch
        {
        }
    }

'@
$dispatcherAnchor = '    private void OnDispatcherUnhandledException(object sender, System.Windows.Threading.DispatcherUnhandledExceptionEventArgs e)' + $nl + '    {'
Replace-TextOnce "App.xaml.cs" $dispatcherAnchor ($noticeMethod + $dispatcherAnchor)

# Application updates now use this fork's releases, not the original NetFix repository.
Replace-TextOnce "Services/UpdateService.cs" 'private const string GitHubRepo = "rupleide/NetFix";' 'private const string GitHubRepo = "h00042842-rgb/breindpi";'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix/1.0' 'BreinDPI/1.0'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix_Setup.exe' 'BreinDPI_Setup.exe'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix_Setup_{latestTag}.exe' 'BreinDPI_Setup_{latestTag}.exe'

# Translate visible product references in relevant UI files only; code namespaces and data paths stay intact.
foreach ($file in @(
    "MainWindow/Interface/MainWindow.Faq.cs",
    "MainWindow/Interface/MainWindow.Settings.cs",
    "MainWindow/Backups/MainWindow.DataExport.cs",
    "MainWindow/Network/MainWindow.Report.cs",
    "TrayPopup.xaml.cs",
    "Views/UpdateWindow.xaml.cs",
    "MainWindow/Interface/MainWindow.Onboarding.cs",
    "Services/AdminRights.cs",
    "Services/SiteProbe.cs"
)) {
    Replace-ProductNameInStringLiterals $file
}

# Replace original NetFix Telegram-channel promotions in the Mods area with this fork's GitHub support.
$oldModsHomeHelp = @'
        help.Children.Add(FaqLinkRow("TelegramLogoIcon", "Ещё моды - в Telegram-канале NetFix", "Пользователи делятся рабочими стратегиями и списками",
            () => OpenTelegramChannel_Click(this, new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent))));
'@
$newModsHomeHelp = @'
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Предложить мод или стратегию", "Сообщить о рабочем варианте в BreinDPI",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
Replace-TextOnce "MainWindow/Mods/MainWindow.Mods.cs" $oldModsHomeHelp $newModsHomeHelp

$oldModsMore = @'
        more.Children.Add(FaqLinkRow("TelegramLogoIcon", $"{moreTitle} - в Telegram-канале NetFix", "В комментариях пользователи делятся модами",
            () => OpenTelegramChannel_Click(this, new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent))));
'@
$newModsMore = @'
        more.Children.Add(FaqLinkRow("GitHubMarkIcon", $"Предложить: {moreTitle.ToLowerInvariant()}", "Сообщить о новых вариантах в репозитории BreinDPI",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
Replace-TextOnce "MainWindow/Mods/MainWindow.Mods.cs" $oldModsMore $newModsMore

# About panel carries the required permanent fork marker.
Replace-TextOnce "MainWindow/Interface/MainWindow.Settings.cs" '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}";' '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}\n(fork of NetFix by rupleide)";'

# The companion mobile app is an original NetFix promotion and is not part of this fork.
$faqPath = Get-SourcePath "MainWindow/Interface/MainWindow.Faq.cs"
$faq = [System.IO.File]::ReadAllText($faqPath).Replace("`r`n", "`n").Replace("`r", "`n")
$mobilePattern = '(?m)^        FaqContainer\.Children\.Add\(FaqGroupHeader\("NETFIX MOBILE"\)\);\n        FaqContainer\.Children\.Add\(FaqMobileCard\(\)\);\n'
$mobileCount = [regex]::Matches($faq, $mobilePattern).Count
if ($mobileCount -ne 1) {
    throw "Could not locate exactly one original NetFix Mobile promotion in the FAQ. Found $mobileCount."
}
$faq = [regex]::Replace($faq, $mobilePattern, "")
$faq = $faq.Replace("    private enum FaqView { Home, Section, Search, Mobile }", "    private enum FaqView { Home, Section, Search }")

$oldHelp = @'
        help.Children.Add(FaqLinkRow("TelegramLogoIcon", "Написать в поддержку в Telegram", "Поможем разобраться с проблемой", OpenSupportTelegram));
        help.Children.Add(FaqSeparator());
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Создать обращение на GitHub BreinDPI", "Опишите проблему или предложите идею",
            () => OpenUrl("https://github.com/rupleide/BreinDPI/issues")));
'@
$oldHelp = $oldHelp.Replace("`r`n", "`n").Replace("`r", "`n")
$newHelp = @'
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Сообщить о проблеме в BreinDPI", "Опишите проблему или предложите улучшение",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
if (-not $faq.Contains($oldHelp)) {
    throw "Could not locate the original support links in the FAQ."
}
$faq = $faq.Replace($oldHelp, $newHelp)

$startMobile = $faq.IndexOf("    private const double FaqBannerAspect")
$endMobile = $faq.IndexOf("    private Grid FaqInfoRow", $startMobile)
if ($startMobile -lt 0 -or $endMobile -lt 0) {
    throw "Could not locate the unused mobile-promotion implementation in the FAQ."
}
$faq = $faq.Remove($startMobile, $endMobile - $startMobile)

$openTelegram = @'
    private void OpenSupportTelegram()
    {
        try
        {
            NetFix.Services.UserLauncher.Open("tg://resolve?domain=sofirka_hanabi");
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"tg:// не открылся: {ex.Message}");
            OpenUrl("https://t.me/sofirka_hanabi");
        }
    }

'@
$openTelegram = $openTelegram.Replace("`r`n", "`n").Replace("`r", "`n")
$faq = $faq.Replace($openTelegram, "")
Write-Utf8NoBom $faqPath $faq

$mobileBanner = Get-SourcePath "Assets/Screenshots/netfix_mobile_banner.jpg"
if (Test-Path -LiteralPath $mobileBanner) {
    Remove-Item -LiteralPath $mobileBanner -Force
}

# Use this fork's own release page in the update dialog.
Replace-TextOnce "Views/UpdateWindow.xaml.cs" '    private const string ReleasesUrl = "https://github.com/rupleide/BreinDPI/releases";' '    private const string ReleasesUrl = "https://github.com/h00042842-rgb/breindpi/releases";'

# Generate a small original BreinDPI icon; do not ship the original NetFix shield.
Add-Type -AssemblyName System.Drawing
$bitmap = [System.Drawing.Bitmap]::new(256, 256)
$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
$graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$graphics.Clear([System.Drawing.Color]::FromArgb(20, 28, 43))
$borderPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(85, 166, 255), 10)
$graphics.DrawEllipse($borderPen, 18, 18, 220, 220)
$font = [System.Drawing.Font]::new("Segoe UI", 132, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
$brush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::White)
$format = [System.Drawing.StringFormat]::new()
$format.Alignment = [System.Drawing.StringAlignment]::Center
$format.LineAlignment = [System.Drawing.StringAlignment]::Center
$graphics.DrawString("B", $font, $brush, [System.Drawing.RectangleF]::new(20, 18, 216, 220), $format)
$pngStream = [System.IO.MemoryStream]::new()
$bitmap.Save($pngStream, [System.Drawing.Imaging.ImageFormat]::Png)
$pngBytes = $pngStream.ToArray()
$icoStream = [System.IO.MemoryStream]::new()
$writer = [System.IO.BinaryWriter]::new($icoStream)
$writer.Write([UInt16]0)
$writer.Write([UInt16]1)
$writer.Write([UInt16]1)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([UInt16]1)
$writer.Write([UInt16]32)
$writer.Write([UInt32]$pngBytes.Length)
$writer.Write([UInt32]22)
$writer.Write($pngBytes)
[System.IO.File]::WriteAllBytes((Get-SourcePath "Assets/icon.ico"), $icoStream.ToArray())
$writer.Dispose()
$icoStream.Dispose()
$pngStream.Dispose()
$format.Dispose()
$brush.Dispose()
$font.Dispose()
$borderPen.Dispose()
$graphics.Dispose()
$bitmap.Dispose()

# Correctly brand the tray popup without changing its WPF namespace declarations.
Replace-TextOnce "TrayPopup.xaml" '<Run Text="NetFix" FontSize="15"' '<Run Text="BreinDPI" FontSize="15"'
Replace-TextOnce "TrayPopup.xaml" 'Text="Открыть NetFix"' 'Text="Открыть BreinDPI"'
Replace-TextOnce "TrayPopup.xaml" 'Text="Выйти из NetFix"' 'Text="Выйти из BreinDPI"'

# Preserve upstream attribution links, but remove NetFix Mobile promotional UI.

$mainXamlPath = Get-SourcePath "MainWindow.xaml"
$mainXaml = [System.IO.File]::ReadAllText($mainXamlPath).Replace("`r`n", "`n").Replace("`r", "`n")
$mainXaml = $mainXaml.Replace('Text="О NETFIX"', 'Text="О BREINDPI"')
$mainXaml = $mainXaml.Replace('Text="NetFix"', 'Text="BreinDPI"')
$mainXaml = $mainXaml.Replace('Content="NetFix"', 'Content="BreinDPI"')
$mainXaml = $mainXaml.Replace('Text="  by rupleide"', 'Text="  (fork of NetFix by rupleide)"')
$mainXaml = $mainXaml.Replace('Выбери встроенный трек NetFix или свой уровень', 'Выбери встроенный трек BreinDPI или свой уровень')
$mainXaml = $mainXaml.Replace('ТРЕКИ NETFIX', 'ТРЕКИ BREINDPI')
$mainXaml = $mainXaml.Replace('В NetFix нет встроенного VPN!', 'В BreinDPI нет встроенного VPN!')
$mainXaml = $mainXaml.Replace('Играй карты osu!mania в NetFix', 'Играй карты osu!mania в BreinDPI')
$mainXaml = $mainXaml.Replace('NetFix работает только с режимом ', 'BreinDPI работает только с режимом ')
$mainXaml = $mainXaml.Replace('Запускать NetFix вместе с Windows', 'Запускать BreinDPI вместе с Windows')
$mainXaml = $mainXaml.Replace('Для смены NetFix перезапустится', 'Для смены BreinDPI перезапустится')
$mainXaml = $mainXaml.Replace('Обновлять NetFix автоматически', 'Обновлять BreinDPI автоматически')
$mainXaml = $mainXaml.Replace('NetFix откроется того же размера и на том же месте', 'BreinDPI откроется того же размера и на том же месте')
$mainXaml = $mainXaml.Replace('Показывает в профиле, что вы в NetFix или в игре', 'Показывает в профиле, что вы в BreinDPI или в игре')
$mainXaml = $mainXaml.Replace('Выйти из NetFix', 'Выйти из BreinDPI')
$mainXaml = $mainXaml.Replace('В копии: Zapret 1 и 2, TgWsProxy, hosts, DNS и настройки NetFix.', 'В копии: Zapret 1 и 2, TgWsProxy, hosts, DNS и настройки BreinDPI.')

# Redirect legacy promotional Hyperlinks to this fork's GitHub discussions.
$mainXaml = $mainXaml.Replace('Ещё больше .bat стратегий вы можете найти в Telegram-канале ', 'Ещё больше .bat стратегий и обсуждение: ')
$mainXaml = $mainXaml.Replace('Ещё больше готовых списков доменов вы можете найти в Telegram-канале ', 'Готовые списки доменов и обсуждение: ')
$mainXaml = $mainXaml.Replace('Не обнаружено ни одного мода. Добавьте мод или скачайте уже существующие в Telegram-канале ', 'Не обнаружено ни одного мода. Предложите мод или найдите обсуждение: ')
$mainXaml = $mainXaml.Replace('<Hyperlink Click="OpenTelegramChannel_Click"', '<Hyperlink NavigateUri="https://github.com/h00042842-rgb/breindpi/issues" RequestNavigate="Hyperlink_RequestNavigate"')
$mainXaml = $mainXaml.Replace('- в комментариях пользователи делятся своими стратегиями.', '- предложения и обсуждения в репозитории.')
$mainXaml = $mainXaml.Replace('- в комментариях пользователи делятся своими наработками.', '- обсуждайте изменения в репозитории.')
$mainXaml = $mainXaml.Replace('Text="NetFix на GitHub"', 'Text="Исходный проект NetFix"')
$mainXaml = $mainXaml.Replace('Text="Поддержать проект"', 'Text="Поддержать rupleide"')
$mainXaml = $mainXaml.Replace('Content="NetFix"', 'Content="BreinDPI"')
$mainXaml = $mainXaml.Replace('TextBlock x:Name="SettingsAppVersionText" Text="NetFix"', 'TextBlock x:Name="SettingsAppVersionText" Text="BreinDPI"')

$mobileRowPattern = '(?s)<Button[^>]*Click="LinkNetFixMobile_Click">.*?</Button>\s*<Border Height="1" Background="\{DynamicResource Nb_14FFFFFF\}" Margin="10,0,10,0"/>'
$mobileRowMatches = [regex]::Matches($mainXaml, $mobileRowPattern)
if ($mobileRowMatches.Count -ne 1) {
    throw "Expected one NetFix Mobile settings row, found $($mobileRowMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $mobileRowPattern, "", 1)

$oldAboutOriginal = '<TextBlock Text="NetFix сделал rupleide, чтобы обход блокировок на Windows настраивался в пару нажатий. Интерфейс, логика и дизайн - авторская работа."'
$newAboutOriginal = '<TextBlock Text="Оригинальный NetFix разработан rupleide. BreinDPI является неофициальной производной сборкой; изменения и исходный код опубликованы в отдельном репозитории."'
if (-not $mainXaml.Contains($oldAboutOriginal)) { throw "Original NetFix attribution text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutOriginal, $newAboutOriginal)

$oldAboutZapret = '<TextBlock Text="Zapret и TgWsProxy - инструменты разработчика Flowseal. NetFix не претендует на их авторство и использует их как основу: заслуга обхода блокировок принадлежит ему."'
$newAboutZapret = '<TextBlock Text="Zapret и TgWsProxy - сторонние инструменты разработчика Flowseal. Основной движок BreinDPI - пользовательская сборка Zapret 2.0.0; исходный Zapret 1 сохранён как резервный вариант."'
if (-not $mainXaml.Contains($oldAboutZapret)) { throw "Original third-party attribution text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutZapret, $newAboutZapret)

$oldAboutChannel = '<TextBlock Text="В Telegram-канале @NetFixRuBi выходят новые обходы и новости об обновлениях Zapret, TgWsProxy и NetFix."'
$newAboutChannel = '<TextBlock Text="BreinDPI поддерживается отдельно от оригинального NetFix. Исходный код и обновления этой сборки публикуются в репозитории GitHub."'
if (-not $mainXaml.Contains($oldAboutChannel)) { throw "Original NetFix channel promotion was not found." }
$mainXaml = $mainXaml.Replace($oldAboutChannel, $newAboutChannel)

$oldAboutMobile = '<TextBlock Text="Есть и NetFix Mobile, для телефонов и Smart TV на Android." FontFamily="{StaticResource FontText}" FontSize="12.5" Foreground="{StaticResource BrushTextSecondary}" TextWrapping="Wrap" LineHeight="17" Margin="0"/>'
if (-not $mainXaml.Contains($oldAboutMobile)) { throw "Original NetFix Mobile about text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutMobile, "")

# Replace the original NetFix Telegram promotion in the music game with neutral import guidance.
$gameSharePattern = '(?s)<Border Background="\{DynamicResource Nb_FF0F1419\}" CornerRadius="6" Padding="10,8"\s+BorderBrush="\{DynamicResource Nb_FF3B82F6\}" BorderThickness="1" Opacity="0.8">\s*<Grid>.*?</Grid>\s*</Border>'
$gameShareReplacement = @'
                                                     <Border Background="{DynamicResource Nb_FF0F1419}" CornerRadius="6" Padding="10,8"
                                                             BorderBrush="{DynamicResource Nb_FF3B82F6}" BorderThickness="1" Opacity="0.8">
                                                         <Grid>
                                                             <Grid.ColumnDefinitions>
                                                                 <ColumnDefinition Width="Auto"/>
                                                                 <ColumnDefinition Width="*"/>
                                                             </Grid.ColumnDefinitions>
                                                             <Path Grid.Column="0" Data="{StaticResource LucideInfo}"
                                                                   Stroke="{DynamicResource Nb_FF3B82F6}" StrokeThickness="2" Width="14" Height="14"
                                                                   Stretch="Uniform" Margin="0,2,8,0" VerticalAlignment="Top"/>
                                                             <TextBlock Grid.Column="1" FontFamily="Segoe UI" FontSize="11" Foreground="{DynamicResource Nb_FFAAAAAA}"
                                                                        TextWrapping="Wrap" LineHeight="16"
                                                                        Text="Обменивайтесь ZIP/RAR-архивами с пользовательскими уровнями с друзьями. Для загрузки полученного архива используйте кнопку «Загрузить трек»."/>
                                                         </Grid>
                                                     </Border>
'@
$gameShareMatches = [regex]::Matches($mainXaml, $gameSharePattern)
if ($gameShareMatches.Count -ne 1) {
    throw "Expected one original NetFix music-game Telegram promotion, found $($gameShareMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $gameSharePattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $gameShareReplacement }, 1)

# Remove the original NetFix Telegram-channel promotion from settings.
$telegramSettingsPattern = '(?s)<Border Margin="0,14,0,0" Background="\{StaticResource BrushSurface\}" CornerRadius="20" BorderBrush="\{StaticResource BrushBorder\}" BorderThickness="1" Padding="4">\s*<Grid Margin="10,0,10,0" Height="56">.*?Click="OpenTelegramChannel_Click".*?</Grid>\s*</Border>'
$telegramSettingsMatches = [regex]::Matches($mainXaml, $telegramSettingsPattern)
if ($telegramSettingsMatches.Count -ne 1) {
    throw "Expected one original NetFix Telegram channel settings row, found $($telegramSettingsMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $telegramSettingsPattern, "", 1)

Write-Utf8NoBom $mainXamlPath $mainXaml

# Remove the now-unused handler for the original NetFix Telegram channel.
$oldTelegramHandler = @'
    private void OpenTelegramChannel_Click(object s, RoutedEventArgs e)
    {
        try {
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo {
                FileName = "https://t.me/NetFixRuBi",
                UseShellExecute = true
            });
        } catch { }
    }

'@
Replace-TextOnce "MainWindow.xaml.cs" $oldTelegramHandler ""

# Rich Presence buttons now direct users to BreinDPI, not the upstream Telegram channel.
Replace-TextOnce "Services/DiscordRpcService.cs" 'new DiscordRPC.Button { Label = "Открыть GitHub", Url = "https://github.com/rupleide/NetFix" },' 'new DiscordRPC.Button { Label = "Открыть BreinDPI", Url = "https://github.com/h00042842-rgb/breindpi" },'
Replace-TextOnce "Services/DiscordRpcService.cs" 'new DiscordRPC.Button { Label = "Telegram канал", Url = "https://t.me/NetFixRuBi" }' 'new DiscordRPC.Button { Label = "Обсудить BreinDPI", Url = "https://github.com/h00042842-rgb/breindpi/issues" }'

# Keep the built-in DNS preset feed independent from the upstream app repository.
Replace-TextOnce "Services/DnsCatalogService.cs" 'https://cdn.jsdelivr.net/gh/rupleide/NetFix@main/dns-presets.json' 'https://cdn.jsdelivr.net/gh/h00042842-rgb/breindpi@main/dns-presets.json'
Replace-TextOnce "Services/DnsCatalogService.cs" 'https://raw.githubusercontent.com/rupleide/NetFix/main/dns-presets.json' 'https://raw.githubusercontent.com/h00042842-rgb/breindpi/main/dns-presets.json'

# Keep the original NetFix source URL as attribution in the onboarding screen.
Replace-TextOnce "MainWindow/Interface/MainWindow.Onboarding.cs" 'https://github.com/rupleide/BreinDPI"' 'https://github.com/rupleide/NetFix"'

$onboardingPath = Get-SourcePath "MainWindow/Interface/MainWindow.Onboarding.cs"
$onboarding = [System.IO.File]::ReadAllText($onboardingPath).Replace("`r`n", "`n").Replace("`r", "`n")
$oldMobileOnboarding = @'
        var mobile = new Button
        {
            Style = (Style)FindResource("TextLinkButton"),
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 8, 0, 0),
            Content = "BreinDPI Mobile для Android на GitHub"
        };
        mobile.Click += (_, _) => OpenUrl("https://github.com/rupleide/BreinDPIMobile");
        p.Children.Add(mobile);

'@
$oldMobileOnboarding = $oldMobileOnboarding.Replace("`r`n", "`n").Replace("`r", "`n")
if (-not $onboarding.Contains($oldMobileOnboarding)) {
    throw "Original NetFix Mobile onboarding promotion was not found."
}
$onboarding = $onboarding.Replace($oldMobileOnboarding, "")
Write-Utf8NoBom $onboardingPath $onboarding

# Preserve upstream notices and the additional fork terms in the repository.
Copy-Item -LiteralPath (Get-SourcePath "build-config/README.md") -Destination (Get-SourcePath "README.md") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/NOTICE") -Destination (Get-SourcePath "NOTICE") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/UPSTREAM-TERMS.md") -Destination (Get-SourcePath "UPSTREAM-TERMS.md") -Force
$installerDir = Get-SourcePath "installer"
New-Item -ItemType Directory -Force -Path $installerDir | Out-Null
Copy-Item -LiteralPath (Get-SourcePath "build-config/BreinDPI.iss") -Destination (Join-Path $installerDir "BreinDPI.iss") -Force

Write-Host "BreinDPI source patch completed."
Write-Host "Zapret 2.0.0 payload is embedded as BreinDPI package revision 2.0.0.2 with NVIDIA exclusions."
Write-Host "Zapret 1 remains available as the fallback generation."
) {
            throw "Invalid NVIDIA domain in build-config/nvidia-exclude.txt: $domain"
        }
        if ($seenDomains.Add($domain)) {
            $excludeLines.Add($domain)
            $nvidiaAdded++
        }
    }

    [System.IO.File]::WriteAllLines($excludePath, $excludeLines, [System.Text.UTF8Encoding]::new($false))
    Write-Host "NVIDIA exclusions added: $nvidiaAdded; total hostlist-exclude entries: $($excludeLines.Count)."

    # Bump the embedded package revision so installations with the previous 2.0.0.1
    # payload replace it with this updated exclusion list.
    $servicePath = Join-Path $stagingDir "service.bat"
    $serviceText = [System.IO.File]::ReadAllText($servicePath)
    $versionMarker = 'set "LOCAL_VERSION=2.0.0.1"'
    if ([regex]::Matches($serviceText, [regex]::Escape($versionMarker)).Count -ne 1) {
        throw "Expected exactly one Zapret LOCAL_VERSION=2.0.0.1 marker before creating revision 2.0.0.2."
    }
    $serviceText = $serviceText.Replace($versionMarker, 'set "LOCAL_VERSION=2.0.0.2"')
    Write-Utf8NoBom $servicePath $serviceText

    [System.IO.Compression.ZipFile]::CreateFromDirectory(
        $stagingDir,
        $patchedArchive,
        [System.IO.Compression.CompressionLevel]::Optimal,
        $false
    )

    $verifyArchive = [System.IO.Compression.ZipFile]::OpenRead($patchedArchive)
    try {
        $verifyNames = @($verifyArchive.Entries | ForEach-Object { $_.FullName.Replace("\", "/").TrimStart("/") })
        foreach ($required in @("service.bat", "bin/winws2.exe", "general.bat", "lists/list-exclude.txt", "utils/test zapret.ps1")) {
            if ($verifyNames -notcontains $required) {
                throw "Patched Zapret archive is missing required path: $required"
            }
        }
        $verifyServiceEntry = $verifyArchive.GetEntry("service.bat")
        $verifyReader = [System.IO.StreamReader]::new($verifyServiceEntry.Open())
        try { $verifyServiceText = $verifyReader.ReadToEnd() } finally { $verifyReader.Dispose() }
        if (-not $verifyServiceText.Contains('set "LOCAL_VERSION=2.0.0.2"')) {
            throw "Patched Zapret archive does not contain LOCAL_VERSION=2.0.0.2."
        }
        if ($verifyServiceText.Contains("GITHUB_VERSION_URL=") -or $verifyServiceText.Contains("GITHUB_DOWNLOAD_URL=")) {
            throw "Patched Zapret archive unexpectedly contains Flowseal auto-update URLs."
        }
    }
    finally {
        $verifyArchive.Dispose()
    }

    Copy-Item -LiteralPath $patchedArchive -Destination $embeddedArchive -Force
}
finally {
    if (Test-Path -LiteralPath $tempWork) {
        Remove-Item -LiteralPath $tempWork -Recurse -Force
    }
}
$zapretHash = (Get-FileHash -LiteralPath $embeddedArchive -Algorithm SHA256).Hash.ToLowerInvariant()

$manifestPath = Get-SourcePath "Assets/Fallback/metadata.json"
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Assets/Fallback/metadata.json was not found."
}
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
if ($null -eq $manifest.Zapret2) {
    $manifest | Add-Member -NotePropertyName Zapret2 -NotePropertyValue ([pscustomobject]@{
        Version = "2.0.0.2"
        ReleaseDate = "2026-12-30"
        Sha256 = $zapretHash
    })
}
else {
    $manifest.Zapret2.Version = "2.0.0.2"
    $manifest.Zapret2.ReleaseDate = "2026-12-30"
    $manifest.Zapret2.Sha256 = $zapretHash
}
Write-Utf8NoBom $manifestPath ($manifest | ConvertTo-Json -Depth 10)
Write-Host "Embedded BreinDPI Zapret package 2.0.0.2 SHA-256: $zapretHash"

# Include the custom fallback in source control while retaining the other upstream ignore rules.
$gitIgnorePath = Get-SourcePath ".gitignore"
$gitIgnore = [System.IO.File]::ReadAllText($gitIgnorePath)
$gitIgnore = [regex]::Replace($gitIgnore, '(?m)^Assets/Fallback/zapret2-fallback\.zip\r?\n', '')

# The upstream Visual Studio ignore rule Backup*/ also matches the source-code folder MainWindow/Backups.
# Explicitly unignore this application source folder so its partial classes are committed and compiled.
if (-not $gitIgnore.Contains('!MainWindow/Backups/')) {
    $gitIgnore += @"

# Keep the application's backup UI source files; this is not a generated backup folder.
!MainWindow/Backups/
!MainWindow/Backups/**
"@
}
Write-Utf8NoBom $gitIgnorePath $gitIgnore

# The app's Zapret 2 version picker now exposes only the bundled BreinDPI build.
$nl = [string][char]10
$oldGetAvailable = '    {' + $nl + '        var cache = LoadReleaseCache(generation);'
$newGetAvailable = '    {' + $nl + '        if (generation == ZapretPaths.GenerationV2)' + $nl + '            return WithEmbedded([], null, generation);' + $nl + $nl + '        var cache = LoadReleaseCache(generation);'
Replace-TextOnce "Services/ZapretVersionService.cs" $oldGetAvailable $newGetAvailable

$oldGetLatest = '        var releases = await GetAvailableAsync(false, generation, ct);' + $nl + '        return releases.Releases.FirstOrDefault(r => !r.IsEmbedded)?.Version;'
$newGetLatest = '        var releases = await GetAvailableAsync(false, generation, ct);' + $nl + '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded) ?? releases.Releases.FirstOrDefault();' + $nl + '        return latest?.Version;'
Replace-TextOnce "Services/ZapretVersionService.cs" $oldGetLatest $newGetLatest
Replace-TextOnce "Services/ZapretVersionService.cs" '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded);' '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded) ?? releases.Releases.FirstOrDefault();'

# A clean install defaults to Zapret 2. Existing users with an installed Zapret 1 keep their saved choice.
Replace-TextOnce "Models/DiagModels.cs" '    public int ZapretGeneration { get; set; } = 1;' '    public int ZapretGeneration { get; set; } = 2;'
Replace-TextOnce "Services/ZapretPaths.cs" '    public static int Active { get; set; } = GenerationV1;' '    public static int Active { get; set; } = GenerationV2;'

$oldReconcile = @'
        if (settings.ZapretGeneration == GenerationV2 && !v2Ready && V2FolderLooksDamaged())
        {
            QueueNotice($"В Zapret 2 не хватает {BinaryNameFor(GenerationV2)}. Скорее всего, его удалил антивирус. Добавьте {RootV1} в исключения антивируса и переустановите Zapret 2: настройки → «Zapret».");
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready)
        {
            settings.ZapretGeneration = GenerationV1;
            settings.ZapretPath = v1Ready ? ServiceBatFor(GenerationV1) : settings.ZapretPath;
            notice = v1Ready
                ? "Zapret 2 не найден на компьютере, включён Zapret 1. Установить Zapret 2 можно в настройках."
                : "Zapret 2 не найден на компьютере. Установите Zapret в настройках.";
            QueueNotice(notice);
        }
'@
$newReconcile = @'
        if (settings.ZapretGeneration == GenerationV2 && !v2Ready && v1Ready)
        {
            settings.ZapretGeneration = GenerationV1;
            settings.ZapretPath = ServiceBatFor(GenerationV1);
            notice = "Zapret 2 не найден или повреждён, включён резервный Zapret 1. Переустановить основной Zapret 2 можно в настройках.";
            QueueNotice(notice);
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready && V2FolderLooksDamaged())
        {
            notice = $"В Zapret 2 не хватает {BinaryNameFor(GenerationV2)}. Скорее всего, его удалил антивирус. Добавьте {RootV1} в исключения антивируса и переустановите Zapret 2: настройки → «Zapret».";
            QueueNotice(notice);
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready)
        {
            settings.ZapretPath = ServiceBatFor(GenerationV2);
            notice = "Основной BreinDPI Zapret 2.0.0.1 ещё не установлен. Установите его в настройках → «Zapret».";
            QueueNotice(notice);
        }
'@
Replace-TextOnce "Services/ZapretPaths.cs" $oldReconcile $newReconcile

# Rename the app's public identity without changing internal namespaces or existing NetFix data paths.
$projectPath = Get-SourcePath "NetFix.csproj"
Replace-TextOnce "NetFix.csproj" "<AssemblyName>NetFix</AssemblyName>" "<AssemblyName>BreinDPI</AssemblyName>"
Replace-TextOnce "NetFix.csproj" "<Product>NetFix</Product>" "<Product>BreinDPI</Product>"
Replace-TextOnce "NetFix.csproj" "<Description>NetFix - GUI приложение для обхода блокировок Telegram и Discord</Description>" "<Description>BreinDPI - unofficial NetFix fork with a custom Zapret 2 build</Description>"
Replace-TextOnce "NetFix.csproj" "<Version>1.2.1</Version>" "<Version>1.0.0</Version>"
Replace-TextOnce "NetFix.csproj" "<AssemblyVersion>1.2.1.0</AssemblyVersion>" "<AssemblyVersion>1.0.0.0</AssemblyVersion>"
Replace-TextOnce "NetFix.csproj" "<FileVersion>1.2.1.0</FileVersion>" "<FileVersion>1.0.0.0</FileVersion>"
Replace-TextOnce "NetFix.csproj" "<Copyright>© 2024-2026 rupleide</Copyright>" "<Copyright>BreinDPI modifications; original NetFix copyright remains with rupleide</Copyright>"
$hdPhotoCopyBlock = @'
    <None Include="Assets\Screenshots\hd_phototv.png">
      <CopyToOutputDirectory>PreserveNewest</CopyToOutputDirectory>
    </None>
'@
Replace-TextOnce "NetFix.csproj" $hdPhotoCopyBlock ""
Replace-TextOnce "NetFix.csproj" '    <Resource Include="Assets\Screenshots\hd_phototv.png" />' ""
Replace-TextOnce "NetFix.csproj" '    <Resource Include="Assets\Screenshots\netfix_mobile_banner.jpg" />' ""

# The Screenshots folder contained only upstream promotional/readme images. Runtime code
# no longer references it after removing the mobile banner and its loader.
$screenshotsDir = Get-SourcePath "Assets/Screenshots"
if (Test-Path -LiteralPath $screenshotsDir) {
    Remove-Item -LiteralPath $screenshotsDir -Recurse -Force
}
$projectTarget = Get-SourcePath "BreinDPI.csproj"
if (Test-Path -LiteralPath $projectTarget) {
    Remove-Item -LiteralPath $projectTarget -Force
}
Rename-Item -LiteralPath $projectPath -NewName "BreinDPI.csproj"

$solutionPath = Get-SourcePath "NetFix.sln"
$solution = [System.IO.File]::ReadAllText($solutionPath)
$solution = $solution.Replace('"NetFix", "NetFix.csproj", "{65B277D8-D082-5EE5-A355-CA00026A6535}"', '"BreinDPI", "BreinDPI.csproj", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}"')
$solution = $solution.Replace("{65B277D8-D082-5EE5-A355-CA00026A6535}", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}")
$solution = $solution.Replace("{8793CE6E-4405-4C15-A21F-8703B1B92AD9}", "{B09DA6FC-2B62-48C8-88C9-2DB150B8B8A1}")
if (-not $solution.Contains('"BreinDPI", "BreinDPI.csproj"')) {
    throw "Could not update the solution project identity."
}
Write-Utf8NoBom $solutionPath $solution
$solutionTarget = Get-SourcePath "BreinDPI.sln"
if (Test-Path -LiteralPath $solutionTarget) {
    Remove-Item -LiteralPath $solutionTarget -Force
}
Rename-Item -LiteralPath $solutionPath -NewName "BreinDPI.sln"

# Set a new assembly GUID/Application identity.
$propertiesDir = Get-SourcePath "Properties"
New-Item -ItemType Directory -Force -Path $propertiesDir | Out-Null
Write-Utf8NoBom (Join-Path $propertiesDir "AssemblyInfo.cs") @'
using System.Runtime.InteropServices;

[assembly: Guid("7A0E6F93-CC48-41CF-91D8-8ADACB7B8DA1")]
'@

Replace-TextOnce "app.manifest" 'name="NetFix"' 'name="BreinDPI"'
Replace-TextOnce "MainWindow.xaml" 'Title="NetFix"' 'Title="BreinDPI (fork of NetFix by rupleide)"'

# One-time GPL additional-term notice on first launch.
Replace-TextOnce "App.xaml.cs" '    private const string MutexName = "NetFix_SingleInstance_Mutex";' '    private const string MutexName = "BreinDPI_SingleInstance_Mutex";'
Replace-TextOnce "App.xaml.cs" '    private const string PipeName = "NetFix_SingleInstance_Pipe";' '    private const string PipeName = "BreinDPI_SingleInstance_Pipe";'

$startupAnchor = @'
        if (!isNewInstance)
        {
            if (!e.Args.Contains("--autostart")) SignalExistingInstance();
            Shutdown();
            return;
        }

        System.Windows.Media.Animation.Timeline.DesiredFrameRateProperty.OverrideMetadata(
'@
$startupReplacement = @'
        if (!isNewInstance)
        {
            if (!e.Args.Contains("--autostart")) SignalExistingInstance();
            Shutdown();
            return;
        }

        ShowForkNoticeOnce();

        System.Windows.Media.Animation.Timeline.DesiredFrameRateProperty.OverrideMetadata(
'@
Replace-TextOnce "App.xaml.cs" $startupAnchor $startupReplacement

$noticeMethod = @'
    private static void ShowForkNoticeOnce()
    {
        const string markerName = ".breindpi-fork-notice";
        string appData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "NetFix");
        string markerPath = Path.Combine(appData, markerName);

        try
        {
            if (File.Exists(markerPath)) return;
        }
        catch
        {
        }

        System.Windows.MessageBox.Show(
            "ВНИМАНИЕ! Вы запускаете неофициальный форк программы NetFix. Оригинальный автор (rupleide) не имеет отношения к этой сборке, не гарантирует её безопасность и не оказывает поддержку. Оригинальный чистый NetFix доступен по адресу: github.com/rupleide/NetFix",
            "BreinDPI — уведомление о производной сборке",
            System.Windows.MessageBoxButton.OK,
            System.Windows.MessageBoxImage.Warning);

        try
        {
            Directory.CreateDirectory(appData);
            File.WriteAllText(markerPath, DateTime.UtcNow.ToString("O"));
        }
        catch
        {
        }
    }

'@
$dispatcherAnchor = '    private void OnDispatcherUnhandledException(object sender, System.Windows.Threading.DispatcherUnhandledExceptionEventArgs e)' + $nl + '    {'
Replace-TextOnce "App.xaml.cs" $dispatcherAnchor ($noticeMethod + $dispatcherAnchor)

# Application updates now use this fork's releases, not the original NetFix repository.
Replace-TextOnce "Services/UpdateService.cs" 'private const string GitHubRepo = "rupleide/NetFix";' 'private const string GitHubRepo = "h00042842-rgb/breindpi";'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix/1.0' 'BreinDPI/1.0'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix_Setup.exe' 'BreinDPI_Setup.exe'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix_Setup_{latestTag}.exe' 'BreinDPI_Setup_{latestTag}.exe'

# Translate visible product references in relevant UI files only; code namespaces and data paths stay intact.
foreach ($file in @(
    "MainWindow/Interface/MainWindow.Faq.cs",
    "MainWindow/Interface/MainWindow.Settings.cs",
    "MainWindow/Backups/MainWindow.DataExport.cs",
    "MainWindow/Network/MainWindow.Report.cs",
    "TrayPopup.xaml.cs",
    "Views/UpdateWindow.xaml.cs",
    "MainWindow/Interface/MainWindow.Onboarding.cs",
    "Services/AdminRights.cs",
    "Services/SiteProbe.cs"
)) {
    Replace-ProductNameInStringLiterals $file
}

# Replace original NetFix Telegram-channel promotions in the Mods area with this fork's GitHub support.
$oldModsHomeHelp = @'
        help.Children.Add(FaqLinkRow("TelegramLogoIcon", "Ещё моды - в Telegram-канале NetFix", "Пользователи делятся рабочими стратегиями и списками",
            () => OpenTelegramChannel_Click(this, new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent))));
'@
$newModsHomeHelp = @'
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Предложить мод или стратегию", "Сообщить о рабочем варианте в BreinDPI",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
Replace-TextOnce "MainWindow/Mods/MainWindow.Mods.cs" $oldModsHomeHelp $newModsHomeHelp

$oldModsMore = @'
        more.Children.Add(FaqLinkRow("TelegramLogoIcon", $"{moreTitle} - в Telegram-канале NetFix", "В комментариях пользователи делятся модами",
            () => OpenTelegramChannel_Click(this, new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent))));
'@
$newModsMore = @'
        more.Children.Add(FaqLinkRow("GitHubMarkIcon", $"Предложить: {moreTitle.ToLowerInvariant()}", "Сообщить о новых вариантах в репозитории BreinDPI",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
Replace-TextOnce "MainWindow/Mods/MainWindow.Mods.cs" $oldModsMore $newModsMore

# About panel carries the required permanent fork marker.
Replace-TextOnce "MainWindow/Interface/MainWindow.Settings.cs" '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}";' '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}\n(fork of NetFix by rupleide)";'

# The companion mobile app is an original NetFix promotion and is not part of this fork.
$faqPath = Get-SourcePath "MainWindow/Interface/MainWindow.Faq.cs"
$faq = [System.IO.File]::ReadAllText($faqPath).Replace("`r`n", "`n").Replace("`r", "`n")
$mobilePattern = '(?m)^        FaqContainer\.Children\.Add\(FaqGroupHeader\("NETFIX MOBILE"\)\);\n        FaqContainer\.Children\.Add\(FaqMobileCard\(\)\);\n'
$mobileCount = [regex]::Matches($faq, $mobilePattern).Count
if ($mobileCount -ne 1) {
    throw "Could not locate exactly one original NetFix Mobile promotion in the FAQ. Found $mobileCount."
}
$faq = [regex]::Replace($faq, $mobilePattern, "")
$faq = $faq.Replace("    private enum FaqView { Home, Section, Search, Mobile }", "    private enum FaqView { Home, Section, Search }")

$oldHelp = @'
        help.Children.Add(FaqLinkRow("TelegramLogoIcon", "Написать в поддержку в Telegram", "Поможем разобраться с проблемой", OpenSupportTelegram));
        help.Children.Add(FaqSeparator());
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Создать обращение на GitHub BreinDPI", "Опишите проблему или предложите идею",
            () => OpenUrl("https://github.com/rupleide/BreinDPI/issues")));
'@
$oldHelp = $oldHelp.Replace("`r`n", "`n").Replace("`r", "`n")
$newHelp = @'
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Сообщить о проблеме в BreinDPI", "Опишите проблему или предложите улучшение",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
if (-not $faq.Contains($oldHelp)) {
    throw "Could not locate the original support links in the FAQ."
}
$faq = $faq.Replace($oldHelp, $newHelp)

$startMobile = $faq.IndexOf("    private const double FaqBannerAspect")
$endMobile = $faq.IndexOf("    private Grid FaqInfoRow", $startMobile)
if ($startMobile -lt 0 -or $endMobile -lt 0) {
    throw "Could not locate the unused mobile-promotion implementation in the FAQ."
}
$faq = $faq.Remove($startMobile, $endMobile - $startMobile)

$openTelegram = @'
    private void OpenSupportTelegram()
    {
        try
        {
            NetFix.Services.UserLauncher.Open("tg://resolve?domain=sofirka_hanabi");
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"tg:// не открылся: {ex.Message}");
            OpenUrl("https://t.me/sofirka_hanabi");
        }
    }

'@
$openTelegram = $openTelegram.Replace("`r`n", "`n").Replace("`r", "`n")
$faq = $faq.Replace($openTelegram, "")
Write-Utf8NoBom $faqPath $faq

$mobileBanner = Get-SourcePath "Assets/Screenshots/netfix_mobile_banner.jpg"
if (Test-Path -LiteralPath $mobileBanner) {
    Remove-Item -LiteralPath $mobileBanner -Force
}

# Use this fork's own release page in the update dialog.
Replace-TextOnce "Views/UpdateWindow.xaml.cs" '    private const string ReleasesUrl = "https://github.com/rupleide/BreinDPI/releases";' '    private const string ReleasesUrl = "https://github.com/h00042842-rgb/breindpi/releases";'

# Generate a small original BreinDPI icon; do not ship the original NetFix shield.
Add-Type -AssemblyName System.Drawing
$bitmap = [System.Drawing.Bitmap]::new(256, 256)
$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
$graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$graphics.Clear([System.Drawing.Color]::FromArgb(20, 28, 43))
$borderPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(85, 166, 255), 10)
$graphics.DrawEllipse($borderPen, 18, 18, 220, 220)
$font = [System.Drawing.Font]::new("Segoe UI", 132, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
$brush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::White)
$format = [System.Drawing.StringFormat]::new()
$format.Alignment = [System.Drawing.StringAlignment]::Center
$format.LineAlignment = [System.Drawing.StringAlignment]::Center
$graphics.DrawString("B", $font, $brush, [System.Drawing.RectangleF]::new(20, 18, 216, 220), $format)
$pngStream = [System.IO.MemoryStream]::new()
$bitmap.Save($pngStream, [System.Drawing.Imaging.ImageFormat]::Png)
$pngBytes = $pngStream.ToArray()
$icoStream = [System.IO.MemoryStream]::new()
$writer = [System.IO.BinaryWriter]::new($icoStream)
$writer.Write([UInt16]0)
$writer.Write([UInt16]1)
$writer.Write([UInt16]1)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([UInt16]1)
$writer.Write([UInt16]32)
$writer.Write([UInt32]$pngBytes.Length)
$writer.Write([UInt32]22)
$writer.Write($pngBytes)
[System.IO.File]::WriteAllBytes((Get-SourcePath "Assets/icon.ico"), $icoStream.ToArray())
$writer.Dispose()
$icoStream.Dispose()
$pngStream.Dispose()
$format.Dispose()
$brush.Dispose()
$font.Dispose()
$borderPen.Dispose()
$graphics.Dispose()
$bitmap.Dispose()

# Correctly brand the tray popup without changing its WPF namespace declarations.
Replace-TextOnce "TrayPopup.xaml" '<Run Text="NetFix" FontSize="15"' '<Run Text="BreinDPI" FontSize="15"'
Replace-TextOnce "TrayPopup.xaml" 'Text="Открыть NetFix"' 'Text="Открыть BreinDPI"'
Replace-TextOnce "TrayPopup.xaml" 'Text="Выйти из NetFix"' 'Text="Выйти из BreinDPI"'

# Preserve upstream attribution links, but remove NetFix Mobile promotional UI.

$mainXamlPath = Get-SourcePath "MainWindow.xaml"
$mainXaml = [System.IO.File]::ReadAllText($mainXamlPath).Replace("`r`n", "`n").Replace("`r", "`n")
$mainXaml = $mainXaml.Replace('Text="О NETFIX"', 'Text="О BREINDPI"')
$mainXaml = $mainXaml.Replace('Text="NetFix"', 'Text="BreinDPI"')
$mainXaml = $mainXaml.Replace('Content="NetFix"', 'Content="BreinDPI"')
$mainXaml = $mainXaml.Replace('Text="  by rupleide"', 'Text="  (fork of NetFix by rupleide)"')
$mainXaml = $mainXaml.Replace('Выбери встроенный трек NetFix или свой уровень', 'Выбери встроенный трек BreinDPI или свой уровень')
$mainXaml = $mainXaml.Replace('ТРЕКИ NETFIX', 'ТРЕКИ BREINDPI')
$mainXaml = $mainXaml.Replace('В NetFix нет встроенного VPN!', 'В BreinDPI нет встроенного VPN!')
$mainXaml = $mainXaml.Replace('Играй карты osu!mania в NetFix', 'Играй карты osu!mania в BreinDPI')
$mainXaml = $mainXaml.Replace('NetFix работает только с режимом ', 'BreinDPI работает только с режимом ')
$mainXaml = $mainXaml.Replace('Запускать NetFix вместе с Windows', 'Запускать BreinDPI вместе с Windows')
$mainXaml = $mainXaml.Replace('Для смены NetFix перезапустится', 'Для смены BreinDPI перезапустится')
$mainXaml = $mainXaml.Replace('Обновлять NetFix автоматически', 'Обновлять BreinDPI автоматически')
$mainXaml = $mainXaml.Replace('NetFix откроется того же размера и на том же месте', 'BreinDPI откроется того же размера и на том же месте')
$mainXaml = $mainXaml.Replace('Показывает в профиле, что вы в NetFix или в игре', 'Показывает в профиле, что вы в BreinDPI или в игре')
$mainXaml = $mainXaml.Replace('Выйти из NetFix', 'Выйти из BreinDPI')
$mainXaml = $mainXaml.Replace('В копии: Zapret 1 и 2, TgWsProxy, hosts, DNS и настройки NetFix.', 'В копии: Zapret 1 и 2, TgWsProxy, hosts, DNS и настройки BreinDPI.')

# Redirect legacy promotional Hyperlinks to this fork's GitHub discussions.
$mainXaml = $mainXaml.Replace('Ещё больше .bat стратегий вы можете найти в Telegram-канале ', 'Ещё больше .bat стратегий и обсуждение: ')
$mainXaml = $mainXaml.Replace('Ещё больше готовых списков доменов вы можете найти в Telegram-канале ', 'Готовые списки доменов и обсуждение: ')
$mainXaml = $mainXaml.Replace('Не обнаружено ни одного мода. Добавьте мод или скачайте уже существующие в Telegram-канале ', 'Не обнаружено ни одного мода. Предложите мод или найдите обсуждение: ')
$mainXaml = $mainXaml.Replace('<Hyperlink Click="OpenTelegramChannel_Click"', '<Hyperlink NavigateUri="https://github.com/h00042842-rgb/breindpi/issues" RequestNavigate="Hyperlink_RequestNavigate"')
$mainXaml = $mainXaml.Replace('- в комментариях пользователи делятся своими стратегиями.', '- предложения и обсуждения в репозитории.')
$mainXaml = $mainXaml.Replace('- в комментариях пользователи делятся своими наработками.', '- обсуждайте изменения в репозитории.')
$mainXaml = $mainXaml.Replace('Text="NetFix на GitHub"', 'Text="Исходный проект NetFix"')
$mainXaml = $mainXaml.Replace('Text="Поддержать проект"', 'Text="Поддержать rupleide"')
$mainXaml = $mainXaml.Replace('Content="NetFix"', 'Content="BreinDPI"')
$mainXaml = $mainXaml.Replace('TextBlock x:Name="SettingsAppVersionText" Text="NetFix"', 'TextBlock x:Name="SettingsAppVersionText" Text="BreinDPI"')

$mobileRowPattern = '(?s)<Button[^>]*Click="LinkNetFixMobile_Click">.*?</Button>\s*<Border Height="1" Background="\{DynamicResource Nb_14FFFFFF\}" Margin="10,0,10,0"/>'
$mobileRowMatches = [regex]::Matches($mainXaml, $mobileRowPattern)
if ($mobileRowMatches.Count -ne 1) {
    throw "Expected one NetFix Mobile settings row, found $($mobileRowMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $mobileRowPattern, "", 1)

$oldAboutOriginal = '<TextBlock Text="NetFix сделал rupleide, чтобы обход блокировок на Windows настраивался в пару нажатий. Интерфейс, логика и дизайн - авторская работа."'
$newAboutOriginal = '<TextBlock Text="Оригинальный NetFix разработан rupleide. BreinDPI является неофициальной производной сборкой; изменения и исходный код опубликованы в отдельном репозитории."'
if (-not $mainXaml.Contains($oldAboutOriginal)) { throw "Original NetFix attribution text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutOriginal, $newAboutOriginal)

$oldAboutZapret = '<TextBlock Text="Zapret и TgWsProxy - инструменты разработчика Flowseal. NetFix не претендует на их авторство и использует их как основу: заслуга обхода блокировок принадлежит ему."'
$newAboutZapret = '<TextBlock Text="Zapret и TgWsProxy - сторонние инструменты разработчика Flowseal. Основной движок BreinDPI - пользовательская сборка Zapret 2.0.0; исходный Zapret 1 сохранён как резервный вариант."'
if (-not $mainXaml.Contains($oldAboutZapret)) { throw "Original third-party attribution text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutZapret, $newAboutZapret)

$oldAboutChannel = '<TextBlock Text="В Telegram-канале @NetFixRuBi выходят новые обходы и новости об обновлениях Zapret, TgWsProxy и NetFix."'
$newAboutChannel = '<TextBlock Text="BreinDPI поддерживается отдельно от оригинального NetFix. Исходный код и обновления этой сборки публикуются в репозитории GitHub."'
if (-not $mainXaml.Contains($oldAboutChannel)) { throw "Original NetFix channel promotion was not found." }
$mainXaml = $mainXaml.Replace($oldAboutChannel, $newAboutChannel)

$oldAboutMobile = '<TextBlock Text="Есть и NetFix Mobile, для телефонов и Smart TV на Android." FontFamily="{StaticResource FontText}" FontSize="12.5" Foreground="{StaticResource BrushTextSecondary}" TextWrapping="Wrap" LineHeight="17" Margin="0"/>'
if (-not $mainXaml.Contains($oldAboutMobile)) { throw "Original NetFix Mobile about text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutMobile, "")

# Replace the original NetFix Telegram promotion in the music game with neutral import guidance.
$gameSharePattern = '(?s)<Border Background="\{DynamicResource Nb_FF0F1419\}" CornerRadius="6" Padding="10,8"\s+BorderBrush="\{DynamicResource Nb_FF3B82F6\}" BorderThickness="1" Opacity="0.8">\s*<Grid>.*?</Grid>\s*</Border>'
$gameShareReplacement = @'
                                                     <Border Background="{DynamicResource Nb_FF0F1419}" CornerRadius="6" Padding="10,8"
                                                             BorderBrush="{DynamicResource Nb_FF3B82F6}" BorderThickness="1" Opacity="0.8">
                                                         <Grid>
                                                             <Grid.ColumnDefinitions>
                                                                 <ColumnDefinition Width="Auto"/>
                                                                 <ColumnDefinition Width="*"/>
                                                             </Grid.ColumnDefinitions>
                                                             <Path Grid.Column="0" Data="{StaticResource LucideInfo}"
                                                                   Stroke="{DynamicResource Nb_FF3B82F6}" StrokeThickness="2" Width="14" Height="14"
                                                                   Stretch="Uniform" Margin="0,2,8,0" VerticalAlignment="Top"/>
                                                             <TextBlock Grid.Column="1" FontFamily="Segoe UI" FontSize="11" Foreground="{DynamicResource Nb_FFAAAAAA}"
                                                                        TextWrapping="Wrap" LineHeight="16"
                                                                        Text="Обменивайтесь ZIP/RAR-архивами с пользовательскими уровнями с друзьями. Для загрузки полученного архива используйте кнопку «Загрузить трек»."/>
                                                         </Grid>
                                                     </Border>
'@
$gameShareMatches = [regex]::Matches($mainXaml, $gameSharePattern)
if ($gameShareMatches.Count -ne 1) {
    throw "Expected one original NetFix music-game Telegram promotion, found $($gameShareMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $gameSharePattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $gameShareReplacement }, 1)

# Remove the original NetFix Telegram-channel promotion from settings.
$telegramSettingsPattern = '(?s)<Border Margin="0,14,0,0" Background="\{StaticResource BrushSurface\}" CornerRadius="20" BorderBrush="\{StaticResource BrushBorder\}" BorderThickness="1" Padding="4">\s*<Grid Margin="10,0,10,0" Height="56">.*?Click="OpenTelegramChannel_Click".*?</Grid>\s*</Border>'
$telegramSettingsMatches = [regex]::Matches($mainXaml, $telegramSettingsPattern)
if ($telegramSettingsMatches.Count -ne 1) {
    throw "Expected one original NetFix Telegram channel settings row, found $($telegramSettingsMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $telegramSettingsPattern, "", 1)

Write-Utf8NoBom $mainXamlPath $mainXaml

# Remove the now-unused handler for the original NetFix Telegram channel.
$oldTelegramHandler = @'
    private void OpenTelegramChannel_Click(object s, RoutedEventArgs e)
    {
        try {
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo {
                FileName = "https://t.me/NetFixRuBi",
                UseShellExecute = true
            });
        } catch { }
    }

'@
Replace-TextOnce "MainWindow.xaml.cs" $oldTelegramHandler ""

# Rich Presence buttons now direct users to BreinDPI, not the upstream Telegram channel.
Replace-TextOnce "Services/DiscordRpcService.cs" 'new DiscordRPC.Button { Label = "Открыть GitHub", Url = "https://github.com/rupleide/NetFix" },' 'new DiscordRPC.Button { Label = "Открыть BreinDPI", Url = "https://github.com/h00042842-rgb/breindpi" },'
Replace-TextOnce "Services/DiscordRpcService.cs" 'new DiscordRPC.Button { Label = "Telegram канал", Url = "https://t.me/NetFixRuBi" }' 'new DiscordRPC.Button { Label = "Обсудить BreinDPI", Url = "https://github.com/h00042842-rgb/breindpi/issues" }'

# Keep the built-in DNS preset feed independent from the upstream app repository.
Replace-TextOnce "Services/DnsCatalogService.cs" 'https://cdn.jsdelivr.net/gh/rupleide/NetFix@main/dns-presets.json' 'https://cdn.jsdelivr.net/gh/h00042842-rgb/breindpi@main/dns-presets.json'
Replace-TextOnce "Services/DnsCatalogService.cs" 'https://raw.githubusercontent.com/rupleide/NetFix/main/dns-presets.json' 'https://raw.githubusercontent.com/h00042842-rgb/breindpi/main/dns-presets.json'

# Keep the original NetFix source URL as attribution in the onboarding screen.
Replace-TextOnce "MainWindow/Interface/MainWindow.Onboarding.cs" 'https://github.com/rupleide/BreinDPI"' 'https://github.com/rupleide/NetFix"'

$onboardingPath = Get-SourcePath "MainWindow/Interface/MainWindow.Onboarding.cs"
$onboarding = [System.IO.File]::ReadAllText($onboardingPath).Replace("`r`n", "`n").Replace("`r", "`n")
$oldMobileOnboarding = @'
        var mobile = new Button
        {
            Style = (Style)FindResource("TextLinkButton"),
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 8, 0, 0),
            Content = "BreinDPI Mobile для Android на GitHub"
        };
        mobile.Click += (_, _) => OpenUrl("https://github.com/rupleide/BreinDPIMobile");
        p.Children.Add(mobile);

'@
$oldMobileOnboarding = $oldMobileOnboarding.Replace("`r`n", "`n").Replace("`r", "`n")
if (-not $onboarding.Contains($oldMobileOnboarding)) {
    throw "Original NetFix Mobile onboarding promotion was not found."
}
$onboarding = $onboarding.Replace($oldMobileOnboarding, "")
Write-Utf8NoBom $onboardingPath $onboarding

# Preserve upstream notices and the additional fork terms in the repository.
Copy-Item -LiteralPath (Get-SourcePath "build-config/README.md") -Destination (Get-SourcePath "README.md") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/NOTICE") -Destination (Get-SourcePath "NOTICE") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/UPSTREAM-TERMS.md") -Destination (Get-SourcePath "UPSTREAM-TERMS.md") -Force
$installerDir = Get-SourcePath "installer"
New-Item -ItemType Directory -Force -Path $installerDir | Out-Null
Copy-Item -LiteralPath (Get-SourcePath "build-config/BreinDPI.iss") -Destination (Join-Path $installerDir "BreinDPI.iss") -Force

Write-Host "BreinDPI source patch completed."
Write-Host "Zapret 2.0.0 payload is embedded as BreinDPI package revision 2.0.0.2 with NVIDIA exclusions."
Write-Host "Zapret 1 remains available as the fallback generation."
) {
            throw "Invalid NVIDIA domain in build-config/nvidia-exclude.txt: $domain"
        }
        if ($seenDomains.Add($domain)) {
            $excludeLines.Add($domain)
            $nvidiaAdded++
        }
    }
    [System.IO.File]::WriteAllLines($excludePath, $excludeLines, [System.Text.UTF8Encoding]::new($false))
    Write-Host "NVIDIA exclusions added: $nvidiaAdded; total hostlist-exclude entries: $($excludeLines.Count)."

    # Bump the embedded package revision so installations with the previous 2.0.0.1
    # payload replace it with this updated exclusion list.
    $servicePath = Join-Path $stagingDir "service.bat"
    $serviceText = [System.IO.File]::ReadAllText($servicePath)
    $versionMarker = 'set "LOCAL_VERSION=2.0.0.1"'
    if ([regex]::Matches($serviceText, [regex]::Escape($versionMarker)).Count -ne 1) {
        throw "Expected exactly one Zapret LOCAL_VERSION=2.0.0.1 marker before creating revision 2.0.0.2."
    }
    $serviceText = $serviceText.Replace($versionMarker, 'set "LOCAL_VERSION=2.0.0.2"')
    Write-Utf8NoBom $servicePath $serviceText

    [System.IO.Compression.ZipFile]::CreateFromDirectory(
        $stagingDir,
        $patchedArchive,
        [System.IO.Compression.CompressionLevel]::Optimal,
        $false
    )

    $verifyArchive = [System.IO.Compression.ZipFile]::OpenRead($patchedArchive)
    try {
        $verifyNames = @($verifyArchive.Entries | ForEach-Object { $_.FullName.Replace("\", "/").TrimStart("/") })
        foreach ($required in @("service.bat", "bin/winws2.exe", "general.bat", "lists/list-exclude.txt", "utils/test zapret.ps1")) {
            if ($verifyNames -notcontains $required) {
                throw "Patched Zapret archive is missing required path: $required"
            }
        }
        $verifyServiceEntry = $verifyArchive.GetEntry("service.bat")
        $verifyReader = [System.IO.StreamReader]::new($verifyServiceEntry.Open())
        try { $verifyServiceText = $verifyReader.ReadToEnd() } finally { $verifyReader.Dispose() }
        if (-not $verifyServiceText.Contains('set "LOCAL_VERSION=2.0.0.2"')) {
            throw "Patched Zapret archive does not contain LOCAL_VERSION=2.0.0.2."
        }
        if ($verifyServiceText.Contains("GITHUB_VERSION_URL=") -or $verifyServiceText.Contains("GITHUB_DOWNLOAD_URL=")) {
            throw "Patched Zapret archive unexpectedly contains Flowseal auto-update URLs."
        }
    }
    finally {
        $verifyArchive.Dispose()
    }

    Copy-Item -LiteralPath $patchedArchive -Destination $embeddedArchive -Force
}
finally {
    if (Test-Path -LiteralPath $tempWork) {
        Remove-Item -LiteralPath $tempWork -Recurse -Force
    }
}
$zapretHash = (Get-FileHash -LiteralPath $embeddedArchive -Algorithm SHA256).Hash.ToLowerInvariant()

$manifestPath = Get-SourcePath "Assets/Fallback/metadata.json"
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Assets/Fallback/metadata.json was not found."
}
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
if ($null -eq $manifest.Zapret2) {
    $manifest | Add-Member -NotePropertyName Zapret2 -NotePropertyValue ([pscustomobject]@{
        Version = "2.0.0.2"
        ReleaseDate = "2026-12-30"
        Sha256 = $zapretHash
    })
}
else {
    $manifest.Zapret2.Version = "2.0.0.2"
    $manifest.Zapret2.ReleaseDate = "2026-12-30"
    $manifest.Zapret2.Sha256 = $zapretHash
}
Write-Utf8NoBom $manifestPath ($manifest | ConvertTo-Json -Depth 10)
Write-Host "Embedded BreinDPI Zapret package 2.0.0.2 SHA-256: $zapretHash"

# Include the custom fallback in source control while retaining the other upstream ignore rules.
$gitIgnorePath = Get-SourcePath ".gitignore"
$gitIgnore = [System.IO.File]::ReadAllText($gitIgnorePath)
$gitIgnore = [regex]::Replace($gitIgnore, '(?m)^Assets/Fallback/zapret2-fallback\.zip\r?\n', '')

# The upstream Visual Studio ignore rule Backup*/ also matches the source-code folder MainWindow/Backups.
# Explicitly unignore this application source folder so its partial classes are committed and compiled.
if (-not $gitIgnore.Contains('!MainWindow/Backups/')) {
    $gitIgnore += @"

# Keep the application's backup UI source files; this is not a generated backup folder.
!MainWindow/Backups/
!MainWindow/Backups/**
"@
}
Write-Utf8NoBom $gitIgnorePath $gitIgnore

# The app's Zapret 2 version picker now exposes only the bundled BreinDPI build.
$nl = [string][char]10
$oldGetAvailable = '    {' + $nl + '        var cache = LoadReleaseCache(generation);'
$newGetAvailable = '    {' + $nl + '        if (generation == ZapretPaths.GenerationV2)' + $nl + '            return WithEmbedded([], null, generation);' + $nl + $nl + '        var cache = LoadReleaseCache(generation);'
Replace-TextOnce "Services/ZapretVersionService.cs" $oldGetAvailable $newGetAvailable

$oldGetLatest = '        var releases = await GetAvailableAsync(false, generation, ct);' + $nl + '        return releases.Releases.FirstOrDefault(r => !r.IsEmbedded)?.Version;'
$newGetLatest = '        var releases = await GetAvailableAsync(false, generation, ct);' + $nl + '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded) ?? releases.Releases.FirstOrDefault();' + $nl + '        return latest?.Version;'
Replace-TextOnce "Services/ZapretVersionService.cs" $oldGetLatest $newGetLatest
Replace-TextOnce "Services/ZapretVersionService.cs" '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded);' '        var latest = releases.Releases.FirstOrDefault(r => !r.IsEmbedded) ?? releases.Releases.FirstOrDefault();'

# A clean install defaults to Zapret 2. Existing users with an installed Zapret 1 keep their saved choice.
Replace-TextOnce "Models/DiagModels.cs" '    public int ZapretGeneration { get; set; } = 1;' '    public int ZapretGeneration { get; set; } = 2;'
Replace-TextOnce "Services/ZapretPaths.cs" '    public static int Active { get; set; } = GenerationV1;' '    public static int Active { get; set; } = GenerationV2;'

$oldReconcile = @'
        if (settings.ZapretGeneration == GenerationV2 && !v2Ready && V2FolderLooksDamaged())
        {
            QueueNotice($"В Zapret 2 не хватает {BinaryNameFor(GenerationV2)}. Скорее всего, его удалил антивирус. Добавьте {RootV1} в исключения антивируса и переустановите Zapret 2: настройки → «Zapret».");
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready)
        {
            settings.ZapretGeneration = GenerationV1;
            settings.ZapretPath = v1Ready ? ServiceBatFor(GenerationV1) : settings.ZapretPath;
            notice = v1Ready
                ? "Zapret 2 не найден на компьютере, включён Zapret 1. Установить Zapret 2 можно в настройках."
                : "Zapret 2 не найден на компьютере. Установите Zapret в настройках.";
            QueueNotice(notice);
        }
'@
$newReconcile = @'
        if (settings.ZapretGeneration == GenerationV2 && !v2Ready && v1Ready)
        {
            settings.ZapretGeneration = GenerationV1;
            settings.ZapretPath = ServiceBatFor(GenerationV1);
            notice = "Zapret 2 не найден или повреждён, включён резервный Zapret 1. Переустановить основной Zapret 2 можно в настройках.";
            QueueNotice(notice);
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready && V2FolderLooksDamaged())
        {
            notice = $"В Zapret 2 не хватает {BinaryNameFor(GenerationV2)}. Скорее всего, его удалил антивирус. Добавьте {RootV1} в исключения антивируса и переустановите Zapret 2: настройки → «Zapret».";
            QueueNotice(notice);
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready)
        {
            settings.ZapretPath = ServiceBatFor(GenerationV2);
            notice = "Основной BreinDPI Zapret 2.0.0.1 ещё не установлен. Установите его в настройках → «Zapret».";
            QueueNotice(notice);
        }
'@
Replace-TextOnce "Services/ZapretPaths.cs" $oldReconcile $newReconcile

# Rename the app's public identity without changing internal namespaces or existing NetFix data paths.
$projectPath = Get-SourcePath "NetFix.csproj"
Replace-TextOnce "NetFix.csproj" "<AssemblyName>NetFix</AssemblyName>" "<AssemblyName>BreinDPI</AssemblyName>"
Replace-TextOnce "NetFix.csproj" "<Product>NetFix</Product>" "<Product>BreinDPI</Product>"
Replace-TextOnce "NetFix.csproj" "<Description>NetFix - GUI приложение для обхода блокировок Telegram и Discord</Description>" "<Description>BreinDPI - unofficial NetFix fork with a custom Zapret 2 build</Description>"
Replace-TextOnce "NetFix.csproj" "<Version>1.2.1</Version>" "<Version>1.0.0</Version>"
Replace-TextOnce "NetFix.csproj" "<AssemblyVersion>1.2.1.0</AssemblyVersion>" "<AssemblyVersion>1.0.0.0</AssemblyVersion>"
Replace-TextOnce "NetFix.csproj" "<FileVersion>1.2.1.0</FileVersion>" "<FileVersion>1.0.0.0</FileVersion>"
Replace-TextOnce "NetFix.csproj" "<Copyright>© 2024-2026 rupleide</Copyright>" "<Copyright>BreinDPI modifications; original NetFix copyright remains with rupleide</Copyright>"
$hdPhotoCopyBlock = @'
    <None Include="Assets\Screenshots\hd_phototv.png">
      <CopyToOutputDirectory>PreserveNewest</CopyToOutputDirectory>
    </None>
'@
Replace-TextOnce "NetFix.csproj" $hdPhotoCopyBlock ""
Replace-TextOnce "NetFix.csproj" '    <Resource Include="Assets\Screenshots\hd_phototv.png" />' ""
Replace-TextOnce "NetFix.csproj" '    <Resource Include="Assets\Screenshots\netfix_mobile_banner.jpg" />' ""

# The Screenshots folder contained only upstream promotional/readme images. Runtime code
# no longer references it after removing the mobile banner and its loader.
$screenshotsDir = Get-SourcePath "Assets/Screenshots"
if (Test-Path -LiteralPath $screenshotsDir) {
    Remove-Item -LiteralPath $screenshotsDir -Recurse -Force
}
$projectTarget = Get-SourcePath "BreinDPI.csproj"
if (Test-Path -LiteralPath $projectTarget) {
    Remove-Item -LiteralPath $projectTarget -Force
}
Rename-Item -LiteralPath $projectPath -NewName "BreinDPI.csproj"

$solutionPath = Get-SourcePath "NetFix.sln"
$solution = [System.IO.File]::ReadAllText($solutionPath)
$solution = $solution.Replace('"NetFix", "NetFix.csproj", "{65B277D8-D082-5EE5-A355-CA00026A6535}"', '"BreinDPI", "BreinDPI.csproj", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}"')
$solution = $solution.Replace("{65B277D8-D082-5EE5-A355-CA00026A6535}", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}")
$solution = $solution.Replace("{8793CE6E-4405-4C15-A21F-8703B1B92AD9}", "{B09DA6FC-2B62-48C8-88C9-2DB150B8B8A1}")
if (-not $solution.Contains('"BreinDPI", "BreinDPI.csproj"')) {
    throw "Could not update the solution project identity."
}
Write-Utf8NoBom $solutionPath $solution
$solutionTarget = Get-SourcePath "BreinDPI.sln"
if (Test-Path -LiteralPath $solutionTarget) {
    Remove-Item -LiteralPath $solutionTarget -Force
}
Rename-Item -LiteralPath $solutionPath -NewName "BreinDPI.sln"

# Set a new assembly GUID/Application identity.
$propertiesDir = Get-SourcePath "Properties"
New-Item -ItemType Directory -Force -Path $propertiesDir | Out-Null
Write-Utf8NoBom (Join-Path $propertiesDir "AssemblyInfo.cs") @'
using System.Runtime.InteropServices;

[assembly: Guid("7A0E6F93-CC48-41CF-91D8-8ADACB7B8DA1")]
'@

Replace-TextOnce "app.manifest" 'name="NetFix"' 'name="BreinDPI"'
Replace-TextOnce "MainWindow.xaml" 'Title="NetFix"' 'Title="BreinDPI (fork of NetFix by rupleide)"'

# One-time GPL additional-term notice on first launch.
Replace-TextOnce "App.xaml.cs" '    private const string MutexName = "NetFix_SingleInstance_Mutex";' '    private const string MutexName = "BreinDPI_SingleInstance_Mutex";'
Replace-TextOnce "App.xaml.cs" '    private const string PipeName = "NetFix_SingleInstance_Pipe";' '    private const string PipeName = "BreinDPI_SingleInstance_Pipe";'

$startupAnchor = @'
        if (!isNewInstance)
        {
            if (!e.Args.Contains("--autostart")) SignalExistingInstance();
            Shutdown();
            return;
        }

        System.Windows.Media.Animation.Timeline.DesiredFrameRateProperty.OverrideMetadata(
'@
$startupReplacement = @'
        if (!isNewInstance)
        {
            if (!e.Args.Contains("--autostart")) SignalExistingInstance();
            Shutdown();
            return;
        }

        ShowForkNoticeOnce();

        System.Windows.Media.Animation.Timeline.DesiredFrameRateProperty.OverrideMetadata(
'@
Replace-TextOnce "App.xaml.cs" $startupAnchor $startupReplacement

$noticeMethod = @'
    private static void ShowForkNoticeOnce()
    {
        const string markerName = ".breindpi-fork-notice";
        string appData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "NetFix");
        string markerPath = Path.Combine(appData, markerName);

        try
        {
            if (File.Exists(markerPath)) return;
        }
        catch
        {
        }

        System.Windows.MessageBox.Show(
            "ВНИМАНИЕ! Вы запускаете неофициальный форк программы NetFix. Оригинальный автор (rupleide) не имеет отношения к этой сборке, не гарантирует её безопасность и не оказывает поддержку. Оригинальный чистый NetFix доступен по адресу: github.com/rupleide/NetFix",
            "BreinDPI — уведомление о производной сборке",
            System.Windows.MessageBoxButton.OK,
            System.Windows.MessageBoxImage.Warning);

        try
        {
            Directory.CreateDirectory(appData);
            File.WriteAllText(markerPath, DateTime.UtcNow.ToString("O"));
        }
        catch
        {
        }
    }

'@
$dispatcherAnchor = '    private void OnDispatcherUnhandledException(object sender, System.Windows.Threading.DispatcherUnhandledExceptionEventArgs e)' + $nl + '    {'
Replace-TextOnce "App.xaml.cs" $dispatcherAnchor ($noticeMethod + $dispatcherAnchor)

# Application updates now use this fork's releases, not the original NetFix repository.
Replace-TextOnce "Services/UpdateService.cs" 'private const string GitHubRepo = "rupleide/NetFix";' 'private const string GitHubRepo = "h00042842-rgb/breindpi";'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix/1.0' 'BreinDPI/1.0'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix_Setup.exe' 'BreinDPI_Setup.exe'
Replace-TextIfPresent "Services/UpdateService.cs" 'NetFix_Setup_{latestTag}.exe' 'BreinDPI_Setup_{latestTag}.exe'

# Translate visible product references in relevant UI files only; code namespaces and data paths stay intact.
foreach ($file in @(
    "MainWindow/Interface/MainWindow.Faq.cs",
    "MainWindow/Interface/MainWindow.Settings.cs",
    "MainWindow/Backups/MainWindow.DataExport.cs",
    "MainWindow/Network/MainWindow.Report.cs",
    "TrayPopup.xaml.cs",
    "Views/UpdateWindow.xaml.cs",
    "MainWindow/Interface/MainWindow.Onboarding.cs",
    "Services/AdminRights.cs",
    "Services/SiteProbe.cs"
)) {
    Replace-ProductNameInStringLiterals $file
}

# Replace original NetFix Telegram-channel promotions in the Mods area with this fork's GitHub support.
$oldModsHomeHelp = @'
        help.Children.Add(FaqLinkRow("TelegramLogoIcon", "Ещё моды - в Telegram-канале NetFix", "Пользователи делятся рабочими стратегиями и списками",
            () => OpenTelegramChannel_Click(this, new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent))));
'@
$newModsHomeHelp = @'
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Предложить мод или стратегию", "Сообщить о рабочем варианте в BreinDPI",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
Replace-TextOnce "MainWindow/Mods/MainWindow.Mods.cs" $oldModsHomeHelp $newModsHomeHelp

$oldModsMore = @'
        more.Children.Add(FaqLinkRow("TelegramLogoIcon", $"{moreTitle} - в Telegram-канале NetFix", "В комментариях пользователи делятся модами",
            () => OpenTelegramChannel_Click(this, new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent))));
'@
$newModsMore = @'
        more.Children.Add(FaqLinkRow("GitHubMarkIcon", $"Предложить: {moreTitle.ToLowerInvariant()}", "Сообщить о новых вариантах в репозитории BreinDPI",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
Replace-TextOnce "MainWindow/Mods/MainWindow.Mods.cs" $oldModsMore $newModsMore

# About panel carries the required permanent fork marker.
Replace-TextOnce "MainWindow/Interface/MainWindow.Settings.cs" '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}";' '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}\n(fork of NetFix by rupleide)";'

# The companion mobile app is an original NetFix promotion and is not part of this fork.
$faqPath = Get-SourcePath "MainWindow/Interface/MainWindow.Faq.cs"
$faq = [System.IO.File]::ReadAllText($faqPath).Replace("`r`n", "`n").Replace("`r", "`n")
$mobilePattern = '(?m)^        FaqContainer\.Children\.Add\(FaqGroupHeader\("NETFIX MOBILE"\)\);\n        FaqContainer\.Children\.Add\(FaqMobileCard\(\)\);\n'
$mobileCount = [regex]::Matches($faq, $mobilePattern).Count
if ($mobileCount -ne 1) {
    throw "Could not locate exactly one original NetFix Mobile promotion in the FAQ. Found $mobileCount."
}
$faq = [regex]::Replace($faq, $mobilePattern, "")
$faq = $faq.Replace("    private enum FaqView { Home, Section, Search, Mobile }", "    private enum FaqView { Home, Section, Search }")

$oldHelp = @'
        help.Children.Add(FaqLinkRow("TelegramLogoIcon", "Написать в поддержку в Telegram", "Поможем разобраться с проблемой", OpenSupportTelegram));
        help.Children.Add(FaqSeparator());
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Создать обращение на GitHub BreinDPI", "Опишите проблему или предложите идею",
            () => OpenUrl("https://github.com/rupleide/BreinDPI/issues")));
'@
$oldHelp = $oldHelp.Replace("`r`n", "`n").Replace("`r", "`n")
$newHelp = @'
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Сообщить о проблеме в BreinDPI", "Опишите проблему или предложите улучшение",
            () => OpenUrl("https://github.com/h00042842-rgb/breindpi/issues")));
'@
if (-not $faq.Contains($oldHelp)) {
    throw "Could not locate the original support links in the FAQ."
}
$faq = $faq.Replace($oldHelp, $newHelp)

$startMobile = $faq.IndexOf("    private const double FaqBannerAspect")
$endMobile = $faq.IndexOf("    private Grid FaqInfoRow", $startMobile)
if ($startMobile -lt 0 -or $endMobile -lt 0) {
    throw "Could not locate the unused mobile-promotion implementation in the FAQ."
}
$faq = $faq.Remove($startMobile, $endMobile - $startMobile)

$openTelegram = @'
    private void OpenSupportTelegram()
    {
        try
        {
            NetFix.Services.UserLauncher.Open("tg://resolve?domain=sofirka_hanabi");
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"tg:// не открылся: {ex.Message}");
            OpenUrl("https://t.me/sofirka_hanabi");
        }
    }

'@
$openTelegram = $openTelegram.Replace("`r`n", "`n").Replace("`r", "`n")
$faq = $faq.Replace($openTelegram, "")
Write-Utf8NoBom $faqPath $faq

$mobileBanner = Get-SourcePath "Assets/Screenshots/netfix_mobile_banner.jpg"
if (Test-Path -LiteralPath $mobileBanner) {
    Remove-Item -LiteralPath $mobileBanner -Force
}

# Use this fork's own release page in the update dialog.
Replace-TextOnce "Views/UpdateWindow.xaml.cs" '    private const string ReleasesUrl = "https://github.com/rupleide/BreinDPI/releases";' '    private const string ReleasesUrl = "https://github.com/h00042842-rgb/breindpi/releases";'

# Generate a small original BreinDPI icon; do not ship the original NetFix shield.
Add-Type -AssemblyName System.Drawing
$bitmap = [System.Drawing.Bitmap]::new(256, 256)
$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
$graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$graphics.Clear([System.Drawing.Color]::FromArgb(20, 28, 43))
$borderPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(85, 166, 255), 10)
$graphics.DrawEllipse($borderPen, 18, 18, 220, 220)
$font = [System.Drawing.Font]::new("Segoe UI", 132, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
$brush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::White)
$format = [System.Drawing.StringFormat]::new()
$format.Alignment = [System.Drawing.StringAlignment]::Center
$format.LineAlignment = [System.Drawing.StringAlignment]::Center
$graphics.DrawString("B", $font, $brush, [System.Drawing.RectangleF]::new(20, 18, 216, 220), $format)
$pngStream = [System.IO.MemoryStream]::new()
$bitmap.Save($pngStream, [System.Drawing.Imaging.ImageFormat]::Png)
$pngBytes = $pngStream.ToArray()
$icoStream = [System.IO.MemoryStream]::new()
$writer = [System.IO.BinaryWriter]::new($icoStream)
$writer.Write([UInt16]0)
$writer.Write([UInt16]1)
$writer.Write([UInt16]1)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([byte]0)
$writer.Write([UInt16]1)
$writer.Write([UInt16]32)
$writer.Write([UInt32]$pngBytes.Length)
$writer.Write([UInt32]22)
$writer.Write($pngBytes)
[System.IO.File]::WriteAllBytes((Get-SourcePath "Assets/icon.ico"), $icoStream.ToArray())
$writer.Dispose()
$icoStream.Dispose()
$pngStream.Dispose()
$format.Dispose()
$brush.Dispose()
$font.Dispose()
$borderPen.Dispose()
$graphics.Dispose()
$bitmap.Dispose()

# Correctly brand the tray popup without changing its WPF namespace declarations.
Replace-TextOnce "TrayPopup.xaml" '<Run Text="NetFix" FontSize="15"' '<Run Text="BreinDPI" FontSize="15"'
Replace-TextOnce "TrayPopup.xaml" 'Text="Открыть NetFix"' 'Text="Открыть BreinDPI"'
Replace-TextOnce "TrayPopup.xaml" 'Text="Выйти из NetFix"' 'Text="Выйти из BreinDPI"'

# Preserve upstream attribution links, but remove NetFix Mobile promotional UI.

$mainXamlPath = Get-SourcePath "MainWindow.xaml"
$mainXaml = [System.IO.File]::ReadAllText($mainXamlPath).Replace("`r`n", "`n").Replace("`r", "`n")
$mainXaml = $mainXaml.Replace('Text="О NETFIX"', 'Text="О BREINDPI"')
$mainXaml = $mainXaml.Replace('Text="NetFix"', 'Text="BreinDPI"')
$mainXaml = $mainXaml.Replace('Content="NetFix"', 'Content="BreinDPI"')
$mainXaml = $mainXaml.Replace('Text="  by rupleide"', 'Text="  (fork of NetFix by rupleide)"')
$mainXaml = $mainXaml.Replace('Выбери встроенный трек NetFix или свой уровень', 'Выбери встроенный трек BreinDPI или свой уровень')
$mainXaml = $mainXaml.Replace('ТРЕКИ NETFIX', 'ТРЕКИ BREINDPI')
$mainXaml = $mainXaml.Replace('В NetFix нет встроенного VPN!', 'В BreinDPI нет встроенного VPN!')
$mainXaml = $mainXaml.Replace('Играй карты osu!mania в NetFix', 'Играй карты osu!mania в BreinDPI')
$mainXaml = $mainXaml.Replace('NetFix работает только с режимом ', 'BreinDPI работает только с режимом ')
$mainXaml = $mainXaml.Replace('Запускать NetFix вместе с Windows', 'Запускать BreinDPI вместе с Windows')
$mainXaml = $mainXaml.Replace('Для смены NetFix перезапустится', 'Для смены BreinDPI перезапустится')
$mainXaml = $mainXaml.Replace('Обновлять NetFix автоматически', 'Обновлять BreinDPI автоматически')
$mainXaml = $mainXaml.Replace('NetFix откроется того же размера и на том же месте', 'BreinDPI откроется того же размера и на том же месте')
$mainXaml = $mainXaml.Replace('Показывает в профиле, что вы в NetFix или в игре', 'Показывает в профиле, что вы в BreinDPI или в игре')
$mainXaml = $mainXaml.Replace('Выйти из NetFix', 'Выйти из BreinDPI')
$mainXaml = $mainXaml.Replace('В копии: Zapret 1 и 2, TgWsProxy, hosts, DNS и настройки NetFix.', 'В копии: Zapret 1 и 2, TgWsProxy, hosts, DNS и настройки BreinDPI.')

# Redirect legacy promotional Hyperlinks to this fork's GitHub discussions.
$mainXaml = $mainXaml.Replace('Ещё больше .bat стратегий вы можете найти в Telegram-канале ', 'Ещё больше .bat стратегий и обсуждение: ')
$mainXaml = $mainXaml.Replace('Ещё больше готовых списков доменов вы можете найти в Telegram-канале ', 'Готовые списки доменов и обсуждение: ')
$mainXaml = $mainXaml.Replace('Не обнаружено ни одного мода. Добавьте мод или скачайте уже существующие в Telegram-канале ', 'Не обнаружено ни одного мода. Предложите мод или найдите обсуждение: ')
$mainXaml = $mainXaml.Replace('<Hyperlink Click="OpenTelegramChannel_Click"', '<Hyperlink NavigateUri="https://github.com/h00042842-rgb/breindpi/issues" RequestNavigate="Hyperlink_RequestNavigate"')
$mainXaml = $mainXaml.Replace('- в комментариях пользователи делятся своими стратегиями.', '- предложения и обсуждения в репозитории.')
$mainXaml = $mainXaml.Replace('- в комментариях пользователи делятся своими наработками.', '- обсуждайте изменения в репозитории.')
$mainXaml = $mainXaml.Replace('Text="NetFix на GitHub"', 'Text="Исходный проект NetFix"')
$mainXaml = $mainXaml.Replace('Text="Поддержать проект"', 'Text="Поддержать rupleide"')
$mainXaml = $mainXaml.Replace('Content="NetFix"', 'Content="BreinDPI"')
$mainXaml = $mainXaml.Replace('TextBlock x:Name="SettingsAppVersionText" Text="NetFix"', 'TextBlock x:Name="SettingsAppVersionText" Text="BreinDPI"')

$mobileRowPattern = '(?s)<Button[^>]*Click="LinkNetFixMobile_Click">.*?</Button>\s*<Border Height="1" Background="\{DynamicResource Nb_14FFFFFF\}" Margin="10,0,10,0"/>'
$mobileRowMatches = [regex]::Matches($mainXaml, $mobileRowPattern)
if ($mobileRowMatches.Count -ne 1) {
    throw "Expected one NetFix Mobile settings row, found $($mobileRowMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $mobileRowPattern, "", 1)

$oldAboutOriginal = '<TextBlock Text="NetFix сделал rupleide, чтобы обход блокировок на Windows настраивался в пару нажатий. Интерфейс, логика и дизайн - авторская работа."'
$newAboutOriginal = '<TextBlock Text="Оригинальный NetFix разработан rupleide. BreinDPI является неофициальной производной сборкой; изменения и исходный код опубликованы в отдельном репозитории."'
if (-not $mainXaml.Contains($oldAboutOriginal)) { throw "Original NetFix attribution text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutOriginal, $newAboutOriginal)

$oldAboutZapret = '<TextBlock Text="Zapret и TgWsProxy - инструменты разработчика Flowseal. NetFix не претендует на их авторство и использует их как основу: заслуга обхода блокировок принадлежит ему."'
$newAboutZapret = '<TextBlock Text="Zapret и TgWsProxy - сторонние инструменты разработчика Flowseal. Основной движок BreinDPI - пользовательская сборка Zapret 2.0.0; исходный Zapret 1 сохранён как резервный вариант."'
if (-not $mainXaml.Contains($oldAboutZapret)) { throw "Original third-party attribution text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutZapret, $newAboutZapret)

$oldAboutChannel = '<TextBlock Text="В Telegram-канале @NetFixRuBi выходят новые обходы и новости об обновлениях Zapret, TgWsProxy и NetFix."'
$newAboutChannel = '<TextBlock Text="BreinDPI поддерживается отдельно от оригинального NetFix. Исходный код и обновления этой сборки публикуются в репозитории GitHub."'
if (-not $mainXaml.Contains($oldAboutChannel)) { throw "Original NetFix channel promotion was not found." }
$mainXaml = $mainXaml.Replace($oldAboutChannel, $newAboutChannel)

$oldAboutMobile = '<TextBlock Text="Есть и NetFix Mobile, для телефонов и Smart TV на Android." FontFamily="{StaticResource FontText}" FontSize="12.5" Foreground="{StaticResource BrushTextSecondary}" TextWrapping="Wrap" LineHeight="17" Margin="0"/>'
if (-not $mainXaml.Contains($oldAboutMobile)) { throw "Original NetFix Mobile about text was not found." }
$mainXaml = $mainXaml.Replace($oldAboutMobile, "")

# Replace the original NetFix Telegram promotion in the music game with neutral import guidance.
$gameSharePattern = '(?s)<Border Background="\{DynamicResource Nb_FF0F1419\}" CornerRadius="6" Padding="10,8"\s+BorderBrush="\{DynamicResource Nb_FF3B82F6\}" BorderThickness="1" Opacity="0.8">\s*<Grid>.*?</Grid>\s*</Border>'
$gameShareReplacement = @'
                                                     <Border Background="{DynamicResource Nb_FF0F1419}" CornerRadius="6" Padding="10,8"
                                                             BorderBrush="{DynamicResource Nb_FF3B82F6}" BorderThickness="1" Opacity="0.8">
                                                         <Grid>
                                                             <Grid.ColumnDefinitions>
                                                                 <ColumnDefinition Width="Auto"/>
                                                                 <ColumnDefinition Width="*"/>
                                                             </Grid.ColumnDefinitions>
                                                             <Path Grid.Column="0" Data="{StaticResource LucideInfo}"
                                                                   Stroke="{DynamicResource Nb_FF3B82F6}" StrokeThickness="2" Width="14" Height="14"
                                                                   Stretch="Uniform" Margin="0,2,8,0" VerticalAlignment="Top"/>
                                                             <TextBlock Grid.Column="1" FontFamily="Segoe UI" FontSize="11" Foreground="{DynamicResource Nb_FFAAAAAA}"
                                                                        TextWrapping="Wrap" LineHeight="16"
                                                                        Text="Обменивайтесь ZIP/RAR-архивами с пользовательскими уровнями с друзьями. Для загрузки полученного архива используйте кнопку «Загрузить трек»."/>
                                                         </Grid>
                                                     </Border>
'@
$gameShareMatches = [regex]::Matches($mainXaml, $gameSharePattern)
if ($gameShareMatches.Count -ne 1) {
    throw "Expected one original NetFix music-game Telegram promotion, found $($gameShareMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $gameSharePattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $gameShareReplacement }, 1)

# Remove the original NetFix Telegram-channel promotion from settings.
$telegramSettingsPattern = '(?s)<Border Margin="0,14,0,0" Background="\{StaticResource BrushSurface\}" CornerRadius="20" BorderBrush="\{StaticResource BrushBorder\}" BorderThickness="1" Padding="4">\s*<Grid Margin="10,0,10,0" Height="56">.*?Click="OpenTelegramChannel_Click".*?</Grid>\s*</Border>'
$telegramSettingsMatches = [regex]::Matches($mainXaml, $telegramSettingsPattern)
if ($telegramSettingsMatches.Count -ne 1) {
    throw "Expected one original NetFix Telegram channel settings row, found $($telegramSettingsMatches.Count)."
}
$mainXaml = [regex]::Replace($mainXaml, $telegramSettingsPattern, "", 1)

Write-Utf8NoBom $mainXamlPath $mainXaml

# Remove the now-unused handler for the original NetFix Telegram channel.
$oldTelegramHandler = @'
    private void OpenTelegramChannel_Click(object s, RoutedEventArgs e)
    {
        try {
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo {
                FileName = "https://t.me/NetFixRuBi",
                UseShellExecute = true
            });
        } catch { }
    }

'@
Replace-TextOnce "MainWindow.xaml.cs" $oldTelegramHandler ""

# Rich Presence buttons now direct users to BreinDPI, not the upstream Telegram channel.
Replace-TextOnce "Services/DiscordRpcService.cs" 'new DiscordRPC.Button { Label = "Открыть GitHub", Url = "https://github.com/rupleide/NetFix" },' 'new DiscordRPC.Button { Label = "Открыть BreinDPI", Url = "https://github.com/h00042842-rgb/breindpi" },'
Replace-TextOnce "Services/DiscordRpcService.cs" 'new DiscordRPC.Button { Label = "Telegram канал", Url = "https://t.me/NetFixRuBi" }' 'new DiscordRPC.Button { Label = "Обсудить BreinDPI", Url = "https://github.com/h00042842-rgb/breindpi/issues" }'

# Keep the built-in DNS preset feed independent from the upstream app repository.
Replace-TextOnce "Services/DnsCatalogService.cs" 'https://cdn.jsdelivr.net/gh/rupleide/NetFix@main/dns-presets.json' 'https://cdn.jsdelivr.net/gh/h00042842-rgb/breindpi@main/dns-presets.json'
Replace-TextOnce "Services/DnsCatalogService.cs" 'https://raw.githubusercontent.com/rupleide/NetFix/main/dns-presets.json' 'https://raw.githubusercontent.com/h00042842-rgb/breindpi/main/dns-presets.json'

# Keep the original NetFix source URL as attribution in the onboarding screen.
Replace-TextOnce "MainWindow/Interface/MainWindow.Onboarding.cs" 'https://github.com/rupleide/BreinDPI"' 'https://github.com/rupleide/NetFix"'

$onboardingPath = Get-SourcePath "MainWindow/Interface/MainWindow.Onboarding.cs"
$onboarding = [System.IO.File]::ReadAllText($onboardingPath).Replace("`r`n", "`n").Replace("`r", "`n")
$oldMobileOnboarding = @'
        var mobile = new Button
        {
            Style = (Style)FindResource("TextLinkButton"),
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 8, 0, 0),
            Content = "BreinDPI Mobile для Android на GitHub"
        };
        mobile.Click += (_, _) => OpenUrl("https://github.com/rupleide/BreinDPIMobile");
        p.Children.Add(mobile);

'@
$oldMobileOnboarding = $oldMobileOnboarding.Replace("`r`n", "`n").Replace("`r", "`n")
if (-not $onboarding.Contains($oldMobileOnboarding)) {
    throw "Original NetFix Mobile onboarding promotion was not found."
}
$onboarding = $onboarding.Replace($oldMobileOnboarding, "")
Write-Utf8NoBom $onboardingPath $onboarding

# Preserve upstream notices and the additional fork terms in the repository.
Copy-Item -LiteralPath (Get-SourcePath "build-config/README.md") -Destination (Get-SourcePath "README.md") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/NOTICE") -Destination (Get-SourcePath "NOTICE") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/UPSTREAM-TERMS.md") -Destination (Get-SourcePath "UPSTREAM-TERMS.md") -Force
$installerDir = Get-SourcePath "installer"
New-Item -ItemType Directory -Force -Path $installerDir | Out-Null
Copy-Item -LiteralPath (Get-SourcePath "build-config/BreinDPI.iss") -Destination (Join-Path $installerDir "BreinDPI.iss") -Force

Write-Host "BreinDPI source patch completed."
Write-Host "Zapret 2.0.0 payload is embedded as BreinDPI package revision 2.0.0.2 with NVIDIA exclusions."
Write-Host "Zapret 1 remains available as the fallback generation."
