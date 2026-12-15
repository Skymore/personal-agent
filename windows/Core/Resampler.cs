using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace PersonalAgent.Core;

public sealed class Resampler
{
    readonly BufferedWaveProvider buffer;
    readonly ISampleProvider output;
    readonly int sourceRate;
    long received, produced;

    public Resampler(WaveFormat format)
    {
        sourceRate = format.SampleRate;
        if (format is WaveFormatExtensible extended) format = extended.ToStandardWaveFormat();
        buffer = new BufferedWaveProvider(format) { ReadFully = false };
        var samples = buffer.ToSampleProvider();
        if (format.Channels > 1)
        {
            var mono = new MultiplexingSampleProvider([samples], 1);
            mono.ConnectInputToOutput(0, 0);
            samples = format.Channels == 2 ? new StereoToMonoSampleProvider(samples) : mono;
        }
        output = new WdlResamplingSampleProvider(samples, AudioSession.Rate);
    }

    public short[] Convert(byte[] data, int count)
    {
        buffer.AddSamples(data, 0, count);
        received += count / buffer.WaveFormat.BlockAlign;
        // Keep a short look-ahead for the WDL filter and round once on the full timeline.
        int size = (int)(received * AudioSession.Rate / sourceRate - produced - 16);
        if (size <= 0) return [];
        var samples = new float[size];
        int frames = output.Read(samples, 0, size);
        produced += frames;
        var pcm = new short[frames];
        for (int i = 0; i < frames; i++)
            pcm[i] = (short)Math.Clamp(samples[i] * 32768f, short.MinValue, short.MaxValue);
        return pcm;
    }
}
