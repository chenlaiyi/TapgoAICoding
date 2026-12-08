package com.tapgo.terminal;

import android.app.AlertDialog;
import android.content.Intent;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Handler;
import android.provider.OpenableColumns;
import android.text.Editable;
import android.text.TextUtils;
import android.text.TextWatcher;
import android.util.Base64;
import android.view.Gravity;
import android.view.View;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.HorizontalScrollView;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import io.noties.markwon.AbstractMarkwonPlugin;
import io.noties.markwon.Markwon;
import io.noties.markwon.MarkwonConfiguration;
import io.noties.markwon.ext.tables.TablePlugin;
import okhttp3.Response;
import okhttp3.WebSocket;
import okhttp3.WebSocketListener;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Date;
import java.util.HashMap;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.TimeZone;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.function.BiConsumer;
import java.util.function.Consumer;

/** Native conversation view with iOS 1.0.66 + DSH alpha.3 feature parity. */
final class NativeChat {
    private static final class DraftAttachment {
        final String id = UUID.randomUUID().toString();
        final boolean isImage;
        final String name;
        final byte[] data;
        final Bitmap preview;

        DraftAttachment(boolean isImage, String name, byte[] data, Bitmap preview) {
            this.isImage = isImage;
            this.name = name;
            this.data = data;
            this.preview = preview;
        }
    }

    private static final class FeedbackRecord {
        final String messageId;
        final String rating; // "positive" or "negative"
        final String version;

        FeedbackRecord(String messageId, String rating, String version) {
            this.messageId = messageId;
            this.rating = rating;
            this.version = version;
        }
    }

    private final MainActivity activity;
    private final RemoteClient client;
    private final ExecutorService worker;
    private final Handler handler;
    private final String id;
    private final String origin;
    private final SubagentCore.Context initialSubagent;
    private final Runnable workspaceAction;
    private final Consumer<SubagentCore.Context> onOpenSubagent;
    private final BiConsumer<String, String> onOpenFork;

    private final ChatProjection state = new ChatProjection();
    private final LinearLayout transcript;
    private final ScrollView scroll;
    private final TextView titleView;
    private final TextView badgeView;
    private final TextView statusView;
    private final View statusDot;
    private final LinearLayout searchBar;
    private final EditText searchInput;
    private final TextView searchCounter;
    private final LinearLayout bannerSlot;
    private final LinearLayout subagentStrip;
    private final LinearLayout modeStatusSlot;
    private final LinearLayout queueSlot;
    private final LinearLayout attachmentsRow;
    private final HorizontalScrollView attachmentsScroll;
    private final LinearLayout readOnlyBar;
    private final TextView readOnlyText;
    private final Button readOnlyStop;
    private final MobileComposer composerView;
    private final EditText composer;
    private final Button send, stop, model, permission;
    private final TextView balanceView;
    private final Markwon markdown;
    private final VoiceRecorder voiceRecorder;
    private final ReadAloudPlayer readAloudPlayer;

    private String title;
    private JSONArray models = new JSONArray();
    private JSONArray permissions = new JSONArray();
    private boolean closed, paused, sending, loadingOlder, queueExpanded;
    private ComposerState.Mode composerMode = ComposerState.Mode.MESSAGE;
    private ComposerState.QueueSnapshot queueSnapshot;
    private SpeechCatalog speechCatalog;
    private String bannerMessage;
    private boolean bannerIsError;

    private final Set<ChatProjection.Line> expandedTurns = Collections.newSetFromMap(new IdentityHashMap<>());
    private final List<DraftAttachment> draftAttachments = new ArrayList<>();
    private final Map<String, Bitmap> attachmentBitmaps = new LinkedHashMap<>();
    private final Map<String, byte[]> attachmentRawBytes = new LinkedHashMap<>();
    private final Set<String> loadingAttachments = new HashSet<>();
    private final Map<String, FeedbackRecord> feedbackMap = new HashMap<>();
    private boolean feedbackLoaded;
    private String feedbackBusyId;
    private final Map<String, String> liveJobOutputs = new HashMap<>();
    private final Map<String, String> jobStreamToJobId = new HashMap<>();
    private final Set<String> followedJobIds = new HashSet<>();

    private final List<View> searchMatches = new ArrayList<>();
    private int searchIndex = -1;
    private String activeSearchQuery = "";

    private long epoch;
    private int retry;
    private WebSocket socket;
    private MobileBalances funds = new MobileBalances();
    private String selectedProvider;
    private long balanceRevision;
    private AlertDialog settingsDialog;
    private TextView settingsSummaryView;

    NativeChat(MainActivity activity, LinearLayout root, RemoteClient client, ExecutorService worker,
               Handler handler, String id, String title, String origin, SubagentCore.Context subagent,
               Runnable back, Runnable workspace, Consumer<SubagentCore.Context> onOpenSubagent,
               BiConsumer<String, String> onOpenFork) {
        this.activity = activity;
        this.client = client;
        this.worker = worker;
        this.handler = handler;
        this.id = id;
        this.title = title;
        this.origin = origin;
        this.initialSubagent = subagent;
        this.workspaceAction = workspace;
        this.onOpenSubagent = onOpenSubagent;
        this.onOpenFork = onOpenFork;
        this.state.ownerSessionId = id;

        markdown = Markwon.builder(activity)
                .usePlugin(TablePlugin.create(activity))
                .usePlugin(new AbstractMarkwonPlugin() {
                    @Override
                    public void configureConfiguration(MarkwonConfiguration.Builder builder) {
                        builder.linkResolver((view, link) -> {
                            Uri uri = Uri.parse(link);
                            if ("https".equals(uri.getScheme()) || "http".equals(uri.getScheme())) {
                                try {
                                    activity.startActivity(new Intent(Intent.ACTION_VIEW, uri));
                                } catch (android.content.ActivityNotFoundException unavailable) {
                                    Toast.makeText(activity, R.string.file_unavailable, Toast.LENGTH_LONG).show();
                                }
                            }
                        });
                    }
                })
                .build();

        voiceRecorder = new VoiceRecorder(activity, handler, worker, new VoiceRecorder.Listener() {
            @Override
            public void onStateChanged(boolean starting, boolean recording, boolean finalizing,
                                       String sourceLabel, boolean isCloud) {
                if (closed) return;
                composerView.setRecordingState(starting, recording, finalizing, sourceLabel);
            }

            @Override
            public void onLevel(float normalizedLevel, int elapsedSeconds) {
                if (closed) return;
                composerView.updateRecordingLevel(normalizedLevel, elapsedSeconds);
            }

            @Override
            public void onTranscript(String text, boolean sendImmediately) {
                if (closed) return;
                String current = composer.getText().toString();
                String merged = current.trim().isEmpty() ? text : (current + (current.endsWith(" ") ? "" : " ") + text);
                composer.setText(merged);
                composer.setSelection(composer.length());
                if (sendImmediately) send();
            }

            @Override
            public void onError(String message) {
                if (closed) return;
                showBanner(message, true);
            }
        });

        readAloudPlayer = new ReadAloudPlayer(handler, new ReadAloudPlayer.Listener() {
            @Override
            public void onReadAloudChanged() {
                if (!closed) render();
            }

            @Override
            public void onReadAloudNotice(String notice) {
                if (!closed) showBanner(notice, false);
            }
        });

        // --- Header toolbar ---
        LinearLayout headerCard = new LinearLayout(activity);
        headerCard.setOrientation(LinearLayout.VERTICAL);
        headerCard.setPadding(0, UiStyles.dp(activity, 4), 0, UiStyles.dp(activity, 6));

        LinearLayout toolbar = new LinearLayout(activity);
        toolbar.setOrientation(LinearLayout.HORIZONTAL);
        toolbar.setGravity(Gravity.CENTER_VERTICAL);
        toolbar.addView(headerButton(R.string.back, back));
        View spacer = new View(activity);
        toolbar.addView(spacer, new LinearLayout.LayoutParams(0, 1, 1));
        toolbar.addView(headerButton(R.string.workspace, workspaceAction));
        toolbar.addView(headerButton(R.string.settings, this::settings));
        toolbar.addView(headerButton(R.string.more_actions, this::showMoreActions));
        headerCard.addView(toolbar);

        LinearLayout titleRow = new LinearLayout(activity);
        titleRow.setOrientation(LinearLayout.HORIZONTAL);
        titleRow.setGravity(Gravity.CENTER_VERTICAL);
        titleRow.setPadding(UiStyles.dp(activity, 2), UiStyles.dp(activity, 4), UiStyles.dp(activity, 2), 0);

        titleView = new TextView(activity);
        titleView.setText(title);
        titleView.setTextSize(17);
        titleView.setTypeface(null, Typeface.BOLD);
        titleView.setTextColor(activity.getColor(R.color.primary));
        titleView.setSingleLine(true);
        titleView.setEllipsize(TextUtils.TruncateAt.END);
        titleRow.addView(titleView, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

        badgeView = UiStyles.badge(activity, "", R.color.accent_soft, R.color.accent);
        badgeView.setVisibility(View.GONE);
        titleRow.addView(badgeView);
        headerCard.addView(titleRow);

        LinearLayout statusRow = new LinearLayout(activity);
        statusRow.setOrientation(LinearLayout.HORIZONTAL);
        statusRow.setGravity(Gravity.CENTER_VERTICAL);
        statusRow.setPadding(UiStyles.dp(activity, 2), UiStyles.dp(activity, 2), UiStyles.dp(activity, 2), 0);
        statusDot = UiStyles.statusDot(activity, R.color.warning, 8);
        LinearLayout.LayoutParams dotLp = (LinearLayout.LayoutParams) statusDot.getLayoutParams();
        dotLp.rightMargin = UiStyles.dp(activity, 6);
        statusRow.addView(statusDot);

        statusView = new TextView(activity);
        statusView.setText(R.string.loading);
        statusView.setTextSize(12);
        statusView.setTextColor(activity.getColor(R.color.secondary));
        statusView.setSingleLine(true);
        statusView.setEllipsize(TextUtils.TruncateAt.END);
        statusRow.addView(statusView, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));
        headerCard.addView(statusRow);
        root.addView(headerCard);

        // --- Toggleable In-Chat Search Bar ---
        searchBar = new LinearLayout(activity);
        searchBar.setOrientation(LinearLayout.HORIZONTAL);
        searchBar.setGravity(Gravity.CENTER_VERTICAL);
        UiStyles.card(searchBar, 12);
        searchBar.setPadding(UiStyles.dp(activity, 8), UiStyles.dp(activity, 4), UiStyles.dp(activity, 6), UiStyles.dp(activity, 4));
        searchBar.setVisibility(View.GONE);

        searchInput = new EditText(activity);
        searchInput.setSingleLine(true);
        searchInput.setHint("搜索本对话消息…");
        searchInput.setTextSize(13);
        searchInput.setBackground(null);
        searchInput.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {
                activeSearchQuery = s.toString().trim();
                searchIndex = -1;
                render();
                if (!searchMatches.isEmpty()) jumpToMatch(0);
            }
            @Override public void afterTextChanged(Editable s) {}
        });
        searchBar.addView(searchInput, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

        searchCounter = new TextView(activity);
        searchCounter.setTextSize(11);
        searchCounter.setTextColor(activity.getColor(R.color.secondary));
        searchCounter.setPadding(UiStyles.dp(activity, 6), 0, UiStyles.dp(activity, 6), 0);
        searchBar.addView(searchCounter);

        Button prevMatch = new Button(activity);
        prevMatch.setText("↑");
        UiStyles.compactActionButton(prevMatch, R.color.primary);
        prevMatch.setOnClickListener(v -> stepMatch(-1));
        searchBar.addView(prevMatch);

        Button nextMatch = new Button(activity);
        nextMatch.setText("↓");
        UiStyles.compactActionButton(nextMatch, R.color.primary);
        nextMatch.setOnClickListener(v -> stepMatch(1));
        searchBar.addView(nextMatch);

        Button closeSearch = new Button(activity);
        closeSearch.setText("×");
        UiStyles.compactActionButton(closeSearch, R.color.secondary);
        closeSearch.setOnClickListener(v -> closeSearch());
        searchBar.addView(closeSearch);
        LinearLayout.LayoutParams sLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        sLp.bottomMargin = UiStyles.dp(activity, 6);
        root.addView(searchBar, sLp);

        // --- Transcript Scroll ---
        scroll = new ScrollView(activity);
        scroll.setFillViewport(false);
        transcript = new LinearLayout(activity);
        transcript.setOrientation(LinearLayout.VERTICAL);
        transcript.setPadding(0, UiStyles.dp(activity, 4), 0, UiStyles.dp(activity, 12));
        scroll.addView(transcript);
        root.addView(scroll, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1));

        // --- Dynamic Status & Mode Strips Above Composer ---
        bannerSlot = new LinearLayout(activity);
        bannerSlot.setOrientation(LinearLayout.VERTICAL);
        root.addView(bannerSlot);

        subagentStrip = new LinearLayout(activity);
        subagentStrip.setOrientation(LinearLayout.VERTICAL);
        root.addView(subagentStrip);

        modeStatusSlot = new LinearLayout(activity);
        modeStatusSlot.setOrientation(LinearLayout.VERTICAL);
        root.addView(modeStatusSlot);

        queueSlot = new LinearLayout(activity);
        queueSlot.setOrientation(LinearLayout.VERTICAL);
        root.addView(queueSlot);

        attachmentsScroll = new HorizontalScrollView(activity);
        attachmentsScroll.setHorizontalScrollBarEnabled(false);
        attachmentsScroll.setVisibility(View.GONE);
        attachmentsRow = new LinearLayout(activity);
        attachmentsRow.setOrientation(LinearLayout.HORIZONTAL);
        attachmentsRow.setGravity(Gravity.CENTER_VERTICAL);
        attachmentsRow.setPadding(0, UiStyles.dp(activity, 4), 0, UiStyles.dp(activity, 6));
        attachmentsScroll.addView(attachmentsRow);
        root.addView(attachmentsScroll);

        // --- Read-Only Subagent Bar ---
        readOnlyBar = new LinearLayout(activity);
        readOnlyBar.setOrientation(LinearLayout.HORIZONTAL);
        readOnlyBar.setGravity(Gravity.CENTER_VERTICAL);
        UiStyles.secondaryCard(readOnlyBar, 14);
        readOnlyBar.setPadding(UiStyles.dp(activity, 12), UiStyles.dp(activity, 10),
                UiStyles.dp(activity, 12), UiStyles.dp(activity, 10));
        readOnlyBar.setVisibility(View.GONE);
        readOnlyText = new TextView(activity);
        readOnlyText.setTextSize(13);
        readOnlyText.setTextColor(activity.getColor(R.color.secondary));
        readOnlyBar.addView(readOnlyText, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));
        readOnlyStop = new Button(activity);
        readOnlyStop.setText(R.string.stop);
        UiStyles.compactActionButton(readOnlyStop, R.color.danger);
        readOnlyStop.setOnClickListener(v -> cancelTurn());
        readOnlyBar.addView(readOnlyStop);
        root.addView(readOnlyBar);

        // --- Composer ---
        composerView = new MobileComposer(
                activity,
                R.string.photo,
                this::showAddMenu,
                this::models,
                this::permissions,
                this::toggleVoice,
                voiceRecorder::cancel,
                () -> voiceRecorder.stop(false),
                () -> voiceRecorder.stop(true),
                this::send,
                this::cancelTurn);
        composer = composerView.input;
        model = composerView.model;
        balanceView = composerView.balance;
        permission = composerView.permission;
        send = composerView.send;
        stop = composerView.stop;

        if (initialSubagent != null) {
            permission.setVisibility(View.GONE);
        }

        // Restore saved draft & persist edits.
        String draftKey = origin + ":" + id;
        String savedDraft = activity.getSharedPreferences("drafts", 0).getString(draftKey, "");
        if (savedDraft != null && !savedDraft.isEmpty()) {
            composer.setText(savedDraft);
            composer.setSelection(composer.length());
        }
        composer.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {}
            @Override public void afterTextChanged(Editable s) {
                activity.getSharedPreferences("drafts", 0).edit().putString(draftKey, s.toString()).apply();
            }
        });

        LinearLayout.LayoutParams composerLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        composerLp.topMargin = UiStyles.dp(activity, 4);
        composerLp.bottomMargin = UiStyles.dp(activity, 6);
        root.addView(composerView, composerLp);

        updateHeaderState();
        connect();
        loadSettings();
        loadSpeechCatalogQuietly();
    }

    private SubagentCore.Context effectiveSubagent() {
        if (initialSubagent == null) return null;
        return initialSubagent.withMode(state.liveSubagentMode);
    }

    private Button headerButton(int label, Runnable action) {
        Button b = new Button(activity);
        b.setText(label);
        UiStyles.compactActionButton(b, R.color.primary);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.leftMargin = UiStyles.dp(activity, 4);
        b.setLayoutParams(lp);
        b.setOnClickListener(v -> action.run());
        return b;
    }

    private void showBanner(String message, boolean isError) {
        bannerMessage = message;
        bannerIsError = isError;
        renderBanners();
    }

    private void renderBanners() {
        bannerSlot.removeAllViews();
        if (bannerMessage == null || bannerMessage.isEmpty()) return;
        LinearLayout row = UiStyles.banner(
                activity,
                bannerMessage,
                bannerIsError ? R.color.danger_soft : R.color.accent_soft,
                bannerIsError ? R.color.danger : R.color.accent,
                null, null,
                () -> {
                    bannerMessage = null;
                    renderBanners();
                });
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = UiStyles.dp(activity, 6);
        bannerSlot.addView(row, lp);
    }

    private void updateHeaderState() {
        String displayTitle = state.composerState.sessionTitle != null && !state.composerState.sessionTitle.isEmpty()
                ? state.composerState.sessionTitle : title;
        titleView.setText(displayTitle);

        SubagentCore.Context sub = effectiveSubagent();
        if (sub != null) {
            badgeView.setText(sub.headerBadge());
            badgeView.setVisibility(View.VISIBLE);
            permission.setVisibility(View.GONE);
            if (sub.isReadOnly()) {
                composerView.setVisibility(View.GONE);
                readOnlyBar.setVisibility(View.VISIBLE);
                readOnlyText.setText(sub.readOnlyNotice());
                readOnlyStop.setVisibility(state.running ? View.VISIBLE : View.GONE);
            } else {
                composerView.setVisibility(View.VISIBLE);
                readOnlyBar.setVisibility(View.GONE);
            }
        } else if (state.isFork) {
            badgeView.setText("分支对话");
            badgeView.setVisibility(View.VISIBLE);
            composerView.setVisibility(View.VISIBLE);
            readOnlyBar.setVisibility(View.GONE);
        } else {
            badgeView.setVisibility(View.GONE);
            composerView.setVisibility(View.VISIBLE);
            readOnlyBar.setVisibility(View.GONE);
        }
    }

    private void updateStatusLine(String baseStatus, int dotColorRes) {
        statusDot.setBackground(UiStyles.rounded(activity, dotColorRes, 0, 10));
        boolean showContext = activity.getSharedPreferences("prefs", 0).getBoolean("show_context_usage", true);
        if (showContext && state.composerState.contextUsage != null) {
            statusView.setText(baseStatus + " · " + state.composerState.contextUsage.compactText());
        } else {
            statusView.setText(baseStatus);
        }
    }

    private JSONObject request(JSONObject fields) {
        try {
            fields.put("sessionId", id);
            return new JSONObject().put("request", fields);
        } catch (JSONException exception) {
            throw new IllegalStateException(exception);
        }
    }

    private void connect() {
        long current = ++epoch;
        worker.execute(() -> {
            try {
                client.authenticate();
                handler.post(() -> {
                    if (closed || paused || current != epoch) return;
                    String baseId = UUID.randomUUID().toString();
                    String followStream = baseId;
                    String projectionStream = baseId + "-composer";
                    String stateStream = baseId + "-state";
                    String jobsStream = baseId + "-jobs";
                    jobStreamToJobId.clear();
                    followedJobIds.clear();

                    readAloudPlayer.observeStatus(client);
                    loadFeedback();

                    socket = client.events(new WebSocketListener() {
                        @Override
                        public void onOpen(WebSocket ws, Response response) {
                            try {
                                ws.send(new JSONObject()
                                        .put("type", "open")
                                        .put("streamId", projectionStream)
                                        .put("endpoint", "session/observeProjections")
                                        .put("payload", new JSONObject().put("args", request(new JSONObject())))
                                        .toString());
                                ws.send(new JSONObject()
                                        .put("type", "open")
                                        .put("streamId", followStream)
                                        .put("endpoint", "session/follow")
                                        .put("payload", new JSONObject().put("args", new JSONObject()
                                                .put("request", new JSONObject()
                                                        .put("address", new JSONObject().put("kind", "session").put("sessionId", id))
                                                        .put("assistantStream", true)
                                                        .put("maxMessages", 200)
                                                        .put("turnWindow", new JSONObject().put("minMessages", 1).put("minTurns", 1)))))
                                        .toString());
                                ws.send(new JSONObject()
                                        .put("type", "open")
                                        .put("streamId", stateStream)
                                        .put("endpoint", "session/observeState")
                                        .put("payload", new JSONObject().put("args", request(new JSONObject())))
                                        .toString());
                                ws.send(new JSONObject()
                                        .put("type", "open")
                                        .put("streamId", jobsStream)
                                        .put("endpoint", "job/list")
                                        .put("payload", new JSONObject().put("args", request(new JSONObject())))
                                        .toString());
                            } catch (JSONException exception) {
                                ws.cancel();
                                handler.post(() -> reconnect(current));
                            }
                        }

                        @Override
                        public void onMessage(WebSocket ws, String raw) {
                            handler.post(() -> {
                                if (closed || paused || current != epoch) return;
                                try {
                                    JSONObject frame = new JSONObject(raw);
                                    String sid = frame.optString("streamId");
                                    String frameType = frame.optString("type");

                                    if (followStream.equals(sid)) {
                                        if ("error".equals(frameType)) {
                                            ws.cancel();
                                            reconnect(current);
                                            return;
                                        }
                                        if ("item".equals(frameType)) {
                                            JSONObject value = frame.getJSONObject("value");
                                            state.receive(value);
                                            JSONObject event = value.optJSONObject("event");
                                            if (event != null && "model/selection".equals(event.optString("type"))) {
                                                JSONObject choice = event.optJSONObject("data");
                                                if (choice != null) selectProvider(choice.optString("provider"));
                                            }
                                            if (event != null && "turn/end".equals(event.optString("type"))) {
                                                refreshBalances();
                                            }
                                            retry = 0;
                                            updateHeaderState();
                                            updateStatusLine(activity.getString(client.computer.usingFallback()
                                                    ? R.string.connected_relay : R.string.connected), R.color.success);
                                            render();
                                        }
                                    } else if (projectionStream.equals(sid) && "item".equals(frameType)) {
                                        JSONObject value = frame.optJSONObject("value");
                                        if (value != null) {
                                            if ("snapshot".equals(value.optString("type")) && value.optJSONObject("values") != null) {
                                                JSONObject vals = value.getJSONObject("values");
                                                state.composerState.restoreFromProjectionValues(vals);
                                                JSONObject subObj = vals.optJSONObject("subagent");
                                                if (subObj != null && !subObj.optString("mode", "").isEmpty()) {
                                                    state.liveSubagentMode = subObj.optString("mode");
                                                }
                                            } else if ("change".equals(value.optString("type"))) {
                                                state.composerState.consumeProjectionChange(value);
                                                if ("subagent".equals(value.optString("key"))) {
                                                    JSONObject subVal = value.optJSONObject("val");
                                                    if (subVal != null && !subVal.optString("mode", "").isEmpty()) {
                                                        state.liveSubagentMode = subVal.optString("mode");
                                                    }
                                                }
                                            }
                                            updateHeaderState();
                                            updateStatusLine(activity.getString(client.computer.usingFallback()
                                                    ? R.string.connected_relay : R.string.connected), R.color.success);
                                            renderBottomStrips();
                                        }
                                    } else if (stateStream.equals(sid) && "item".equals(frameType)) {
                                        ComposerState.QueueSnapshot snap = ComposerState.QueueSnapshot.parse(frame.optJSONObject("value"));
                                        if (snap != null) {
                                            queueSnapshot = snap;
                                            renderBottomStrips();
                                        }
                                    } else if (jobsStream.equals(sid) && "item".equals(frameType)) {
                                        handleJobListFrame(ws, frame.optJSONObject("value"));
                                    } else if (jobStreamToJobId.containsKey(sid) && "item".equals(frameType)) {
                                        String jobId = jobStreamToJobId.get(sid);
                                        JSONObject val = frame.optJSONObject("value");
                                        if (jobId != null && val != null) {
                                            String chunk = val.optString("data", val.optString("text", ""));
                                            if (!chunk.isEmpty()) {
                                                String prev = liveJobOutputs.get(jobId);
                                                String next = prev == null ? chunk : (prev + chunk);
                                                if (next.length() > 12_000) next = next.substring(next.length() - 12_000);
                                                liveJobOutputs.put(jobId, next);
                                            }
                                        }
                                    }
                                } catch (JSONException exception) {
                                    ws.cancel();
                                    reconnect(current);
                                }
                            });
                        }

                        @Override
                        public void onFailure(WebSocket ws, Throwable error, Response response) {
                            handler.post(() -> reconnect(current));
                        }

                        @Override
                        public void onClosed(WebSocket ws, int code, String reason) {
                            handler.post(() -> reconnect(current));
                        }
                    });
                });
            } catch (Exception exception) {
                handler.post(() -> reconnect(current));
            }
        });
    }

    private void handleJobListFrame(WebSocket ws, JSONObject value) {
        if (value == null) return;
        JSONArray jobs = value.optJSONArray("jobs");
        if (jobs == null) jobs = value.optJSONArray("items");
        if (jobs == null && value.has("jobId")) {
            jobs = new JSONArray().put(value);
        }
        if (jobs == null) return;
        for (int i = 0; i < jobs.length(); i++) {
            JSONObject job = jobs.optJSONObject(i);
            if (job == null) continue;
            String jobId = job.optString("jobId", job.optString("id", ""));
            String jobStatus = job.optString("status", "");
            if (jobId.isEmpty() || followedJobIds.contains(jobId)) continue;
            if ("running".equals(jobStatus) || "stopping".equals(jobStatus)) {
                followedJobIds.add(jobId);
                String jStream = "tool-output-" + UUID.randomUUID();
                jobStreamToJobId.put(jStream, jobId);
                try {
                    ws.send(new JSONObject()
                            .put("type", "open")
                            .put("streamId", jStream)
                            .put("endpoint", "job/follow")
                            .put("payload", new JSONObject().put("args", new JSONObject().put("request",
                                    new JSONObject().put("sessionId", id).put("jobId", jobId).put("from", 0))))
                            .toString());
                } catch (JSONException ignoredSend) {
                    // Best-effort live tool stream.
                }
            }
        }
    }

    private void reconnect(long current) {
        if (closed || paused || current != epoch) return;
        epoch++;
        if (socket != null) {
            socket.cancel();
            socket = null;
        }
        updateStatusLine(activity.getString(R.string.connecting_chat), R.color.warning);
        long scheduled = epoch;
        handler.postDelayed(() -> {
            if (!closed && !paused && scheduled == epoch) connect();
        }, Math.min(30, 1 << Math.min(retry++, 5)) * 1000L);
    }

    void pause() {
        paused = true;
        epoch++;
        if (socket != null) {
            socket.cancel();
            socket = null;
        }
        voiceRecorder.cancel();
        readAloudPlayer.stopPlayback();
    }

    void resume() {
        if (paused && !closed) {
            paused = false;
            connect();
            refreshBalances();
        }
    }

    void close() {
        closed = true;
        pause();
        readAloudPlayer.shutdown();
        clearAllAttachments();
        for (Bitmap bmp : attachmentBitmaps.values()) {
            if (bmp != null && !bmp.isRecycled()) bmp.recycle();
        }
        attachmentBitmaps.clear();
        attachmentRawBytes.clear();
    }

    private void clearAllAttachments() {
        for (DraftAttachment att : draftAttachments) {
            if (att.preview != null && !att.preview.isRecycled()) att.preview.recycle();
        }
        draftAttachments.clear();
        renderAttachmentStrip();
    }

    private void renderAttachmentStrip() {
        attachmentsRow.removeAllViews();
        if (draftAttachments.isEmpty()) {
            attachmentsScroll.setVisibility(View.GONE);
            return;
        }
        attachmentsScroll.setVisibility(View.VISIBLE);
        int thumbSize = UiStyles.dp(activity, 56);
        for (DraftAttachment att : new ArrayList<>(draftAttachments)) {
            LinearLayout chip = new LinearLayout(activity);
            chip.setOrientation(LinearLayout.HORIZONTAL);
            chip.setGravity(Gravity.CENTER_VERTICAL);
            UiStyles.card(chip, 12);
            chip.setPadding(UiStyles.dp(activity, 6), UiStyles.dp(activity, 4),
                    UiStyles.dp(activity, 6), UiStyles.dp(activity, 4));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            lp.rightMargin = UiStyles.dp(activity, 8);

            if (att.isImage && att.preview != null) {
                ImageView iv = new ImageView(activity);
                iv.setScaleType(ImageView.ScaleType.CENTER_CROP);
                iv.setImageBitmap(att.preview);
                iv.setOnClickListener(v -> {
                    Bitmap full = BitmapFactory.decodeByteArray(att.data, 0, att.data.length);
                    if (full != null) WorkspaceDialogs.showImageViewer(activity, full, att.name, att.data);
                });
                chip.addView(iv, new LinearLayout.LayoutParams(thumbSize, thumbSize));
            } else {
                TextView fileLabel = new TextView(activity);
                fileLabel.setText("📄 " + att.name + " (" + MultipartParser.formatBytes(att.data.length) + ")");
                fileLabel.setTextSize(12);
                fileLabel.setTextColor(activity.getColor(R.color.primary));
                fileLabel.setMaxWidth(UiStyles.dp(activity, 180));
                fileLabel.setSingleLine(true);
                fileLabel.setEllipsize(TextUtils.TruncateAt.MIDDLE);
                chip.addView(fileLabel);
            }

            Button remove = new Button(activity);
            remove.setText(att.isImage ? R.string.remove_photo : R.string.remove);
            UiStyles.compactActionButton(remove, R.color.danger);
            remove.setOnClickListener(v -> {
                draftAttachments.remove(att);
                if (att.preview != null && !att.preview.isRecycled()) att.preview.recycle();
                renderAttachmentStrip();
            });
            LinearLayout.LayoutParams rLp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            rLp.leftMargin = UiStyles.dp(activity, 6);
            chip.addView(remove, rLp);
            attachmentsRow.addView(chip, lp);
        }
    }

    private void render() {
        if (closed) return;
        updateHeaderState();

        JSONObject selection = state.projections.optJSONObject("modelSelection");
        JSONObject next = selection == null ? null : selection.optJSONObject("next");
        if (next != null) {
            String modelId = next.optString("model");
            String effort = next.optString("reasoningEffort", "");
            selectProvider(next.optString("provider"));
            for (int i = 0; i < models.length(); i++) {
                JSONObject candidate = models.optJSONObject(i);
                if (candidate.optString("id").equals(modelId)
                        && candidate.optString("provider").equals(next.optString("provider"))) {
                    model.setText(ModelDisplay.nameWithEffort(candidate.optString("name", modelId), modelId, effort));
                    break;
                }
            }
        }
        JSONObject access = state.projections.optJSONObject("permissions");
        if (access != null) {
            for (int i = 0; i < permissions.length(); i++) {
                JSONObject preset = permissions.optJSONObject(i);
                if (preset.optString("value").equals(access.optString("currentValue"))) {
                    permission.setContentDescription(preset.optString("name"));
                    break;
                }
            }
        }

        boolean atBottom = scroll.getChildAt(0) == null
                || scroll.getScrollY() + scroll.getHeight() >= scroll.getChildAt(0).getHeight() - 100;
        transcript.removeAllViews();
        searchMatches.clear();

        if (state.hasOlderHistory) {
            Button loadOlderBtn = new Button(activity);
            loadOlderBtn.setText(loadingOlder ? "正在加载更早消息…" : activity.getString(R.string.load_older));
            loadOlderBtn.setEnabled(!loadingOlder);
            UiStyles.pillButton(loadOlderBtn, false);
            loadOlderBtn.setOnClickListener(v -> loadOlderHistory());
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            lp.gravity = Gravity.CENTER_HORIZONTAL;
            lp.bottomMargin = UiStyles.dp(activity, 10);
            transcript.addView(loadOlderBtn, lp);
        }

        String lowerQuery = activeSearchQuery.toLowerCase(Locale.ROOT);
        for (ChatProjection.Line line : state.lines) {
            if ("turn".equals(line.role)) {
                renderTurnProcess(line);
                continue;
            }
            if ("user".equals(line.role)) {
                renderUserLine(line, lowerQuery);
            } else {
                renderAssistantLine(line, lowerQuery);
            }
        }

        if (!state.live.isEmpty()) {
            LinearLayout liveCard = new LinearLayout(activity);
            liveCard.setOrientation(LinearLayout.VERTICAL);
            liveCard.setBackground(UiStyles.rounded(activity, R.color.surface, R.color.accent, 16));
            liveCard.setPadding(UiStyles.dp(activity, 14), UiStyles.dp(activity, 10),
                    UiStyles.dp(activity, 14), UiStyles.dp(activity, 10));
            TextView liveText = createBodyText("");
            markdown.setMarkdown(liveText, state.live);
            liveCard.addView(liveText);
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            lp.bottomMargin = UiStyles.dp(activity, 10);
            transcript.addView(liveCard, lp);
        }

        if (!state.subagents.isEmpty()) {
            Button subBtn = new Button(activity);
            subBtn.setText("🤖 " + state.subagents.size() + " 个子智能体 · 查看");
            UiStyles.pillButton(subBtn, false);
            subBtn.setOnClickListener(v -> WorkspaceDialogs.showSubagentsDialog(
                    activity, state.subagents, state, this::openSubagentEntry));
            LinearLayout.LayoutParams slp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            slp.bottomMargin = UiStyles.dp(activity, 8);
            transcript.addView(subBtn, slp);
        }

        if (!state.running && (effectiveSubagent() == null || effectiveSubagent().isContinuable())) {
            if (state.nextPrompts.failed) {
                TextView failed = new TextView(activity);
                failed.setText(R.string.next_prompts_failed);
                failed.setTextSize(13);
                failed.setTextColor(activity.getColor(R.color.secondary));
                failed.setPadding(0, UiStyles.dp(activity, 6), 0, UiStyles.dp(activity, 6));
                transcript.addView(failed);
            } else if (!state.nextPrompts.prompts.isEmpty()) {
                TextView heading = new TextView(activity);
                heading.setText(R.string.next_prompts);
                heading.setTextSize(13);
                heading.setTypeface(null, Typeface.BOLD);
                heading.setTextColor(activity.getColor(R.color.secondary));
                heading.setPadding(0, UiStyles.dp(activity, 6), 0, UiStyles.dp(activity, 6));
                transcript.addView(heading);
                for (String prompt : state.nextPrompts.prompts) {
                    Button suggestion = new Button(activity);
                    suggestion.setText(prompt);
                    suggestion.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
                    UiStyles.button(suggestion);
                    suggestion.setEnabled(!sending);
                    suggestion.setOnClickListener(v -> {
                        composer.setText(NextPrompts.appending(prompt, composer.getText().toString()));
                        composer.setSelection(composer.length());
                        composer.requestFocus();
                        InputMethodManager imm = (InputMethodManager) activity.getSystemService(MainActivity.INPUT_METHOD_SERVICE);
                        if (imm != null) imm.showSoftInput(composer, InputMethodManager.SHOW_IMPLICIT);
                    });
                    LinearLayout.LayoutParams plp = new LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                    plp.bottomMargin = UiStyles.dp(activity, 6);
                    transcript.addView(suggestion, plp);
                }
            }
        }

        if (!activeSearchQuery.isEmpty()) {
            searchCounter.setText(searchMatches.isEmpty()
                    ? "0/0"
                    : ((Math.max(0, searchIndex) + 1) + "/" + searchMatches.size()));
        } else {
            searchCounter.setText("");
        }

        composerView.running(state.running);
        renderBottomStrips();
        if (atBottom && activeSearchQuery.isEmpty()) {
            scroll.post(() -> scroll.fullScroll(View.FOCUS_DOWN));
        }
    }

    private void renderTurnProcess(ChatProjection.Line line) {
        String processText = state.process(line);
        boolean hasProcess = !processText.isEmpty() || !line.activities.isEmpty();
        boolean hasChanges = line.changesSequence >= 0;
        boolean hasDeliverables = !line.deliverables.isEmpty();
        if (!hasProcess && !hasChanges && !hasDeliverables) return;

        LinearLayout container = new LinearLayout(activity);
        container.setOrientation(LinearLayout.VERTICAL);
        UiStyles.secondaryCard(container, 14);
        container.setPadding(UiStyles.dp(activity, 10), UiStyles.dp(activity, 8),
                UiStyles.dp(activity, 10), UiStyles.dp(activity, 8));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = UiStyles.dp(activity, 8);

        if (hasProcess) {
            LinearLayout topRow = new LinearLayout(activity);
            topRow.setOrientation(LinearLayout.HORIZONTAL);
            topRow.setGravity(Gravity.CENTER_VERTICAL);

            TextView summary = new TextView(activity);
            String summaryText = state.processSummary(line);
            if (line.startedAt > 0 && line.endedAt > line.startedAt) {
                summaryText += " · " + MultipartParser.formatDuration(Math.round((line.endedAt - line.startedAt) / 1000.0));
            }
            summary.setText(summaryText);
            summary.setTextSize(12);
            summary.setTextColor(activity.getColor(R.color.secondary));
            topRow.addView(summary, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

            Button toggle = new Button(activity);
            toggle.setText(R.string.reasoning);
            UiStyles.compactActionButton(toggle, R.color.secondary);
            toggle.setOnClickListener(v -> {
                if (!expandedTurns.add(line)) expandedTurns.remove(line);
                render();
            });
            topRow.addView(toggle);

            Button detailBtn = new Button(activity);
            detailBtn.setText(R.string.view_process);
            UiStyles.compactActionButton(detailBtn, R.color.accent);
            detailBtn.setOnClickListener(v -> WorkspaceDialogs.showProcessDetails(
                    activity, line, line.reasoning + (line == state.currentTurn ? state.liveReasoning : ""), liveJobOutputs));
            LinearLayout.LayoutParams dLp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            dLp.leftMargin = UiStyles.dp(activity, 4);
            topRow.addView(detailBtn, dLp);
            container.addView(topRow);

            if (expandedTurns.contains(line) && !processText.isEmpty()) {
                TextView raw = new TextView(activity);
                raw.setText(processText);
                raw.setTextSize(12);
                raw.setTextColor(activity.getColor(R.color.primary));
                raw.setTextIsSelectable(true);
                raw.setPadding(0, UiStyles.dp(activity, 6), 0, 0);
                container.addView(raw);
            }
        }

        if (hasChanges || hasDeliverables) {
            LinearLayout chips = new LinearLayout(activity);
            chips.setOrientation(LinearLayout.HORIZONTAL);
            chips.setPadding(0, UiStyles.dp(activity, 6), 0, 0);
            if (hasChanges) {
                Button changesBtn = new Button(activity);
                changesBtn.setText("± " + activity.getString(R.string.view_changes));
                UiStyles.compactActionButton(changesBtn, R.color.accent);
                changesBtn.setOnClickListener(v -> WorkspaceDialogs.showChangesDialog(
                        activity, client, worker, handler, id, line.changesSequence, line.deliverables));
                chips.addView(changesBtn);
            }
            for (String path : line.deliverables) {
                String leaf = path.contains("/") ? path.substring(path.lastIndexOf('/') + 1) : path;
                Button deliv = new Button(activity);
                deliv.setText("📦 " + leaf);
                UiStyles.compactActionButton(deliv, R.color.primary);
                deliv.setOnClickListener(v -> WorkspaceDialogs.previewWorkspaceFile(
                        activity, client, worker, handler, id, path));
                LinearLayout.LayoutParams dlp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                dlp.leftMargin = UiStyles.dp(activity, 6);
                chips.addView(deliv, dlp);
            }
            HorizontalScrollView hScroll = new HorizontalScrollView(activity);
            hScroll.setHorizontalScrollBarEnabled(false);
            hScroll.addView(chips);
            container.addView(hScroll);
        }

        transcript.addView(container, lp);
    }

    private void renderUserLine(ChatProjection.Line line, String lowerQuery) {
        boolean matched = !lowerQuery.isEmpty() && line.text.toLowerCase(Locale.ROOT).contains(lowerQuery);
        LinearLayout wrapper = new LinearLayout(activity);
        wrapper.setOrientation(LinearLayout.VERTICAL);
        wrapper.setGravity(Gravity.END);
        LinearLayout.LayoutParams wLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        wLp.bottomMargin = UiStyles.dp(activity, 10);

        LinearLayout bubble = new LinearLayout(activity);
        bubble.setOrientation(LinearLayout.VERTICAL);
        bubble.setBackground(UiStyles.rounded(
                activity,
                matched ? R.color.warning_soft : R.color.user_bubble,
                matched ? R.color.warning : 0,
                18));
        bubble.setPadding(UiStyles.dp(activity, 14), UiStyles.dp(activity, 10),
                UiStyles.dp(activity, 14), UiStyles.dp(activity, 10));

        if (!line.attachments.isEmpty()) {
            renderMessageAttachments(bubble, line.attachments);
        }
        if (!line.text.isEmpty()) {
            TextView tv = new TextView(activity);
            tv.setText(line.text);
            tv.setTextSize(15);
            tv.setTextColor(activity.getColor(R.color.user_bubble_text));
            tv.setTextIsSelectable(true);
            bubble.addView(tv);
        }
        bubble.setOnLongClickListener(v -> {
            String[] opts = {"复制消息", "填入输入框"};
            new AlertDialog.Builder(activity).setItems(opts, (d, which) -> {
                if (which == 0) WorkspaceDialogs.copyText(activity, line.text);
                else {
                    composer.setText(line.text);
                    composer.setSelection(composer.length());
                }
            }).show();
            return true;
        });

        LinearLayout.LayoutParams bLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        bLp.leftMargin = UiStyles.dp(activity, 48);
        wrapper.addView(bubble, bLp);
        if (matched) searchMatches.add(wrapper);
        transcript.addView(wrapper, wLp);
    }

    private void renderAssistantLine(ChatProjection.Line line, String lowerQuery) {
        boolean matched = !lowerQuery.isEmpty() && line.text.toLowerCase(Locale.ROOT).contains(lowerQuery);
        LinearLayout card = new LinearLayout(activity);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(UiStyles.rounded(
                activity,
                matched ? R.color.warning_soft : R.color.surface,
                matched ? R.color.warning : R.color.border,
                16));
        card.setPadding(UiStyles.dp(activity, 14), UiStyles.dp(activity, 10),
                UiStyles.dp(activity, 14), UiStyles.dp(activity, 8));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = UiStyles.dp(activity, 10);

        if (!line.attachments.isEmpty()) {
            renderMessageAttachments(card, line.attachments);
        }
        if (!line.text.isEmpty()) {
            TextView body = createBodyText("");
            markdown.setMarkdown(body, line.text);
            card.addView(body);
        }

        // Action strip for finalized assistant reply
        LinearLayout actions = new LinearLayout(activity);
        actions.setOrientation(LinearLayout.HORIZONTAL);
        actions.setGravity(Gravity.CENTER_VERTICAL);
        actions.setPadding(0, UiStyles.dp(activity, 6), 0, 0);

        Button copyBtn = new Button(activity);
        copyBtn.setText("复制");
        UiStyles.compactActionButton(copyBtn, R.color.secondary);
        copyBtn.setOnClickListener(v -> WorkspaceDialogs.copyText(activity, line.text));
        actions.addView(copyBtn);

        if (line.messageId != null && !line.messageId.isEmpty()) {
            ReadAloudCore.Phase phase = readAloudPlayer.phaseForMessage(id, line.messageId);
            if (readAloudPlayer.status().isReady() || phase != ReadAloudCore.Phase.IDLE) {
                Button speakBtn = new Button(activity);
                if (phase == ReadAloudCore.Phase.LOADING) speakBtn.setText(R.string.read_aloud_loading);
                else if (phase == ReadAloudCore.Phase.PLAYING) speakBtn.setText(R.string.read_aloud_stop);
                else speakBtn.setText(R.string.read_aloud);
                UiStyles.compactActionButton(speakBtn, phase == ReadAloudCore.Phase.IDLE ? R.color.secondary : R.color.accent);
                speakBtn.setOnClickListener(v -> readAloudPlayer.toggle(client, id, line.messageId));
                addMarginLeft(actions, speakBtn, 6);
            }

            if (feedbackLoaded) {
                FeedbackRecord rec = feedbackMap.get(line.messageId);
                boolean isPos = rec != null && "positive".equals(rec.rating);
                boolean isNeg = rec != null && "negative".equals(rec.rating);
                Button upBtn = new Button(activity);
                upBtn.setText(isPos ? "👍 已赞" : "👍");
                UiStyles.compactActionButton(upBtn, isPos ? R.color.accent : R.color.secondary);
                upBtn.setEnabled(feedbackBusyId == null);
                upBtn.setOnClickListener(v -> rateReply(line.messageId, "positive"));
                addMarginLeft(actions, upBtn, 6);

                Button downBtn = new Button(activity);
                downBtn.setText(isNeg ? "👎 已踩" : "👎");
                UiStyles.compactActionButton(downBtn, isNeg ? R.color.danger : R.color.secondary);
                downBtn.setEnabled(feedbackBusyId == null);
                downBtn.setOnClickListener(v -> rateReply(line.messageId, "negative"));
                addMarginLeft(actions, downBtn, 4);
            }
        }

        if (effectiveSubagent() == null && line.seq > 0) {
            Button forkBtn = new Button(activity);
            forkBtn.setText(R.string.fork_branch);
            UiStyles.compactActionButton(forkBtn, R.color.secondary);
            forkBtn.setOnClickListener(v -> forkFromLine(line.seq));
            addMarginLeft(actions, forkBtn, 6);
        }

        if (line.interrupted) {
            TextView tag = UiStyles.badge(activity, "已中断", R.color.warning_soft, R.color.warning);
            addMarginLeft(actions, tag, 6);
        }

        if (line.timestamp > 0) {
            TextView ts = new TextView(activity);
            ts.setText(new SimpleDateFormat("HH:mm", Locale.getDefault()).format(new Date((long) line.timestamp)));
            ts.setTextSize(11);
            ts.setTextColor(activity.getColor(R.color.secondary));
            addMarginLeft(actions, ts, 8);
        }

        HorizontalScrollView actionScroll = new HorizontalScrollView(activity);
        actionScroll.setHorizontalScrollBarEnabled(false);
        actionScroll.addView(actions);
        card.addView(actionScroll);

        if (matched) searchMatches.add(card);
        transcript.addView(card, lp);
    }

    private void renderMessageAttachments(LinearLayout parent, List<ChatProjection.AttachmentRef> list) {
        LinearLayout row = new LinearLayout(activity);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setPadding(0, 0, 0, UiStyles.dp(activity, 6));
        int thumb = UiStyles.dp(activity, 96);
        for (ChatProjection.AttachmentRef ref : list) {
            if ("image".equals(ref.kind) && !ref.attachmentId.isEmpty()) {
                Bitmap cached = attachmentBitmaps.get(ref.attachmentId);
                if (cached != null && !cached.isRecycled()) {
                    ImageView iv = new ImageView(activity);
                    iv.setScaleType(ImageView.ScaleType.CENTER_CROP);
                    iv.setImageBitmap(cached);
                    iv.setOnClickListener(v -> WorkspaceDialogs.showImageViewer(
                            activity, cached, ref.name, attachmentRawBytes.get(ref.attachmentId)));
                    LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(thumb, thumb);
                    lp.rightMargin = UiStyles.dp(activity, 6);
                    row.addView(iv, lp);
                } else {
                    TextView placeholder = UiStyles.badge(activity, "🖼 " + ref.name, R.color.surface_secondary, R.color.secondary);
                    LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                    lp.rightMargin = UiStyles.dp(activity, 6);
                    row.addView(placeholder, lp);
                    loadDurableImage(ref);
                }
            } else {
                String label = "📄 " + ref.name + (ref.bytes > 0 ? " (" + MultipartParser.formatBytes(ref.bytes) + ")" : "");
                TextView chip = UiStyles.badge(activity, label, R.color.surface_secondary, R.color.primary);
                LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                lp.rightMargin = UiStyles.dp(activity, 6);
                row.addView(chip, lp);
            }
        }
        HorizontalScrollView hScroll = new HorizontalScrollView(activity);
        hScroll.setHorizontalScrollBarEnabled(false);
        hScroll.addView(row);
        parent.addView(hScroll);
    }

    private void loadDurableImage(ChatProjection.AttachmentRef ref) {
        if (ref.attachmentId.isEmpty() || !loadingAttachments.add(ref.attachmentId)) return;
        worker.execute(() -> {
            try {
                byte[] bytes = client.readAttachmentBytes(id, ref.wire);
                BitmapFactory.Options opts = new BitmapFactory.Options();
                opts.inJustDecodeBounds = true;
                BitmapFactory.decodeByteArray(bytes, 0, bytes.length, opts);
                opts.inSampleSize = 1;
                while (opts.outWidth / opts.inSampleSize > 1200 || opts.outHeight / opts.inSampleSize > 1200) {
                    opts.inSampleSize *= 2;
                }
                opts.inJustDecodeBounds = false;
                Bitmap bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.length, opts);
                handler.post(() -> {
                    loadingAttachments.remove(ref.attachmentId);
                    if (closed || bmp == null) {
                        if (bmp != null) bmp.recycle();
                        return;
                    }
                    if (attachmentBitmaps.size() >= 24) {
                        Iterator<String> it = attachmentBitmaps.keySet().iterator();
                        if (it.hasNext()) {
                            String oldest = it.next();
                            Bitmap oldBmp = attachmentBitmaps.remove(oldest);
                            attachmentRawBytes.remove(oldest);
                            if (oldBmp != null && !oldBmp.isRecycled()) oldBmp.recycle();
                        }
                    }
                    attachmentBitmaps.put(ref.attachmentId, bmp);
                    attachmentRawBytes.put(ref.attachmentId, bytes);
                    render();
                });
            } catch (Exception ignoredLoad) {
                handler.post(() -> loadingAttachments.remove(ref.attachmentId));
            }
        });
    }

    private void renderBottomStrips() {
        renderBanners();

        // 1. Running subagent quick strip
        subagentStrip.removeAllViews();
        if (effectiveSubagent() == null) {
            for (SubagentCore.Entry entry : state.subagents) {
                if (state.isSubagentRunning(entry) && !"external".equals(entry.mode)) {
                    LinearLayout row = UiStyles.banner(
                            activity,
                            "子智能体运行中 · " + entry.displayName(),
                            R.color.accent_soft, R.color.accent,
                            "查看", () -> openSubagentEntry(entry), null);
                    LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                    lp.bottomMargin = UiStyles.dp(activity, 6);
                    subagentStrip.addView(row, lp);
                    break;
                }
            }
        }

        // 2. Continue Generation / Plan / Goal status strips
        modeStatusSlot.removeAllViews();
        boolean queueEmpty = queueSnapshot == null || queueSnapshot.items.isEmpty();
        if (effectiveSubagent() == null && state.composerState.continuationEnding != null && !state.running && queueEmpty) {
            LinearLayout cont = UiStyles.banner(
                    activity,
                    "上轮生成中断，可从断点继续",
                    R.color.warning_soft, R.color.warning,
                    "继续生成", this::continueGeneration, null);
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            lp.bottomMargin = UiStyles.dp(activity, 6);
            modeStatusSlot.addView(cont, lp);
        }

        if (effectiveSubagent() == null && state.composerState.planActive) {
            LinearLayout planRow = UiStyles.banner(
                    activity,
                    state.composerState.planPending ? "方案模式等待确认" : "方案模式已开启",
                    R.color.accent_soft, R.color.accent,
                    "退出方案", () -> executeSlashCommand("/plan off"), null);
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            lp.bottomMargin = UiStyles.dp(activity, 6);
            modeStatusSlot.addView(planRow, lp);
        }

        if (effectiveSubagent() == null && state.composerState.goalObjective != null) {
            LinearLayout goalCard = new LinearLayout(activity);
            goalCard.setOrientation(LinearLayout.VERTICAL);
            UiStyles.card(goalCard, 14);
            goalCard.setPadding(UiStyles.dp(activity, 10), UiStyles.dp(activity, 8),
                    UiStyles.dp(activity, 10), UiStyles.dp(activity, 8));
            boolean pausedGoal = "paused".equals(state.composerState.goalPhase);
            String rounds = state.composerState.goalMaxRounds > 0
                    ? (" · " + state.composerState.goalRoundsStarted + "/" + state.composerState.goalMaxRounds + " 轮") : "";
            TextView goalText = new TextView(activity);
            goalText.setText("🎯 目标" + (pausedGoal ? "（已暂停）" : "") + rounds + "：" + state.composerState.goalObjective);
            goalText.setTextSize(12);
            goalText.setTextColor(activity.getColor(R.color.primary));
            goalCard.addView(goalText);

            LinearLayout goalBtns = new LinearLayout(activity);
            goalBtns.setOrientation(LinearLayout.HORIZONTAL);
            goalBtns.setPadding(0, UiStyles.dp(activity, 6), 0, 0);
            Button pauseResume = new Button(activity);
            pauseResume.setText(pausedGoal ? "继续" : "暂停");
            UiStyles.compactActionButton(pauseResume, R.color.accent);
            pauseResume.setOnClickListener(v -> executeSlashCommand(pausedGoal ? "/goal resume" : "/goal pause"));
            goalBtns.addView(pauseResume);

            Button editGoal = new Button(activity);
            editGoal.setText("编辑");
            UiStyles.compactActionButton(editGoal, R.color.primary);
            editGoal.setOnClickListener(v -> promptEditGoal());
            addMarginLeft(goalBtns, editGoal, 6);

            Button clearGoal = new Button(activity);
            clearGoal.setText("清除");
            UiStyles.compactActionButton(clearGoal, R.color.danger);
            clearGoal.setOnClickListener(v -> executeSlashCommand("/goal clear"));
            addMarginLeft(goalBtns, clearGoal, 6);

            goalCard.addView(goalBtns);
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            lp.bottomMargin = UiStyles.dp(activity, 6);
            modeStatusSlot.addView(goalCard, lp);
        }

        // 3. Queue strip
        queueSlot.removeAllViews();
        if (queueSnapshot != null && !queueSnapshot.items.isEmpty()) {
            LinearLayout qCard = new LinearLayout(activity);
            qCard.setOrientation(LinearLayout.VERTICAL);
            UiStyles.secondaryCard(qCard, 12);
            qCard.setPadding(UiStyles.dp(activity, 10), UiStyles.dp(activity, 6),
                    UiStyles.dp(activity, 10), UiStyles.dp(activity, 6));

            LinearLayout qHeader = new LinearLayout(activity);
            qHeader.setOrientation(LinearLayout.HORIZONTAL);
            qHeader.setGravity(Gravity.CENTER_VERTICAL);
            TextView qTitle = new TextView(activity);
            qTitle.setText("⏳ 排队中 " + queueSnapshot.items.size() + " 条消息");
            qTitle.setTextSize(12);
            qTitle.setTypeface(null, Typeface.BOLD);
            qTitle.setTextColor(activity.getColor(R.color.primary));
            qHeader.addView(qTitle, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

            Button toggle = new Button(activity);
            toggle.setText(queueExpanded ? "收起" : "管理");
            UiStyles.compactActionButton(toggle, R.color.accent);
            toggle.setOnClickListener(v -> {
                queueExpanded = !queueExpanded;
                renderBottomStrips();
            });
            qHeader.addView(toggle);
            qCard.addView(qHeader);

            if (queueExpanded) {
                for (ComposerState.QueuedItem item : queueSnapshot.items) {
                    LinearLayout row = new LinearLayout(activity);
                    row.setOrientation(LinearLayout.HORIZONTAL);
                    row.setGravity(Gravity.CENTER_VERTICAL);
                    row.setPadding(0, UiStyles.dp(activity, 6), 0, 0);

                    TextView preview = new TextView(activity);
                    String label = item.text.isEmpty() ? ("附件 ×" + item.attachmentCount) : item.text;
                    preview.setText((item.steering ? "[插话] " : "") + label);
                    preview.setTextSize(12);
                    preview.setTextColor(activity.getColor(R.color.primary));
                    preview.setSingleLine(true);
                    preview.setEllipsize(TextUtils.TruncateAt.END);
                    row.addView(preview, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

                    if (queueSnapshot.running && !item.steering) {
                        Button steer = new Button(activity);
                        steer.setText("插话");
                        UiStyles.compactActionButton(steer, R.color.accent);
                        steer.setOnClickListener(v -> updateQueueItem(item.id, "steer", null));
                        addMarginLeft(row, steer, 4);
                    }
                    if (item.editable) {
                        Button edit = new Button(activity);
                        edit.setText("编辑");
                        UiStyles.compactActionButton(edit, R.color.primary);
                        edit.setOnClickListener(v -> promptEditQueuedItem(item));
                        addMarginLeft(row, edit, 4);
                    }
                    Button del = new Button(activity);
                    del.setText("删");
                    UiStyles.compactActionButton(del, R.color.danger);
                    del.setOnClickListener(v -> updateQueueItem(item.id, "remove", null));
                    addMarginLeft(row, del, 4);
                    qCard.addView(row);
                }
            }
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            lp.bottomMargin = UiStyles.dp(activity, 6);
            queueSlot.addView(qCard, lp);
        }

        composerView.setMode(composerMode, () -> {
            composerMode = ComposerState.Mode.MESSAGE;
            composerView.setMode(composerMode, null);
        });
    }

    private void addMarginLeft(LinearLayout parent, View child, int dp) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.leftMargin = UiStyles.dp(activity, dp);
        parent.addView(child, lp);
    }

    private TextView createBodyText(String value) {
        TextView t = new TextView(activity);
        t.setText(value);
        t.setTextSize(15);
        t.setLineSpacing(UiStyles.dp(activity, 2), 1.0f);
        t.setTextColor(activity.getColor(R.color.primary));
        t.setTextIsSelectable(true);
        return t;
    }

    // --- Actions & Dialogs ---

    private void showMoreActions() {
        List<String> items = new ArrayList<>();
        items.add("浏览工作区文件");
        items.add("搜索对话内容");
        items.add("插件管理（语音 / 朗读 / IM）");
        if (!state.subagents.isEmpty()) items.add("子智能体（" + state.subagents.size() + "）");
        if (effectiveSubagent() == null) items.add("重命名对话");
        items.add("复制会话 ID");
        items.add("重新同步连接");

        new AlertDialog.Builder(activity)
                .setTitle("对话操作")
                .setItems(items.toArray(new String[0]), (d, which) -> {
                    String chosen = items.get(which);
                    if (chosen.equals("浏览工作区文件")) {
                        WorkspaceDialogs.showFileBrowser(activity, client, worker, handler, id, "");
                    } else if (chosen.equals("搜索对话内容")) {
                        searchBar.setVisibility(View.VISIBLE);
                        searchInput.requestFocus();
                    } else if (chosen.startsWith("插件管理")) {
                        WorkspaceDialogs.showPluginsDialog(activity, client, worker, handler, () -> {
                            loadSpeechCatalogQuietly();
                            readAloudPlayer.observeStatus(client);
                        });
                    } else if (chosen.startsWith("子智能体")) {
                        WorkspaceDialogs.showSubagentsDialog(activity, state.subagents, state, this::openSubagentEntry);
                    } else if (chosen.equals("重命名对话")) {
                        promptRenameSession();
                    } else if (chosen.equals("复制会话 ID")) {
                        WorkspaceDialogs.copyText(activity, id);
                    } else if (chosen.equals("重新同步连接")) {
                        connect();
                    }
                })
                .show();
    }

    private void showAddMenu() {
        List<String> labels = new ArrayList<>();
        labels.add("拍照");
        labels.add("选择照片");
        labels.add("选择文件");
        labels.add("插件管理（语音 / 朗读 / IM）");
        if (effectiveSubagent() == null) {
            labels.add("方案模式（/plan）");
            labels.add("追求目标（/goal）");
        }
        new AlertDialog.Builder(activity)
                .setTitle("添加附件或切换模式")
                .setItems(labels.toArray(new String[0]), (d, which) -> {
                    switch (which) {
                        case 0: activity.captureChatPhoto(); break;
                        case 1: activity.pickChatPhoto(); break;
                        case 2: activity.pickChatFile(); break;
                        case 3:
                            WorkspaceDialogs.showPluginsDialog(activity, client, worker, handler, () -> {
                                loadSpeechCatalogQuietly();
                                readAloudPlayer.observeStatus(client);
                            });
                            break;
                        case 4:
                            composerMode = ComposerState.Mode.PLAN;
                            renderBottomStrips();
                            break;
                        case 5:
                            composerMode = ComposerState.Mode.GOAL;
                            renderBottomStrips();
                            break;
                        default: break;
                    }
                })
                .show();
    }

    private void toggleVoice() {
        if (voiceRecorder.isRecording()) {
            voiceRecorder.stop(false);
            return;
        }
        if (voiceRecorder.isBusy()) return;
        activity.ensureMicPermission(() -> {
            if (closed) return;
            SpeechCatalog.VoiceEngine pref = SpeechCatalog.VoiceEngine.fromRaw(
                    activity.getSharedPreferences("prefs", 0).getString("voice_engine", "auto"));
            voiceRecorder.start(client, pref, speechCatalog);
        });
    }

    private void openSubagentEntry(SubagentCore.Entry entry) {
        SubagentCore.Context ctx = SubagentCore.Context.from(entry, id);
        if (ctx != null && onOpenSubagent != null) {
            onOpenSubagent.accept(ctx);
        }
    }

    private void stepMatch(int delta) {
        if (searchMatches.isEmpty()) return;
        int next = (searchIndex + delta + searchMatches.size()) % searchMatches.size();
        jumpToMatch(next);
    }

    private void jumpToMatch(int index) {
        if (index < 0 || index >= searchMatches.size()) return;
        searchIndex = index;
        searchCounter.setText((index + 1) + "/" + searchMatches.size());
        View target = searchMatches.get(index);
        scroll.post(() -> scroll.smoothScrollTo(0, Math.max(0, target.getTop() - UiStyles.dp(activity, 24))));
    }

    private void closeSearch() {
        activeSearchQuery = "";
        searchInput.setText("");
        searchBar.setVisibility(View.GONE);
        render();
    }

    private void loadOlderHistory() {
        if (loadingOlder || !state.hasOlderHistory || state.oldestSeq == Long.MAX_VALUE) return;
        loadingOlder = true;
        render();
        long before = state.oldestSeq;
        worker.execute(() -> {
            try {
                JSONObject page = client.rpc("session/events", new JSONObject().put("request",
                        new JSONObject()
                                .put("address", new JSONObject().put("kind", "session").put("sessionId", id))
                                .put("beforeSeq", before)
                                .put("maxMessages", 80)
                                .put("turnWindow", new JSONObject().put("minMessages", 30).put("minTurns", 2))));
                handler.post(() -> {
                    loadingOlder = false;
                    if (closed) return;
                    try {
                        state.prependOlderPage(page);
                    } catch (JSONException ignored) {
                        state.hasOlderHistory = false;
                    }
                    render();
                });
            } catch (Exception failure) {
                handler.post(() -> {
                    loadingOlder = false;
                    if (!closed) {
                        showBanner("加载历史消息失败，请重试", true);
                        render();
                    }
                });
            }
        });
    }

    private void continueGeneration() {
        if (sending) return;
        sending = true;
        worker.execute(() -> {
            try {
                JSONObject payload = request(new JSONObject()
                        .put("requestId", UUID.randomUUID().toString())
                        .put("mode", "queue")
                        .put("content", new JSONArray())
                        .put("clientTimeZone", TimeZone.getDefault().getID()));
                client.rpc("session/prompt", payload, 120);
                handler.post(() -> {
                    sending = false;
                    if (!closed) renderBottomStrips();
                });
            } catch (Exception failure) {
                handler.post(() -> {
                    sending = false;
                    if (!closed) showBanner(failure.getMessage() != null ? failure.getMessage() : "继续生成失败", true);
                });
            }
        });
    }

    private void executeSlashCommand(String commandLine) {
        worker.execute(() -> {
            try {
                JSONObject res = client.rpc("commands/execute", new JSONObject()
                        .put("agentId", id)
                        .put("line", commandLine)
                        .put("submittedAttachments", new JSONArray()), 60);
                JSONObject inner = res.optJSONObject("result");
                if (inner == null || !"success".equals(inner.optString("kind"))) {
                    String errText = inner != null ? inner.optString("text", "命令未生效") : "命令未生效";
                    throw new IOException(errText);
                }
                handler.post(() -> {
                    if (!closed) Toast.makeText(activity, "已执行 " + commandLine, Toast.LENGTH_SHORT).show();
                });
            } catch (Exception failure) {
                handler.post(() -> {
                    if (!closed) showBanner(failure.getMessage() != null ? failure.getMessage() : "操作失败", true);
                });
            }
        });
    }

    private void promptEditGoal() {
        EditText input = new EditText(activity);
        input.setText(state.composerState.goalObjective == null ? "" : state.composerState.goalObjective);
        input.setHint("输入新的目标描述");
        new AlertDialog.Builder(activity)
                .setTitle("编辑目标")
                .setView(input)
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton(R.string.save, (d, w) -> {
                    String text = input.getText().toString().trim();
                    if (!text.isEmpty()) executeSlashCommand("/goal edit " + text);
                })
                .show();
    }

    private void promptRenameSession() {
        EditText input = new EditText(activity);
        input.setSingleLine(true);
        input.setText(titleView.getText().toString());
        new AlertDialog.Builder(activity)
                .setTitle("重命名对话")
                .setView(input)
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton(R.string.save, (d, w) -> {
                    String nextTitle = input.getText().toString().trim();
                    if (nextTitle.isEmpty() || nextTitle.length() > 120) {
                        Toast.makeText(activity, "对话名称需为 1–120 个字符", Toast.LENGTH_SHORT).show();
                        return;
                    }
                    worker.execute(() -> {
                        try {
                            client.rpc("session/rename", request(new JSONObject().put("title", nextTitle)));
                            handler.post(() -> {
                                if (closed) return;
                                title = nextTitle;
                                state.composerState.sessionTitle = nextTitle;
                                updateHeaderState();
                            });
                        } catch (Exception failure) {
                            handler.post(() -> {
                                if (!closed) Toast.makeText(activity, "重命名失败", Toast.LENGTH_SHORT).show();
                            });
                        }
                    });
                })
                .show();
    }

    private void promptEditQueuedItem(ComposerState.QueuedItem item) {
        EditText input = new EditText(activity);
        input.setText(item.text);
        new AlertDialog.Builder(activity)
                .setTitle("编辑排队消息")
                .setView(input)
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton(R.string.save, (d, w) -> {
                    String text = input.getText().toString().trim();
                    if (!text.isEmpty()) updateQueueItem(item.id, "edit", text);
                })
                .show();
    }

    private void updateQueueItem(String itemId, String kind, String editedText) {
        worker.execute(() -> {
            try {
                JSONObject action = new JSONObject().put("kind", kind);
                if ("edit".equals(kind) && editedText != null) {
                    action.put("content", new JSONArray().put(new JSONObject().put("type", "text").put("text", editedText)));
                }
                client.rpc("session/updateQueue", request(new JSONObject().put("itemId", itemId).put("action", action)));
            } catch (Exception failure) {
                handler.post(() -> {
                    if (!closed) showBanner(failure.getMessage() != null ? failure.getMessage() : "队列操作失败", true);
                });
            }
        });
    }

    private void loadFeedback() {
        worker.execute(() -> {
            try {
                JSONObject result = client.rpc("messageFeedback/list", request(new JSONObject()));
                if (!result.optBoolean("ok", true)) return;
                JSONObject val = result.has("value") ? result.optJSONObject("value") : result;
                JSONArray items = val == null ? null : val.optJSONArray("items");
                if (items == null) return;
                Map<String, FeedbackRecord> loaded = new HashMap<>();
                for (int i = 0; i < items.length(); i++) {
                    JSONObject item = items.optJSONObject(i);
                    if (item == null) continue;
                    String mid = item.optString("messageId", "");
                    String rating = item.optString("rating", "");
                    String version = item.optString("version", "");
                    if (!mid.isEmpty() && !version.isEmpty()) {
                        loaded.put(mid, new FeedbackRecord(mid, rating, version));
                    }
                }
                handler.post(() -> {
                    if (closed) return;
                    feedbackMap.clear();
                    feedbackMap.putAll(loaded);
                    feedbackLoaded = true;
                    render();
                });
            } catch (Exception ignoredUnsupported) {
                // Older Hosts without messageFeedback stay clean without buttons.
            }
        });
    }

    private void rateReply(String messageId, String rating) {
        if (feedbackBusyId != null) return;
        FeedbackRecord existing = feedbackMap.get(messageId);
        boolean retract = existing != null && rating.equals(existing.rating);
        feedbackBusyId = messageId;
        render();

        worker.execute(() -> {
            try {
                JSONObject req = new JSONObject()
                        .put("sessionId", id)
                        .put("messageId", messageId)
                        .put("ifVersion", existing == null ? JSONObject.NULL : existing.version);
                if (!retract) req.put("rating", rating);
                JSONObject res = client.rpc(retract ? "messageFeedback/delete" : "messageFeedback/put",
                        new JSONObject().put("request", req));
                handler.post(() -> {
                    feedbackBusyId = null;
                    if (closed) return;
                    if (res.optBoolean("ok", true)) {
                        if (retract) {
                            feedbackMap.remove(messageId);
                        } else {
                            JSONObject val = res.has("value") ? res.optJSONObject("value") : res;
                            if (val != null) {
                                feedbackMap.put(messageId, new FeedbackRecord(
                                        messageId, val.optString("rating", rating), val.optString("version", "")));
                            }
                        }
                    } else {
                        showBanner("反馈未保存，已刷新最新状态", true);
                        loadFeedback();
                    }
                    render();
                });
            } catch (Exception failure) {
                handler.post(() -> {
                    feedbackBusyId = null;
                    if (!closed) {
                        showBanner("反馈提交失败，请稍后重试", true);
                        render();
                    }
                });
            }
        });
    }

    private void forkFromLine(long atSeq) {
        new AlertDialog.Builder(activity)
                .setTitle("从此处创建分支对话")
                .setMessage("将保留此回复及之前的历史上下文，并打开新的独立分支会话。")
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton("创建分支", (d, w) -> worker.execute(() -> {
                    try {
                        JSONObject res = client.rpc("session/fork", request(new JSONObject().put("atSeq", atSeq)));
                        String forkedId = res.optString("sessionId", "");
                        if (forkedId.isEmpty()) throw new IOException("分支会话 ID 无效");
                        handler.post(() -> {
                            if (!closed && onOpenFork != null) {
                                onOpenFork.accept(forkedId, title + " · 分支");
                            }
                        });
                    } catch (Exception failure) {
                        handler.post(() -> {
                            if (!closed) showBanner("创建分支失败，请重试", true);
                        });
                    }
                }))
                .show();
    }

    // --- Attachments & Sending ---

    void photo(Uri uri) {
        worker.execute(() -> {
            try (InputStream input = activity.getContentResolver().openInputStream(uri)) {
                if (input == null) throw new IOException();
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                byte[] buffer = new byte[8192];
                int n;
                while ((n = input.read(buffer)) != -1) {
                    bytes.write(buffer, 0, n);
                    if (bytes.size() > 12 * 1024 * 1024) throw new IOException();
                }
                byte[] data = bytes.toByteArray();
                BitmapFactory.Options options = new BitmapFactory.Options();
                options.inJustDecodeBounds = true;
                BitmapFactory.decodeByteArray(data, 0, data.length, options);
                options.inSampleSize = 1;
                while (options.outWidth / options.inSampleSize > 2048 || options.outHeight / options.inSampleSize > 2048) {
                    options.inSampleSize *= 2;
                }
                options.inJustDecodeBounds = false;
                Bitmap bitmap = BitmapFactory.decodeByteArray(data, 0, data.length, options);
                if (bitmap == null) throw new IOException();
                ByteArrayOutputStream jpeg = new ByteArrayOutputStream();
                bitmap.compress(Bitmap.CompressFormat.JPEG, 85, jpeg);
                bitmap.recycle();
                byte[] encoded = jpeg.toByteArray();

                BitmapFactory.Options previewOptions = new BitmapFactory.Options();
                previewOptions.inSampleSize = 8;
                Bitmap preview = BitmapFactory.decodeByteArray(encoded, 0, encoded.length, previewOptions);
                String name = resolveDisplayName(uri, "photo.jpg");

                handler.post(() -> {
                    if (closed) {
                        if (preview != null) preview.recycle();
                        return;
                    }
                    int imageCount = 0;
                    for (DraftAttachment a : draftAttachments) if (a.isImage) imageCount++;
                    if (imageCount >= state.composerState.maxImagesPerMessage) {
                        if (preview != null) preview.recycle();
                        showBanner("单条消息最多附加 " + state.composerState.maxImagesPerMessage + " 张图片", true);
                        return;
                    }
                    draftAttachments.add(new DraftAttachment(true, name, encoded, preview));
                    renderAttachmentStrip();
                    updateStatusLine(activity.getString(R.string.photo_ready), R.color.success);
                });
            } catch (Exception exception) {
                handler.post(() -> {
                    if (!closed) Toast.makeText(activity, R.string.photo_error, Toast.LENGTH_LONG).show();
                });
            }
        });
    }

    void file(Uri uri) {
        worker.execute(() -> {
            try (InputStream input = activity.getContentResolver().openInputStream(uri)) {
                if (input == null) throw new IOException();
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                byte[] buffer = new byte[8192];
                int n;
                while ((n = input.read(buffer)) != -1) {
                    bytes.write(buffer, 0, n);
                    if (bytes.size() > 25 * 1024 * 1024) throw new IOException();
                }
                byte[] data = bytes.toByteArray();
                String name = resolveDisplayName(uri, "file.bin");
                handler.post(() -> {
                    if (closed) return;
                    draftAttachments.add(new DraftAttachment(false, name, data, null));
                    renderAttachmentStrip();
                });
            } catch (Exception exception) {
                handler.post(() -> {
                    if (!closed) Toast.makeText(activity, R.string.file_error, Toast.LENGTH_LONG).show();
                });
            }
        });
    }

    private String resolveDisplayName(Uri uri, String fallback) {
        try (Cursor cursor = activity.getContentResolver().query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                String val = cursor.getString(0);
                if (val != null && !val.trim().isEmpty()) return val.trim();
            }
        } catch (Exception ignoredQuery) {
            // Fall back to default filename.
        }
        return fallback;
    }

    void prefill(String value) {
        composer.setText(value);
        if (!value.trim().isEmpty()) send();
    }

    private void cancelTurn() {
        SubagentCore.Context sub = effectiveSubagent();
        if (sub != null) {
            try {
                rpc("subagents/interruptByUser", SubagentCore.interruptArgs(sub.childSessionId), () -> {});
            } catch (JSONException ignored) {}
        } else {
            rpc("session/cancel", request(new JSONObject()), () -> {});
        }
    }

    private void send() {
        SubagentCore.Context sub = effectiveSubagent();
        if (sub != null && sub.isReadOnly()) {
            showBanner(sub.readOnlyNotice(), true);
            return;
        }
        String submittedDraft = composer.getText().toString();
        String message = submittedDraft.trim();
        if (sending || (message.isEmpty() && draftAttachments.isEmpty())) return;

        if (sub == null && composerMode != ComposerState.Mode.MESSAGE) {
            String validation = ComposerState.validateModeInput(composerMode, message);
            if (validation != null) {
                showBanner(validation, true);
                return;
            }
        }

        sending = true;
        send.setEnabled(false);
        List<DraftAttachment> snapshotAttachments = new ArrayList<>(draftAttachments);
        ComposerState.Mode activeMode = sub != null ? ComposerState.Mode.MESSAGE : composerMode;
        ComposerState.Delivery delivery = ComposerState.Delivery.fromRaw(
                activity.getSharedPreferences("prefs", 0).getString("prompt_delivery", "queue"));
        String targetSession = sub != null ? sub.childSessionId : id;
        String requestId = UUID.randomUUID().toString();
        String tz = TimeZone.getDefault().getID();

        worker.execute(() -> {
            try {
                JSONArray content = new JSONArray();
                JSONArray nonTextAttachments = new JSONArray();
                for (DraftAttachment att : snapshotAttachments) {
                    if (att.isImage) {
                        JSONObject img = new JSONObject()
                                .put("type", "image")
                                .put("mediaType", "image/jpeg")
                                .put("name", att.name)
                                .put("data", Base64.encodeToString(att.data, Base64.NO_WRAP));
                        content.put(img);
                        nonTextAttachments.put(img);
                    } else {
                        String receipt = client.uploadFileBinary(targetSession, att.name, att.data);
                        JSONObject fileObj = new JSONObject().put("type", "file").put("receiptId", receipt);
                        content.put(fileObj);
                        nonTextAttachments.put(fileObj);
                    }
                }
                if (!message.isEmpty()) {
                    content.put(new JSONObject().put("type", "text").put("text", message));
                }

                if (sub != null) {
                    client.rpc("subagents/prompt",
                            SubagentCore.promptArgs(sub.childSessionId, requestId, delivery.rawValue, content, tz), 120);
                } else if (activeMode.command != null) {
                    String cmdLine = "/" + activeMode.command + (message.isEmpty() ? "" : " " + message);
                    JSONObject res = client.rpc("commands/execute", new JSONObject()
                            .put("agentId", id)
                            .put("line", cmdLine)
                            .put("submittedAttachments", nonTextAttachments), 120);
                    JSONObject inner = res.optJSONObject("result");
                    if (inner == null || !"success".equals(inner.optString("kind"))) {
                        throw new IOException(inner != null ? inner.optString("text", "发送失败") : "发送失败");
                    }
                } else {
                    JSONObject payload = request(new JSONObject()
                            .put("requestId", requestId)
                            .put("mode", delivery.rawValue)
                            .put("content", content)
                            .put("clientTimeZone", tz));
                    client.rpc("session/prompt", payload, 120);
                }

                handler.post(() -> {
                    if (closed) return;
                    sending = false;
                    send.setEnabled(true);
                    if (composer.getText().toString().equals(submittedDraft)) composer.setText("");
                    if (draftAttachments.equals(snapshotAttachments)) clearAllAttachments();
                    if (activeMode != ComposerState.Mode.MESSAGE) {
                        composerMode = ComposerState.Mode.MESSAGE;
                        renderBottomStrips();
                    }
                });
            } catch (Exception exception) {
                handler.post(() -> {
                    if (closed) return;
                    sending = false;
                    send.setEnabled(true);
                    String msg = exception.getMessage();
                    showBanner(msg != null && !msg.isEmpty() ? msg : activity.getString(R.string.send_failed), true);
                    updateStatusLine(activity.getString(R.string.send_failed), R.color.danger);
                });
            }
        });
    }

    // --- Settings, Models, Balances, Voice & Read-Aloud ---

    private void loadSpeechCatalogQuietly() {
        worker.execute(() -> {
            try {
                SpeechCatalog catalog = client.fetchSpeechCatalog();
                handler.post(() -> {
                    if (!closed) speechCatalog = catalog;
                });
            } catch (Exception ignoredUnavailable) {
                handler.post(() -> {
                    if (!closed) speechCatalog = null;
                });
            }
        });
    }

    private void loadSettings() {
        worker.execute(() -> {
            try {
                JSONObject catalog = client.fetchModelCatalog();
                JSONArray all = new JSONArray();
                JSONArray groups = catalog.optJSONArray("groups");
                if (groups != null) {
                    for (int i = 0; i < groups.length(); i++) {
                        JSONObject group = groups.getJSONObject(i);
                        JSONArray rows = group.optJSONArray("models");
                        if (rows != null) {
                            for (int j = 0; j < rows.length(); j++) {
                                all.put(new JSONObject(rows.getJSONObject(j).toString())
                                        .put("provider", group.getString("id")));
                            }
                        }
                    }
                }
                JSONArray access = client.rpc("permissionPresets/catalog", new JSONObject()).optJSONArray("options");
                handler.post(() -> {
                    if (closed) return;
                    models = all;
                    permissions = access == null ? new JSONArray() : access;
                    JSONObject selection = state.projections.optJSONObject("modelSelection");
                    JSONObject next = selection == null ? null : selection.optJSONObject("next");
                    JSONObject fallback = catalog.optJSONObject("default");
                    selectProvider(next != null ? next.optString("provider")
                            : (fallback == null ? null : fallback.optString("provider")));
                    render();
                    refreshBalances();
                });
            } catch (Exception exception) {
                handler.post(() -> {
                    if (!closed) updateStatusLine(activity.getString(R.string.no_models), R.color.warning);
                });
            }
        });
    }

    private void selectProvider(String provider) {
        if (Objects.equals(provider, selectedProvider)) return;
        selectedProvider = provider;
        balanceRevision++;
        if (provider != null && !"deepseek-account".equals(provider)) funds.providers.remove(provider);
        showBalance();
        refreshBalances();
    }

    private void showBalance() {
        String amount = funds.available(selectedProvider);
        balanceView.setText(amount == null
                ? activity.getString(R.string.balance_unavailable)
                : activity.getString(R.string.balance, amount));
    }

    private void refreshBalances() {
        long revision = ++balanceRevision;
        String provider = selectedProvider;
        worker.execute(() -> {
            MobileBalances value = MobileBalances.load(client, provider);
            handler.post(() -> {
                if (closed || revision != balanceRevision) return;
                funds = value;
                showBalance();
                if (settingsDialog != null && settingsDialog.isShowing() && settingsSummaryView != null) {
                    settingsSummaryView.setText(settingsSummary());
                }
            });
        });
    }

    private String settingsSummary() {
        JSONObject usage = state.projections.optJSONObject("tokenUsage");
        JSONObject pressure = state.projections.optJSONObject("contextPressure");
        StringBuilder summary = new StringBuilder(funds.summary(activity));
        if (usage != null) {
            long total = 0;
            for (String key : new String[]{"uncachedInputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens"}) {
                total += usage.optLong(key);
            }
            summary.append("\n").append(activity.getString(R.string.token_usage, total));
        }
        if (pressure != null) {
            long window = pressure.optLong("contextWindow");
            summary.append("\n").append(activity.getString(
                    R.string.context_budget, Math.max(0, window - pressure.optLong("projectedTokens")), window));
        }
        return summary.toString();
    }

    private void settings() {
        LinearLayout body = new LinearLayout(activity);
        body.setOrientation(LinearLayout.VERTICAL);
        body.setPadding(UiStyles.dp(activity, 18), UiStyles.dp(activity, 8),
                UiStyles.dp(activity, 18), UiStyles.dp(activity, 8));

        settingsSummaryView = new TextView(activity);
        settingsSummaryView.setText(settingsSummary());
        settingsSummaryView.setTextSize(14);
        settingsSummaryView.setTextColor(activity.getColor(R.color.primary));
        settingsSummaryView.setPadding(0, 0, 0, UiStyles.dp(activity, 12));
        body.addView(settingsSummaryView);

        // Delivery Mode Row
        ComposerState.Delivery currentDelivery = ComposerState.Delivery.fromRaw(
                activity.getSharedPreferences("prefs", 0).getString("prompt_delivery", "queue"));
        Button deliveryBtn = new Button(activity);
        deliveryBtn.setText("运行中发送方式：" + currentDelivery.title);
        UiStyles.button(deliveryBtn);
        deliveryBtn.setOnClickListener(v -> {
            ComposerState.Delivery next = currentDelivery == ComposerState.Delivery.QUEUE
                    ? ComposerState.Delivery.STEER : ComposerState.Delivery.QUEUE;
            activity.getSharedPreferences("prefs", 0).edit().putString("prompt_delivery", next.rawValue).apply();
            if (settingsDialog != null) settingsDialog.dismiss();
            settings();
        });
        addSpacerBottom(body, deliveryBtn, 8);

        // Voice Engine Row
        SpeechCatalog.VoiceEngine currentVoice = SpeechCatalog.VoiceEngine.fromRaw(
                activity.getSharedPreferences("prefs", 0).getString("voice_engine", "auto"));
        String hostHint = speechCatalog != null && speechCatalog.canRecordOnHost()
                ? "（云端已就绪）" : "（本机可用）";
        Button voiceBtn = new Button(activity);
        voiceBtn.setText("语音识别引擎：" + currentVoice.title + " " + hostHint);
        UiStyles.button(voiceBtn);
        voiceBtn.setOnClickListener(v -> {
            SpeechCatalog.VoiceEngine[] vals = SpeechCatalog.VoiceEngine.values();
            String[] labels = new String[vals.length];
            for (int i = 0; i < vals.length; i++) labels[i] = vals[i].title;
            new AlertDialog.Builder(activity)
                    .setTitle("语音识别引擎")
                    .setItems(labels, (d, idx) -> {
                        activity.getSharedPreferences("prefs", 0).edit()
                                .putString("voice_engine", vals[idx].rawValue).apply();
                        if (settingsDialog != null) settingsDialog.dismiss();
                        settings();
                    })
                    .show();
        });
        addSpacerBottom(body, voiceBtn, 8);

        // Read-Aloud Voice Picker & Audition
        ReadAloudCore.Status ra = readAloudPlayer.status();
        if (ra.isReady() && !ra.voices.isEmpty()) {
            LinearLayout raRow = new LinearLayout(activity);
            raRow.setOrientation(LinearLayout.HORIZONTAL);
            Button voicePick = new Button(activity);
            voicePick.setText("朗读音色：" + ReadAloudCore.Status.localizedVoiceName(ra.voice));
            UiStyles.button(voicePick);
            voicePick.setOnClickListener(v -> {
                String[] labels = new String[ra.voices.size()];
                for (int i = 0; i < ra.voices.size(); i++) {
                    labels[i] = ReadAloudCore.Status.localizedVoiceName(ra.voices.get(i));
                }
                new AlertDialog.Builder(activity)
                        .setTitle("选择朗读音色")
                        .setItems(labels, (d, idx) -> {
                            String chosen = ra.voices.get(idx);
                            readAloudPlayer.selectVoice(client, chosen, () -> {
                                if (settingsDialog != null && settingsDialog.isShowing()) {
                                    settingsDialog.dismiss();
                                    settings();
                                }
                            });
                        })
                        .show();
            });
            raRow.addView(voicePick, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

            Button audition = new Button(activity);
            audition.setText(readAloudPlayer.phaseForSample(ra.voice) == ReadAloudCore.Phase.IDLE ? "试听" : "停止");
            UiStyles.compactActionButton(audition, R.color.accent);
            audition.setOnClickListener(v -> readAloudPlayer.toggleSample(client, ra.voice));
            addMarginLeft(raRow, audition, 6);
            addSpacerBottom(body, raRow, 8);
        }

        Button pluginsBtn = new Button(activity);
        pluginsBtn.setText("管理电脑端插件（语音 / 朗读 / IM）");
        UiStyles.button(pluginsBtn);
        pluginsBtn.setOnClickListener(v -> {
            if (settingsDialog != null) settingsDialog.dismiss();
            WorkspaceDialogs.showPluginsDialog(activity, client, worker, handler, () -> {
                loadSpeechCatalogQuietly();
                readAloudPlayer.observeStatus(client);
            });
        });
        body.addView(pluginsBtn);

        ScrollView sc = new ScrollView(activity);
        sc.addView(body);
        AlertDialog.Builder builder = new AlertDialog.Builder(activity)
                .setTitle(R.string.settings)
                .setView(sc)
                .setPositiveButton(R.string.model, (d, w) -> models())
                .setNegativeButton(R.string.close, null);
        if (effectiveSubagent() == null) {
            builder.setNeutralButton(R.string.permission, (d, w) -> permissions());
        }
        settingsDialog = builder.create();
        settingsDialog.show();
        refreshBalances();
    }

    private void addSpacerBottom(LinearLayout parent, View child, int dp) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = UiStyles.dp(activity, dp);
        parent.addView(child, lp);
    }

    private void models() {
        if (models.length() == 0) {
            Toast.makeText(activity, R.string.no_models, Toast.LENGTH_LONG).show();
            loadSettings();
            return;
        }
        String[] names = new String[models.length()];
        for (int i = 0; i < names.length; i++) {
            JSONObject row = models.optJSONObject(i);
            names[i] = row.optString("name", row.optString("id"));
        }
        new AlertDialog.Builder(activity)
                .setTitle(R.string.model)
                .setItems(names, (d, index) -> {
                    JSONObject chosen = models.optJSONObject(index);
                    List<String> efforts = NewConversationComposer.parseEfforts(chosen);
                    if (efforts.size() > 1) {
                        String[] effortLabels = new String[efforts.size()];
                        for (int i = 0; i < efforts.size(); i++) effortLabels[i] = ModelDisplay.effortLabel(efforts.get(i));
                        new AlertDialog.Builder(activity)
                                .setTitle(names[index] + " · 思考强度")
                                .setItems(effortLabels, (d2, eIdx) -> applyModelSelection(chosen, efforts.get(eIdx)))
                                .show();
                    } else {
                        applyModelSelection(chosen, efforts.isEmpty() ? null : efforts.get(0));
                    }
                })
                .show();
    }

    private void applyModelSelection(JSONObject chosen, String effort) {
        try {
            String provider = chosen.getString("provider");
            String modelId = chosen.getString("id");
            String displayName = chosen.optString("name", modelId);
            SubagentCore.Context sub = effectiveSubagent();
            if (sub != null) {
                rpc("subagents/selectModelByUser",
                        SubagentCore.selectModelArgs(sub.childSessionId, provider, modelId, effort),
                        () -> {
                            selectProvider(provider);
                            refreshBalances();
                            model.setText(ModelDisplay.nameWithEffort(displayName, modelId, effort));
                        });
                return;
            }
            JSONObject fields = new JSONObject().put("provider", provider).put("model", modelId);
            if (effort != null && !effort.isEmpty()) fields.put("reasoningEffort", effort);
            rpc("session/selectModel", request(fields), () -> {
                selectProvider(provider);
                refreshBalances();
                model.setText(ModelDisplay.nameWithEffort(displayName, modelId, effort));
                try {
                    JSONObject saved = new JSONObject().put("provider", provider).put("model", modelId);
                    if (effort != null && !effort.isEmpty()) saved.put("reasoningEffort", effort);
                    activity.getSharedPreferences("models", 0).edit().putString(origin, saved.toString()).apply();
                } catch (JSONException exception) {
                    showBanner(activity.getString(R.string.no_models), true);
                }
            });
        } catch (JSONException exception) {
            showBanner(activity.getString(R.string.no_models), true);
        }
    }

    private void permissions() {
        if (effectiveSubagent() != null) return;
        if (permissions.length() == 0) {
            Toast.makeText(activity, R.string.no_permissions, Toast.LENGTH_LONG).show();
            return;
        }
        String[] names = new String[permissions.length()];
        for (int i = 0; i < names.length; i++) {
            JSONObject row = permissions.optJSONObject(i);
            names[i] = row.optString("name", row.optString("value"));
        }
        new AlertDialog.Builder(activity)
                .setTitle(R.string.permission)
                .setItems(names, (d, index) -> {
                    JSONObject chosen = permissions.optJSONObject(index);
                    new AlertDialog.Builder(activity)
                            .setTitle(names[index])
                            .setMessage(chosen.optString("description"))
                            .setNegativeButton(R.string.cancel, null)
                            .setPositiveButton(R.string.submit, (x, y) -> {
                                try {
                                    rpc("commands/execute", new JSONObject()
                                                    .put("agentId", id)
                                                    .put("line", "/permission " + chosen.getString("value"))
                                                    .put("submittedAttachments", new JSONArray()),
                                            () -> permission.setContentDescription(names[index]));
                                } catch (JSONException exception) {
                                    showBanner(activity.getString(R.string.no_permissions), true);
                                }
                            })
                            .show();
                })
                .show();
    }

    private void rpc(String method, JSONObject args, Runnable done) {
        worker.execute(() -> {
            try {
                JSONObject result = client.rpc(method, args);
                if ("commands/execute".equals(method)) {
                    JSONObject inner = result.optJSONObject("result");
                    if (inner == null || !"success".equals(inner.optString("kind"))) {
                        throw new IOException("Command rejected");
                    }
                }
                handler.post(() -> {
                    if (!closed) done.run();
                });
            } catch (Exception exception) {
                handler.post(() -> {
                    if (!closed) {
                        String msg = exception.getMessage();
                        showBanner(msg != null && !msg.isEmpty() ? msg : activity.getString(R.string.delivery_error), true);
                    }
                });
            }
        });
    }
}
