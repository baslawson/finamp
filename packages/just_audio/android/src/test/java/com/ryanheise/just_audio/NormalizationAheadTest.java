package com.ryanheise.just_audio;

import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.audio.AudioProcessor.AudioFormat;
import androidx.media3.exoplayer.audio.AudioSink;
import java.lang.reflect.Proxy;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/** Without a crossfade, each song starts at its own gain: Flutter only hears of it once it's heard. */
public final class NormalizationAheadTest {
    private static final String ID = "ahead";
    private static final int RATE = 48000;
    private static final AudioFormat FORMAT = new AudioFormat(RATE, 2, C.ENCODING_PCM_16BIT);
    private static final float LEVEL = 0.25f;

    private final NormalizationAudioProcessor processor = new NormalizationAudioProcessor(ID);
    private final CrossfadeAudioSink sink;
    private float last;

    private NormalizationAheadTest() throws Exception {
        NormalizationSettings.remove(ID);
        processor.configure(FORMAT);
        processor.flush();
        AudioSink delegate = (AudioSink) Proxy.newProxyInstance(AudioSink.class.getClassLoader(),
                new Class<?>[] {AudioSink.class}, (proxy, method, args) -> {
                    if (method.getName().equals("handleBuffer")) {
                        processor.queueInput((ByteBuffer) args[0]);
                        ByteBuffer pcm = processor.getOutput().order(ByteOrder.nativeOrder());
                        while (pcm.hasRemaining()) last = pcm.getFloat();
                        return true;
                    }
                    if (method.getName().equals("flush") || method.getName().equals("reset")) processor.flush();
                    Class<?> result = method.getReturnType();
                    return result == boolean.class ? (Object) false : result == long.class ? (Object) 0L
                            : result == int.class ? (Object) 0 : null;
                });
        sink = new CrossfadeAudioSink(delegate, ID);
        sink.configure(new Format.Builder().setSampleRate(RATE).setChannelCount(2)
                .setPcmEncoding(C.ENCODING_PCM_16BIT).build(), 0, null);
    }

    public static void main(String[] args) throws Exception {
        CrossfadeBridge.disarm();

        NormalizationAheadTest player = new NormalizationAheadTest();
        player.hear("a", 0, "b", -6);
        player.sink.handleDiscontinuity(); // The first song isn't the next one.
        player.expect(0, 5, "the song it starts with");
        player.sink.handleDiscontinuity();
        player.expect(-6, 200, "the next song, before the app knows");
        player.hear("a", 0, "b", -6); // Something else changed while the last of "a" is heard.
        player.expect(-6, 5, "still the next song");
        player.hear("a", 3, "b", -3); // As the listener chose another level.
        player.expect(-3, 200, "a changed level");
        player.hear("b", -3, "c", 6);
        player.expect(-3, 5, "the song, now heard");
        player.sink.handleDiscontinuity();
        player.expect(6, 200, "the one after that");

        // Back within "b" while its last bit is heard: that's what goes on, and then "c" again.
        player.sink.flush();
        player.sink.handleDiscontinuity();
        player.expect(-3, 1, "the song sought in");
        player.sink.handleDiscontinuity();
        player.expect(6, 200, "the next song again");

        // To another song: from its first sample.
        player.hear("c", 6, "d", 0);
        NormalizationSettings.beforeSeek(ID, "x", NormalizationSettings.value(true, -12, 0));
        player.expect(6, 5, "the song until the jump");
        player.sink.flush();
        player.sink.handleDiscontinuity();
        player.expect(-12, 1, "the song jumped to");
        player.hear("x", -12, "y", 0);
        // A jump that didn't happen.
        NormalizationSettings.beforeSeek(ID, "a", NormalizationSettings.value(true, 6, 0));
        player.hear("x", -12, "y", 0);
        player.sink.flush();
        player.expect(-12, 1, "the song that goes on");

        // Repeated, and the last one.
        player.hear("x", -12, "x", -12);
        player.sink.handleDiscontinuity();
        player.expect(-12, 5, "a repeated song");
        player.hear("x", -9, "x", -9);
        player.expect(-9, 200, "a repeated song at another level");
        player.hear("x", -9, null, 0);
        player.sink.handleDiscontinuity();
        player.expect(-9, 5, "a song nobody announced");
        // Repeating is turned on, or another song put next, while the next one is being processed already.
        for (String then : new String[] {"a", "d"}) {
            double level = then.equals("a") ? 0 : 6;
            player.hear("a", 0, "b", -6);
            player.sink.handleDiscontinuity();
            player.expect(-6, 200, "the next song as it was");
            player.hear("a", 0, then, level);
            player.sink.flush();
            player.sink.handleDiscontinuity();
            player.expect(0, 1, "the song still heard");
            player.sink.handleDiscontinuity();
            player.expect(level, 200, "what comes next now");
            player.hear(then, level, null, 0);
        }
        // Players that only ever play one.
        NormalizationSettings.set(ID, true, 0, 0);
        player.sink.handleDiscontinuity();
        player.expect(0, 200, "a player without songs");

        NormalizationSettings.remove(ID);
        System.out.println("Normalization ahead: a song's own gain from its start, after changes, seeks, jumps and repeats");
    }

    private void hear(String track, double gainDb, String next, double nextGainDb) {
        NormalizationSettings.set(ID, track, NormalizationSettings.value(true, gainDb, 0), next,
                next == null ? null : NormalizationSettings.value(true, nextGainDb, 0));
    }

    /** The level after [ms] more of the music. */
    private void expect(double gainDb, int ms, String what) throws Exception {
        int frames = RATE / 1000 * ms;
        ByteBuffer input = ByteBuffer.allocateDirect(frames * 4).order(ByteOrder.nativeOrder());
        for (int i = 0; i < frames * 2; i++) input.putShort((short) (LEVEL * 32768));
        input.flip();
        assert sink.handleBuffer(input, 0, 1);
        double wanted = LEVEL * Math.pow(10, gainDb / 20);
        assert Math.abs(last - wanted) < 0.002 : what + " plays at " + last + " instead of " + wanted;
    }
}
