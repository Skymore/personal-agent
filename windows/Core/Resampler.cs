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
        if (format.Channels > 1) samples = new MonoMix(samples);
        output = new WdlResamplingSampleProvider(samples, AudioSession.Rate);
    }

    // WASAPI can deliver speech on the center or rear channels of a surround device.
    sealed class MonoMix(ISampleProvider source) : ISampleProvider
    {
        public WaveFormat WaveFormat { get; } = WaveFormat.CreateIeeeFloatWaveFormat(source.WaveFormat.SampleRate, 1);
        readonly int channels = source.WaveFormat.Channels;
        float[] input = [];

        public int Read(float[] buffer, int offset, int count)
        {
            int needed = count * channels;
            if (input.Length < needed) input = new float[needed];
            int frames = source.Read(input, 0, needed) / channels;
            for (int frame = 0; frame < frames; frame++)
            {
                float sum = 0;
                for (int c = 0; c < channels; c++) sum += input[frame * channels + c];
                buffer[offset + frame] = sum / channels;
            }
            return frames;
        }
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
