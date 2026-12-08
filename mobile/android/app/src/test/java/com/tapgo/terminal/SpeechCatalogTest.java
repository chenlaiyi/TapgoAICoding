package com.tapgo.terminal;

import org.json.JSONObject;
import org.junit.Test;
import static org.junit.Assert.*;

public class SpeechCatalogTest {
    @Test
    public void parsesCatalogAndResolvesRouting() throws Exception {
        JSONObject raw = new JSONObject("{"
                + "\"providers\":[{\"id\":\"deepseek-asr\",\"name\":\"DeepSeek\",\"location\":\"cloud\","
                + "\"languages\":[\"auto\",\"zh\"],\"preparation\":{\"phase\":\"ready\"}}],"
                + "\"selection\":{\"mode\":\"auto\",\"providerId\":\"deepseek-asr\",\"language\":\"zh\"},"
                + "\"maxAudioBytes\":2097152,\"maxDurationSeconds\":60}");
        SpeechCatalog catalog = SpeechCatalog.parse(raw);
        assertNotNull(catalog);
        assertTrue(catalog.canRecordOnHost());
        assertEquals("DeepSeek 云端", catalog.selectedProvider().shortBadge());

        assertEquals(SpeechCatalog.Route.Kind.HOST,
                SpeechCatalog.resolveRoute(SpeechCatalog.VoiceEngine.AUTO, catalog).kind);
        assertEquals(SpeechCatalog.Route.Kind.ON_DEVICE,
                SpeechCatalog.resolveRoute(SpeechCatalog.VoiceEngine.AUTO, null).kind);
        assertEquals(SpeechCatalog.Route.Kind.ON_DEVICE,
                SpeechCatalog.resolveRoute(SpeechCatalog.VoiceEngine.ON_DEVICE, catalog).kind);
        assertEquals(SpeechCatalog.Route.Kind.UNAVAILABLE,
                SpeechCatalog.resolveRoute(SpeechCatalog.VoiceEngine.HOST, null).kind);
    }

    @Test
    public void encodesCanonical16kMonoWaveAndClipsToBounds() {
        short[] samples = new short[16_000];
        for (int i = 0; i < samples.length; i++) samples[i] = (short) (i % 1000);
        byte[] wav = SpeechCatalog.WaveEncoder.encodePcm16(samples, 10.0, 64_000);
        assertNotNull(wav);
        assertEquals(44 + 32_000, wav.length);
        Double duration = SpeechCatalog.WaveEncoder.validateWave(wav, 10.0);
        assertNotNull(duration);
        assertEquals(1.0, duration, 0.001);

        byte[] clipped = SpeechCatalog.WaveEncoder.encodePcm16(samples, 0.25, 64_000);
        assertNotNull(clipped);
        assertEquals(44 + 8_000, clipped.length);
        assertEquals(0.25, SpeechCatalog.WaveEncoder.validateWave(clipped, 10.0), 0.001);
        assertNull(SpeechCatalog.WaveEncoder.validateWave(clipped, 0.1));
    }

    @Test
    public void localizesSpeechErrors() {
        assertTrue(SpeechCatalog.localizedFailure("speech/invalid-audio", null, null).contains("限制"));
        assertTrue(SpeechCatalog.localizedFailure("speech/failed", "sign-in-required", null).contains("登录"));
        assertTrue(SpeechCatalog.localizedFailure("speech/failed", "quota-exceeded", null).contains("余额"));
    }
}
