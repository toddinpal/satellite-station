using System.Text.Json;
using System.Runtime.Versioning;
using System.Runtime.InteropServices;
using NAudio.CoreAudioApi;
using NAudio.Wave;

[assembly: SupportedOSPlatform("windows")]

try
{
    using var enumerator = new MMDeviceEnumerator();
    if (args is ["--list"] or ["--list-render"])
    {
        var direction = args[0] == "--list" ? DataFlow.Capture : DataFlow.Render;
        var inputs = enumerator.EnumerateAudioEndPoints(direction, DeviceState.Active);
        var devices = new List<object>();
        foreach (var input in inputs)
        {
            using (input)
            {
                devices.Add(new { id = input.ID, name = input.FriendlyName });
            }
        }
        Console.WriteLine(JsonSerializer.Serialize(devices));
        return 0;
    }
    if (args is ["--play-device", var outputDeviceId])
    {
        using var render = enumerator.GetDevice(outputDeviceId);
        if (render.DataFlow != DataFlow.Render || render.State != DeviceState.Active)
            throw new InvalidOperationException("The configured radio playback endpoint is unavailable.");
        using var playback = new WasapiPlayerBuilder()
            .WithDevice(render)
            .WithLatency(80)
            .Build();
        var buffer = new BufferedWaveProvider(new WaveFormat(24_000, 16, 1), TimeSpan.FromMilliseconds(450));
        playback.Init(buffer);
        playback.Play();
        Console.WriteLine("READY");
        using var microphone = Console.OpenStandardInput();
        var frame = new byte[4800];
        try
        {
            for (;;)
            {
                await microphone.ReadExactlyAsync(frame);
                buffer.AddSamples(frame, 0, frame.Length);
            }
        }
        catch (EndOfStreamException)
        {
            return 0;
        }
        finally
        {
            playback.Stop();
        }
    }
    if (args is ["--native-wav", var nativeDeviceId, var wavePath, var secondsText])
    {
        if (!int.TryParse(secondsText, out var seconds) || seconds < 1 || seconds > 3600)
            throw new ArgumentException("Specify a recording duration between 1 and 3600 seconds.");
        using var nativeDevice = enumerator.GetDevice(nativeDeviceId);
        if (nativeDevice.DataFlow != DataFlow.Capture || nativeDevice.State != DeviceState.Active)
            throw new InvalidOperationException("The selected capture endpoint is unavailable.");
        using var nativeCapture = new WasapiRecorderBuilder()
            .WithDevice(nativeDevice)
            .WithBufferLength(40)
            .Build();
        using var file = new FileStream(wavePath, FileMode.CreateNew, FileAccess.Write, FileShare.Read);
        using var wave = new WaveFileWriter(file, nativeCapture.WaveFormat);
        var nativeFinished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        nativeCapture.DataAvailable += (samples, _, _, _) => wave.Write(samples);
        nativeCapture.RecordingStopped += (_, status) =>
        {
            if (status.Exception is { } error) nativeFinished.TrySetException(error);
            else nativeFinished.TrySetResult();
        };
        nativeCapture.StartRecording();
        Console.WriteLine($"Recording {nativeDevice.FriendlyName}: {nativeCapture.WaveFormat}");
        await Task.WhenAny(Task.Delay(TimeSpan.FromSeconds(seconds)), nativeFinished.Task);
        if (!nativeFinished.Task.IsCompleted) nativeCapture.StopRecording();
        await nativeFinished.Task;
        return 0;
    }
    if (args is not ["--device", var deviceId])
        throw new ArgumentException("Use --list or --device followed by a Windows capture endpoint ID.");

    // An explicit capture endpoint is mandatory. Windows' default microphone is never used.
    using var device = enumerator.GetDevice(deviceId);
    if (device.DataFlow != DataFlow.Capture || device.State != DeviceState.Active)
        throw new InvalidOperationException("The selected Digirig capture endpoint is unavailable.");
    using var output = Console.OpenStandardOutput();
    var finished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    using var inputCapture = StartReceiveCapture(device, output, finished);
    await finished.Task;
    return 0;
}
catch (Exception error)
{
    Console.Error.WriteLine(error.Message);
    return 1;
}

static WasapiRecorder StartReceiveCapture(MMDevice device, Stream output, TaskCompletionSource finished)
{
    const int rawModeUnsupported = unchecked((int)0x88890027);
    try
    {
        // Speech enhancements can suppress radio audio before it reaches the gateway.
        return Start(raw: true);
    }
    catch (COMException error) when (error.HResult == rawModeUnsupported)
    {
        return Start(raw: false);
    }

    WasapiRecorder Start(bool raw)
    {
        var builder = new WasapiRecorderBuilder()
            .WithDevice(device)
            .WithBufferLength(40)
            .WithFormat(new WaveFormat(24_000, 16, 1));
        if (raw) builder.WithRawMode();
        var recorder = builder.Build();
        try
        {
            recorder.DataAvailable += (samples, _, _, _) => output.Write(samples);
            recorder.RecordingStopped += (_, status) =>
            {
                if (status.Exception is { } error) finished.TrySetException(error);
                else finished.TrySetResult();
            };
            recorder.StartRecording();
            return recorder;
        }
        catch
        {
            recorder.Dispose();
            throw;
        }
    }
}
