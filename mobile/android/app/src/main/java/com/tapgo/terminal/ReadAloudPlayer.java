package com.tapgo.terminal;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.os.Handler;
import android.util.Base64;
import okhttp3.Response;
import okhttp3.WebSocket;
import okhttp3.WebSocketListener;
import org.json.JSONObject;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;

/** Streams assistant replies and voice auditions from Host `readAloud/*` endpoints via AudioTrack. */
final class ReadAloudPlayer {
    interface Listener {
        void onReadAloudChanged();
        void onReadAloudNotice(String notice);
    }

    private static final class KeptPlan {
        final String sessionId;
        final String messageId;
        final ReadAloudCore.ReadingPlan plan;
        final int nextIndex;

        KeptPlan(String sessionId, String messageId, ReadAloudCore.ReadingPlan plan, int nextIndex) {
            this.sessionId = sessionId;
            this.messageId = messageId;
            this.plan = plan;
            this.nextIndex = nextIndex;
        }
    }

    private static final class StreamFailure extends Exception {
        final String code;
        final String detailCode;
        StreamFailure(String code, String detailCode) {
            this.code = code;
            this.detailCode = detailCode;
        }
    }

    private final Handler handler;
    private final Listener listener;
    private final ExecutorService audioExecutor = Executors.newSingleThreadExecutor();

    private ReadAloudCore.Status status = ReadAloudCore.Status.UNAVAILABLE;
    private String readingSessionId;
    private String readingMessageId;
    private ReadAloudCore.Phase readingPhase = ReadAloudCore.Phase.IDLE;
    private String sampleVoice;
    private ReadAloudCore.Phase samplePhase = ReadAloudCore.Phase.IDLE;
    private KeptPlan kept;

    private WebSocket statusSocket;
    private long statusGeneration;

    private volatile long playbackGeneration;
    private volatile WebSocket playbackSocket;
    private volatile AudioTrack activeTrack;

    ReadAloudPlayer(Handler handler, Listener listener) {
        this.handler = handler;
        this.listener = listener;
    }

    ReadAloudCore.Status status() { return status; }

    ReadAloudCore.Phase phaseForMessage(String sessionId, String messageId) {
        if (sessionId != null && messageId != null
                && sessionId.equals(readingSessionId) && messageId.equals(readingMessageId)) {
            return readingPhase;
        }
        return ReadAloudCore.Phase.IDLE;
    }

    ReadAloudCore.Phase phaseForSample(String voice) {
        return voice != null && voice.equals(sampleVoice) ? samplePhase : ReadAloudCore.Phase.IDLE;
    }

    void observeStatus(RemoteClient client) {
        stopStatusObservation();
        if (client == null) return;
        long gen = ++statusGeneration;
        String streamId = "readaloud-follow-" + UUID.randomUUID();
        statusSocket = client.events(new WebSocketListener() {
            @Override
            public void onOpen(WebSocket ws, Response response) {
                try {
                    ws.send(new JSONObject()
                            .put("type", "open")
                            .put("streamId", streamId)
                            .put("endpoint", "readAloud/follow")
                            .put("payload", new JSONObject().put("args", new JSONObject()))
                            .toString());
                } catch (Exception ignoredSend) {
                    ws.cancel();
                }
            }

            @Override
            public void onMessage(WebSocket ws, String text) {
                try {
                    JSONObject frame = new JSONObject(text);
                    if (!streamId.equals(frame.optString("streamId"))) return;
                    String type = frame.optString("type");
                    if ("item".equals(type)) {
                        ReadAloudCore.Status parsed = ReadAloudCore.Status.parse(frame.optJSONObject("value"));
                        if (parsed != null) {
                            handler.post(() -> {
                                if (statusGeneration != gen) return;
                                status = parsed;
                                listener.onReadAloudChanged();
                            });
                        }
                    } else if ("error".equals(type) || "end".equals(type)) {
                        handler.post(() -> {
                            if (statusGeneration != gen) return;
                            status = ReadAloudCore.Status.UNAVAILABLE;
                            listener.onReadAloudChanged();
                        });
                    }
                } catch (Exception ignoredMalformed) {
                    // Ignore malformed status frame.
                }
            }

            @Override
            public void onFailure(WebSocket ws, Throwable t, Response response) {
                handler.post(() -> {
                    if (statusGeneration != gen) return;
                    status = ReadAloudCore.Status.UNAVAILABLE;
                    listener.onReadAloudChanged();
                });
            }
        });
    }

    void toggle(RemoteClient client, String sessionId, String messageId) {
        if (sessionId.equals(readingSessionId) && messageId.equals(readingMessageId)
                && readingPhase != ReadAloudCore.Phase.IDLE) {
            kept = null;
            stopPlayback();
            return;
        }
        stopPlayback();
        long gen = ++playbackGeneration;
        readingSessionId = sessionId;
        readingMessageId = messageId;
        readingPhase = ReadAloudCore.Phase.LOADING;
        listener.onReadAloudChanged();

        KeptPlan existingKept = kept;
        audioExecutor.execute(() -> runMessagePlayback(client, sessionId, messageId, existingKept, gen));
    }

    void toggleSample(RemoteClient client, String voice) {
        if (voice.equals(sampleVoice) && samplePhase != ReadAloudCore.Phase.IDLE) {
            stopPlayback();
            return;
        }
        kept = null;
        stopPlayback();
        long gen = ++playbackGeneration;
        sampleVoice = voice;
        samplePhase = ReadAloudCore.Phase.LOADING;
        listener.onReadAloudChanged();

        audioExecutor.execute(() -> runSamplePlayback(client, voice, gen));
    }

    void selectVoice(RemoteClient client, String voice, Runnable onSuccess) {
        audioExecutor.execute(() -> {
            try {
                client.configureReadAloud(voice);
                handler.post(() -> {
                    kept = null;
                    if (status.voices.contains(voice)) {
                        status = new ReadAloudCore.Status(status.state, status.voices, voice, status.sampleRate);
                    }
                    stopPlayback();
                    listener.onReadAloudChanged();
                    if (onSuccess != null) onSuccess.run();
                });
            } catch (Exception failure) {
                handler.post(() -> listener.onReadAloudNotice("切换朗读音色失败，请重试"));
            }
        });
    }

    void stopPlayback() {
        playbackGeneration++;
        WebSocket ws = playbackSocket;
        playbackSocket = null;
        if (ws != null) ws.cancel();
        releaseTrack();
        readingSessionId = null;
        readingMessageId = null;
        readingPhase = ReadAloudCore.Phase.IDLE;
        sampleVoice = null;
        samplePhase = ReadAloudCore.Phase.IDLE;
        listener.onReadAloudChanged();
    }

    void disconnect() {
        kept = null;
        stopPlayback();
        stopStatusObservation();
        status = ReadAloudCore.Status.UNAVAILABLE;
    }

    void shutdown() {
        disconnect();
        audioExecutor.shutdownNow();
    }

    private void stopStatusObservation() {
        statusGeneration++;
        if (statusSocket != null) {
            statusSocket.cancel();
            statusSocket = null;
        }
    }

    private void runMessagePlayback(RemoteClient client, String sessionId, String messageId,
                                    KeptPlan existingKept, long gen) {
        try {
            ReadAloudCore.ReadingPlan plan;
            int startIndex = 0;
            if (existingKept != null
                    && sessionId.equals(existingKept.sessionId)
                    && messageId.equals(existingKept.messageId)
                    && existingKept.nextIndex < existingKept.plan.segments.size()) {
                plan = existingKept.plan;
                startIndex = existingKept.nextIndex;
            } else {
                kept = null;
                plan = client.planReadAloud(sessionId, messageId);
            }
            if (playbackGeneration != gen) return;
            if (plan.segments.isEmpty()) {
                finishWithNotice(gen, ReadAloudCore.Failure.localizedNotice("no-text"), null);
                return;
            }

            AudioTrack track = createTrack(plan.sampleRate);
            activeTrack = track;
            track.play();
            long writtenFrames = 0;
            boolean receivedAny = false;

            for (int index = startIndex; index < plan.segments.size(); index++) {
                if (playbackGeneration != gen) return;
                if (index > startIndex) {
                    while (playbackGeneration == gen) {
                        long played = track.getPlaybackHeadPosition() & 0xFFFFFFFFL;
                        long remainingFrames = Math.max(0, writtenFrames - played);
                        double bufferedMs = ((double) remainingFrames / plan.sampleRate) * 1000.0;
                        if (ReadAloudCore.PcmMath.shouldDispatchNext(bufferedMs, plan.dispatchBelowMs)) break;
                        Thread.sleep(200);
                    }
                }
                if (playbackGeneration != gen) return;
                ReadAloudCore.ReadingSegment seg = plan.segments.get(index);
                try {
                    long segFrames = streamPcmSegment(client, "readAloud/synthesize",
                            new JSONObject().put("request", plan.segmentRequest(sessionId, messageId, seg)),
                            track, gen, () -> handler.post(() -> {
                                if (playbackGeneration == gen && readingPhase == ReadAloudCore.Phase.LOADING) {
                                    readingPhase = ReadAloudCore.Phase.PLAYING;
                                    listener.onReadAloudChanged();
                                }
                            }));
                    if (segFrames > 0) {
                        receivedAny = true;
                        writtenFrames += segFrames;
                    }
                } catch (StreamFailure failure) {
                    ReadAloudCore.Failure classified = ReadAloudCore.Failure.classify(failure.code, failure.detailCode);
                    KeptPlan nextKept = classified.resumable ? new KeptPlan(sessionId, messageId, plan, index) : null;
                    finishWithNotice(gen, classified.message, nextKept);
                    return;
                }
            }

            if (!receivedAny) {
                finishWithNotice(gen, ReadAloudCore.Failure.localizedNotice("no-text"), null);
                return;
            }
            waitForDrain(track, writtenFrames, plan.sampleRate, gen);
            if (playbackGeneration == gen) {
                handler.post(() -> {
                    if (playbackGeneration == gen) {
                        kept = null;
                        stopPlayback();
                    }
                });
            }
        } catch (RemoteClient.RpcFailure rpc) {
            ReadAloudCore.Failure classified = ReadAloudCore.Failure.classify(rpc.code, rpc.detailCode);
            finishWithNotice(gen, classified.message, null);
        } catch (Exception failure) {
            if (playbackGeneration == gen) {
                finishWithNotice(gen, ReadAloudCore.Failure.localizedNotice("failed"), null);
            }
        } finally {
            if (playbackGeneration != gen) releaseTrack();
        }
    }

    private void runSamplePlayback(RemoteClient client, String voice, long gen) {
        try {
            int sampleRate = status.sampleRate;
            AudioTrack track = createTrack(sampleRate);
            activeTrack = track;
            track.play();
            long frames = streamPcmSegment(client, "readAloud/sample",
                    new JSONObject().put("request", new JSONObject().put("voice", voice).put("language", "zh")),
                    track, gen, () -> handler.post(() -> {
                        if (playbackGeneration == gen && samplePhase == ReadAloudCore.Phase.LOADING) {
                            samplePhase = ReadAloudCore.Phase.PLAYING;
                            listener.onReadAloudChanged();
                        }
                    }));
            waitForDrain(track, frames, sampleRate, gen);
            if (playbackGeneration == gen) {
                handler.post(() -> {
                    if (playbackGeneration == gen) stopPlayback();
                });
            }
        } catch (StreamFailure failure) {
            ReadAloudCore.Failure classified = ReadAloudCore.Failure.classify(failure.code, failure.detailCode);
            finishWithNotice(gen, classified.message, null);
        } catch (Exception failure) {
            if (playbackGeneration == gen) {
                finishWithNotice(gen, ReadAloudCore.Failure.localizedNotice("failed"), null);
            }
        } finally {
            if (playbackGeneration != gen) releaseTrack();
        }
    }

    private long streamPcmSegment(RemoteClient client, String endpoint, JSONObject args,
                                  AudioTrack track, long gen, Runnable onFirstAudio) throws Exception {
        CountDownLatch done = new CountDownLatch(1);
        AtomicReference<Exception> failureRef = new AtomicReference<>();
        AtomicBoolean gotFirst = new AtomicBoolean(false);
        long[] frameCounter = new long[1];
        String streamId = "readaloud-" + UUID.randomUUID();

        WebSocket ws = client.events(new WebSocketListener() {
            @Override
            public void onOpen(WebSocket socket, Response response) {
                try {
                    socket.send(new JSONObject()
                            .put("type", "open")
                            .put("streamId", streamId)
                            .put("endpoint", endpoint)
                            .put("payload", new JSONObject().put("args", args))
                            .toString());
                } catch (Exception e) {
                    failureRef.set(e);
                    done.countDown();
                }
            }

            @Override
            public void onMessage(WebSocket socket, String text) {
                if (playbackGeneration != gen) {
                    socket.cancel();
                    done.countDown();
                    return;
                }
                try {
                    JSONObject frame = new JSONObject(text);
                    if (!streamId.equals(frame.optString("streamId"))) return;
                    String type = frame.optString("type");
                    if ("item".equals(type)) {
                        JSONObject val = frame.optJSONObject("value");
                        String pcmBase64 = val == null ? "" : val.optString("pcm", "");
                        if (!pcmBase64.isEmpty()) {
                            byte[] pcm = Base64.decode(pcmBase64, Base64.DEFAULT);
                            int validBytes = (pcm.length / 2) * 2;
                            if (validBytes > 0 && playbackGeneration == gen) {
                                track.write(pcm, 0, validBytes);
                                frameCounter[0] += validBytes / 2;
                                if (gotFirst.compareAndSet(false, true)) {
                                    onFirstAudio.run();
                                }
                            }
                        }
                    } else if ("end".equals(type)) {
                        done.countDown();
                    } else if ("error".equals(type)) {
                        JSONObject err = frame.optJSONObject("error");
                        String code = err == null ? null : err.optString("code", null);
                        JSONObject details = err == null ? null : err.optJSONObject("details");
                        String detailCode = details == null ? null : details.optString("code", null);
                        failureRef.set(new StreamFailure(code, detailCode));
                        done.countDown();
                    }
                } catch (Exception e) {
                    failureRef.set(e);
                    done.countDown();
                }
            }

            @Override
            public void onFailure(WebSocket socket, Throwable t, Response response) {
                failureRef.set(new Exception(t));
                done.countDown();
            }

            @Override
            public void onClosed(WebSocket socket, int code, String reason) {
                done.countDown();
            }
        });
        playbackSocket = ws;
        try {
            if (!done.await(90, TimeUnit.SECONDS)) {
                throw new StreamFailure("readAloud/synthesis-failed", "timeout");
            }
            if (failureRef.get() != null) throw failureRef.get();
            return frameCounter[0];
        } finally {
            ws.cancel();
            if (playbackSocket == ws) playbackSocket = null;
        }
    }

    private AudioTrack createTrack(int sampleRate) {
        int minBuf = AudioTrack.getMinBufferSize(
                sampleRate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
        int bufferBytes = Math.max(minBuf * 2, sampleRate); // >= 0.5s buffer
        return new AudioTrack.Builder()
                .setAudioAttributes(new AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build())
                .setAudioFormat(new AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(sampleRate)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                        .build())
                .setBufferSizeInBytes(bufferBytes)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build();
    }

    private void waitForDrain(AudioTrack track, long writtenFrames, int sampleRate, long gen) {
        if (writtenFrames <= 0) return;
        long deadline = System.currentTimeMillis() + (long) (((double) writtenFrames / sampleRate) * 1000.0) + 2500L;
        while (playbackGeneration == gen && System.currentTimeMillis() < deadline) {
            long played = track.getPlaybackHeadPosition() & 0xFFFFFFFFL;
            if (played >= writtenFrames) break;
            try { Thread.sleep(80); } catch (InterruptedException ignored) { break; }
        }
    }

    private void finishWithNotice(long gen, String message, KeptPlan nextKept) {
        handler.post(() -> {
            if (playbackGeneration != gen) return;
            kept = nextKept;
            stopPlayback();
            listener.onReadAloudNotice(message);
        });
    }

    private void releaseTrack() {
        AudioTrack track = activeTrack;
        activeTrack = null;
        if (track != null) {
            try { track.pause(); track.flush(); track.stop(); } catch (Exception ignoredStop) {}
            try { track.release(); } catch (Exception ignoredRelease) {}
        }
    }
}
