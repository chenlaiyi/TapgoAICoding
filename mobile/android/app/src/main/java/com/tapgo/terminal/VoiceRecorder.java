package com.tapgo.terminal;

import android.Manifest;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.media.AudioFormat;
import android.media.AudioRecord;
import android.media.MediaRecorder;
import android.os.Bundle;
import android.os.Handler;
import android.speech.RecognitionListener;
import android.speech.RecognizerIntent;
import android.speech.SpeechRecognizer;
import androidx.core.content.ContextCompat;
import java.util.ArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicBoolean;

/** Dual-engine voice dictation supporting Host/DeepSeek cloud STT (16 kHz PCM16 WAV) and Android SpeechRecognizer. */
final class VoiceRecorder {
    interface Listener {
        void onStateChanged(boolean starting, boolean recording, boolean finalizing, String sourceLabel, boolean isCloud);
        void onLevel(float normalizedLevel, int elapsedSeconds);
        void onTranscript(String text, boolean sendImmediately);
        void onError(String message);
    }

    private final Context context;
    private final Handler handler;
    private final ExecutorService worker;
    private final Listener listener;

    private boolean starting;
    private boolean recording;
    private boolean finalizing;
    private boolean cancelled;
    private boolean activeIsCloud;
    private String activeSourceLabel = "本机识别";
    private long startedAtMs;

    private RemoteClient activeClient;
    private SpeechCatalog activeCatalog;
    private final AtomicBoolean audioLoopRunning = new AtomicBoolean(false);
    private Thread captureThread;
    private short[] capturedSamples = new short[0];
    private int capturedCount;

    private SpeechRecognizer onDeviceRecognizer;
    private String onDeviceTranscript = "";
    private boolean pendingSendOnStop;

    VoiceRecorder(Context context, Handler handler, ExecutorService worker, Listener listener) {
        this.context = context.getApplicationContext();
        this.handler = handler;
        this.worker = worker;
        this.listener = listener;
    }

    boolean isBusy() { return starting || recording || finalizing; }
    boolean isRecording() { return recording; }

    static boolean hasMicPermission(Context context) {
        return ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO)
                == PackageManager.PERMISSION_GRANTED;
    }

    void start(RemoteClient client, SpeechCatalog.VoiceEngine preference, SpeechCatalog cachedCatalog) {
        if (starting || recording || finalizing) return;
        if (!hasMicPermission(context)) {
            listener.onError("需要允许麦克风权限才能语音输入");
            return;
        }
        starting = true;
        cancelled = false;
        pendingSendOnStop = false;
        notifyState();

        if (preference == SpeechCatalog.VoiceEngine.ON_DEVICE || client == null) {
            startOnDevice();
            return;
        }

        if (cachedCatalog != null) {
            dispatchRoute(client, preference, cachedCatalog);
            return;
        }

        worker.execute(() -> {
            SpeechCatalog fetched = null;
            try {
                fetched = client.fetchSpeechCatalog();
            } catch (Exception ignoredUnavailable) {
                // Fall back according to VoiceEngine policy.
            }
            SpeechCatalog finalCatalog = fetched;
            handler.post(() -> {
                if (cancelled) {
                    starting = false;
                    notifyState();
                    return;
                }
                dispatchRoute(client, preference, finalCatalog);
            });
        });
    }

    private void dispatchRoute(RemoteClient client, SpeechCatalog.VoiceEngine preference, SpeechCatalog catalog) {
        SpeechCatalog.Route route = SpeechCatalog.resolveRoute(preference, catalog);
        if (route.kind == SpeechCatalog.Route.Kind.UNAVAILABLE) {
            starting = false;
            notifyState();
            listener.onError(route.errorMessage);
            return;
        }
        if (route.kind == SpeechCatalog.Route.Kind.HOST) {
            startHostCapture(client, route.catalog);
        } else {
            startOnDevice();
        }
    }

    private void startHostCapture(RemoteClient client, SpeechCatalog catalog) {
        int minBuf = AudioRecord.getMinBufferSize(
                SpeechCatalog.WaveEncoder.SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT);
        if (minBuf <= 0) {
            starting = false;
            notifyState();
            listener.onError("麦克风录音初始化失败");
            return;
        }
        int bufSize = Math.max(minBuf * 2, 4096);
        AudioRecord record;
        try {
            record = new AudioRecord(
                    MediaRecorder.AudioSource.VOICE_RECOGNITION,
                    SpeechCatalog.WaveEncoder.SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    bufSize);
            if (record.getState() != AudioRecord.STATE_INITIALIZED) {
                record.release();
                throw new IllegalStateException("AudioRecord not initialized");
            }
        } catch (SecurityException | IllegalStateException error) {
            starting = false;
            notifyState();
            listener.onError("无法启动麦克风：" + error.getMessage());
            return;
        }

        activeClient = client;
        activeCatalog = catalog;
        SpeechCatalog.ProviderView provider = catalog.selectedProvider();
        activeSourceLabel = provider != null ? provider.shortBadge() : "DeepSeek 云端";
        activeIsCloud = provider == null || provider.isCloud();

        int maxByDuration = (int) Math.floor(catalog.maxDurationSeconds * SpeechCatalog.WaveEncoder.SAMPLE_RATE);
        int maxByBytes = Math.max(1, (catalog.maxAudioBytes - SpeechCatalog.WaveEncoder.HEADER_BYTES) / 2);
        int maxSamples = Math.max(SpeechCatalog.WaveEncoder.SAMPLE_RATE, Math.min(maxByDuration, maxByBytes));
        capturedSamples = new short[Math.min(maxSamples, SpeechCatalog.WaveEncoder.SAMPLE_RATE * 120)];
        capturedCount = 0;

        starting = false;
        recording = true;
        startedAtMs = System.currentTimeMillis();
        audioLoopRunning.set(true);
        notifyState();

        captureThread = new Thread(() -> {
            short[] chunk = new short[1024];
            try {
                record.startRecording();
                while (audioLoopRunning.get()) {
                    int read = record.read(chunk, 0, chunk.length);
                    if (read > 0) {
                        int remaining = capturedSamples.length - capturedCount;
                        int take = Math.min(read, remaining);
                        if (take > 0) {
                            System.arraycopy(chunk, 0, capturedSamples, capturedCount, take);
                            capturedCount += take;
                        }
                        float level = computeLevel(chunk, read);
                        int elapsed = (int) Math.max(0, (System.currentTimeMillis() - startedAtMs) / 1000L);
                        handler.post(() -> {
                            if (recording) listener.onLevel(level, elapsed);
                        });
                        if (capturedCount >= capturedSamples.length) {
                            audioLoopRunning.set(false);
                            handler.post(() -> stop(false));
                            break;
                        }
                    }
                }
            } catch (Exception ignoredCaptureStop) {
                // Stopped cleanly or interrupted.
            } finally {
                try { record.stop(); } catch (Exception ignoredStop) {}
                record.release();
            }
        }, "TapgoVoiceCapture");
        captureThread.start();
    }

    private void startOnDevice() {
        if (!SpeechRecognizer.isRecognitionAvailable(context)) {
            starting = false;
            notifyState();
            listener.onError("此安卓设备未安装本机语音识别服务；可在插件中开启电脑端云端语音识别");
            return;
        }
        activeClient = null;
        activeCatalog = null;
        activeSourceLabel = "本机识别";
        activeIsCloud = false;
        onDeviceTranscript = "";

        try {
            if (onDeviceRecognizer != null) {
                onDeviceRecognizer.destroy();
            }
            onDeviceRecognizer = SpeechRecognizer.createSpeechRecognizer(context);
            onDeviceRecognizer.setRecognitionListener(new RecognitionListener() {
                @Override public void onReadyForSpeech(Bundle params) {
                    starting = false;
                    recording = true;
                    startedAtMs = System.currentTimeMillis();
                    notifyState();
                }
                @Override public void onBeginningOfSpeech() {}
                @Override public void onRmsChanged(float rmsdB) {
                    if (!recording) return;
                    float normalized = Math.max(0f, Math.min(1f, (rmsdB + 2f) / 12f));
                    int elapsed = (int) Math.max(0, (System.currentTimeMillis() - startedAtMs) / 1000L);
                    listener.onLevel(normalized, elapsed);
                }
                @Override public void onBufferReceived(byte[] buffer) {}
                @Override public void onEndOfSpeech() {
                    if (recording) {
                        recording = false;
                        finalizing = true;
                        notifyState();
                    }
                }
                @Override public void onError(int error) {
                    boolean wasCancelled = cancelled;
                    String text = onDeviceTranscript.trim();
                    boolean sendNow = pendingSendOnStop;
                    cleanupOnDevice();
                    if (wasCancelled) return;
                    if (!text.isEmpty()) {
                        listener.onTranscript(text, sendNow);
                    } else if (error != SpeechRecognizer.ERROR_CLIENT) {
                        listener.onError("本机语音识别未识别到内容，请重试");
                    }
                }
                @Override public void onResults(Bundle results) {
                    ArrayList<String> matches = results.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION);
                    if (matches != null && !matches.isEmpty()) onDeviceTranscript = matches.get(0);
                    String text = onDeviceTranscript.trim();
                    boolean sendNow = pendingSendOnStop;
                    boolean wasCancelled = cancelled;
                    cleanupOnDevice();
                    if (!wasCancelled) {
                        if (!text.isEmpty()) listener.onTranscript(text, sendNow);
                        else listener.onError("未识别到文字，请重新说话");
                    }
                }
                @Override public void onPartialResults(Bundle partialResults) {
                    ArrayList<String> matches = partialResults.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION);
                    if (matches != null && !matches.isEmpty()) onDeviceTranscript = matches.get(0);
                }
                @Override public void onEvent(int eventType, Bundle params) {}
            });
            Intent intent = new Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH);
            intent.putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM);
            intent.putExtra(RecognizerIntent.EXTRA_LANGUAGE, "zh-CN");
            intent.putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true);
            onDeviceRecognizer.startListening(intent);
        } catch (Exception error) {
            cleanupOnDevice();
            listener.onError("无法启动本机语音识别：" + error.getMessage());
        }
    }

    void stop(boolean sendImmediately) {
        if (!recording && !starting) return;
        pendingSendOnStop = sendImmediately;
        if (activeCatalog != null && activeClient != null) {
            recording = false;
            starting = false;
            finalizing = true;
            notifyState();

            audioLoopRunning.set(false);
            Thread thread = captureThread;
            captureThread = null;
            RemoteClient client = activeClient;
            SpeechCatalog catalog = activeCatalog;
            activeClient = null;
            activeCatalog = null;

            worker.execute(() -> {
                if (thread != null) {
                    try { thread.join(1500); } catch (InterruptedException ignoredInterrupt) {}
                }
                if (cancelled) {
                    handler.post(() -> { finalizing = false; notifyState(); });
                    return;
                }
                int count = capturedCount;
                if (count <= 0) {
                    handler.post(() -> {
                        finalizing = false;
                        notifyState();
                        listener.onError("未录到有效语音，请重试");
                    });
                    return;
                }
                short[] copy = new short[count];
                System.arraycopy(capturedSamples, 0, copy, 0, count);
                capturedSamples = new short[0];
                capturedCount = 0;

                byte[] wav = SpeechCatalog.WaveEncoder.encodePcm16(copy, catalog.maxDurationSeconds, catalog.maxAudioBytes);
                if (wav == null) {
                    handler.post(() -> {
                        finalizing = false;
                        notifyState();
                        listener.onError("录音编码失败，请重试");
                    });
                    return;
                }
                try {
                    String text = client.transcribeSpeech(wav, catalog.selectedProviderId, catalog.language).trim();
                    handler.post(() -> {
                        finalizing = false;
                        notifyState();
                        if (cancelled) return;
                        if (text.isEmpty()) listener.onError("未识别到文字，请重新说话");
                        else listener.onTranscript(text, sendImmediately);
                    });
                } catch (RemoteClient.RpcFailure rpcFailure) {
                    String msg = SpeechCatalog.localizedFailure(rpcFailure.code, rpcFailure.detailCode, rpcFailure.serverMessage);
                    handler.post(() -> {
                        finalizing = false;
                        notifyState();
                        if (!cancelled) listener.onError(msg);
                    });
                } catch (Exception failure) {
                    handler.post(() -> {
                        finalizing = false;
                        notifyState();
                        if (!cancelled) listener.onError("云端语音识别失败，请检查网络连接或切换为本机识别");
                    });
                }
            });
            return;
        }

        if (onDeviceRecognizer != null) {
            recording = false;
            finalizing = true;
            notifyState();
            try { onDeviceRecognizer.stopListening(); } catch (Exception ignoredStop) {}
        }
    }

    void cancel() {
        cancelled = true;
        pendingSendOnStop = false;
        audioLoopRunning.set(false);
        captureThread = null;
        activeClient = null;
        activeCatalog = null;
        capturedSamples = new short[0];
        capturedCount = 0;
        cleanupOnDevice();
    }

    private void cleanupOnDevice() {
        starting = false;
        recording = false;
        finalizing = false;
        if (onDeviceRecognizer != null) {
            try { onDeviceRecognizer.cancel(); } catch (Exception ignoredCancel) {}
            try { onDeviceRecognizer.destroy(); } catch (Exception ignoredDestroy) {}
            onDeviceRecognizer = null;
        }
        notifyState();
    }

    private void notifyState() {
        listener.onStateChanged(starting, recording, finalizing, activeSourceLabel, activeIsCloud);
    }

    private static float computeLevel(short[] samples, int count) {
        if (count <= 0) return 0f;
        double sum = 0;
        for (int i = 0; i < count; i++) {
            double normalized = samples[i] / 32768.0;
            sum += normalized * normalized;
        }
        double rms = Math.sqrt(sum / count);
        double db = 20.0 * Math.log10(Math.max(rms, 1e-7));
        return (float) Math.max(0.0, Math.min(1.0, (db + 50.0) / 40.0));
    }
}
