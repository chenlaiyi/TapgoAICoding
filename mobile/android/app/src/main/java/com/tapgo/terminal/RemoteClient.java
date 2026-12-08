package com.tapgo.terminal;

import android.util.Base64;
import android.webkit.CookieManager;
import okhttp3.*;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.IOException;
import java.net.ConnectException;
import java.net.SocketTimeoutException;
import java.net.UnknownHostException;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;
import javax.net.ssl.SSLException;

/** Authenticated Host RPC, WebSocket mux, binary upload/download, and LAN-to-relay failover client. */
final class RemoteClient {
    static final class Expired extends IOException {}

    static final class RpcFailure extends IOException {
        final String code;
        final String serverMessage;
        final String detailCode;

        RpcFailure(String code, String serverMessage, String detailCode) {
            super(ComposerState.localizedHostError(code, serverMessage));
            this.code = code;
            this.serverMessage = serverMessage;
            this.detailCode = detailCode;
        }
    }

    static final class WorkspaceFileBytes {
        final String path;
        final String name;
        final byte[] data;

        WorkspaceFileBytes(String path, String name, byte[] data) {
            this.path = path;
            this.name = name;
            this.data = data;
        }
    }

    final OkHttpClient http = new OkHttpClient.Builder()
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(45, TimeUnit.SECONDS)
            .writeTimeout(60, TimeUnit.SECONDS)
            .followRedirects(false)
            .followSslRedirects(false)
            .pingInterval(20, TimeUnit.SECONDS)
            .build();

    final ComputerStore.Computer computer;

    RemoteClient(ComputerStore.Computer computer) {
        this.computer = computer;
    }

    String activeOrigin() { return computer.activeOrigin(); }
    String connectionUrl() { return computer.connectionUrl(); }

    static boolean isRouteFailure(Throwable error) {
        Throwable cursor = error;
        while (cursor != null) {
            if (cursor instanceof UnknownHostException
                    || cursor instanceof ConnectException
                    || cursor instanceof SocketTimeoutException
                    || cursor instanceof SSLException) {
                return true;
            }
            cursor = cursor.getCause();
        }
        return false;
    }

    private Request.Builder request(String url) {
        String activeOrigin = activeOrigin();
        Request.Builder result = new Request.Builder().url(url);
        String cookie = CookieManager.getInstance().getCookie(activeOrigin);
        if (cookie != null) result.header("Cookie", cookie);
        return result;
    }

    private void cookies(Response response) {
        String activeOrigin = activeOrigin();
        for (String value : response.headers("Set-Cookie")) {
            CookieManager.getInstance().setCookie(activeOrigin, value);
        }
        CookieManager.getInstance().flush();
    }

    /** Probes the preferred LAN route quickly and restores it when reachable again. */
    boolean probeAndRestorePreferred() {
        if (!computer.usingFallback()) return false;
        OkHttpClient probe = http.newBuilder().connectTimeout(2, TimeUnit.SECONDS).readTimeout(2, TimeUnit.SECONDS).build();
        try (Response response = probe.newCall(new Request.Builder().url(computer.url).build()).execute()) {
            if (response.code() < 400) {
                computer.restorePreferred();
                return true;
            }
        } catch (Exception ignoredUnreachable) {
            // Keep fallback route while preferred LAN address is unreachable.
        }
        return false;
    }

    void authenticate() throws IOException {
        try {
            authenticateCurrentRoute();
        } catch (IOException firstFailure) {
            if (!(firstFailure instanceof Expired) && isRouteFailure(firstFailure) && computer.switchToFallback()) {
                authenticateCurrentRoute();
                return;
            }
            throw firstFailure;
        }
    }

    private void authenticateCurrentRoute() throws IOException {
        String url = connectionUrl();
        String origin = activeOrigin();
        for (int redirects = 0; redirects < 5; redirects++) {
            try (Response response = http.newCall(request(url).build()).execute()) {
                cookies(response);
                if (response.code() == 401 || response.code() == 403) throw new Expired();
                if (response.isSuccessful()) return;
                if (response.code() == 301 || response.code() == 302 || response.code() == 303
                        || response.code() == 307 || response.code() == 308) {
                    String location = response.header("Location");
                    HttpUrl next = location == null ? null : response.request().url().resolve(location);
                    if (next == null || !PairingLink.sameOrigin(origin, next.toString())) {
                        throw new IOException("Authentication redirect outside paired origin");
                    }
                    url = next.toString();
                    continue;
                }
                throw new IOException("Authentication failed (" + response.code() + ")");
            }
        }
        throw new IOException("Authentication redirect limit reached");
    }

    JSONObject rpc(String method, JSONObject args) throws Exception {
        return rpc(method, args, 45);
    }

    JSONObject rpc(String method, JSONObject args, int readTimeoutSeconds) throws Exception {
        Object value = rpcValue(method, args, readTimeoutSeconds);
        if (value == null || value == JSONObject.NULL) return new JSONObject();
        if (value instanceof JSONObject) return (JSONObject) value;
        throw new IOException("Expected object RPC result");
    }

    Object rpcValue(String method, JSONObject args) throws Exception {
        return rpcValue(method, args, 45);
    }

    Object rpcValue(String method, JSONObject args, int readTimeoutSeconds) throws Exception {
        try {
            return rpcValueCurrentRoute(method, args, readTimeoutSeconds);
        } catch (IOException firstFailure) {
            if (!(firstFailure instanceof Expired) && !(firstFailure instanceof RpcFailure)
                    && isRouteFailure(firstFailure) && computer.switchToFallback()) {
                return rpcValueCurrentRoute(method, args, readTimeoutSeconds);
            }
            throw firstFailure;
        }
    }

    private Object rpcValueCurrentRoute(String method, JSONObject args, int readTimeoutSeconds) throws Exception {
        JSONObject envelope = new JSONObject()
                .put("type", "client-request")
                .put("rpcId", UUID.randomUUID().toString())
                .put("method", method)
                .put("payload", new JSONObject().put("args", args == null ? new JSONObject() : args));
        RequestBody body = RequestBody.create(envelope.toString(), MediaType.get("application/json"));
        OkHttpClient callClient = readTimeoutSeconds == 45
                ? http
                : http.newBuilder().readTimeout(readTimeoutSeconds, TimeUnit.SECONDS).build();
        for (int attempt = 0; attempt < 2; attempt++) {
            String url = activeOrigin() + "/api/" + method;
            try (Response response = callClient.newCall(request(url).post(body).build()).execute()) {
                cookies(response);
                if (response.code() == 401) {
                    if (attempt == 0) {
                        authenticateCurrentRoute();
                        continue;
                    }
                    throw new Expired();
                }
                if (!response.isSuccessful() || response.body() == null) {
                    throw new IOException("RPC unavailable (" + response.code() + ")");
                }
                JSONObject result = new JSONObject(response.body().string()).getJSONObject("result");
                if (!result.getBoolean("ok")) {
                    JSONObject error = result.optJSONObject("error");
                    if (error != null) {
                        String code = error.optString("code", "gateway/internal");
                        String message = error.optString("message", null);
                        JSONObject details = error.optJSONObject("details");
                        String detailCode = details == null ? null : details.optString("code", null);
                        throw new RpcFailure(code, message, detailCode);
                    }
                    throw new IOException("RPC refused");
                }
                return result.opt("value");
            }
        }
        throw new Expired();
    }

    /** Reads the model catalog from `models/catalog`, falling back to legacy `session/modelCatalog` on older hosts. */
    JSONObject fetchModelCatalog() throws Exception {
        try {
            return rpc("models/catalog", new JSONObject());
        } catch (Expired expired) {
            throw expired;
        } catch (Exception primaryFailure) {
            if (isRouteFailure(primaryFailure)) throw primaryFailure;
            return rpc("session/modelCatalog", new JSONObject());
        }
    }

    /** Uploads raw file bytes to `/api/session/uploadFileBinary` and returns the receiptId. */
    String uploadFileBinary(String sessionId, String name, byte[] data) throws Exception {
        HttpUrl base = HttpUrl.parse(activeOrigin() + "/api/session/uploadFileBinary");
        if (base == null) throw new IOException("Invalid origin");
        HttpUrl url = base.newBuilder()
                .addQueryParameter("sessionId", sessionId)
                .addQueryParameter("name", name)
                .build();
        RequestBody body = RequestBody.create(data, MediaType.get("application/octet-stream"));
        OkHttpClient uploadClient = http.newBuilder().readTimeout(120, TimeUnit.SECONDS).writeTimeout(120, TimeUnit.SECONDS).build();
        for (int attempt = 0; attempt < 2; attempt++) {
            try (Response response = uploadClient.newCall(request(url.toString()).post(body).build()).execute()) {
                cookies(response);
                if (response.code() == 401 && attempt == 0) {
                    authenticateCurrentRoute();
                    continue;
                }
                if (!response.isSuccessful() || response.body() == null) {
                    throw new IOException("文件上传失败，附件已保留，请重试");
                }
                JSONObject json = new JSONObject(response.body().string());
                if (!json.optBoolean("ok")) throw new IOException("文件上传失败，附件已保留，请重试");
                JSONObject val = json.optJSONObject("value");
                String receipt = val == null ? "" : val.optString("receiptId", "");
                if (receipt.isEmpty()) throw new IOException("文件上传失败，附件已保留，请重试");
                return receipt;
            }
        }
        throw new Expired();
    }

    /** Reads raw workspace file bytes via `/api/workspaceFiles/readBytes` multipart response. */
    WorkspaceFileBytes readWorkspaceFileBytes(String sessionId, String path) throws Exception {
        JSONObject envelope = new JSONObject()
                .put("type", "client-request")
                .put("rpcId", UUID.randomUUID().toString())
                .put("method", "workspaceFiles/readBytes")
                .put("payload", new JSONObject().put("args", new JSONObject()
                        .put("workspaceFileScopeId", sessionId)
                        .put("path", path)
                        .put("options", new JSONObject())));
        RequestBody body = RequestBody.create(envelope.toString(), MediaType.get("application/json"));
        OkHttpClient fileClient = http.newBuilder().readTimeout(60, TimeUnit.SECONDS).build();
        for (int attempt = 0; attempt < 2; attempt++) {
            try (Response response = fileClient.newCall(request(activeOrigin() + "/api/workspaceFiles/readBytes").post(body).build()).execute()) {
                cookies(response);
                if (response.code() == 401 && attempt == 0) {
                    authenticateCurrentRoute();
                    continue;
                }
                if (response.body() == null) throw new IOException("无法读取文件");
                String contentType = response.header("Content-Type", "");
                byte[] raw = response.body().bytes();
                if (contentType != null && contentType.startsWith("multipart/form-data")) {
                    Map<String, byte[]> parts = MultipartParser.parse(raw, contentType);
                    if (parts == null || !parts.containsKey("metadata")) throw new IOException("无法解析文件响应");
                    JSONObject meta = new JSONObject(new String(parts.get("metadata"), StandardCharsets.UTF_8));
                    JSONObject res = meta.optJSONObject("result");
                    if (res == null || !res.optBoolean("ok")) {
                        JSONObject err = res == null ? null : res.optJSONObject("error");
                        throw new IOException(err != null ? err.optString("message", "无法读取文件") : "无法读取文件");
                    }
                    JSONArray attachments = meta.optJSONArray("attachments");
                    String partName = attachments != null && attachments.length() > 0
                            ? attachments.getJSONObject(0).optString("part", "") : "";
                    byte[] bytes = parts.get(partName);
                    if (bytes == null) throw new IOException("文件内容缺失");
                    if (bytes.length > 25 * 1024 * 1024) throw new IOException("文件超过 25 MB 预览上限");
                    String leaf = path.contains("/") ? path.substring(path.lastIndexOf('/') + 1) : path;
                    return new WorkspaceFileBytes(path, leaf.isEmpty() ? "file" : leaf, bytes);
                }
                JSONObject json = new JSONObject(new String(raw, StandardCharsets.UTF_8));
                JSONObject res = json.optJSONObject("result");
                JSONObject err = res == null ? null : res.optJSONObject("error");
                throw new IOException(err != null ? err.optString("message", "无法读取文件") : "无法读取文件");
            }
        }
        throw new Expired();
    }

    /** Reads `/api/changes.summary` or `/api/changes.diff` JSON document. */
    JSONObject readChangeDocument(String endpointPath, long seq, Integer index) throws Exception {
        HttpUrl base = HttpUrl.parse(activeOrigin() + endpointPath);
        if (base == null) throw new IOException("Invalid origin");
        HttpUrl.Builder builder = base.newBuilder().addQueryParameter("seq", Long.toString(seq));
        if (index != null) builder.addQueryParameter("index", Integer.toString(index));
        return fetchChangeDocument(builder);
    }

    JSONObject readChangeDocument(String endpointPath, String sessionId, long seq, Integer index) throws Exception {
        HttpUrl base = HttpUrl.parse(activeOrigin() + endpointPath);
        if (base == null) throw new IOException("Invalid origin");
        HttpUrl.Builder builder = base.newBuilder()
                .addQueryParameter("sessionId", sessionId)
                .addQueryParameter("seq", Long.toString(seq));
        if (index != null) builder.addQueryParameter("index", Integer.toString(index));
        return fetchChangeDocument(builder);
    }

    private JSONObject fetchChangeDocument(HttpUrl.Builder urlBuilder) throws Exception {
        for (int attempt = 0; attempt < 2; attempt++) {
            try (Response response = http.newCall(request(urlBuilder.build().toString()).build()).execute()) {
                cookies(response);
                if (response.code() == 401 && attempt == 0) {
                    authenticateCurrentRoute();
                    continue;
                }
                if (response.code() == 404) throw new IOException("该轮文件变更预览已过期");
                if (!response.isSuccessful() || response.body() == null) throw new IOException("无法读取文件变更");
                return new JSONObject(response.body().string());
            }
        }
        throw new Expired();
    }

    byte[] readAttachmentBytes(String sessionId, JSONObject attachmentRef) throws Exception {
        JSONObject result = rpc("session/attachment", new JSONObject().put("request",
                new JSONObject().put("sessionId", sessionId).put("attachment", attachmentRef)));
        String encoded = result.optString("data", "");
        if (encoded.isEmpty()) throw new IOException("图片数据不可用");
        return Base64.decode(encoded, Base64.DEFAULT);
    }

    SpeechCatalog fetchSpeechCatalog() throws Exception {
        JSONObject value = rpc("speech/catalog", new JSONObject(), 5);
        SpeechCatalog catalog = SpeechCatalog.parse(value);
        if (catalog == null) throw new IOException("语音目录不可用");
        return catalog;
    }

    String transcribeSpeech(byte[] wavData, String providerId, String language) throws Exception {
        JSONObject req = new JSONObject().put("audioBase64", Base64.encodeToString(wavData, Base64.NO_WRAP));
        if (providerId != null && !providerId.isEmpty()) req.put("providerId", providerId);
        if (language != null && !language.isEmpty()) req.put("language", language);
        JSONObject value = rpc("speech/transcribe", new JSONObject().put("request", req), 90);
        return value.optString("text", "");
    }

    ReadAloudCore.ReadingPlan planReadAloud(String sessionId, String messageId) throws Exception {
        JSONObject value = rpc("readAloud/plan", new JSONObject().put("target",
                new JSONObject().put("sessionId", sessionId).put("messageId", messageId)), 20);
        ReadAloudCore.ReadingPlan plan = ReadAloudCore.ReadingPlan.parse(value);
        if (plan == null) throw new IOException("无法规划朗读段落");
        return plan;
    }

    void configureReadAloud(String voice) throws Exception {
        rpcValue("readAloud/configure", new JSONObject().put("selection", new JSONObject().put("voice", voice)), 15);
    }

    JSONArray listBundles() throws Exception {
        Object value = rpcValue("pluginManager/listBundles", new JSONObject(), 15);
        if (value instanceof JSONArray) return (JSONArray) value;
        throw new IOException("无法读取插件列表");
    }

    JSONObject setBundleEnabled(String name, boolean enabled) throws Exception {
        return rpc("pluginManager/setBundleEnabled", new JSONObject().put("name", name).put("enabled", enabled), 60);
    }

    JSONObject installBundle(String spec) throws Exception {
        return rpc("pluginManager/installBundle", new JSONObject().put("spec", spec), 180);
    }

    JSONObject account() throws Exception {
        return rpc("account/getBalance", new JSONObject().put("client", new JSONObject()
                .put("version", BuildConfig.VERSION_NAME)
                .put("locale", java.util.Locale.getDefault().toLanguageTag())
                .put("timezoneOffsetSeconds", java.util.TimeZone.getDefault().getOffset(System.currentTimeMillis()) / 1000)));
    }

    WebSocket events(WebSocketListener listener) {
        return http.newWebSocket(request(PairingLink.webSocketOrigin(activeOrigin()) + "/api/remote.mux").build(), listener);
    }

    JSONObject baseline() throws Exception {
        CountDownLatch done = new CountDownLatch(1);
        AtomicReference<JSONObject> result = new AtomicReference<>();
        String stream = UUID.randomUUID().toString();
        WebSocket socket = events(new WebSocketListener() {
            @Override
            public void onOpen(WebSocket ws, Response response) {
                try {
                    ws.send(new JSONObject()
                            .put("type", "open")
                            .put("streamId", stream)
                            .put("endpoint", "workspace/follow")
                            .put("payload", new JSONObject().put("args", new JSONObject()))
                            .toString());
                } catch (Exception exception) {
                    done.countDown();
                }
            }

            @Override
            public void onMessage(WebSocket ws, String raw) {
                try {
                    JSONObject frame = new JSONObject(raw);
                    JSONObject value = frame.optJSONObject("value");
                    if (stream.equals(frame.optString("streamId")) && value != null
                            && "baseline".equals(value.optString("type"))) {
                        result.set(value.getJSONObject("value"));
                        done.countDown();
                    }
                } catch (Exception exception) {
                    done.countDown();
                }
            }

            @Override
            public void onFailure(WebSocket ws, Throwable error, Response response) {
                done.countDown();
            }
        });
        try {
            if (!done.await(8, TimeUnit.SECONDS) || result.get() == null) {
                throw new IOException("Workspace baseline unavailable");
            }
            return result.get();
        } finally {
            socket.cancel();
        }
    }

    void close() {
        http.dispatcher().cancelAll();
        http.dispatcher().executorService().execute(() -> http.connectionPool().evictAll());
    }
}
