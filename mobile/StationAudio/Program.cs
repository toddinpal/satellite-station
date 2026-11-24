using System.Text.Json;
using System.Runtime.Versioning;
using NAudio.CoreAudioApi;
using NAudio.Wave;

[assembly: SupportedOSPlatform("windows")]

try
{
    using var enumerator = new MMDeviceEnumerator();
    if (args is ["--list"])
    {
        var inputs = enumerator.EnumerateAudioEndPoints(DataFlow.Capture, DeviceState.Active);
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
    if (args is ["--native-wav", var nativeDeviceId, var wavePath, var secondsText])
    {
        if (!int.TryParse(secondsText, out var seconds) || seconds < 1 || seconds > 3600)
            throw new ArgumentException("Specify a recording duration between 1 and 3600 seconds.");
        using var nativeDevice = enumerator.GetDevice(nativeDeviceId);
        if (nativeDevice.DataFlow != DataFlow.Capture || nativeDevice.State != DeviceState.Active)
            throw new InvalidOperationException("The selected capture endpoint is unavailable.");
        using var nativeCapture = new WasapiCapture(nativeDevice, true, 40);
        using var file = new FileStream(wavePath, FileMode.CreateNew, FileAccess.Write, FileShare.Read);
        using var wave = new WaveFileWriter(file, nativeCapture.WaveFormat);
        var nativeFinished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        nativeCapture.DataAvailable += (_, data) => wave.Write(data.Buffer, 0, data.BytesRecorded);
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
    using var inputCapture = new WasapiCapture(device, true, 40)
    {
        WaveFormat = new WaveFormat(24_000, 16, 1),
    };
    var finished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    inputCapture.DataAvailable += (_, args) =>
    {
        if (args.BytesRecorded > 0) output.Write(args.Buffer, 0, args.BytesRecorded);
    };
    inputCapture.RecordingStopped += (_, args) =>
    {
        if (args.Exception is { } error) finished.TrySetException(error);
        else finished.TrySetResult();
    };
    inputCapture.StartRecording();
    await finished.Task;
    return 0;
}
catch (Exception error)
{
    Console.Error.WriteLine(error.Message);
    return 1;
}
