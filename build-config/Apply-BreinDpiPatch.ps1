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

    $content = [regex]::Replace([System.IO.File]::ReadAllText($path), "\r\n", "\n")
    $old = [regex]::Replace($OldText, "\r\n", "\n")
    $new = [regex]::Replace($NewText, "\r\n", "\n")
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

    $content = [System.IO.File]::ReadAllText($path)
    if ($content.Contains($OldText)) {
        $content = $content.Replace($OldText, $NewText)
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
}
finally {
    $archive.Dispose()
}

$fallbackDir = Get-SourcePath "Assets/Fallback"
New-Item -ItemType Directory -Force -Path $fallbackDir | Out-Null
$embeddedArchive = Join-Path $fallbackDir "zapret2-fallback.zip"
Copy-Item -LiteralPath $CustomZapretArchive -Destination $embeddedArchive -Force
$zapretHash = (Get-FileHash -LiteralPath $embeddedArchive -Algorithm SHA256).Hash.ToLowerInvariant()

$manifestPath = Get-SourcePath "Assets/Fallback/metadata.json"
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Assets/Fallback/metadata.json was not found."
}
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
if ($null -eq $manifest.Zapret2) {
    $manifest | Add-Member -NotePropertyName Zapret2 -NotePropertyValue ([pscustomobject]@{
        Version = "2.0.0"
        ReleaseDate = "2026-12-30"
        Sha256 = $zapretHash
    })
}
else {
    $manifest.Zapret2.Version = "2.0.0"
    $manifest.Zapret2.ReleaseDate = "2026-12-30"
    $manifest.Zapret2.Sha256 = $zapretHash
}
Write-Utf8NoBom $manifestPath ($manifest | ConvertTo-Json -Depth 10)
Write-Host "Embedded Zapret 2.0.0 SHA-256: $zapretHash"

# Include the custom fallback in source control while retaining the other upstream ignore rules.
$gitIgnorePath = Get-SourcePath ".gitignore"
$gitIgnore = [System.IO.File]::ReadAllText($gitIgnorePath)
$gitIgnore = [regex]::Replace($gitIgnore, '(?m)^Assets/Fallback/zapret2-fallback\.zip\r?\n', '')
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
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready && v1Ready)
        {
            settings.ZapretGeneration = GenerationV1;
            settings.ZapretPath = ServiceBatFor(GenerationV1);
            notice = "Zapret 2 не найден на компьютере, включён резервный Zapret 1. Установить Zapret 2 можно в настройках.";
            QueueNotice(notice);
        }
        else if (settings.ZapretGeneration == GenerationV2 && !v2Ready)
        {
            settings.ZapretPath = ServiceBatFor(GenerationV2);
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
Replace-TextIfPresent "NetFix.csproj" '    <Resource Include="Assets\Screenshots\netfix_mobile_banner.jpg" />' ""
Rename-Item -LiteralPath $projectPath -NewName "BreinDPI.csproj" -Force

$solutionPath = Get-SourcePath "NetFix.sln"
$solution = [System.IO.File]::ReadAllText($solutionPath)
$solution = $solution.Replace('"NetFix", "NetFix.csproj", "{65B277D8-D082-5EE5-A355-CA00026A6535}"', '"BreinDPI", "BreinDPI.csproj", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}"')
$solution = $solution.Replace("{65B277D8-D082-5EE5-A355-CA00026A6535}", "{6A9E3F8C-1C4E-4F39-A0E4-3C2A46E9B11F}")
$solution = $solution.Replace("{8793CE6E-4405-4C15-A21F-8703B1B92AD9}", "{B09DA6FC-2B62-48C8-88C9-2DB150B8B8A1}")
if (-not $solution.Contains('"BreinDPI", "BreinDPI.csproj"')) {
    throw "Could not update the solution project identity."
}
Write-Utf8NoBom $solutionPath $solution
Rename-Item -LiteralPath $solutionPath -NewName "BreinDPI.sln" -Force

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

        MessageBox.Show(
            "ВНИМАНИЕ! Вы запускаете неофициальный форк программы NetFix. Оригинальный автор (rupleide) не имеет отношения к этой сборке, не гарантирует её безопасность и не оказывает поддержку. Оригинальный чистый NetFix доступен по адресу: github.com/rupleide/NetFix",
            "BreinDPI — уведомление о производной сборке",
            MessageBoxButton.OK,
            MessageBoxImage.Warning);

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
    "TrayPopup.xaml"
)) {
    Replace-ProductNameInStringLiterals $file
}

# About panel carries the required permanent fork marker.
Replace-TextOnce "MainWindow/Interface/MainWindow.Settings.cs" '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}";' '        SettingsAppVersionText.Text = $"BreinDPI {AppVersion.Current}\n(fork of NetFix by rupleide)";'

# The companion mobile app is an original NetFix promotion and is not part of this fork.
$faqPath = Get-SourcePath "MainWindow/Interface/MainWindow.Faq.cs"
$faq = [regex]::Replace([System.IO.File]::ReadAllText($faqPath), "\r\n", "\n")
$mobileUi = @'
        FaqContainer.Children.Add(FaqGroupHeader("BreinDPI MOBILE"));
        FaqContainer.Children.Add(FaqMobileCard());

'@
if (-not $faq.Contains($mobileUi)) {
    throw "Could not locate the original NetFix Mobile promotion in the FAQ."
}
$faq = $faq.Replace($mobileUi, "")
$faq = $faq.Replace("    private enum FaqView { Home, Section, Search, Mobile }", "    private enum FaqView { Home, Section, Search }")

$oldHelp = @'
        help.Children.Add(FaqLinkRow("TelegramLogoIcon", "Написать в поддержку в Telegram", "Поможем разобраться с проблемой", OpenSupportTelegram));
        help.Children.Add(FaqSeparator());
        help.Children.Add(FaqLinkRow("GitHubMarkIcon", "Создать обращение на GitHub BreinDPI", "Опишите проблему или предложите идею",
            () => OpenUrl("https://github.com/rupleide/BreinDPI/issues")));
'@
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

# Preserve upstream notices and the additional fork terms in the repository.
Copy-Item -LiteralPath (Get-SourcePath "build-config/README.md") -Destination (Get-SourcePath "README.md") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/NOTICE") -Destination (Get-SourcePath "NOTICE") -Force
Copy-Item -LiteralPath (Get-SourcePath "build-config/UPSTREAM-TERMS.md") -Destination (Get-SourcePath "UPSTREAM-TERMS.md") -Force
$installerDir = Get-SourcePath "installer"
New-Item -ItemType Directory -Force -Path $installerDir | Out-Null
Copy-Item -LiteralPath (Get-SourcePath "build-config/BreinDPI.iss") -Destination (Join-Path $installerDir "BreinDPI.iss") -Force

Write-Host "BreinDPI source patch completed."
Write-Host "Primary Zapret 2.0.0 is embedded at Assets/Fallback/zapret2-fallback.zip."
Write-Host "Zapret 1 remains available as the fallback generation."
