using System;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using NetFix.Services;

using Application = System.Windows.Application;

namespace NetFix;

public partial class App : Application
{
    private const int MaxAnimationFrameRate = 240;
    private const string MutexName = "BreinDPI_SingleInstance_Mutex";
    private const string PipeName = "BreinDPI_SingleInstance_Pipe";
    private static Mutex? _mutex;
    private static CancellationTokenSource? _pipeCts;

    protected override void OnStartup(StartupEventArgs e)
    {
        bool fullCleanup = e.Args.Contains(CleanupService.FullArgument);
        if (fullCleanup || e.Args.Contains(CleanupService.BasicArgument))
        {
            StartupUri = null;
            ShutdownMode = ShutdownMode.OnExplicitShutdown;
            CleanUpAndExit(fullCleanup);
            return;
        }

        _mutex = new Mutex(true, MutexName, out bool isNewInstance);
        if (!isNewInstance && e.Args.Contains("--restarted"))
        {
            for (int attempt = 0; attempt < 40 && !isNewInstance; attempt++)
            {
                _mutex.Dispose();
                Thread.Sleep(200);
                _mutex = new Mutex(true, MutexName, out isNewInstance);
            }
        }
        if (!isNewInstance)
        {
            if (!e.Args.Contains("--autostart")) SignalExistingInstance();
            Shutdown();
            return;
        }

        ShowForkNoticeOnce();

        System.Windows.Media.Animation.Timeline.DesiredFrameRateProperty.OverrideMetadata(
            typeof(System.Windows.Media.Animation.Timeline),
            new FrameworkPropertyMetadata { DefaultValue = MaxAnimationFrameRate });

        System.Windows.Controls.ToolTipService.InitialShowDelayProperty.OverrideMetadata(typeof(DependencyObject), new FrameworkPropertyMetadata(300));
        System.Windows.Controls.ToolTipService.BetweenShowDelayProperty.OverrideMetadata(typeof(DependencyObject), new FrameworkPropertyMetadata(0));
        System.Windows.Controls.ToolTipService.ShowDurationProperty.OverrideMetadata(typeof(DependencyObject), new FrameworkPropertyMetadata(15000));

        if (SettingsService.Load().MaxPerformance) Motion.MakeTransitionsInstant();

        var startupSettings = SettingsService.Load();
        if (startupSettings.Theme == NetFix.Services.ThemeService.FollowSystem)
        {
            startupSettings.Theme = NetFix.Services.ThemeService.Resolve(startupSettings.Theme);
            SettingsService.Save(startupSettings);
        }
        NetFix.Services.ThemeService.Apply(startupSettings.Theme);
        if (NetFix.Services.ThemeService.IsLight)
            NetFix.Services.ThemeService.EnableCloseGlyphContrast();
        if (NetFix.Services.ThemeService.IsLight && !startupSettings.MaxPerformance)
            NetFix.Services.ThemeService.EnableCardShadows();

        DispatcherUnhandledException += OnDispatcherUnhandledException;
        TaskScheduler.UnobservedTaskException += OnUnobservedTaskException;

        base.OnStartup(e);
        StartPipeServer();
    }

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
    private void OnDispatcherUnhandledException(object sender, System.Windows.Threading.DispatcherUnhandledExceptionEventArgs e)
    {
        ServiceDebugLog.Write("crash", $"Необработанная ошибка: {e.Exception}");
        e.Handled = true;
        try
        {
            if (MainWindow is MainWindow main)
                main.ReportAction($"Произошла ошибка: {e.Exception.Message}. NetFix продолжает работу, подробности в журнале работы.", "error");
        }
        catch (Exception reportError)
        {
            ServiceDebugLog.Write("crash", $"Ошибку не удалось показать: {reportError.Message}");
        }
    }

    private static void OnUnobservedTaskException(object? sender, UnobservedTaskExceptionEventArgs e)
    {
        ServiceDebugLog.Write("crash", $"Ошибка в фоновой задаче: {e.Exception}");
        e.SetObserved();
    }

    private async void CleanUpAndExit(bool full)
    {
        try
        {
            await CleanupService.RunAsync(full);
        }
        catch (Exception ex)
        {
            ServiceDebugLog.Write("cleanup", $"Очистка прервалась: {ex.Message}");
        }
        finally
        {
            Shutdown();
        }
    }

    private static void SignalExistingInstance()
    {
        try
        {
            using var client = new NamedPipeClientStream(".", PipeName, PipeDirection.Out);
            client.Connect(500);
            using var writer = new StreamWriter(client);
            writer.WriteLine("ACTIVATE");
            writer.Flush();
        }
        catch
        {
        }
    }

    private static void StartPipeServer()
    {
        _pipeCts = new CancellationTokenSource();
        Task.Run(async () =>
        {
            while (!_pipeCts.Token.IsCancellationRequested)
            {
                try
                {
                    using var server = new NamedPipeServerStream(PipeName, PipeDirection.In, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
                    await server.WaitForConnectionAsync(_pipeCts.Token);
                    using var reader = new StreamReader(server);
                    var line = await reader.ReadLineAsync(_pipeCts.Token);
                    if (line == "ACTIVATE")
                    {
                        Current?.Dispatcher.BeginInvoke(() =>
                        {
                            if (Current.MainWindow is MainWindow main)
                            {
                                main.ShowFromTray();
                            }
                        });
                    }
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch
                {
                    await Task.Delay(100);
                }
            }
        });
    }

    protected override void OnExit(ExitEventArgs e)
    {
        _pipeCts?.Cancel();
        try { _mutex?.ReleaseMutex(); } catch { }
        base.OnExit(e);
    }
}
