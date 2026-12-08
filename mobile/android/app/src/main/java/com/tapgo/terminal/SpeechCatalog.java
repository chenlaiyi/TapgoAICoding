package com.tapgo.terminal;

import org.json.JSONArray;
import org.json.JSONObject;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/** Speech-to-text catalog parsing, engine routing, and canonical 16 kHz mono PCM16 WAV encoding. */
final class SpeechCatalog {
    enum VoiceEngine {
        AUTO("auto", "自动（优先云端）", "电脑已启用语音输入插件时优先使用 DeepSeek 云端识别，否则自动使用本机听写"),
        HOST("host", "仅宿主机 / 云端", "通过已配对电脑的语音输入插件（DeepSeek 云端或 SenseVoice）转写录音"),
        ON_DEVICE("onDevice", "仅本机识别", "始终使用安卓系统语音识别，不向电脑发送音频");

        final String rawValue;
        final String title;
        final String subtitle;

        VoiceEngine(String rawValue, String title, String subtitle) {
            this.rawValue = rawValue;
            this.title = title;
            this.subtitle = subtitle;
        }

        static VoiceEngine fromRaw(String raw) {
            if (raw == null) return AUTO;
            for (VoiceEngine value : values()) {
                if (value.rawValue.equals(raw)) return value;
            }
            return AUTO;
        }
    }

    static final class ProviderView {
        final String id;
        final String name;
        final String location;
        final List<String> languages;
        final String phase;
        final String unavailableReason;

        ProviderView(String id, String name, String location, List<String> languages, String phase, String unavailableReason) {
            this.id = id;
            this.name = name;
            this.location = location;
            this.languages = languages;
            this.phase = phase;
            this.unavailableReason = unavailableReason;
        }

        boolean isCloud() { return "cloud".equals(location); }

        boolean canRecord() {
            return "ready".equals(phase) || "standby".equals(phase) || "waking".equals(phase);
        }

        String shortBadge() {
            return isCloud() ? (name + " 云端") : (name + " 宿主机");
        }
    }

    static final class Route {
        enum Kind { HOST, ON_DEVICE, UNAVAILABLE }
        final Kind kind;
        final SpeechCatalog catalog;
        final String errorMessage;

        private Route(Kind kind, SpeechCatalog catalog, String errorMessage) {
            this.kind = kind;
            this.catalog = catalog;
            this.errorMessage = errorMessage;
        }

        static Route host(SpeechCatalog catalog) { return new Route(Kind.HOST, catalog, null); }
        static Route onDevice() { return new Route(Kind.ON_DEVICE, null, null); }
        static Route unavailable(String message) { return new Route(Kind.UNAVAILABLE, null, message); }
    }

    final List<ProviderView> providers;
    final String selectionMode;
    final String selectedProviderId;
    final String language;
    final int maxAudioBytes;
    final double maxDurationSeconds;

    SpeechCatalog(List<ProviderView> providers, String selectionMode, String selectedProviderId,
                  String language, int maxAudioBytes, double maxDurationSeconds) {
        this.providers = Collections.unmodifiableList(providers);
        this.selectionMode = selectionMode;
        this.selectedProviderId = selectedProviderId;
        this.language = language;
        this.maxAudioBytes = Math.max(46, maxAudioBytes);
        this.maxDurationSeconds = Math.max(1.0, maxDurationSeconds);
    }

    ProviderView selectedProvider() {
        for (ProviderView provider : providers) {
            if (provider.id.equals(selectedProviderId)) return provider;
        }
        return null;
    }

    boolean canRecordOnHost() {
        ProviderView active = selectedProvider();
        return active != null && active.canRecord();
    }

    static SpeechCatalog parse(JSONObject object) {
        if (object == null) return null;
        JSONArray rawProviders = object.optJSONArray("providers");
        JSONObject selection = object.optJSONObject("selection");
        if (rawProviders == null || selection == null) return null;
        String selectedId = selection.optString("providerId", "");
        if (selectedId.isEmpty()) return null;
        List<ProviderView> parsed = new ArrayList<>();
        for (int i = 0; i < rawProviders.length(); i++) {
            JSONObject row = rawProviders.optJSONObject(i);
            if (row == null) continue;
            String id = row.optString("id", "");
            String name = row.optString("name", "");
            String location = row.optString("location", "");
            if (id.isEmpty() || name.isEmpty() || location.isEmpty()) continue;
            List<String> langs = new ArrayList<>();
            JSONArray rawLangs = row.optJSONArray("languages");
            if (rawLangs != null) {
                for (int j = 0; j < rawLangs.length(); j++) {
                    String l = rawLangs.optString(j, "");
                    if (!l.isEmpty()) langs.add(l);
                }
            }
            if (langs.isEmpty()) langs.add("auto");
            JSONObject prep = row.optJSONObject("preparation");
            String phase = prep == null ? "unprepared" : prep.optString("phase", "unprepared");
            String reason = prep == null || prep.isNull("reason") ? null : prep.optString("reason", null);
            parsed.add(new ProviderView(id, name, location, langs, phase, reason));
        }
        String mode = selection.optString("mode", "auto");
        String lang = selection.optString("language", "auto");
        int maxBytes = object.optInt("maxAudioBytes", 4 * 1024 * 1024);
        double maxDuration = object.optDouble("maxDurationSeconds", 120.0);
        if (Double.isNaN(maxDuration) || Double.isInfinite(maxDuration) || maxDuration <= 0) maxDuration = 120.0;
        return new SpeechCatalog(parsed, mode, selectedId, lang, maxBytes, maxDuration);
    }

    static Route resolveRoute(VoiceEngine preference, SpeechCatalog catalog) {
        VoiceEngine effective = preference == null ? VoiceEngine.AUTO : preference;
        if (effective == VoiceEngine.ON_DEVICE) return Route.onDevice();
        if (effective == VoiceEngine.AUTO) {
            return (catalog != null && catalog.canRecordOnHost()) ? Route.host(catalog) : Route.onDevice();
        }
        if (catalog == null) {
            return Route.unavailable("电脑端尚未启用语音输入插件，请在插件中开启「云端与本地语音输入」或切换为自动/本机识别");
        }
        if (catalog.canRecordOnHost()) return Route.host(catalog);
        ProviderView selected = catalog.selectedProvider();
        if (selected != null && "sign-in-required".equals(selected.unavailableReason)) {
            return Route.unavailable("DeepSeek 云端语音识别需要登录 DeepSeek 账号或配置 API Key");
        }
        return Route.unavailable("电脑端语音识别服务尚未就绪，请在电脑端完成准备或切换为本机识别");
    }

    static String localizedFailure(String errorCode, String detailCode, String fallback) {
        if ("speech/invalid-audio".equals(errorCode)) {
            return "录音格式或时长超出服务限制，请缩短录音后重试";
        }
        if (detailCode != null) {
            switch (detailCode) {
                case "sign-in-required": return "DeepSeek 云端识别需要登录账号或配置 API Key";
                case "api-key-invalid": return "DeepSeek API Key 无效，请在电脑端模型设置中更换";
                case "rate-limited": return "语音识别请求过于频繁，请稍后重试";
                case "quota-exceeded": return "DeepSeek 账户余额不足，请充值或改用本机识别";
                case "service-unavailable": return "云端语音识别服务暂时不可用，请稍后重试或改用本机识别";
                case "invalid-audio": return "录音内容无法识别，请重新录制";
                case "timeout": return "云端语音识别超时，请稍后重试";
                case "service-error": return "云端语音识别出错，请稍后重试";
                default: break;
            }
        }
        if (fallback != null && !fallback.isEmpty()) return "语音识别失败：" + fallback;
        return "语音识别失败，请重试";
    }

    /** Encodes 16 kHz mono signed PCM16 into canonical 44-byte RIFF WAV verified by Host validateWave. */
    static final class WaveEncoder {
        static final int SAMPLE_RATE = 16_000;
        static final int BYTE_RATE = 32_000;
        static final int HEADER_BYTES = 44;

        private WaveEncoder() {}

        static byte[] encodePcm16(short[] samples, Double maxDurationSeconds, Integer maxAudioBytes) {
            if (samples == null || samples.length == 0) return null;
            int limit = samples.length;
            if (maxDurationSeconds != null && maxDurationSeconds > 0) {
                int maxByDuration = (int) Math.floor(maxDurationSeconds * SAMPLE_RATE);
                limit = Math.min(limit, Math.max(1, maxByDuration));
            }
            if (maxAudioBytes != null && maxAudioBytes >= HEADER_BYTES + 2) {
                int maxByBytes = (maxAudioBytes - HEADER_BYTES) / 2;
                limit = Math.min(limit, Math.max(1, maxByBytes));
            }
            if (limit <= 0) return null;
            int dataBytes = limit * 2;
            int chunkSize = 36 + dataBytes;
            ByteArrayOutputStream out = new ByteArrayOutputStream(HEADER_BYTES + dataBytes);
            out.write('R'); out.write('I'); out.write('F'); out.write('F');
            writeInt32LE(out, chunkSize);
            out.write('W'); out.write('A'); out.write('V'); out.write('E');
            out.write('f'); out.write('m'); out.write('t'); out.write(' ');
            writeInt32LE(out, 16);
            writeInt16LE(out, 1);
            writeInt16LE(out, 1);
            writeInt32LE(out, SAMPLE_RATE);
            writeInt32LE(out, BYTE_RATE);
            writeInt16LE(out, 2);
            writeInt16LE(out, 16);
            out.write('d'); out.write('a'); out.write('t'); out.write('a');
            writeInt32LE(out, dataBytes);
            for (int i = 0; i < limit; i++) {
                writeInt16LE(out, samples[i]);
            }
            return out.toByteArray();
        }

        static Double validateWave(byte[] data, double maxDurationSeconds) {
            if (data == null || data.length < 46) return null;
            if (!"RIFF".equals(new String(data, 0, 4, StandardCharsets.US_ASCII))
                    || !"WAVE".equals(new String(data, 8, 4, StandardCharsets.US_ASCII))
                    || !"fmt ".equals(new String(data, 12, 4, StandardCharsets.US_ASCII))
                    || !"data".equals(new String(data, 36, 4, StandardCharsets.US_ASCII))) {
                return null;
            }
            int riffSize = readInt32LE(data, 4);
            int fmtSize = readInt32LE(data, 16);
            int audioFormat = readUInt16LE(data, 20);
            int channels = readUInt16LE(data, 22);
            int rate = readInt32LE(data, 24);
            int byteRate = readInt32LE(data, 28);
            int blockAlign = readUInt16LE(data, 32);
            int bits = readUInt16LE(data, 34);
            int dataSize = readInt32LE(data, 40);
            if (fmtSize != 16 || audioFormat != 1 || channels != 1
                    || rate != SAMPLE_RATE || byteRate != BYTE_RATE
                    || blockAlign != 2 || bits != 16
                    || riffSize != data.length - 8
                    || dataSize != data.length - 44
                    || (data.length - 44) % 2 != 0) {
                return null;
            }
            double seconds = (double) (data.length - 44) / BYTE_RATE;
            return seconds <= maxDurationSeconds ? seconds : null;
        }

        private static void writeInt16LE(ByteArrayOutputStream out, int value) {
            out.write(value & 0xFF);
            out.write((value >>> 8) & 0xFF);
        }

        private static void writeInt32LE(ByteArrayOutputStream out, int value) {
            out.write(value & 0xFF);
            out.write((value >>> 8) & 0xFF);
            out.write((value >>> 16) & 0xFF);
            out.write((value >>> 24) & 0xFF);
        }

        private static int readUInt16LE(byte[] data, int offset) {
            return (data[offset] & 0xFF) | ((data[offset + 1] & 0xFF) << 8);
        }

        private static int readInt32LE(byte[] data, int offset) {
            return (data[offset] & 0xFF)
                    | ((data[offset + 1] & 0xFF) << 8)
                    | ((data[offset + 2] & 0xFF) << 16)
                    | ((data[offset + 3] & 0xFF) << 24);
        }
    }
}
