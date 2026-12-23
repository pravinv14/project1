#Requires -Version 5.1
<#
.SYNOPSIS
    Inline C# 5.0 performance and concurrency helpers for the Azure Infrastructure Operations Console.
.DESCRIPTION
    Compiles native C# 5.0 types into the current AppDomain using Add-Type (compatible with
    Windows PowerShell 5.1 and .NET Framework 4.x). Provides:
      - AzureOps.ProcessExecutor           : Async cmd.exe /c az.cmd executor with live LogBuffer streaming
      - AzureOps.ProcessRunner             : Compatibility facade delegating to ProcessExecutor
      - AzureOps.ProcessResult             : Immutable result DTO returned by ProcessExecutor
      - AzureOps.LogEntry / LogBuffer      : Thread-safe ConcurrentQueue-backed log buffer
      - AzureOps.VmItem                    : INotifyPropertyChanged model for WPF DataGrid binding
      - AzureOps.ExecutionJob              : INotifyPropertyChanged model for bulk orchestration tracking
      - AzureOps.ParameterItem             : INotifyPropertyChanged model for key-value --parameters DataGrid
      - AzureOps.ActionItem                : Metadata model for Quick Actions & 5-Pillar Script Catalog
      - AzureOps.SafeObservableCollection  : ObservableCollection with batched ReplaceAll support
#>

Set-StrictMode -Version Latest

if (-not ('AzureOps.SearchSuggestion' -as [type])) {
    $csharpSource = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;

namespace AzureOps
{
    /// <summary>
    /// Immutable execution result returned by ProcessRunner.
    /// </summary>
    public sealed class ProcessResult
    {
        public string Executable { get; private set; }
        public string Arguments { get; private set; }
        public string CommandLine { get; private set; }
        public int ExitCode { get; private set; }
        public string StdOut { get; private set; }
        public string StdErr { get; private set; }
        public long DurationMs { get; private set; }
        public bool TimedOut { get; private set; }
        public bool Canceled { get; private set; }

        public ProcessResult(
            string executable,
            string arguments,
            int exitCode,
            string stdOut,
            string stdErr,
            long durationMs,
            bool timedOut,
            bool canceled)
        {
            Executable = executable ?? string.Empty;
            Arguments = arguments ?? string.Empty;
            CommandLine = string.IsNullOrEmpty(Arguments)
                ? Executable
                : string.Format("{0} {1}", Executable, Arguments);
            ExitCode = exitCode;
            StdOut = stdOut ?? string.Empty;
            StdErr = stdErr ?? string.Empty;
            DurationMs = durationMs;
            TimedOut = timedOut;
            Canceled = canceled;
        }
    }

    /// <summary>
    /// Deadlock-free asynchronous external process executor engineered for az.cmd on Windows PowerShell 5.1.
    /// Uses ProcessStartInfo (cmd.exe /d /s /c) with BeginOutputReadLine / BeginErrorReadLine,
    /// streams live lines directly into the lock-free LogBuffer (no PS Runspace callback on ThreadPool threads),
    /// and kills the entire process tree (az.cmd -> python.exe) on timeout or cancellation.
    /// </summary>
    public static class ProcessExecutor
    {
        private const int PollIntervalMs = 150;

        /// <summary>
        /// Resolves the path to az.cmd (or az) across PATH and standard Windows install locations.
        /// </summary>
        public static string ResolveAzPath()
        {
            string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
            string[] dirs = pathEnv.Split(new char[] { Path.PathSeparator }, StringSplitOptions.RemoveEmptyEntries);
            string[] candidates = new string[] { "az.cmd", "az.exe", "az" };

            for (int i = 0; i < dirs.Length; i++)
            {
                string dir = dirs[i].Trim().Trim('"');
                if (string.IsNullOrEmpty(dir))
                {
                    continue;
                }

                for (int j = 0; j < candidates.Length; j++)
                {
                    string full = Path.Combine(dir, candidates[j]);
                    if (File.Exists(full))
                    {
                        return full;
                    }
                }
            }

            string progX86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
            string progFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            string[] wellKnown = new string[]
            {
                string.IsNullOrEmpty(progX86) ? string.Empty : Path.Combine(progX86, @"Microsoft SDKs\Azure\CLI2\wbin\az.cmd"),
                string.IsNullOrEmpty(progFiles) ? string.Empty : Path.Combine(progFiles, @"Microsoft SDKs\Azure\CLI2\wbin\az.cmd")
            };

            for (int i = 0; i < wellKnown.Length; i++)
            {
                if (!string.IsNullOrEmpty(wellKnown[i]) && File.Exists(wellKnown[i]))
                {
                    return wellKnown[i];
                }
            }

            return null;
        }

        /// <summary>
        /// Safely quotes a single command-line argument following Windows CRT parsing rules.
        /// </summary>
        public static string EscapeArgument(string arg)
        {
            if (arg == null)
            {
                return "\"\"";
            }

            if (arg.Length == 0)
            {
                return "\"\"";
            }

            bool needsQuotes = false;
            for (int i = 0; i < arg.Length; i++)
            {
                char c = arg[i];
                if (c == ' ' || c == '\t' || c == '\n' || c == '\v' || c == '"')
                {
                    needsQuotes = true;
                    break;
                }
            }

            if (!needsQuotes)
            {
                return arg;
            }

            StringBuilder sb = new StringBuilder();
            sb.Append('"');

            int backslashes = 0;
            for (int i = 0; i < arg.Length; i++)
            {
                char c = arg[i];
                if (c == '\\')
                {
                    backslashes++;
                }
                else if (c == '"')
                {
                    sb.Append('\\', (backslashes * 2) + 1);
                    sb.Append('"');
                    backslashes = 0;
                }
                else
                {
                    if (backslashes > 0)
                    {
                        sb.Append('\\', backslashes);
                        backslashes = 0;
                    }
                    sb.Append(c);
                }
            }

            if (backslashes > 0)
            {
                sb.Append('\\', backslashes * 2);
            }

            sb.Append('"');
            return sb.ToString();
        }

        /// <summary>
        /// Joins an argument array into a safely escaped Windows command-line string.
        /// </summary>
        public static string BuildArgumentString(string[] args)
        {
            if (args == null || args.Length == 0)
            {
                return string.Empty;
            }

            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < args.Length; i++)
            {
                if (i > 0)
                {
                    sb.Append(' ');
                }
                sb.Append(EscapeArgument(args[i]));
            }
            return sb.ToString();
        }

        /// <summary>
        /// Executes an executable with asynchronous stdout/stderr capture, optional line streaming callback,
        /// timeout enforcement, and CancellationToken support.
        /// </summary>
        public static ProcessResult Run(
            string executable,
            string arguments,
            int timeoutMs,
            CancellationToken cancellationToken,
            Action<string, bool> onOutputLine,
            string workingDirectory)
        {
            if (string.IsNullOrEmpty(executable))
            {
                throw new ArgumentException("Executable path must not be empty.", "executable");
            }

            string effectiveArgs = arguments ?? string.Empty;
            StringBuilder stdOutBuilder = new StringBuilder();
            StringBuilder stdErrBuilder = new StringBuilder();
            object stdOutLock = new object();
            object stdErrLock = new object();
            Stopwatch sw = Stopwatch.StartNew();

            bool timedOut = false;
            bool canceled = false;
            int exitCode = -1;

            bool isBatchScript = executable.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase)
                || executable.EndsWith(".bat", StringComparison.OrdinalIgnoreCase);

            ProcessStartInfo psi = new ProcessStartInfo();
            if (isBatchScript)
            {
                string cmdExe = Environment.GetEnvironmentVariable("COMSPEC");
                if (string.IsNullOrEmpty(cmdExe))
                {
                    cmdExe = "cmd.exe";
                }
                psi.FileName = cmdExe;
                // Outer quotes required by cmd.exe /s /c to preserve inner quoted paths and arguments.
                psi.Arguments = string.Format("/d /s /c \"\"{0}\" {1}\"", executable, effectiveArgs);
            }
            else
            {
                psi.FileName = executable;
                psi.Arguments = effectiveArgs;
            }

            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.RedirectStandardInput = false;
            psi.StandardOutputEncoding = Encoding.UTF8;
            psi.StandardErrorEncoding = Encoding.UTF8;

            if (!string.IsNullOrEmpty(workingDirectory) && Directory.Exists(workingDirectory))
            {
                psi.WorkingDirectory = workingDirectory;
            }

            // Ensure Azure CLI outputs plain UTF-8 without interactive prompts or ANSI color escapes.
            if (!psi.EnvironmentVariables.ContainsKey("AZURE_CORE_NO_COLOR"))
            {
                psi.EnvironmentVariables["AZURE_CORE_NO_COLOR"] = "true";
            }
            if (!psi.EnvironmentVariables.ContainsKey("PYTHONIOENCODING"))
            {
                psi.EnvironmentVariables["PYTHONIOENCODING"] = "utf-8";
            }

            using (Process process = new Process())
            {
                process.StartInfo = psi;
                process.EnableRaisingEvents = true;

                process.OutputDataReceived += delegate(object sender, DataReceivedEventArgs e)
                {
                    if (e.Data == null)
                    {
                        return;
                    }
                    lock (stdOutLock)
                    {
                        if (stdOutBuilder.Length > 0)
                        {
                            stdOutBuilder.AppendLine();
                        }
                        stdOutBuilder.Append(e.Data);
                    }
                    if (onOutputLine != null)
                    {
                        try
                        {
                            onOutputLine(e.Data, false);
                        }
                        catch
                        {
                            // Never let a UI callback tear down the async reader thread.
                        }
                    }
                };

                process.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e)
                {
                    if (e.Data == null)
                    {
                        return;
                    }
                    lock (stdErrLock)
                    {
                        if (stdErrBuilder.Length > 0)
                        {
                            stdErrBuilder.AppendLine();
                        }
                        stdErrBuilder.Append(e.Data);
                    }
                    if (onOutputLine != null)
                    {
                        try
                        {
                            onOutputLine(e.Data, true);
                        }
                        catch
                        {
                            // Never let a UI callback tear down the async reader thread.
                        }
                    }
                };

                try
                {
                    if (!process.Start())
                    {
                        sw.Stop();
                        return new ProcessResult(
                            executable,
                            effectiveArgs,
                            -1,
                            string.Empty,
                            "Failed to start process.",
                            sw.ElapsedMilliseconds,
                            false,
                            false);
                    }

                    process.BeginOutputReadLine();
                    process.BeginErrorReadLine();

                    while (!process.WaitForExit(PollIntervalMs))
                    {
                        if (cancellationToken.IsCancellationRequested)
                        {
                            canceled = true;
                            KillProcessTree(process);
                            break;
                        }

                        if (timeoutMs > 0 && sw.ElapsedMilliseconds >= timeoutMs)
                        {
                            timedOut = true;
                            KillProcessTree(process);
                            break;
                        }
                    }

                    if (!canceled && !timedOut)
                    {
                        // Parameterless WaitForExit guarantees all async Output/Error events have flushed.
                        process.WaitForExit();
                        exitCode = process.ExitCode;
                    }
                    else
                    {
                        // Wait briefly for handles to drain after termination.
                        try
                        {
                            process.WaitForExit(2000);
                        }
                        catch
                        {
                        }
                        exitCode = timedOut ? 124 : 130;
                    }
                }
                catch (Exception ex)
                {
                    lock (stdErrLock)
                    {
                        if (stdErrBuilder.Length > 0)
                        {
                            stdErrBuilder.AppendLine();
                        }
                        stdErrBuilder.Append(ex.Message);
                    }
                    exitCode = -1;
                }
                finally
                {
                    sw.Stop();
                }
            }

            string finalOut;
            string finalErr;
            lock (stdOutLock)
            {
                finalOut = stdOutBuilder.ToString();
            }
            lock (stdErrLock)
            {
                finalErr = stdErrBuilder.ToString();
            }

            return new ProcessResult(
                executable,
                effectiveArgs,
                exitCode,
                finalOut,
                finalErr,
                sw.ElapsedMilliseconds,
                timedOut,
                canceled);
        }

        /// <summary>
        /// Overload for simple invocations from PowerShell without callbacks or working directory.
        /// </summary>
        public static ProcessResult Run(
            string executable,
            string arguments,
            int timeoutMs,
            CancellationToken cancellationToken)
        {
            return Run(executable, arguments, timeoutMs, cancellationToken, null, null);
        }

        /// <summary>
        /// Executes az.cmd asynchronously and streams stderr (and optionally stdout) lines directly
        /// into the lock-free LogBuffer from C# async reader threads (safe on PS 5.1 with no Runspace dependency).
        /// </summary>
        public static ProcessResult ExecuteAz(
            string azPath,
            string arguments,
            int timeoutMs,
            CancellationToken cancellationToken,
            LogBuffer streamBuffer,
            string streamSource,
            bool streamStdOut)
        {
            string source = string.IsNullOrEmpty(streamSource) ? "az" : streamSource;
            Action<string, bool> lineSink = null;

            if (streamBuffer != null)
            {
                lineSink = delegate(string line, bool isErr)
                {
                    if (string.IsNullOrEmpty(line))
                    {
                        return;
                    }
                    if (isErr)
                    {
                        string level = line.IndexOf("WARNING", StringComparison.OrdinalIgnoreCase) >= 0
                            ? "WARN"
                            : "INFO";
                        streamBuffer.Enqueue(level, source, line);
                    }
                    else if (streamStdOut)
                    {
                        streamBuffer.Enqueue("OUTPUT", source, line);
                    }
                };
            }

            return Run(azPath, arguments, timeoutMs, cancellationToken, lineSink, null);
        }

        /// <summary>
        /// Terminates a process and all descendant processes (critical for az.cmd -> python.exe trees).
        /// </summary>
        private static void KillProcessTree(Process process)
        {
            int pid = -1;
            try
            {
                pid = process.Id;
            }
            catch
            {
                return;
            }

            if (Path.DirectorySeparatorChar == '\\' && pid > 0)
            {
                try
                {
                    ProcessStartInfo killInfo = new ProcessStartInfo();
                    killInfo.FileName = "taskkill.exe";
                    killInfo.Arguments = string.Format("/PID {0} /T /F", pid);
                    killInfo.UseShellExecute = false;
                    killInfo.CreateNoWindow = true;
                    killInfo.RedirectStandardOutput = true;
                    killInfo.RedirectStandardError = true;

                    using (Process killer = Process.Start(killInfo))
                    {
                        if (killer != null)
                        {
                            killer.WaitForExit(3000);
                        }
                    }
                }
                catch
                {
                    // Fallback below.
                }
            }

            try
            {
                if (!process.HasExited)
                {
                    process.Kill();
                }
            }
            catch
            {
                // Process may have already exited.
            }
        }
    }

    /// <summary>
    /// Compatibility facade forwarding ProcessRunner calls to ProcessExecutor.
    /// </summary>
    public static class ProcessRunner
    {
        public static string ResolveAzPath()
        {
            return ProcessExecutor.ResolveAzPath();
        }

        public static string EscapeArgument(string arg)
        {
            return ProcessExecutor.EscapeArgument(arg);
        }

        public static string BuildArgumentString(string[] args)
        {
            return ProcessExecutor.BuildArgumentString(args);
        }

        public static ProcessResult Run(
            string executable,
            string arguments,
            int timeoutMs,
            CancellationToken cancellationToken)
        {
            return ProcessExecutor.Run(executable, arguments, timeoutMs, cancellationToken);
        }

        public static ProcessResult Run(
            string executable,
            string arguments,
            int timeoutMs,
            CancellationToken cancellationToken,
            Action<string, bool> onOutputLine,
            string workingDirectory)
        {
            return ProcessExecutor.Run(executable, arguments, timeoutMs, cancellationToken, onOutputLine, workingDirectory);
        }
    }

    /// <summary>
    /// Represents a single structured log entry emitted by UI or background Runspaces.
    /// </summary>
    public sealed class LogEntry
    {
        public DateTime Timestamp { get; private set; }
        public string Level { get; private set; }
        public string Source { get; private set; }
        public string Message { get; private set; }
        public string FormattedLine { get; private set; }

        public LogEntry(string level, string source, string message)
        {
            Timestamp = DateTime.Now;
            Level = string.IsNullOrEmpty(level) ? "INFO" : level.ToUpperInvariant();
            Source = string.IsNullOrEmpty(source) ? "System" : source;
            Message = message ?? string.Empty;
            FormattedLine = string.Format("[{0:HH:mm:ss.fff}] [{1,-7}] [{2}] {3}", Timestamp, Level, Source, Message);
        }
    }

    /// <summary>
    /// Lock-free ConcurrentQueue buffer allowing Runspaces to emit logs at high frequency
    /// while the WPF DispatcherTimer drains them in batches without freezing the UI.
    /// </summary>
    public sealed class LogBuffer
    {
        private readonly ConcurrentQueue<LogEntry> _queue;
        private readonly int _maxPending;
        private int _pendingCount;

        public LogBuffer() : this(10000)
        {
        }

        public LogBuffer(int maxPending)
        {
            _queue = new ConcurrentQueue<LogEntry>();
            _maxPending = maxPending > 0 ? maxPending : 10000;
            _pendingCount = 0;
        }

        public int Count
        {
            get { return _pendingCount; }
        }

        public void Enqueue(string level, string source, string message)
        {
            LogEntry entry = new LogEntry(level, source, message);
            _queue.Enqueue(entry);
            int current = Interlocked.Increment(ref _pendingCount);

            // Prevent unbounded memory growth if the UI is paused for a very long run.
            if (current > _maxPending)
            {
                LogEntry discarded;
                if (_queue.TryDequeue(out discarded))
                {
                    Interlocked.Decrement(ref _pendingCount);
                }
            }
        }

        public LogEntry[] DrainAll(int maxItems)
        {
            List<LogEntry> items = new List<LogEntry>();
            int limit = maxItems > 0 ? maxItems : 500;
            LogEntry entry;

            while (items.Count < limit && _queue.TryDequeue(out entry))
            {
                Interlocked.Decrement(ref _pendingCount);
                items.Add(entry);
            }

            return items.ToArray();
        }
    }

    /// <summary>
    /// Bindable Azure Virtual Machine model implementing INotifyPropertyChanged for WPF DataGrid.
    /// </summary>
    public sealed class VmItem : INotifyPropertyChanged
    {
        private bool _isSelected;
        private string _id;
        private string _name;
        private string _resourceGroup;
        private string _location;
        private string _vmSize;
        private string _osType;
        private string _powerState;
        private string _privateIp;
        private string _publicIp;
        private string _provisioningState;
        private string _subscriptionId;
        private string _lastRunStatus;
        private string _lastRunTime;
        private string _lastRunOutput;
        private string _tagsSummary;

        public event PropertyChangedEventHandler PropertyChanged;

        public VmItem()
        {
            _id = string.Empty;
            _name = string.Empty;
            _resourceGroup = string.Empty;
            _location = string.Empty;
            _vmSize = string.Empty;
            _osType = "Unknown";
            _powerState = "unknown";
            _privateIp = "-";
            _publicIp = "-";
            _provisioningState = string.Empty;
            _subscriptionId = string.Empty;
            _lastRunStatus = "Idle";
            _lastRunTime = "-";
            _lastRunOutput = string.Empty;
            _tagsSummary = string.Empty;
        }

        public bool IsSelected
        {
            get { return _isSelected; }
            set { if (_isSelected != value) { _isSelected = value; OnPropertyChanged("IsSelected"); } }
        }

        public string Id
        {
            get { return _id; }
            set { if (_id != value) { _id = value ?? string.Empty; OnPropertyChanged("Id"); } }
        }

        public string Name
        {
            get { return _name; }
            set { if (_name != value) { _name = value ?? string.Empty; OnPropertyChanged("Name"); } }
        }

        public string ResourceGroup
        {
            get { return _resourceGroup; }
            set { if (_resourceGroup != value) { _resourceGroup = value ?? string.Empty; OnPropertyChanged("ResourceGroup"); } }
        }

        public string Location
        {
            get { return _location; }
            set { if (_location != value) { _location = value ?? string.Empty; OnPropertyChanged("Location"); } }
        }

        public string VmSize
        {
            get { return _vmSize; }
            set { if (_vmSize != value) { _vmSize = value ?? string.Empty; OnPropertyChanged("VmSize"); } }
        }

        public string OsType
        {
            get { return _osType; }
            set { if (_osType != value) { _osType = value ?? "Unknown"; OnPropertyChanged("OsType"); } }
        }

        public string PowerState
        {
            get { return _powerState; }
            set { if (_powerState != value) { _powerState = value ?? "unknown"; OnPropertyChanged("PowerState"); } }
        }

        public string PrivateIp
        {
            get { return _privateIp; }
            set { if (_privateIp != value) { _privateIp = value ?? "-"; OnPropertyChanged("PrivateIp"); } }
        }

        public string PublicIp
        {
            get { return _publicIp; }
            set { if (_publicIp != value) { _publicIp = value ?? "-"; OnPropertyChanged("PublicIp"); } }
        }

        public string ProvisioningState
        {
            get { return _provisioningState; }
            set { if (_provisioningState != value) { _provisioningState = value ?? string.Empty; OnPropertyChanged("ProvisioningState"); } }
        }

        public string SubscriptionId
        {
            get { return _subscriptionId; }
            set { if (_subscriptionId != value) { _subscriptionId = value ?? string.Empty; OnPropertyChanged("SubscriptionId"); } }
        }

        public string LastRunStatus
        {
            get { return _lastRunStatus; }
            set { if (_lastRunStatus != value) { _lastRunStatus = value ?? "Idle"; OnPropertyChanged("LastRunStatus"); } }
        }

        public string LastRunTime
        {
            get { return _lastRunTime; }
            set { if (_lastRunTime != value) { _lastRunTime = value ?? "-"; OnPropertyChanged("LastRunTime"); } }
        }

        public string LastRunOutput
        {
            get { return _lastRunOutput; }
            set { if (_lastRunOutput != value) { _lastRunOutput = value ?? string.Empty; OnPropertyChanged("LastRunOutput"); } }
        }

        public string TagsSummary
        {
            get { return _tagsSummary; }
            set { if (_tagsSummary != value) { _tagsSummary = value ?? string.Empty; OnPropertyChanged("TagsSummary"); } }
        }

        private void OnPropertyChanged(string propertyName)
        {
            PropertyChangedEventHandler handler = PropertyChanged;
            if (handler != null)
            {
                handler(this, new PropertyChangedEventArgs(propertyName));
            }
        }
    }

    /// <summary>
    /// Bindable bulk orchestration job model for real-time execution tracking.
    /// </summary>
    public sealed class ExecutionJob : INotifyPropertyChanged
    {
        private string _jobId;
        private string _vmName;
        private string _resourceGroup;
        private string _osType;
        private string _commandName;
        private string _status;
        private string _exitCode;
        private string _startedAt;
        private string _completedAt;
        private string _durationText;
        private string _summary;
        private string _fullOutput;
        private string _commandLine;

        public event PropertyChangedEventHandler PropertyChanged;

        public ExecutionJob()
        {
            _jobId = string.Empty;
            _vmName = string.Empty;
            _resourceGroup = string.Empty;
            _osType = string.Empty;
            _commandName = string.Empty;
            _status = "Queued";
            _exitCode = "-";
            _startedAt = "-";
            _completedAt = "-";
            _durationText = "-";
            _summary = string.Empty;
            _fullOutput = string.Empty;
            _commandLine = string.Empty;
        }

        public string JobId
        {
            get { return _jobId; }
            set { if (_jobId != value) { _jobId = value ?? string.Empty; OnPropertyChanged("JobId"); } }
        }

        public string VmName
        {
            get { return _vmName; }
            set { if (_vmName != value) { _vmName = value ?? string.Empty; OnPropertyChanged("VmName"); } }
        }

        public string ResourceGroup
        {
            get { return _resourceGroup; }
            set { if (_resourceGroup != value) { _resourceGroup = value ?? string.Empty; OnPropertyChanged("ResourceGroup"); } }
        }

        public string OsType
        {
            get { return _osType; }
            set { if (_osType != value) { _osType = value ?? string.Empty; OnPropertyChanged("OsType"); } }
        }

        public string CommandName
        {
            get { return _commandName; }
            set { if (_commandName != value) { _commandName = value ?? string.Empty; OnPropertyChanged("CommandName"); } }
        }

        public string Status
        {
            get { return _status; }
            set { if (_status != value) { _status = value ?? "Queued"; OnPropertyChanged("Status"); } }
        }

        public string ExitCode
        {
            get { return _exitCode; }
            set { if (_exitCode != value) { _exitCode = value ?? "-"; OnPropertyChanged("ExitCode"); } }
        }

        public string StartedAt
        {
            get { return _startedAt; }
            set { if (_startedAt != value) { _startedAt = value ?? "-"; OnPropertyChanged("StartedAt"); } }
        }

        public string CompletedAt
        {
            get { return _completedAt; }
            set { if (_completedAt != value) { _completedAt = value ?? "-"; OnPropertyChanged("CompletedAt"); } }
        }

        public string DurationText
        {
            get { return _durationText; }
            set { if (_durationText != value) { _durationText = value ?? "-"; OnPropertyChanged("DurationText"); } }
        }

        public string Summary
        {
            get { return _summary; }
            set { if (_summary != value) { _summary = value ?? string.Empty; OnPropertyChanged("Summary"); } }
        }

        public string FullOutput
        {
            get { return _fullOutput; }
            set { if (_fullOutput != value) { _fullOutput = value ?? string.Empty; OnPropertyChanged("FullOutput"); } }
        }

        public string CommandLine
        {
            get { return _commandLine; }
            set { if (_commandLine != value) { _commandLine = value ?? string.Empty; OnPropertyChanged("CommandLine"); } }
        }

        private void OnPropertyChanged(string propertyName)
        {
            PropertyChangedEventHandler handler = PropertyChanged;
            if (handler != null)
            {
                handler(this, new PropertyChangedEventArgs(propertyName));
            }
        }
    }

    /// <summary>
    /// Bindable key-value parameter row for the Parameters DataGrid (--parameters in az vm run-command invoke).
    /// Supports automatic population from catalog metadata or PowerShell AST param() discovery.
    /// </summary>
    public sealed class ParameterItem : INotifyPropertyChanged
    {
        private string _name;
        private string _value;
        private string _defaultValue;
        private string _description;
        private bool _isRequired;
        private string _source;

        public event PropertyChangedEventHandler PropertyChanged;

        public ParameterItem()
        {
            _name = string.Empty;
            _value = string.Empty;
            _defaultValue = string.Empty;
            _description = string.Empty;
            _isRequired = false;
            _source = "Manual";
        }

        public string Name
        {
            get { return _name; }
            set { if (_name != value) { _name = value ?? string.Empty; OnPropertyChanged("Name"); } }
        }

        public string Value
        {
            get { return _value; }
            set { if (_value != value) { _value = value ?? string.Empty; OnPropertyChanged("Value"); } }
        }

        public string DefaultValue
        {
            get { return _defaultValue; }
            set { if (_defaultValue != value) { _defaultValue = value ?? string.Empty; OnPropertyChanged("DefaultValue"); } }
        }

        public string Description
        {
            get { return _description; }
            set { if (_description != value) { _description = value ?? string.Empty; OnPropertyChanged("Description"); } }
        }

        public bool IsRequired
        {
            get { return _isRequired; }
            set { if (_isRequired != value) { _isRequired = value; OnPropertyChanged("IsRequired"); } }
        }

        public string Source
        {
            get { return _source; }
            set { if (_source != value) { _source = value ?? "Manual"; OnPropertyChanged("Source"); } }
        }

        private void OnPropertyChanged(string propertyName)
        {
            PropertyChangedEventHandler handler = PropertyChanged;
            if (handler != null)
            {
                handler(this, new PropertyChangedEventArgs(propertyName));
            }
        }
    }

    /// <summary>
    /// Metadata model representing a reusable operational task or imported one-off script
    /// aligned with the 5 Azure Well-Architected Framework pillars.
    /// </summary>
    public sealed class ActionItem : INotifyPropertyChanged
    {
        private string _id;
        private string _name;
        private string _description;
        private string _pillar;
        private string _category;
        private string _osType;
        private string _commandId;
        private string _scriptPath;
        private string _riskLevel;
        private string _source;
        private string _parametersJson;

        public event PropertyChangedEventHandler PropertyChanged;

        public ActionItem()
        {
            _id = string.Empty;
            _name = string.Empty;
            _description = string.Empty;
            _pillar = "Operational Excellence";
            _category = "General";
            _osType = "Both";
            _commandId = "Auto";
            _scriptPath = string.Empty;
            _riskLevel = "Low";
            _source = "BuiltIn";
            _parametersJson = "[]";
        }

        public string Id
        {
            get { return _id; }
            set { if (_id != value) { _id = value ?? string.Empty; OnPropertyChanged("Id"); } }
        }

        public string Name
        {
            get { return _name; }
            set { if (_name != value) { _name = value ?? string.Empty; OnPropertyChanged("Name"); } }
        }

        public string Description
        {
            get { return _description; }
            set { if (_description != value) { _description = value ?? string.Empty; OnPropertyChanged("Description"); } }
        }

        public string Pillar
        {
            get { return _pillar; }
            set { if (_pillar != value) { _pillar = value ?? "Operational Excellence"; OnPropertyChanged("Pillar"); } }
        }

        public string Category
        {
            get { return _category; }
            set { if (_category != value) { _category = value ?? "General"; OnPropertyChanged("Category"); } }
        }

        public string OsType
        {
            get { return _osType; }
            set { if (_osType != value) { _osType = value ?? "Both"; OnPropertyChanged("OsType"); } }
        }

        public string CommandId
        {
            get { return _commandId; }
            set { if (_commandId != value) { _commandId = value ?? "Auto"; OnPropertyChanged("CommandId"); } }
        }

        public string ScriptPath
        {
            get { return _scriptPath; }
            set { if (_scriptPath != value) { _scriptPath = value ?? string.Empty; OnPropertyChanged("ScriptPath"); } }
        }

        public string RiskLevel
        {
            get { return _riskLevel; }
            set { if (_riskLevel != value) { _riskLevel = value ?? "Low"; OnPropertyChanged("RiskLevel"); } }
        }

        public string Source
        {
            get { return _source; }
            set { if (_source != value) { _source = value ?? "BuiltIn"; OnPropertyChanged("Source"); } }
        }

        public string ParametersJson
        {
            get { return _parametersJson; }
            set { if (_parametersJson != value) { _parametersJson = value ?? "[]"; OnPropertyChanged("ParametersJson"); } }
        }

        public string DisplayName
        {
            get { return string.Format("[{0}] {1}", OsType, Name); }
        }

        private void OnPropertyChanged(string propertyName)
        {
            PropertyChangedEventHandler handler = PropertyChanged;
            if (handler != null)
            {
                handler(this, new PropertyChangedEventArgs(propertyName));
            }
        }
    }

    /// <summary>
    /// Bindable suggestion row displayed beneath the Gemini-style omni-search bar on the Home page.
    /// </summary>
    public sealed class SearchSuggestion : INotifyPropertyChanged
    {
        private string _title;
        private string _subtitle;
        private string _category;
        private string _badge;
        private string _kind;
        private string _targetId;
        private string _queryText;
        private int _score;

        public event PropertyChangedEventHandler PropertyChanged;

        public SearchSuggestion()
        {
            _title = string.Empty;
            _subtitle = string.Empty;
            _category = "Action";
            _badge = "Run";
            _kind = "Command";
            _targetId = string.Empty;
            _queryText = string.Empty;
            _score = 0;
        }

        public string Title
        {
            get { return _title; }
            set { if (_title != value) { _title = value ?? string.Empty; OnPropertyChanged("Title"); } }
        }

        public string Subtitle
        {
            get { return _subtitle; }
            set { if (_subtitle != value) { _subtitle = value ?? string.Empty; OnPropertyChanged("Subtitle"); } }
        }

        public string Category
        {
            get { return _category; }
            set { if (_category != value) { _category = value ?? "Action"; OnPropertyChanged("Category"); } }
        }

        public string Badge
        {
            get { return _badge; }
            set { if (_badge != value) { _badge = value ?? string.Empty; OnPropertyChanged("Badge"); } }
        }

        public string Kind
        {
            get { return _kind; }
            set { if (_kind != value) { _kind = value ?? "Command"; OnPropertyChanged("Kind"); } }
        }

        public string TargetId
        {
            get { return _targetId; }
            set { if (_targetId != value) { _targetId = value ?? string.Empty; OnPropertyChanged("TargetId"); } }
        }

        public string QueryText
        {
            get { return _queryText; }
            set { if (_queryText != value) { _queryText = value ?? string.Empty; OnPropertyChanged("QueryText"); } }
        }

        public int Score
        {
            get { return _score; }
            set { if (_score != value) { _score = value; OnPropertyChanged("Score"); } }
        }

        private void OnPropertyChanged(string propertyName)
        {
            PropertyChangedEventHandler handler = PropertyChanged;
            if (handler != null)
            {
                handler(this, new PropertyChangedEventArgs(propertyName));
            }
        }
    }

    /// <summary>
    /// ObservableCollection supporting a single Reset notification when replacing all items.
    /// Must be mutated on the WPF Dispatcher thread.
    /// </summary>
    public sealed class SafeObservableCollection<T> : ObservableCollection<T>
    {
        private bool _suppressNotification;

        public void ReplaceAll(IEnumerable<T> items)
        {
            _suppressNotification = true;
            try
            {
                Items.Clear();
                if (items != null)
                {
                    foreach (T item in items)
                    {
                        Items.Add(item);
                    }
                }
            }
            finally
            {
                _suppressNotification = false;
            }

            OnPropertyChanged(new PropertyChangedEventArgs("Count"));
            OnPropertyChanged(new PropertyChangedEventArgs("Item[]"));
            OnCollectionChanged(new NotifyCollectionChangedEventArgs(NotifyCollectionChangedAction.Reset));
        }

        protected override void OnCollectionChanged(NotifyCollectionChangedEventArgs e)
        {
            if (!_suppressNotification)
            {
                base.OnCollectionChanged(e);
            }
        }

        protected override void OnPropertyChanged(PropertyChangedEventArgs e)
        {
            if (!_suppressNotification)
            {
                base.OnPropertyChanged(e);
            }
        }
    }
}
'@

    Add-Type -TypeDefinition $csharpSource -Language CSharp -ReferencedAssemblies @('System', 'System.Core')
}
