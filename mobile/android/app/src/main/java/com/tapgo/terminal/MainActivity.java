package com.tapgo.terminal;

import android.Manifest;
import android.app.AlertDialog;
import android.content.ClipboardManager;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.MediaStore;
import android.text.Editable;
import android.text.TextUtils;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.View;
import android.webkit.CookieManager;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.EditText;
import android.widget.HorizontalScrollView;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Spinner;
import android.widget.TextView;
import android.widget.Toast;
import androidx.activity.OnBackPressedCallback;
import androidx.annotation.NonNull;
import androidx.appcompat.app.AppCompatActivity;
import androidx.core.app.ActivityCompat;
import androidx.core.content.ContextCompat;
import androidx.core.content.FileProvider;
import androidx.core.view.ViewCompat;
import androidx.core.view.WindowInsetsCompat;
import androidx.webkit.WebViewCompat;
import androidx.webkit.WebViewFeature;
import com.google.zxing.integration.android.IntentIntegrator;
import com.google.zxing.integration.android.IntentResult;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.File;
import java.io.IOException;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Deque;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Native pairing/home shell and conversation host aligned with iOS 1.0.66 and DSH alpha.3. */
public final class MainActivity extends AppCompatActivity {
    private static final int REQ_WEB_FILE = 501;
    private static final int REQ_CHAT_PHOTO = 502;
    private static final int REQ_CHAT_CAMERA = 503;
    private static final int REQ_CHAT_FILE = 504;
    private static final int REQ_MIC_PERMISSION = 601;

    private enum SortMode { RECENT, PROJECT, PRIORITY }

    private static final class ChatRoute {
        final String sessionId;
        final String title;
        final SubagentCore.Context subagent;

        ChatRoute(String sessionId, String title, SubagentCore.Context subagent) {
            this.sessionId = sessionId;
            this.title = title;
            this.subagent = subagent;
        }
    }

    private ComputerStore store;
    private RemoteClient client;
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final Handler handler = new Handler(Looper.getMainLooper());
    private LinearLayout root, list;
    private TextView status, homeBalance;
    private View homeStatusDot;
    private Button runningFilterBtn, sortProjectBtn, sortRecentBtn, sortPriorityBtn;
    private MobileBalances funds = new MobileBalances();
    private EditText search;
    private JSONArray sessions = new JSONArray();
    private JSONArray workspaces = new JSONArray();
    private final List<String> pinnedSessionIds = new ArrayList<>();
    private final Set<String> collapsedProjects = new HashSet<>();
    private WebView web;
    private ValueCallback<Uri[]> fileResult;
    private Uri pendingCameraUri;
    private Runnable pendingMicCallback;
    private long generation;
    private boolean foreground, loading, filterRunningOnly;
    private SortMode sortMode = SortMode.RECENT;
    private InteractionStream interactions;
    private NativeChat chat;
    private ChatRoute activeRoute;
    private final Deque<ChatRoute> chatBackStack = new ArrayDeque<>();
    private Spinner projectPicker;

    private final Runnable refreshLoop = new Runnable() {
        @Override
        public void run() {
            if (foreground && web == null && chat == null && store != null && store.current() != null) {
                refresh();
            }
            handler.postDelayed(this, 15_000);
        }
    };

    private int dp(int value) { return UiStyles.dp(this, value); }
    private int color(int value) { return getColor(value); }

    private TextView text(String value, int size) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextSize(size);
        view.setTextColor(color(R.color.primary));
        view.setPadding(0, dp(4), 0, dp(4));
        return view;
    }

    private Button button(int title, Runnable action) {
        Button view = new Button(this);
        view.setText(title);
        UiStyles.button(view);
        view.setOnClickListener(v -> action.run());
        return view;
    }

    private LinearLayout column() {
        LinearLayout value = new LinearLayout(this);
        value.setOrientation(LinearLayout.VERTICAL);
        return value;
    }

    private void base() {
        if (chat != null) {
            chat.close();
            chat = null;
        }
        if (web != null) {
            web.stopLoading();
            web.destroy();
            web = null;
        }
        root = column();
        root.setBackgroundColor(color(R.color.background));
        int horizontalPad = getResources().getConfiguration().screenWidthDp >= 560 ? dp(28) : dp(16);
        root.setPadding(horizontalPad, 0, horizontalPad, 0);
        setContentView(root);
        ViewCompat.setOnApplyWindowInsetsListener(root, (view, insets) -> {
            androidx.core.graphics.Insets bars = insets.getInsets(
                    WindowInsetsCompat.Type.systemBars() | WindowInsetsCompat.Type.ime());
            view.setPadding(horizontalPad + bars.left, bars.top + dp(4), horizontalPad + bars.right, bars.bottom + dp(4));
            return insets;
        });
        ViewCompat.requestApplyInsets(root);
    }

    @Override
    public void onCreate(Bundle state) {
        super.onCreate(state);
        CookieManager.getInstance().setAcceptCookie(true);
        try {
            store = new ComputerStore(this);
        } catch (Exception exception) {
            storageFailure();
            return;
        }
        if (getIntent().getData() != null) {
            pair(getIntent().getData().toString());
        } else {
            showHome();
        }
        getOnBackPressedDispatcher().addCallback(this, new OnBackPressedCallback(true) {
            @Override
            public void handleOnBackPressed() {
                if (chat != null) {
                    navigateBackFromChat();
                } else if (web != null) {
                    if (web.canGoBack()) web.goBack();
                    else showHome();
                } else {
                    moveTaskToBack(true);
                }
            }
        });
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        if (intent.getData() != null) pair(intent.getData().toString());
    }

    @Override
    protected void onResume() {
        super.onResume();
        foreground = true;
        handler.removeCallbacks(refreshLoop);
        handler.post(refreshLoop);
        if (interactions != null && web == null) interactions.start();
        if (chat != null) chat.resume();
    }

    @Override
    protected void onPause() {
        foreground = false;
        if (chat != null) chat.pause();
        handler.removeCallbacks(refreshLoop);
        if (interactions != null) interactions.stop();
        CookieManager.getInstance().flush();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        handler.removeCallbacksAndMessages(null);
        if (interactions != null) interactions.stop();
        if (client != null) client.close();
        worker.shutdownNow();
        if (fileResult != null) {
            fileResult.onReceiveValue(null);
            fileResult = null;
        }
        if (web != null) web.destroy();
        if (chat != null) chat.close();
        super.onDestroy();
    }

    private void storageFailure() {
        new AlertDialog.Builder(this)
                .setMessage(R.string.storage_error)
                .setPositiveButton(R.string.close, (d, w) -> finish())
                .setCancelable(false)
                .show();
    }

    private void notice(int message) {
        Toast.makeText(this, message, Toast.LENGTH_LONG).show();
    }

    private boolean persist() {
        try {
            store.save();
            return true;
        } catch (Exception exception) {
            try {
                store = new ComputerStore(this);
            } catch (Exception recovery) {
                storageFailure();
            }
            notice(R.string.storage_error);
            return false;
        }
    }

    private void brand() {
        LinearLayout header = new LinearLayout(this);
        header.setGravity(Gravity.CENTER_VERTICAL);
        header.setPadding(0, dp(28), 0, dp(24));
        ImageView image = new ImageView(this);
        image.setImageResource(R.drawable.brand_mark);
        header.addView(image, new LinearLayout.LayoutParams(dp(48), dp(48)));
        TextView name = text(getString(R.string.app_name), 28);
        name.setTypeface(null, Typeface.BOLD);
        name.setPadding(dp(12), 0, 0, 0);
        header.addView(name);
        root.addView(header);
    }

    private void showHome() {
        chatBackStack.clear();
        activeRoute = null;
        funds = new MobileBalances();
        generation++;
        loading = false;
        sessions = new JSONArray();
        if (interactions != null) interactions.stop();
        interactions = null;
        if (client != null) client.close();
        client = store.current() == null ? null : new RemoteClient(store.current());
        base();
        if (store.current() == null) {
            showWelcome();
            return;
        }

        // --- Header Card ---
        LinearLayout headerCard = column();
        UiStyles.card(headerCard, 18);
        headerCard.setPadding(dp(14), dp(12), dp(14), dp(12));
        LinearLayout.LayoutParams hcLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        hcLp.bottomMargin = dp(10);

        LinearLayout topRow = new LinearLayout(this);
        topRow.setGravity(Gravity.CENTER_VERTICAL);
        ImageView mark = new ImageView(this);
        mark.setImageResource(R.drawable.brand_mark);
        topRow.addView(mark, new LinearLayout.LayoutParams(dp(28), dp(28)));

        TextView name = text(store.current().name(), 20);
        name.setTypeface(null, Typeface.BOLD);
        name.setPadding(dp(8), 0, dp(8), 0);
        name.setSingleLine(true);
        name.setEllipsize(TextUtils.TruncateAt.END);
        topRow.addView(name, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

        Button switchBtn = new Button(this);
        switchBtn.setText(R.string.switch_computer);
        UiStyles.compactActionButton(switchBtn, R.color.primary);
        switchBtn.setOnClickListener(v -> selectComputer());
        topRow.addView(switchBtn);

        Button settingsBtn = new Button(this);
        settingsBtn.setText(R.string.settings);
        UiStyles.compactActionButton(settingsBtn, R.color.accent);
        settingsBtn.setOnClickListener(v -> settings());
        LinearLayout.LayoutParams setLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        setLp.leftMargin = dp(6);
        topRow.addView(settingsBtn, setLp);
        headerCard.addView(topRow);

        LinearLayout metaRow = new LinearLayout(this);
        metaRow.setGravity(Gravity.CENTER_VERTICAL);
        metaRow.setPadding(0, dp(6), 0, 0);
        homeStatusDot = UiStyles.statusDot(this, R.color.warning, 8);
        LinearLayout.LayoutParams dotLp = (LinearLayout.LayoutParams) homeStatusDot.getLayoutParams();
        dotLp.rightMargin = dp(6);
        metaRow.addView(homeStatusDot);

        status = text(getString(R.string.loading), 13);
        status.setTextColor(color(R.color.secondary));
        status.setPadding(0, 0, dp(8), 0);
        metaRow.addView(status, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

        homeBalance = text("", 12);
        homeBalance.setTextColor(color(R.color.secondary));
        homeBalance.setPadding(0, 0, 0, 0);
        metaRow.addView(homeBalance);
        headerCard.addView(metaRow);

        if (store.computers.size() > 1) {
            HorizontalScrollView compScroll = new HorizontalScrollView(this);
            compScroll.setHorizontalScrollBarEnabled(false);
            LinearLayout compRow = new LinearLayout(this);
            compRow.setPadding(0, dp(8), 0, 0);
            for (ComputerStore.Computer comp : store.computers) {
                boolean active = comp.origin.equals(store.current().origin);
                Button chip = new Button(this);
                chip.setText(comp.name());
                UiStyles.pillButton(chip, active);
                chip.setOnClickListener(v -> {
                    if (!active) {
                        store.active = comp.origin;
                        if (persist()) showHome();
                    }
                });
                LinearLayout.LayoutParams cLp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                cLp.rightMargin = dp(6);
                compRow.addView(chip, cLp);
            }
            compScroll.addView(compRow);
            headerCard.addView(compScroll);
        }
        root.addView(headerCard, hcLp);

        // --- Search Box ---
        LinearLayout searchBox = new LinearLayout(this);
        searchBox.setGravity(Gravity.CENTER_VERTICAL);
        UiStyles.card(searchBox, 14);
        searchBox.setPadding(dp(12), dp(2), dp(6), dp(2));
        search = new EditText(this);
        search.setSingleLine(true);
        search.setHint(R.string.search);
        search.setHintTextColor(color(R.color.secondary));
        search.setTextColor(color(R.color.primary));
        search.setTextSize(14);
        search.setBackground(null);
        searchBox.addView(search, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

        Button clearSearch = new Button(this);
        clearSearch.setText("×");
        clearSearch.setBackground(null);
        clearSearch.setElevation(0);
        clearSearch.setStateListAnimator(null);
        clearSearch.setTextColor(color(R.color.secondary));
        clearSearch.setMinWidth(dp(36));
        clearSearch.setMinimumWidth(dp(36));
        clearSearch.setVisibility(View.GONE);
        clearSearch.setOnClickListener(v -> search.setText(""));
        searchBox.addView(clearSearch);

        search.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {
                clearSearch.setVisibility(s.length() > 0 ? View.VISIBLE : View.GONE);
                renderSessions();
            }
            @Override public void afterTextChanged(Editable value) {}
        });
        LinearLayout.LayoutParams sbLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        sbLp.bottomMargin = dp(8);
        root.addView(searchBox, sbLp);

        // --- Filter & Sort Pill Strip ---
        HorizontalScrollView filterScroll = new HorizontalScrollView(this);
        filterScroll.setHorizontalScrollBarEnabled(false);
        LinearLayout actions = new LinearLayout(this);
        actions.setGravity(Gravity.CENTER_VERTICAL);

        Button refreshBtn = new Button(this);
        refreshBtn.setText(R.string.refresh);
        UiStyles.pillButton(refreshBtn, false);
        refreshBtn.setOnClickListener(v -> refresh());
        addPill(actions, refreshBtn);

        runningFilterBtn = new Button(this);
        runningFilterBtn.setText(R.string.filter_running);
        runningFilterBtn.setOnClickListener(v -> {
            filterRunningOnly = !filterRunningOnly;
            updateFilterPills();
            renderSessions();
        });
        addPill(actions, runningFilterBtn);

        sortProjectBtn = new Button(this);
        sortProjectBtn.setText(R.string.sort_project);
        sortProjectBtn.setOnClickListener(v -> {
            sortMode = sortMode == SortMode.PROJECT ? SortMode.RECENT : SortMode.PROJECT;
            updateFilterPills();
            renderSessions();
        });
        addPill(actions, sortProjectBtn);

        sortRecentBtn = new Button(this);
        sortRecentBtn.setText(R.string.sort_recent);
        sortRecentBtn.setOnClickListener(v -> {
            sortMode = SortMode.RECENT;
            updateFilterPills();
            renderSessions();
        });
        addPill(actions, sortRecentBtn);

        sortPriorityBtn = new Button(this);
        sortPriorityBtn.setText(R.string.sort_priority);
        sortPriorityBtn.setOnClickListener(v -> {
            sortMode = SortMode.PRIORITY;
            updateFilterPills();
            renderSessions();
        });
        addPill(actions, sortPriorityBtn);

        updateFilterPills();
        filterScroll.addView(actions);
        LinearLayout.LayoutParams fsLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        fsLp.bottomMargin = dp(8);
        root.addView(filterScroll, fsLp);

        // --- Sessions List ---
        ScrollView scroll = new ScrollView(this);
        list = column();
        scroll.addView(list);
        root.addView(scroll, new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1));

        // --- Bottom Action Dock ---
        LinearLayout bottomBar = new LinearLayout(this);
        bottomBar.setGravity(Gravity.CENTER_VERTICAL);
        bottomBar.setPadding(0, dp(8), 0, dp(4));

        Button newChatBtn = new Button(this);
        newChatBtn.setText(R.string.new_chat);
        UiStyles.primaryButton(newChatBtn);
        newChatBtn.setOnClickListener(v -> newChat(null));
        bottomBar.addView(newChatBtn, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

        Button workspaceBtn = button(R.string.workspace, () -> openWorkspace(null, false));
        LinearLayout.LayoutParams wsLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        wsLp.leftMargin = dp(8);
        bottomBar.addView(workspaceBtn, wsLp);
        root.addView(bottomBar);

        interactions = new InteractionStream(this, client, worker, handler, generation);
        if (foreground) interactions.start();
        refresh();
    }

    private void addPill(LinearLayout row, Button btn) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.rightMargin = dp(6);
        row.addView(btn, lp);
    }

    private void updateFilterPills() {
        if (runningFilterBtn == null) return;
        int runningCount = 0;
        for (int i = 0; i < sessions.length(); i++) {
            JSONObject row = sessions.optJSONObject(i);
            if (row != null && row.optBoolean("running")) runningCount++;
        }
        runningFilterBtn.setText(runningCount > 0
                ? (getString(R.string.filter_running) + " " + runningCount)
                : getString(R.string.filter_running));
        UiStyles.pillButton(runningFilterBtn, filterRunningOnly);
        UiStyles.pillButton(sortProjectBtn, sortMode == SortMode.PROJECT);
        UiStyles.pillButton(sortRecentBtn, sortMode == SortMode.RECENT);
        UiStyles.pillButton(sortPriorityBtn, sortMode == SortMode.PRIORITY);
    }

    private void showWelcome() {
        brand();
        root.addView(new View(this), new LinearLayout.LayoutParams(1, 0, 1));
        TextView slogan = text(getString(R.string.slogan), 22);
        slogan.setTypeface(null, Typeface.BOLD);
        root.addView(slogan);
        TextView description = text(getString(R.string.description), 20);
        description.setTextColor(color(R.color.secondary));
        root.addView(description);
        TextView help = text(getString(R.string.connect_help), 15);
        help.setTextColor(color(R.color.secondary));
        help.setPadding(0, dp(20), 0, dp(24));
        root.addView(help);

        Button connect = new Button(this);
        connect.setText(R.string.connect_computer);
        UiStyles.primaryButton(connect);
        connect.setOnClickListener(v -> connectionDialog());
        LinearLayout.LayoutParams cLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        cLp.bottomMargin = dp(12);
        root.addView(connect, cLp);

        for (ComputerStore.Computer c : store.computers) {
            Button saved = new Button(this);
            saved.setText(c.name());
            UiStyles.button(saved);
            saved.setOnClickListener(v -> {
                store.active = c.origin;
                if (persist()) showHome();
            });
            LinearLayout.LayoutParams sLp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            sLp.bottomMargin = dp(8);
            root.addView(saved, sLp);
        }
        if (!store.computers.isEmpty()) {
            root.addView(button(R.string.manage_computers, this::manageComputers));
        }
        root.addView(new View(this), new LinearLayout.LayoutParams(1, 0, 1));
    }

    private void pair(String value) {
        try {
            store.pair(PairingLink.parse(value));
            showHome();
        } catch (IllegalArgumentException exception) {
            notice(R.string.invalid_link);
        } catch (Exception exception) {
            notice(R.string.storage_error);
            try {
                store = new ComputerStore(this);
            } catch (Exception recovery) {
                storageFailure();
            }
        }
        if (root == null && store != null) showHome();
    }

    private void connectionDialog() {
        LinearLayout form = column();
        form.setPadding(dp(20), dp(8), dp(20), dp(4));
        EditText input = new EditText(this);
        input.setHint(R.string.link_hint);
        input.setInputType(android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_VARIATION_URI);
        form.addView(input);

        Button pasteBtn = button(R.string.paste, () -> {
            ClipboardManager cb = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
            if (cb != null && cb.hasPrimaryClip() && cb.getPrimaryClip().getItemCount() > 0) {
                input.setText(cb.getPrimaryClip().getItemAt(0).coerceToText(this));
            }
        });
        LinearLayout.LayoutParams pLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        pLp.topMargin = dp(8);
        form.addView(pasteBtn, pLp);

        Button scanBtn = button(R.string.scan, () -> new IntentIntegrator(this)
                .setDesiredBarcodeFormats(Collections.singletonList("QR_CODE"))
                .setPrompt(getString(R.string.scan))
                .setBeepEnabled(false)
                .setOrientationLocked(false)
                .initiateScan());
        LinearLayout.LayoutParams sLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        sLp.topMargin = dp(8);
        form.addView(scanBtn, sLp);

        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle(R.string.connect_computer)
                .setView(form)
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton(R.string.connect, null)
                .create();
        dialog.setOnShowListener(d -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            try {
                PairingLink.parse(input.getText().toString());
                dialog.dismiss();
                pair(input.getText().toString());
            } catch (IllegalArgumentException exception) {
                input.setError(getString(R.string.invalid_link));
            }
        }));
        dialog.show();
    }

    private void selectComputer() {
        int count = store.computers.size();
        String[] names = new String[count + 2];
        for (int i = 0; i < count; i++) names[i] = store.computers.get(i).name();
        names[count] = getString(R.string.connect_computer);
        names[count + 1] = getString(R.string.manage_computers);
        new AlertDialog.Builder(this)
                .setTitle(R.string.switch_computer)
                .setItems(names, (d, index) -> {
                    if (index == count) connectionDialog();
                    else if (index == count + 1) manageComputers();
                    else {
                        store.active = store.computers.get(index).origin;
                        if (persist()) showHome();
                    }
                })
                .show();
    }

    private void manageComputers() {
        LinearLayout rows = column();
        rows.setPadding(dp(20), dp(8), dp(20), dp(8));
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle(R.string.paired_computers)
                .setNegativeButton(R.string.cancel, null)
                .setNeutralButton(R.string.connect_computer, (d, w) -> connectionDialog())
                .create();
        for (ComputerStore.Computer c : store.computers) {
            LinearLayout card = column();
            UiStyles.secondaryCard(card, 14);
            card.setPadding(dp(12), dp(10), dp(12), dp(10));
            LinearLayout.LayoutParams cLp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            cLp.bottomMargin = dp(8);

            TextView nameView = text(c.name(), 16);
            nameView.setTypeface(null, Typeface.BOLD);
            card.addView(nameView);
            TextView originView = text(c.origin + (c.fallbackUrl != null ? "\n中继备用已配置" : ""), 12);
            originView.setTextColor(color(R.color.secondary));
            card.addView(originView);

            LinearLayout actions = new LinearLayout(this);
            actions.setPadding(0, dp(6), 0, 0);
            Button edit = button(R.string.edit_computer, () -> {
                dialog.dismiss();
                editComputer(c);
            });
            edit.setContentDescription(getString(R.string.edit_computer_named, c.name()));
            actions.addView(edit);

            Button remove = button(R.string.remove, () -> {
                dialog.dismiss();
                removeComputer(c);
            });
            remove.setContentDescription(getString(R.string.remove_computer_named, c.name()));
            LinearLayout.LayoutParams rLp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            rLp.leftMargin = dp(8);
            actions.addView(remove, rLp);
            card.addView(actions);
            rows.addView(card, cLp);
        }
        ScrollView scroll = new ScrollView(this);
        scroll.addView(rows);
        dialog.setView(scroll);
        dialog.show();
    }

    private void editComputer(ComputerStore.Computer c) {
        LinearLayout form = column();
        form.setPadding(dp(20), dp(8), dp(20), dp(8));
        EditText input = new EditText(this);
        input.setHint(R.string.computer_name);
        input.setText(c.name());
        form.addView(input);
        form.addView(text(c.origin, 13));
        form.addView(text(getString(R.string.repair_connection_help), 13));
        AlertDialog rename = new AlertDialog.Builder(this)
                .setTitle(R.string.edit_computer)
                .setView(form)
                .setNegativeButton(R.string.cancel, (d, w) -> manageComputers())
                .setPositiveButton(R.string.save, null)
                .create();
        rename.setOnShowListener(x -> rename.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String value = input.getText().toString().trim();
            if (value.isEmpty() || value.length() > 80) {
                input.setError(getString(R.string.name_error));
                return;
            }
            c.customName = value;
            if (persist()) {
                rename.dismiss();
                showHome();
                manageComputers();
            }
        }));
        rename.show();
    }

    private void removeComputer(ComputerStore.Computer c) {
        new AlertDialog.Builder(this)
                .setTitle(getString(R.string.remove_computer_named, c.name()))
                .setMessage(R.string.remove_confirm)
                .setNegativeButton(R.string.cancel, (d, w) -> manageComputers())
                .setPositiveButton(R.string.remove, (d, w) -> {
                    store.computers.remove(c);
                    if (c.origin.equals(store.active)) store.active = null;
                    if (persist()) {
                        showHome();
                        if (!store.computers.isEmpty()) manageComputers();
                    }
                })
                .show();
    }

    private void settings() {
        ComputerStore.Computer c = store.current();
        if (c == null) return;
        LinearLayout body = column();
        body.setPadding(dp(20), dp(8), dp(20), dp(8));

        String routeLine = c.usingFallback()
                ? ("当前通道：HTTPS 中继 (" + c.activeOrigin() + ")")
                : ("当前通道：" + c.activeOrigin());
        TextView info = text(routeLine + "\n" + funds.summary(this), 14);
        body.addView(info);

        AlertDialog[] holder = new AlertDialog[1];

        if (c.usingFallback() && client != null) {
            Button restoreLan = button(R.string.retry, () -> worker.execute(() -> {
                boolean ok = client.probeAndRestorePreferred();
                handler.post(() -> {
                    Toast.makeText(this, ok ? "已切回局域网直连" : "局域网仍不可达，保持中继连接", Toast.LENGTH_SHORT).show();
                    if (ok && holder[0] != null) {
                        holder[0].dismiss();
                        refresh();
                    }
                });
            }));
            restoreLan.setText("尝试切回局域网直连");
            addSettingsRow(body, restoreLan);
        }

        if (client != null) {
            Button plugins = button(R.string.plugins, () -> {
                if (holder[0] != null) holder[0].dismiss();
                WorkspaceDialogs.showPluginsDialog(this, client, worker, handler, null);
            });
            plugins.setText("插件管理（云端语音 / 朗读 / IM 机器人）");
            addSettingsRow(body, plugins);
        }

        ComposerState.Delivery delivery = ComposerState.Delivery.fromRaw(
                getSharedPreferences("prefs", 0).getString("prompt_delivery", "queue"));
        Button deliveryBtn = new Button(this);
        deliveryBtn.setText("运行中发送方式：" + delivery.title);
        UiStyles.button(deliveryBtn);
        deliveryBtn.setOnClickListener(v -> {
            ComposerState.Delivery next = delivery == ComposerState.Delivery.QUEUE
                    ? ComposerState.Delivery.STEER : ComposerState.Delivery.QUEUE;
            getSharedPreferences("prefs", 0).edit().putString("prompt_delivery", next.rawValue).apply();
            if (holder[0] != null) holder[0].dismiss();
            settings();
        });
        addSettingsRow(body, deliveryBtn);

        SpeechCatalog.VoiceEngine voiceEngine = SpeechCatalog.VoiceEngine.fromRaw(
                getSharedPreferences("prefs", 0).getString("voice_engine", "auto"));
        Button voiceBtn = new Button(this);
        voiceBtn.setText("语音识别引擎：" + voiceEngine.title);
        UiStyles.button(voiceBtn);
        voiceBtn.setOnClickListener(v -> {
            SpeechCatalog.VoiceEngine[] vals = SpeechCatalog.VoiceEngine.values();
            String[] labels = new String[vals.length];
            for (int i = 0; i < vals.length; i++) labels[i] = vals[i].title;
            new AlertDialog.Builder(this)
                    .setTitle("语音识别引擎")
                    .setItems(labels, (d, idx) -> {
                        getSharedPreferences("prefs", 0).edit()
                                .putString("voice_engine", vals[idx].rawValue).apply();
                        if (holder[0] != null) holder[0].dismiss();
                        settings();
                    })
                    .show();
        });
        addSettingsRow(body, voiceBtn);

        boolean showCtx = getSharedPreferences("prefs", 0).getBoolean("show_context_usage", true);
        Button ctxBtn = new Button(this);
        ctxBtn.setText("显示剩余上下文：" + (showCtx ? "已开启" : "已关闭"));
        UiStyles.button(ctxBtn);
        ctxBtn.setOnClickListener(v -> {
            getSharedPreferences("prefs", 0).edit().putBoolean("show_context_usage", !showCtx).apply();
            if (holder[0] != null) holder[0].dismiss();
            settings();
        });
        addSettingsRow(body, ctxBtn);

        TextView version = text("点点够终端 v" + BuildConfig.VERSION_NAME, 12);
        version.setTextColor(color(R.color.secondary));
        version.setPadding(0, dp(10), 0, 0);
        body.addView(version);

        ScrollView scroll = new ScrollView(this);
        scroll.addView(body);
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle(c.name())
                .setView(scroll)
                .setPositiveButton(R.string.manage_computers, (d, w) -> manageComputers())
                .setNeutralButton(R.string.connect_computer, (d, w) -> connectionDialog())
                .setNegativeButton(R.string.cancel, null)
                .create();
        holder[0] = dialog;
        dialog.show();
    }

    private void addSettingsRow(LinearLayout parent, View child) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(8);
        parent.addView(child, lp);
    }

    private void refresh() {
        if (client == null || loading || web != null || chat != null) return;
        loading = true;
        long current = generation;
        RemoteClient remote = client;
        String connectionOrigin = store.current().origin;
        worker.execute(() -> {
            try {
                if (remote.computer.usingFallback()) {
                    remote.probeAndRestorePreferred();
                }
                JSONArray rows = remote.rpc("session/list", new JSONObject().put("_request", new JSONObject()))
                        .getJSONArray("items");
                JSONObject baseline = remote.baseline();
                JSONArray projects = baseline.optJSONArray("items");
                JSONArray pinnedRaw = baseline.optJSONArray("pinnedSessionIds");
                List<String> pinnedList = new ArrayList<>();
                if (pinnedRaw != null) {
                    for (int i = 0; i < pinnedRaw.length(); i++) {
                        String pid = pinnedRaw.optString(i, "");
                        if (!pid.isEmpty()) pinnedList.add(pid);
                    }
                }
                handler.post(() -> {
                    if (current != generation) return;
                    loading = false;
                    workspaces = projects == null ? new JSONArray() : projects;
                    sessions = rows;
                    pinnedSessionIds.clear();
                    pinnedSessionIds.addAll(pinnedList);
                    if (homeStatusDot != null) homeStatusDot.setBackground(UiStyles.rounded(this, R.color.success, 0, 10));
                    status.setText(remote.computer.usingFallback() ? R.string.connected_relay : R.string.connected);
                    updateFilterPills();
                    renderSessions();
                });

                JSONObject fallback = remote.fetchModelCatalog().optJSONObject("default");
                String provider = fallback == null ? null : fallback.optString("provider");
                String remembered = getSharedPreferences("models", 0).getString(connectionOrigin, null);
                if (remembered != null) provider = new JSONObject(remembered).optString("provider");
                MobileBalances value = MobileBalances.load(remote, provider);
                String selected = provider;
                handler.post(() -> {
                    if (current == generation && chat == null && web == null) {
                        funds = value;
                        String amount = value.available(selected);
                        homeBalance.setText(amount == null
                                ? getString(R.string.balance_unavailable)
                                : getString(R.string.balance, amount));
                    }
                });
            } catch (Exception exception) {
                handler.post(() -> {
                    if (current != generation) return;
                    loading = false;
                    if (homeStatusDot != null) {
                        homeStatusDot.setBackground(UiStyles.rounded(this, R.color.danger, 0, 10));
                    }
                    status.setText(exception instanceof RemoteClient.Expired ? R.string.expired : R.string.unavailable);
                });
            }
        });
    }

    private void renderSessions() {
        if (list == null || search == null || web != null) return;
        list.removeAllViews();
        String query = search.getText().toString().trim().toLowerCase(Locale.ROOT);
        List<JSONObject> rows = new ArrayList<>();
        for (int i = 0; i < sessions.length(); i++) {
            JSONObject row = sessions.optJSONObject(i);
            if (row == null || row.optString("cwd", "").isEmpty()) continue;
            if (filterRunningOnly && !row.optBoolean("running")) continue;
            if (!query.isEmpty() && !(title(row) + " " + row.optString("cwd")).toLowerCase(Locale.ROOT).contains(query)) {
                continue;
            }
            rows.add(row);
        }

        long nowMs = System.currentTimeMillis();
        Set<String> pinnedSet = new HashSet<>(pinnedSessionIds);

        // Pinned section (when not searching and there are pinned items)
        if (!pinnedSessionIds.isEmpty()) {
            List<JSONObject> pinnedRows = new ArrayList<>();
            Map<String, JSONObject> byId = new LinkedHashMap<>();
            for (JSONObject r : rows) byId.put(r.optString("sessionId"), r);
            for (String pid : pinnedSessionIds) {
                JSONObject hit = byId.get(pid);
                if (hit != null) pinnedRows.add(hit);
            }
            if (!pinnedRows.isEmpty()) {
                TextView pinHeader = text("📌 置顶对话（" + pinnedRows.size() + "）", 13);
                pinHeader.setTypeface(null, Typeface.BOLD);
                pinHeader.setTextColor(color(R.color.secondary));
                list.addView(pinHeader);
                for (JSONObject row : pinnedRows) {
                    list.addView(buildSessionCard(row, nowMs, true));
                }
            }
        }

        List<JSONObject> remaining = new ArrayList<>();
        for (JSONObject row : rows) {
            if (!pinnedSet.contains(row.optString("sessionId"))) remaining.add(row);
        }

        if (sortMode == SortMode.PROJECT) {
            Map<String, List<JSONObject>> groups = new LinkedHashMap<>();
            remaining.sort((a, b) -> Double.compare(b.optDouble("updatedAt"), a.optDouble("updatedAt")));
            for (JSONObject row : remaining) {
                String cwd = row.optString("cwd");
                groups.computeIfAbsent(cwd, k -> new ArrayList<>()).add(row);
            }
            for (Map.Entry<String, List<JSONObject>> entry : groups.entrySet()) {
                String cwd = entry.getKey();
                List<JSONObject> groupRows = entry.getValue();
                boolean collapsed = collapsedProjects.contains(cwd);

                LinearLayout header = new LinearLayout(this);
                header.setGravity(Gravity.CENTER_VERTICAL);
                header.setPadding(dp(4), dp(8), dp(4), dp(4));

                TextView label = new TextView(this);
                label.setText((collapsed ? "▸ " : "▾ ") + projectTitle(cwd) + "（" + groupRows.size() + "）");
                label.setTextSize(13);
                label.setTypeface(null, Typeface.BOLD);
                label.setTextColor(color(R.color.secondary));
                label.setSingleLine(true);
                label.setEllipsize(TextUtils.TruncateAt.MIDDLE);
                label.setOnClickListener(v -> {
                    if (!collapsedProjects.add(cwd)) collapsedProjects.remove(cwd);
                    renderSessions();
                });
                header.addView(label, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

                Button quickNew = new Button(this);
                quickNew.setText("+ 新建");
                UiStyles.compactActionButton(quickNew, R.color.accent);
                quickNew.setOnClickListener(v -> newChat(cwd));
                header.addView(quickNew);
                list.addView(header);

                if (!collapsed) {
                    for (JSONObject row : groupRows) {
                        list.addView(buildSessionCard(row, nowMs, false));
                    }
                }
            }
        } else {
            if (sortMode == SortMode.PRIORITY) {
                remaining.sort((a, b) -> {
                    boolean ra = a.optBoolean("running");
                    boolean rb = b.optBoolean("running");
                    if (ra != rb) return ra ? -1 : 1;
                    return Double.compare(b.optDouble("updatedAt"), a.optDouble("updatedAt"));
                });
            } else {
                remaining.sort((a, b) -> Double.compare(b.optDouble("updatedAt"), a.optDouble("updatedAt")));
            }
            for (JSONObject row : remaining) {
                list.addView(buildSessionCard(row, nowMs, false));
            }
        }

        if (rows.isEmpty()) {
            TextView empty = text(getString(R.string.empty), 15);
            empty.setTextColor(color(R.color.secondary));
            empty.setPadding(dp(4), dp(20), dp(4), dp(20));
            list.addView(empty);
        }
    }

    private String projectTitle(String cwd) {
        if (cwd == null || cwd.isEmpty()) return getString(R.string.other_project);
        for (int i = 0; i < workspaces.length(); i++) {
            JSONObject ws = workspaces.optJSONObject(i);
            if (ws != null && cwd.equals(ws.optString("path"))) {
                String t = ws.optString("title", "");
                if (!t.isEmpty()) return t;
            }
        }
        int slash = cwd.lastIndexOf('/');
        return slash >= 0 && slash < cwd.length() - 1 ? cwd.substring(slash + 1) : cwd;
    }

    private View buildSessionCard(JSONObject row, long nowMs, boolean pinned) {
        String sessionId = row.optString("sessionId");
        String sessionTitle = title(row);
        String cwd = row.optString("cwd");
        boolean isRunning = row.optBoolean("running");
        double updatedAt = row.optDouble("updatedAt", 0);

        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.HORIZONTAL);
        card.setGravity(Gravity.CENTER_VERTICAL);
        UiStyles.card(card, 14);
        card.setPadding(dp(12), dp(8), dp(12), dp(8));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(8);
        card.setLayoutParams(lp);

        if (isRunning) {
            View dot = UiStyles.statusDot(this, R.color.accent, 8);
            LinearLayout.LayoutParams dLp = (LinearLayout.LayoutParams) dot.getLayoutParams();
            dLp.rightMargin = dp(8);
            card.addView(dot);
        }

        Button item = new Button(this);
        item.setAllCaps(false);
        item.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        item.setBackground(null);
        item.setElevation(0);
        item.setStateListAnimator(null);
        item.setTextColor(color(R.color.primary));
        item.setTextSize(14);
        item.setPadding(0, dp(4), dp(6), dp(4));
        item.setText(getString(R.string.session_row, sessionTitle, isRunning ? getString(R.string.running_tag) : "", cwd));
        item.setOnClickListener(v -> openChat(sessionId, sessionTitle, null, false));
        item.setOnLongClickListener(v -> {
            showSessionContextMenu(row, pinned);
            return true;
        });
        card.addView(item, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

        String rel = MultipartParser.relativeTime(updatedAt, nowMs);
        if (!rel.isEmpty()) {
            TextView ts = new TextView(this);
            ts.setText(rel);
            ts.setTextSize(11);
            ts.setTextColor(color(R.color.secondary));
            ts.setSingleLine(true);
            card.addView(ts);
        }

        card.setOnClickListener(v -> openChat(sessionId, sessionTitle, null, false));
        card.setOnLongClickListener(v -> {
            showSessionContextMenu(row, pinned);
            return true;
        });
        return card;
    }

    private void showSessionContextMenu(JSONObject row, boolean pinned) {
        String sessionId = row.optString("sessionId");
        String currentTitle = title(row);
        boolean isRunning = row.optBoolean("running");
        String[] options = {
                "重命名对话",
                pinned ? "取消置顶" : "置顶对话",
                "复制会话 ID",
                "归档对话"
        };
        new AlertDialog.Builder(this)
                .setTitle(currentTitle)
                .setItems(options, (d, which) -> {
                    switch (which) {
                        case 0: promptHomeRename(sessionId, currentTitle); break;
                        case 1: togglePinSession(sessionId, !pinned); break;
                        case 2: WorkspaceDialogs.copyText(this, sessionId); break;
                        case 3: confirmArchiveSession(sessionId, currentTitle, isRunning); break;
                        default: break;
                    }
                })
                .show();
    }

    private void promptHomeRename(String sessionId, String currentTitle) {
        EditText input = new EditText(this);
        input.setSingleLine(true);
        input.setText(currentTitle);
        new AlertDialog.Builder(this)
                .setTitle("重命名对话")
                .setView(input)
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton(R.string.save, (d, w) -> {
                    String next = input.getText().toString().trim();
                    if (next.isEmpty() || next.length() > 120) {
                        Toast.makeText(this, "对话名称需为 1–120 个字符", Toast.LENGTH_SHORT).show();
                        return;
                    }
                    RemoteClient remote = client;
                    if (remote == null) return;
                    worker.execute(() -> {
                        try {
                            remote.rpc("session/rename", new JSONObject().put("request",
                                    new JSONObject().put("sessionId", sessionId).put("title", next)));
                            handler.post(this::refresh);
                        } catch (Exception failure) {
                            handler.post(() -> Toast.makeText(this, "重命名失败", Toast.LENGTH_SHORT).show());
                        }
                    });
                })
                .show();
    }

    private void togglePinSession(String sessionId, boolean pin) {
        RemoteClient remote = client;
        if (remote == null) return;
        worker.execute(() -> {
            try {
                remote.rpc(pin ? "workspace/pinSession" : "workspace/unpinSession",
                        new JSONObject().put("request", new JSONObject().put("sessionId", sessionId)));
                handler.post(this::refresh);
            } catch (Exception failure) {
                handler.post(() -> Toast.makeText(this, pin ? "置顶失败" : "取消置顶失败", Toast.LENGTH_SHORT).show());
            }
        });
    }

    private void confirmArchiveSession(String sessionId, String currentTitle, boolean isRunning) {
        new AlertDialog.Builder(this)
                .setTitle("归档对话")
                .setMessage(isRunning
                        ? "「" + currentTitle + "」仍在运行中，归档将同时停止当前任务。确定继续吗？"
                        : "确定将「" + currentTitle + "」移至归档吗？")
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton("归档", (d, w) -> {
                    RemoteClient remote = client;
                    if (remote == null) return;
                    worker.execute(() -> {
                        try {
                            JSONObject req = new JSONObject().put("sessionId", sessionId);
                            if (isRunning) req.put("stopActivity", true);
                            remote.rpc("workspace/archiveSession", new JSONObject().put("request", req));
                            handler.post(this::refresh);
                        } catch (Exception failure) {
                            handler.post(() -> Toast.makeText(this, "归档失败", Toast.LENGTH_SHORT).show());
                        }
                    });
                })
                .show();
    }

    private String title(JSONObject row) {
        JSONObject p = row.optJSONObject("projections");
        JSONObject values = p == null ? null : p.optJSONObject("values");
        return values == null ? getString(R.string.untitled) : values.optString("title", getString(R.string.untitled));
    }

    private void newChat(String preferredCwd) {
        LinearLayout form = column();
        form.setPadding(dp(12), dp(8), dp(12), dp(4));
        Spinner projects = new Spinner(this);
        projectPicker = projects;
        List<String> names = new ArrayList<>();
        names.add(getString(R.string.other_project));
        int selectedIndex = 0;
        for (int i = 0; i < workspaces.length(); i++) {
            JSONObject ws = workspaces.optJSONObject(i);
            names.add(ws.optString("title"));
            if (preferredCwd != null && preferredCwd.equals(ws.optString("path"))) {
                selectedIndex = i + 1;
            }
        }
        projects.setAdapter(new ArrayAdapter<>(this, android.R.layout.simple_spinner_dropdown_item, names));
        projects.setSelection(selectedIndex);
        form.addView(projects);

        Button browse = button(R.string.add_project, () -> browseDirectory(null));
        LinearLayout.LayoutParams bLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        bLp.topMargin = dp(6);
        bLp.bottomMargin = dp(8);
        form.addView(browse, bLp);

        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle(R.string.new_chat)
                .setView(form)
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton(R.string.send, null)
                .create();
        long previewGeneration = generation;
        String origin = store.current().origin;
        NewConversationComposer preview = new NewConversationComposer(
                this, client, worker, handler, origin,
                () -> previewGeneration == generation && dialog.isShowing(),
                () -> browseDirectory(null),
                () -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).performClick());
        form.addView(preview.view);
        EditText input = preview.view.input;

        dialog.setOnShowListener(d -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(false);
            preview.submitting(true);
            RemoteClient remote = client;
            long current = generation;
            String connectionOrigin = store.current().origin;
            String message = input.getText().toString();
            String remembered = getSharedPreferences("models", 0).getString(connectionOrigin, null);
            String permissionValue = preview.permission();
            JSONObject project = projects.getSelectedItemPosition() == 0
                    ? null : workspaces.optJSONObject(projects.getSelectedItemPosition() - 1);
            worker.execute(() -> {
                try {
                    JSONObject req = new JSONObject();
                    if (project != null) req.put("workspaceId", project.getString("workspaceId"));
                    String id = remote.rpc("session/create", new JSONObject().put("request", req))
                            .getString("sessionId");
                    if (remembered != null) {
                        JSONObject choice = new JSONObject(remembered);
                        remote.rpc("session/selectModel", new JSONObject().put("request", choice.put("sessionId", id)));
                    }
                    if (permissionValue != null) {
                        JSONObject applied = remote.rpc("commands/execute", new JSONObject()
                                .put("agentId", id)
                                .put("line", "/permission " + permissionValue)
                                .put("submittedAttachments", new JSONArray()));
                        if (applied.optJSONObject("result") == null
                                || !"success".equals(applied.optJSONObject("result").optString("kind"))) {
                            throw new IOException("Permission selection rejected");
                        }
                    }
                    handler.post(() -> {
                        if (current != generation) return;
                        dialog.dismiss();
                        openChat(id, getString(R.string.new_chat), null, false);
                        chat.prefill(message);
                    });
                } catch (Exception exception) {
                    handler.post(() -> {
                        if (current != generation) return;
                        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(true);
                        preview.submitting(false);
                        notice(R.string.unavailable);
                    });
                }
            });
        }));
        dialog.setOnDismissListener(d -> {
            if (projectPicker == projects) projectPicker = null;
        });
        dialog.show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setVisibility(View.GONE);
        preview.load();
    }

    private void browseDirectory(String path) {
        RemoteClient remote = client;
        long current = generation;
        worker.execute(() -> {
            try {
                JSONObject args = new JSONObject();
                if (path != null) args.put("path", path);
                JSONObject listing = remote.rpc("directoryPicker/list", args);
                handler.post(() -> {
                    if (current != generation) return;
                    List<String> names = new ArrayList<>(), paths = new ArrayList<>();
                    names.add(getString(R.string.select_directory));
                    paths.add(listing.optString("path"));
                    JSONArray crumbs = listing.optJSONArray("crumbs");
                    if (crumbs != null && crumbs.length() > 1) {
                        names.add(getString(R.string.parent_directory));
                        paths.add(crumbs.optJSONObject(crumbs.length() - 2).optString("path"));
                    }
                    JSONArray entries = listing.optJSONArray("entries");
                    if (entries != null) {
                        for (int i = 0; i < entries.length(); i++) {
                            JSONObject entry = entries.optJSONObject(i);
                            if (entry == null || entry.optBoolean("hidden")) continue;
                            names.add(entry.optString("name"));
                            paths.add(entry.optString("path"));
                        }
                    }
                    new AlertDialog.Builder(this)
                            .setTitle(listing.optString("path"))
                            .setItems(names.toArray(new String[0]), (d, index) -> {
                                if (index == 0) registerProject(paths.get(0));
                                else browseDirectory(paths.get(index));
                            })
                            .setNeutralButton(R.string.create_directory, (d, w) -> createDirectory(listing.optString("path")))
                            .setNegativeButton(R.string.cancel, null)
                            .show();
                });
            } catch (Exception exception) {
                handler.post(() -> {
                    if (current == generation) notice(R.string.unavailable);
                });
            }
        });
    }

    private void createDirectory(String parent) {
        EditText input = new EditText(this);
        input.setSingleLine(true);
        input.setHint(R.string.directory_name);
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle(R.string.create_directory)
                .setView(input)
                .setNegativeButton(R.string.cancel, null)
                .setPositiveButton(R.string.create_directory, null)
                .create();
        dialog.setOnShowListener(d -> dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String name = input.getText().toString().trim();
            if (name.isEmpty() || name.equals(".") || name.equals("..") || name.contains("/") || name.contains("\\")) {
                input.setError(getString(R.string.invalid_directory));
                return;
            }
            RemoteClient remote = client;
            long current = generation;
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(false);
            worker.execute(() -> {
                try {
                    Object value = remote.rpcValue("directoryPicker/createDirectory",
                            new JSONObject().put("path", parent).put("name", name));
                    if (!(value instanceof String)) throw new IOException("Expected directory path");
                    handler.post(() -> {
                        if (current == generation) {
                            dialog.dismiss();
                            browseDirectory((String) value);
                        }
                    });
                } catch (Exception exception) {
                    handler.post(() -> {
                        if (current == generation) {
                            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(true);
                            input.setError(getString(R.string.unavailable));
                        }
                    });
                }
            });
        }));
        dialog.show();
    }

    private void registerProject(String path) {
        RemoteClient remote = client;
        long current = generation;
        worker.execute(() -> {
            try {
                JSONObject project = remote.rpc("workspace/create",
                        new JSONObject().put("request", new JSONObject().put("path", path))).getJSONObject("workspace");
                handler.post(() -> {
                    if (current != generation) return;
                    workspaces.put(project);
                    if (projectPicker != null) {
                        List<String> names = new ArrayList<>();
                        names.add(getString(R.string.other_project));
                        for (int i = 0; i < workspaces.length(); i++) {
                            names.add(workspaces.optJSONObject(i).optString("title"));
                        }
                        projectPicker.setAdapter(new ArrayAdapter<>(this, android.R.layout.simple_spinner_dropdown_item, names));
                        projectPicker.setSelection(workspaces.length());
                    }
                    notice(R.string.project_added);
                });
            } catch (Exception exception) {
                handler.post(() -> notice(R.string.unavailable));
            }
        });
    }

    private void openChat(String id, String title, SubagentCore.Context subagent, boolean pushPrevious) {
        if (pushPrevious && activeRoute != null) {
            chatBackStack.push(activeRoute);
        }
        activeRoute = new ChatRoute(id, title, subagent);
        if (interactions != null) interactions.stop();
        long current = ++generation;
        loading = false;
        base();
        chat = new NativeChat(
                this, root, client, worker, handler, id, title, store.current().origin, subagent,
                this::navigateBackFromChat,
                () -> openWorkspace(id, false),
                subCtx -> openChat(subCtx.childSessionId, subCtx.displayName, subCtx, true),
                (forkedId, forkedTitle) -> openChat(forkedId, forkedTitle, null, true));
        interactions = new InteractionStream(this, client, worker, handler, current);
        if (foreground) interactions.start();
    }

    private void navigateBackFromChat() {
        if (!chatBackStack.isEmpty()) {
            ChatRoute previous = chatBackStack.pop();
            openChat(previous.sessionId, previous.title, previous.subagent, false);
        } else {
            showHome();
        }
    }

    void ensureMicPermission(Runnable onGranted) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            onGranted.run();
            return;
        }
        pendingMicCallback = onGranted;
        ActivityCompat.requestPermissions(this, new String[]{Manifest.permission.RECORD_AUDIO}, REQ_MIC_PERMISSION);
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, @NonNull String[] permissions, @NonNull int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_MIC_PERMISSION) {
            Runnable cb = pendingMicCallback;
            pendingMicCallback = null;
            if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                if (cb != null) cb.run();
            } else {
                Toast.makeText(this, "需要允许麦克风权限才能使用语音输入", Toast.LENGTH_LONG).show();
            }
        }
    }

    void captureChatPhoto() {
        try {
            File dir = new File(getCacheDir(), "camera");
            if (!dir.exists() && !dir.mkdirs()) {
                notice(R.string.file_unavailable);
                return;
            }
            File photoFile = new File(dir, "capture-" + System.currentTimeMillis() + ".jpg");
            pendingCameraUri = FileProvider.getUriForFile(this, getPackageName() + ".fileprovider", photoFile);
            Intent intent = new Intent(MediaStore.ACTION_IMAGE_CAPTURE);
            intent.putExtra(MediaStore.EXTRA_OUTPUT, pendingCameraUri);
            intent.addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION | Intent.FLAG_GRANT_READ_URI_PERMISSION);
            startActivityForResult(intent, REQ_CHAT_CAMERA);
        } catch (Exception exception) {
            pendingCameraUri = null;
            notice(R.string.file_unavailable);
        }
    }

    void pickChatPhoto() {
        try {
            Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("image/*")
                    .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
            startActivityForResult(intent, REQ_CHAT_PHOTO);
        } catch (android.content.ActivityNotFoundException exception) {
            notice(R.string.file_unavailable);
        }
    }

    void pickChatFile() {
        try {
            Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("*/*")
                    .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
            startActivityForResult(intent, REQ_CHAT_FILE);
        } catch (android.content.ActivityNotFoundException exception) {
            notice(R.string.file_unavailable);
        }
    }

    private void openWorkspace(String sessionId, boolean newChat) {
        ComputerStore.Computer c = store.current();
        if (c == null) return;
        long current = ++generation;
        loading = false;
        if (interactions != null) interactions.stop();
        RemoteClient remote = client;
        worker.execute(() -> {
            try {
                remote.authenticate();
                handler.post(() -> {
                    if (current != generation) return;
                    showWorkspace(c, sessionId, newChat);
                });
            } catch (Exception exception) {
                handler.post(() -> {
                    if (current != generation) return;
                    notice(exception instanceof RemoteClient.Expired ? R.string.expired : R.string.unavailable);
                    showHome();
                });
            }
        });
    }

    @SuppressWarnings("SetJavaScriptEnabled")
    private void showWorkspace(ComputerStore.Computer c, String sessionId, boolean newChat) {
        base();
        String activeOrigin = c.activeOrigin();
        root.addView(button(R.string.back, this::showHome));
        web = new WebView(this);
        WebSettings settings = web.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setDomStorageEnabled(true);
        settings.setAllowFileAccess(false);
        settings.setAllowContentAccess(false);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        settings.setMediaPlaybackRequiresUserGesture(true);
        CookieManager.getInstance().setAcceptThirdPartyCookies(web, false);
        WebView.setWebContentsDebuggingEnabled(BuildConfig.DEBUG);
        String script = sessionId == null
                ? (newChat ? "localStorage.removeItem('dsh.sessions.current');" : "")
                : "localStorage.setItem('dsh.sessions.current',"
                + JSONObject.quote("{\"sessionId\":" + JSONObject.quote(sessionId) + "}") + ");";
        boolean early = WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT);
        if (WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT) && !script.isEmpty()) {
            WebViewCompat.addDocumentStartJavaScript(web, script, Collections.singleton(activeOrigin));
        }
        web.setWebViewClient(new WebViewClient() {
            boolean selected = early || script.isEmpty();

            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                if (PairingLink.sameOrigin(activeOrigin, request.getUrl().toString())) return false;
                notice(R.string.origin_blocked);
                return true;
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                if (!selected && PairingLink.sameOrigin(activeOrigin, url)) {
                    selected = true;
                    view.evaluateJavascript(script, result -> view.reload());
                }
                CookieManager.getInstance().flush();
            }

            @Override
            public void onReceivedHttpError(WebView view, WebResourceRequest request, WebResourceResponse response) {
                if (request.isForMainFrame() && response.getStatusCode() == 401) {
                    notice(R.string.expired);
                    showHome();
                }
            }

            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                if (request.isForMainFrame()) {
                    new AlertDialog.Builder(MainActivity.this)
                            .setMessage(R.string.unavailable)
                            .setPositiveButton(R.string.retry, (d, w) -> view.reload())
                            .setNegativeButton(R.string.back, (d, w) -> showHome())
                            .show();
                }
            }
        });
        web.setWebChromeClient(new WebChromeClient() {
            @Override
            public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> callback, FileChooserParams params) {
                if (fileResult != null) fileResult.onReceiveValue(null);
                fileResult = callback;
                Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                        .addCategory(Intent.CATEGORY_OPENABLE)
                        .setType("*/*")
                        .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, params.getMode() == FileChooserParams.MODE_OPEN_MULTIPLE);
                try {
                    startActivityForResult(intent, REQ_WEB_FILE);
                } catch (android.content.ActivityNotFoundException exception) {
                    callback.onReceiveValue(null);
                    fileResult = null;
                    notice(R.string.file_unavailable);
                }
                return true;
            }
        });
        root.addView(web, new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1));
        web.loadUrl(activeOrigin + "/");
    }

    @Override
    protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request == REQ_CHAT_PHOTO) {
            if (result == RESULT_OK && data != null && chat != null) {
                if (data.getClipData() != null) {
                    for (int i = 0; i < data.getClipData().getItemCount(); i++) {
                        Uri uri = data.getClipData().getItemAt(i).getUri();
                        if (uri != null && "content".equals(uri.getScheme())) chat.photo(uri);
                    }
                } else if (data.getData() != null && "content".equals(data.getData().getScheme())) {
                    chat.photo(data.getData());
                }
            }
            return;
        }
        if (request == REQ_CHAT_CAMERA) {
            Uri uri = pendingCameraUri;
            pendingCameraUri = null;
            if (result == RESULT_OK && uri != null && chat != null) {
                chat.photo(uri);
            }
            return;
        }
        if (request == REQ_CHAT_FILE) {
            if (result == RESULT_OK && data != null && chat != null) {
                if (data.getClipData() != null) {
                    for (int i = 0; i < data.getClipData().getItemCount(); i++) {
                        Uri uri = data.getClipData().getItemAt(i).getUri();
                        if (uri != null && "content".equals(uri.getScheme())) chat.file(uri);
                    }
                } else if (data.getData() != null && "content".equals(data.getData().getScheme())) {
                    chat.file(data.getData());
                }
            }
            return;
        }
        if (request == REQ_WEB_FILE) {
            if (fileResult != null) {
                List<Uri> values = new ArrayList<>();
                if (result == RESULT_OK && data != null) {
                    if (data.getClipData() != null) {
                        for (int i = 0; i < data.getClipData().getItemCount(); i++) {
                            Uri uri = data.getClipData().getItemAt(i).getUri();
                            if ("content".equals(uri.getScheme())) values.add(uri);
                        }
                    } else if (data.getData() != null && "content".equals(data.getData().getScheme())) {
                        values.add(data.getData());
                    }
                }
                fileResult.onReceiveValue(values.isEmpty() ? null : values.toArray(new Uri[0]));
                fileResult = null;
            }
            return;
        }
        IntentResult scan = IntentIntegrator.parseActivityResult(request, result, data);
        if (scan != null && scan.getContents() != null) pair(scan.getContents());
    }

    boolean acceptsInteraction(long current) {
        return current == generation && foreground && web == null && !isFinishing();
    }

    void interaction(JSONObject event, InteractionStream stream) {
        InteractionDialog.show(this, event, stream);
    }
}
