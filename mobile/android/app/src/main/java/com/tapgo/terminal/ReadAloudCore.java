package com.tapgo.terminal;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/** Pure-logic state, plan parsing, failure classification, and PCM math for readAloud/* endpoints. */
final class ReadAloudCore {
    enum Phase { IDLE, LOADING, PLAYING }

    static final class Status {
        enum Availability { READY, SIGN_IN_REQUIRED, UNAVAILABLE }

        final Availability state;
        final List<String> voices;
        final String voice;
        final int sampleRate;

        static final Status UNAVAILABLE = new Status(Availability.UNAVAILABLE, Collections.emptyList(), "", 24_000);

        Status(Availability state, List<String> voices, String voice, int sampleRate) {
            this.state = state;
            this.voices = Collections.unmodifiableList(voices);
            this.voice = voice;
            this.sampleRate = Math.max(8_000, sampleRate);
        }

        boolean isReady() { return state == Availability.READY; }

        static Status parse(JSONObject object) {
            if (object == null) return null;
            String rawState = object.optString("state", "");
            Availability availability;
            switch (rawState) {
                case "ready": availability = Availability.READY; break;
                case "sign-in-required": availability = Availability.SIGN_IN_REQUIRED; break;
                case "unavailable": availability = Availability.UNAVAILABLE; break;
                default: return null;
            }
            JSONObject synthesis = object.optJSONObject("synthesis");
            List<String> voices = new ArrayList<>();
            if (synthesis != null) {
                JSONArray rawVoices = synthesis.optJSONArray("voices");
                if (rawVoices != null) {
                    for (int i = 0; i < rawVoices.length(); i++) {
                        String v = rawVoices.optString(i, "");
                        if (!v.isEmpty()) voices.add(v);
                    }
                }
            }
            String voice = synthesis == null ? "" : synthesis.optString("voice", "");
            if (voice.isEmpty() && !voices.isEmpty()) voice = voices.get(0);
            int sampleRate = synthesis == null ? 24_000 : synthesis.optInt("sampleRate", 24_000);
            return new Status(availability, voices, voice, sampleRate);
        }

        static String localizedVoiceName(String id) {
            if ("stella".equals(id)) return "海星（女声）";
            if ("tide".equals(id)) return "暗潮（男声）";
            return id == null ? "" : id;
        }
    }

    static final class ReadingSegment {
        final int start;
        final int end;

        ReadingSegment(int start, int end) {
            this.start = start;
            this.end = end;
        }
    }

    static final class ReadingPlan {
        final int seq;
        final List<ReadingSegment> segments;
        final double dispatchBelowMs;
        final int sampleRate;
        final String voice;

        ReadingPlan(int seq, List<ReadingSegment> segments, double dispatchBelowMs, int sampleRate, String voice) {
            this.seq = seq;
            this.segments = Collections.unmodifiableList(segments);
            this.dispatchBelowMs = Math.max(500.0, dispatchBelowMs);
            this.sampleRate = Math.max(8_000, sampleRate);
            this.voice = voice;
        }

        static ReadingPlan parse(JSONObject object) {
            if (object == null || !object.has("seq")) return null;
            int seq = object.optInt("seq", -1);
            if (seq < 0) return null;
            JSONArray rawSegments = object.optJSONArray("segments");
            String voice = object.optString("voice", "");
            if (rawSegments == null || voice.isEmpty()) return null;
            List<ReadingSegment> list = new ArrayList<>();
            for (int i = 0; i < rawSegments.length(); i++) {
                JSONObject row = rawSegments.optJSONObject(i);
                if (row == null || !row.has("start") || !row.has("end")) continue;
                int start = row.optInt("start", -1);
                int end = row.optInt("end", -1);
                if (start >= 0 && end > start) list.add(new ReadingSegment(start, end));
            }
            double dispatchBelowMs = object.optDouble("dispatchBelowMs", 15_000.0);
            if (Double.isNaN(dispatchBelowMs) || Double.isInfinite(dispatchBelowMs)) dispatchBelowMs = 15_000.0;
            int sampleRate = object.optInt("sampleRate", 24_000);
            return new ReadingPlan(seq, list, dispatchBelowMs, sampleRate, voice);
        }

        JSONObject segmentRequest(String sessionId, String messageId, ReadingSegment segment) throws JSONException {
            return new JSONObject()
                    .put("sessionId", sessionId)
                    .put("messageId", messageId)
                    .put("seq", seq)
                    .put("start", segment.start)
                    .put("end", segment.end)
                    .put("voice", voice);
        }
    }

    static final class Failure {
        private static final Set<String> PASSING_CODES = new HashSet<>(Arrays.asList(
                "rate-limited", "service-unavailable", "timeout", "service-error"
        ));

        final String kind;
        final boolean resumable;
        final String message;

        Failure(String kind, boolean resumable, String message) {
            this.kind = kind;
            this.resumable = resumable;
            this.message = message;
        }

        static Failure classify(String errorCode, String detailCode) {
            if (errorCode != null && !"readAloud/synthesis-failed".equals(errorCode)) {
                return new Failure("failed", false, localizedNotice("failed"));
            }
            if (detailCode == null || detailCode.isEmpty()) {
                return new Failure("failed", true, localizedNotice("failed"));
            }
            return new Failure(detailCode, PASSING_CODES.contains(detailCode), localizedNotice(detailCode));
        }

        static String localizedNotice(String kind) {
            if (kind == null) return "朗读中断，再次点击朗读按钮可继续";
            switch (kind) {
                case "no-text": return "这条回复没有可朗读的文字";
                case "rate-limited": return "语音合成请求过于频繁，稍后再次点击朗读按钮可继续";
                case "service-unavailable": return "语音合成服务暂时不可用，稍后再次点击朗读按钮可继续";
                case "timeout": return "语音合成超时，再次点击朗读按钮可继续";
                case "service-error": return "语音合成出错，再次点击朗读按钮可继续";
                case "sign-in-required": return "朗读需要登录 DeepSeek 账号或配置 API Key";
                case "api-key-invalid": return "DeepSeek API Key 无效，请在电脑端模型设置中更换";
                case "quota-exceeded": return "DeepSeek 账户余额不足，无法继续朗读";
                case "text-rejected": return "这段内容无法朗读";
                default: return "朗读中断，再次点击朗读按钮可继续";
            }
        }
    }

    static final class PcmMath {
        static final int SAMPLE_BYTES = 2;

        private PcmMath() {}

        static int frameCount(int byteCount) {
            return Math.max(0, byteCount) / SAMPLE_BYTES;
        }

        static double durationMs(int byteCount, int sampleRate) {
            if (sampleRate <= 0) return 0.0;
            return ((double) frameCount(byteCount) / sampleRate) * 1000.0;
        }

        static boolean shouldDispatchNext(double bufferedMs, double dispatchBelowMs) {
            return bufferedMs <= dispatchBelowMs;
        }
    }

    private ReadAloudCore() {}
}
