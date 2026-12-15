using PersonalAgent.Core;
using System.Runtime.InteropServices;
using Windows.Graphics.Capture;
using Windows.Graphics.DirectX;
using Windows.Graphics.DirectX.Direct3D11;
using Windows.Media.Core;

namespace PersonalAgent;

static class ScreenCapture
{
    [DllImport("d3d11.dll")]
    static extern int D3D11CreateDevice(nint adapter, int driver, nint software, uint flags,
        nint levels, int count, int sdk, out nint device, out int level, nint context);

    [DllImport("d3d11.dll")]
    static extern int CreateDirect3D11DeviceFromDXGIDevice(nint dxgi, out nint result);

    static IDirect3DDevice CreateDevice()
    {
        var iid = new Guid("54ec77fa-1377-44e6-8c32-88fd5f44c84c");
        Marshal.ThrowExceptionForHR(D3D11CreateDevice(0, 1, 0, 0x20, 0, 0, 7, out var native, out _, 0));
        nint dxgi = 0, projected = 0;
        try
        {
            Marshal.ThrowExceptionForHR(Marshal.QueryInterface(native, ref iid, out dxgi));
            Marshal.ThrowExceptionForHR(CreateDirect3D11DeviceFromDXGIDevice(dxgi, out projected));
            return WinRT.MarshalInterface<IDirect3DDevice>.FromAbi(projected);
        }
        finally
        {
            if (projected != 0) Marshal.Release(projected);
            if (dxgi != 0) Marshal.Release(dxgi);
            Marshal.Release(native);
        }
    }

    // Keep the surface leased until both the capture slot and the encoder have let go.
    sealed class Picture(Direct3D11CaptureFrame frame)
    {
        int references = 1;
        public Picture Retain()
        {
            Interlocked.Increment(ref references);
            return this;
        }
        public MediaStreamSample Sample(TimeSpan at)
        {
            var sample = MediaStreamSample.CreateFromDirect3D11Surface(frame.Surface, at);
            sample.Duration = ScreenEncoder.FrameDuration;
            Retain();
            sample.Processed += (_, _) => Release();
            return sample;
        }
        public void Release()
        {
            if (Interlocked.Decrement(ref references) == 0) frame.Dispose();
        }
    }

    public static async Task Record(GraphicsCaptureItem item, string folder, Func<double> clock, CancellationToken stop)
    {
        using var device = CreateDevice();
        var size = item.Size;
        using var pool = Direct3D11CaptureFramePool.CreateFreeThreaded(device,
            DirectXPixelFormat.B8G8R8A8UIntNormalized, 5, size);
        using var session = pool.CreateCaptureSession(item);
        object gate = new();
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Picture? latest = null, boundary = null;
        bool closed = false;
        string? error = null;

        void Arrived(Direct3D11CaptureFramePool sender, object args)
        {
            lock (gate)
            {
                if (closed || error != null) return;
                try
                {
                    var frame = sender.TryGetNextFrame();
                    if (frame == null) return;
                    if (frame.ContentSize.Width != size.Width || frame.ContentSize.Height != size.Height)
                    {
                        frame.Dispose();
                        error = Ui.T("所选窗口大小已改变，请重新选择录屏范围。", "The selected window changed size. Select the recording area again.");
                    }
                    else
                    {
                        latest?.Release();
                        latest = new Picture(frame);
                    }
                }
                catch (Exception ex) { error = ex.Message; }
                first.TrySetResult();
            }
        }

        void Closed(GraphicsCaptureItem sender, object args)
        {
            lock (gate) error = Ui.T("录屏目标已关闭。", "The screen recording source closed.");
            first.TrySetResult();
        }

        item.Closed += Closed;
        pool.FrameArrived += Arrived;
        try
        {
            session.StartCapture();
            try { await first.Task.WaitAsync(stop); }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { return; }
            var timeline = new ScreenClock(clock());
            lock (gate) boundary = latest?.Retain();
            async Task<MediaStreamSample?> Next()
            {
                double delay = timeline.Due - clock();
                if (delay > 0) await Task.Delay(TimeSpan.FromSeconds(delay));
                lock (gate)
                {
                    if (stop.IsCancellationRequested || error != null) return null;
                    if (timeline.Take(clock()) is not { } at)
                    {
                        // Freeze the boundary image until the next encoder requests its first frame.
                        boundary = latest!.Retain();
                        return null;
                    }
                    var sample = (boundary ?? latest!).Sample(at);
                    boundary?.Release();
                    boundary = null;
                    return sample;
                }
            }
            while (!stop.IsCancellationRequested)
            {
                lock (gate) if (error != null) throw new InvalidOperationException(error);
                await ScreenEncoder.Write(folder, size.Width, size.Height, timeline.Start, Next);
            }
        }
        finally
        {
            pool.FrameArrived -= Arrived;
            item.Closed -= Closed;
            lock (gate)
            {
                closed = true;
                boundary?.Release();
                latest?.Release();
            }
        }
    }
}
