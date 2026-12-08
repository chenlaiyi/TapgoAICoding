package com.tapgo.terminal;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Handler;
import android.text.Editable;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.View;
import android.webkit.MimeTypeMap;
import android.widget.Button;
import android.widget.EditText;
import android.widget.HorizontalScrollView;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import androidx.appcompat.widget.SwitchCompat;
import androidx.core.content.FileProvider;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.File;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.function.Consumer;

/** Native dialogs for plugins/IM, subagents, workspace file browser, diffs, process details, and image viewer. */
final class WorkspaceDialogs {
    private WorkspaceDialogs() {}

    static void copyText(Context context, String text) {
        ClipboardManager cb = (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        if (cb != null) {
            cb.setPrimaryClip(ClipData.newPlainText("Tapgo", text));
            Toast.makeText(context, R.string.copied, Toast.LENGTH_SHORT).show();
        }
    }

    static void shareBytes(Activity activity, String filename, byte[] bytes, String explicitMime) {
        try {
            File dir = new File(activity.getCacheDir(), "shared");
            if (!dir.exists() && !dir.mkdirs()) {
                Toast.makeText(activity, R.string.unavailable, Toast.LENGTH_SHORT).show();
                return;
            }
            String safeName = filename == null || filename.trim().isEmpty()
                    ? "tapgo-file" : filename.replaceAll("[/\\\\:*?\"<>|]", "_");
            File target = new File(dir, safeName);
            try (FileOutputStream out = new FileOutputStream(target)) {
                out.write(bytes);
            }
            Uri uri = FileProvider.getUriForFile(activity, activity.getPackageName() + ".fileprovider", target);
            String mime = explicitMime;
            if (mime == null || mime.isEmpty()) {
                String ext = MimeTypeMap.getFileExtensionFromUrl(safeName);
                mime = ext != null && !ext.isEmpty()
                        ? MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext.toLowerCase(Locale.ROOT))
                        : null;
            }
            if (mime == null || mime.isEmpty()) mime = "application/octet-stream";
            Intent intent = new Intent(Intent.ACTION_SEND);
            intent.setType(mime);
            intent.putExtra(Intent.EXTRA_STREAM, uri);
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            activity.startActivity(Intent.createChooser(intent, "分享 " + safeName));
        } catch (Exception failure) {
            Toast.makeText(activity, "分享文件失败", Toast.LENGTH_SHORT).show();
        }
    }

    static void showImageViewer(Activity activity, Bitmap bitmap, String title, byte[] rawBytes) {
        LinearLayout container = new LinearLayout(activity);
        container.setOrientation(LinearLayout.VERTICAL);
        container.setBackgroundColor(0xFF0B0F17);
        container.setPadding(UiStyles.dp(activity, 12), UiStyles.dp(activity, 12),
                UiStyles.dp(activity, 12), UiStyles.dp(activity, 12));

        ImageView imageView = new ImageView(activity);
        imageView.setAdjustViewBounds(true);
        imageView.setScaleType(ImageView.ScaleType.FIT_CENTER);
        imageView.setImageBitmap(bitmap);
        container.addView(imageView, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, UiStyles.dp(activity, 420)));

        AlertDialog.Builder builder = new AlertDialog.Builder(activity)
                .setTitle(title == null || title.isEmpty() ? "图片预览" : title)
                .setView(container)
                .setNegativeButton(R.string.close, null);
        if (rawBytes != null && rawBytes.length > 0) {
            builder.setPositiveButton("分享图片", (d, w) -> shareBytes(
                    activity, title == null || title.isEmpty() ? "image.jpg" : title, rawBytes, "image/*"));
        }
        builder.show();
    }

    static void showPluginsDialog(Activity activity, RemoteClient client, ExecutorService worker,
                                  Handler handler, Runnable onPluginsChanged) {
        LinearLayout body = new LinearLayout(activity);
        body.setOrientation(LinearLayout.VERTICAL);
        body.setPadding(UiStyles.dp(activity, 16), UiStyles.dp(activity, 10),
                UiStyles.dp(activity, 16), UiStyles.dp(activity, 10));

        TextView loading = new TextView(activity);
        loading.setText("正在加载电脑端插件列表…");
        loading.setTextColor(activity.getColor(R.color.secondary));
        body.addView(loading);

        ScrollView scroll = new ScrollView(activity);
        scroll.addView(body);
        AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle(R.string.plugins)
                .setView(scroll)
                .setNegativeButton(R.string.close, null)
                .create();
        dialog.show();

        Runnable[] reloadRef = new Runnable[1];
        reloadRef[0] = () -> worker.execute(() -> {
            try {
                JSONArray bundles = client.listBundles();
                handler.post(() -> {
                    if (!dialog.isShowing()) return;
                    renderPluginBundles(activity, client, worker, handler, body, bundles, reloadRef[0], onPluginsChanged);
                });
            } catch (Exception failure) {
                handler.post(() -> {
                    if (!dialog.isShowing()) return;
                    body.removeAllViews();
                    TextView err = new TextView(activity);
                    err.setText("无法读取插件列表（电脑端可能版本较旧或连接中断）\n" + failure.getMessage());
                    err.setTextColor(activity.getColor(R.color.danger));
                    body.addView(err);
                });
            }
        });
        reloadRef[0].run();
    }

    private static void renderPluginBundles(Activity activity, RemoteClient client, ExecutorService worker,
                                            Handler handler, LinearLayout body, JSONArray bundles,
                                            Runnable reload, Runnable onPluginsChanged) {
        body.removeAllViews();
        Set<String> installed = new HashSet<>();
        Map<PluginCatalog.Category, List<JSONObject>> grouped = new LinkedHashMap<>();
        for (PluginCatalog.Category cat : PluginCatalog.Category.values()) {
            grouped.put(cat, new ArrayList<>());
        }
        for (int i = 0; i < bundles.length(); i++) {
            JSONObject item = bundles.optJSONObject(i);
            if (item == null) continue;
            String name = item.optString("name", "");
            if (name.isEmpty()) continue;
            installed.add(name);
            PluginCatalog.Presentation pres = PluginCatalog.presentation(name, item.optString("description", ""));
            grouped.get(pres.category).add(item);
        }

        if (PluginCatalog.shouldOfferImInstall(installed)) {
            LinearLayout card = new LinearLayout(activity);
            card.setOrientation(LinearLayout.VERTICAL);
            UiStyles.card(card, 14);
            card.setPadding(UiStyles.dp(activity, 12), UiStyles.dp(activity, 10),
                    UiStyles.dp(activity, 12), UiStyles.dp(activity, 10));
            LinearLayout.LayoutParams cardLp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            cardLp.bottomMargin = UiStyles.dp(activity, 12);

            TextView title = new TextView(activity);
            title.setText("IM 机器人接入（飞书 / QQ）");
            title.setTypeface(null, Typeface.BOLD);
            title.setTextSize(15);
            title.setTextColor(activity.getColor(R.color.primary));
            card.addView(title);

            TextView desc = new TextView(activity);
            desc.setText("一键安装 @deepseek-ai/dsh-im-bundle，在电脑端配置飞书/Lark 或 QQ 机器人后即可在群聊中协同调用点点够。");
            desc.setTextSize(12);
            desc.setTextColor(activity.getColor(R.color.secondary));
            desc.setPadding(0, UiStyles.dp(activity, 4), 0, UiStyles.dp(activity, 8));
            card.addView(desc);

            Button install = new Button(activity);
            install.setText("安装 IM 机器人插件");
            UiStyles.primaryButton(install);
            install.setOnClickListener(v -> {
                install.setEnabled(false);
                install.setText("正在安装（可能需要 1–2 分钟）…");
                worker.execute(() -> {
                    try {
                        client.installBundle(PluginCatalog.IM_BUNDLE);
                        handler.post(() -> {
                            Toast.makeText(activity, "IM 机器人插件已安装", Toast.LENGTH_LONG).show();
                            if (onPluginsChanged != null) onPluginsChanged.run();
                            reload.run();
                        });
                    } catch (Exception failure) {
                        handler.post(() -> {
                            install.setEnabled(true);
                            install.setText("安装 IM 机器人插件");
                            Toast.makeText(activity, "安装失败：" + failure.getMessage(), Toast.LENGTH_LONG).show();
                        });
                    }
                });
            });
            card.addView(install);
            body.addView(card, cardLp);
        }

        for (Map.Entry<PluginCatalog.Category, List<JSONObject>> entry : grouped.entrySet()) {
            if (entry.getValue().isEmpty()) continue;
            TextView section = new TextView(activity);
            section.setText(entry.getKey().title);
            section.setTypeface(null, Typeface.BOLD);
            section.setTextSize(13);
            section.setTextColor(activity.getColor(R.color.secondary));
            section.setPadding(0, UiStyles.dp(activity, 8), 0, UiStyles.dp(activity, 6));
            body.addView(section);

            for (JSONObject item : entry.getValue()) {
                String pkg = item.optString("name", "");
                boolean enabled = item.optBoolean("enabled", false);
                PluginCatalog.Presentation pres = PluginCatalog.presentation(pkg, item.optString("description", ""));

                LinearLayout card = new LinearLayout(activity);
                card.setOrientation(LinearLayout.VERTICAL);
                UiStyles.secondaryCard(card, 14);
                card.setPadding(UiStyles.dp(activity, 12), UiStyles.dp(activity, 10),
                        UiStyles.dp(activity, 12), UiStyles.dp(activity, 10));
                LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                lp.bottomMargin = UiStyles.dp(activity, 8);

                LinearLayout header = new LinearLayout(activity);
                header.setOrientation(LinearLayout.HORIZONTAL);
                header.setGravity(Gravity.CENTER_VERTICAL);

                TextView title = new TextView(activity);
                title.setText(pres.title);
                title.setTypeface(null, Typeface.BOLD);
                title.setTextSize(14);
                title.setTextColor(activity.getColor(R.color.primary));
                header.addView(title, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

                if (pres.experimental) {
                    TextView exp = UiStyles.badge(activity, "实验", R.color.warning_soft, R.color.warning);
                    LinearLayout.LayoutParams expLp = new LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                    expLp.rightMargin = UiStyles.dp(activity, 8);
                    header.addView(exp, expLp);
                }

                SwitchCompat toggle = new SwitchCompat(activity);
                toggle.setChecked(enabled);
                toggle.setOnCheckedChangeListener((buttonView, isChecked) -> {
                    if (!buttonView.isPressed()) return;
                    toggle.setEnabled(false);
                    worker.execute(() -> {
                        try {
                            client.setBundleEnabled(pkg, isChecked);
                            handler.post(() -> {
                                Toast.makeText(activity, pres.title + (isChecked ? "已启用" : "已停用"), Toast.LENGTH_SHORT).show();
                                if (onPluginsChanged != null) onPluginsChanged.run();
                                reload.run();
                            });
                        } catch (Exception failure) {
                            handler.post(() -> {
                                toggle.setEnabled(true);
                                toggle.setChecked(!isChecked);
                                Toast.makeText(activity, "切换失败：" + failure.getMessage(), Toast.LENGTH_LONG).show();
                            });
                        }
                    });
                });
                header.addView(toggle);
                card.addView(header);

                if (!pres.summary.isEmpty()) {
                    TextView summary = new TextView(activity);
                    summary.setText(pres.summary);
                    summary.setTextSize(12);
                    summary.setTextColor(activity.getColor(R.color.secondary));
                    summary.setPadding(0, UiStyles.dp(activity, 4), 0, 0);
                    card.addView(summary);
                }
                if (pres.configHint != null && !pres.configHint.isEmpty()) {
                    TextView hint = new TextView(activity);
                    hint.setText("配置提示：" + pres.configHint);
                    hint.setTextSize(11);
                    hint.setTextColor(activity.getColor(R.color.accent));
                    hint.setPadding(0, UiStyles.dp(activity, 6), 0, 0);
                    card.addView(hint);
                }
                body.addView(card, lp);
            }
        }
    }

    static void showSubagentsDialog(Activity activity, List<SubagentCore.Entry> entries,
                                    ChatProjection projection, Consumer<SubagentCore.Entry> onOpen) {
        LinearLayout content = new LinearLayout(activity);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(UiStyles.dp(activity, 16), UiStyles.dp(activity, 8),
                UiStyles.dp(activity, 16), UiStyles.dp(activity, 8));

        ScrollView scroll = new ScrollView(activity);
        scroll.addView(content);
        AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle("子智能体（" + entries.size() + "）")
                .setView(scroll)
                .setNegativeButton(R.string.close, null)
                .create();

        if (entries.isEmpty()) {
            TextView empty = new TextView(activity);
            empty.setText("当前对话暂无子智能体");
            empty.setTextColor(activity.getColor(R.color.secondary));
            content.addView(empty);
        } else {
            for (SubagentCore.Entry entry : entries) {
                LinearLayout card = new LinearLayout(activity);
                card.setOrientation(LinearLayout.VERTICAL);
                UiStyles.secondaryCard(card, 14);
                card.setPadding(UiStyles.dp(activity, 12), UiStyles.dp(activity, 10),
                        UiStyles.dp(activity, 12), UiStyles.dp(activity, 10));
                LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                lp.bottomMargin = UiStyles.dp(activity, 8);

                LinearLayout top = new LinearLayout(activity);
                top.setOrientation(LinearLayout.HORIZONTAL);
                top.setGravity(Gravity.CENTER_VERTICAL);

                TextView name = new TextView(activity);
                name.setText(entry.displayName());
                name.setTypeface(null, Typeface.BOLD);
                name.setTextSize(15);
                name.setTextColor(activity.getColor(R.color.primary));
                top.addView(name, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

                boolean isRunning = projection.isSubagentRunning(entry);
                boolean hasFailed = projection.hasSubagentFailed(entry);
                TextView statusBadge = UiStyles.badge(
                        activity,
                        isRunning ? "运行中" : (hasFailed ? "运行失败" : "已完成"),
                        isRunning ? R.color.accent_soft : (hasFailed ? R.color.danger_soft : R.color.success_soft),
                        isRunning ? R.color.accent : (hasFailed ? R.color.danger : R.color.success));
                top.addView(statusBadge);
                card.addView(top);

                LinearLayout subRow = new LinearLayout(activity);
                subRow.setOrientation(LinearLayout.HORIZONTAL);
                subRow.setGravity(Gravity.CENTER_VERTICAL);
                subRow.setPadding(0, UiStyles.dp(activity, 6), 0, 0);

                TextView modeBadge = UiStyles.badge(
                        activity, SubagentCore.localizedMode(entry.mode), R.color.surface, R.color.secondary);
                subRow.addView(modeBadge);

                TextView idText = new TextView(activity);
                idText.setText("  " + (entry.id.length() > 14 ? entry.id.substring(0, 14) + "…" : entry.id));
                idText.setTextSize(11);
                idText.setTextColor(activity.getColor(R.color.secondary));
                subRow.addView(idText, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

                if (!"external".equals(entry.mode)) {
                    TextView hint = new TextView(activity);
                    hint.setText("进入对话 ›");
                    hint.setTextSize(12);
                    hint.setTextColor(activity.getColor(R.color.accent));
                    subRow.addView(hint);
                }
                card.addView(subRow);

                card.setOnClickListener(v -> {
                    if ("external".equals(entry.mode)) {
                        Toast.makeText(activity, "外部执行子智能体请在电脑端查看", Toast.LENGTH_SHORT).show();
                        return;
                    }
                    dialog.dismiss();
                    onOpen.accept(entry);
                });
                card.setOnLongClickListener(v -> {
                    copyText(activity, entry.id);
                    return true;
                });
                content.addView(card, lp);
            }
        }
        dialog.show();
    }

    static void showFileBrowser(Activity activity, RemoteClient client, ExecutorService worker,
                                Handler handler, String sessionId, String initialPath) {
        LinearLayout root = new LinearLayout(activity);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(UiStyles.dp(activity, 14), UiStyles.dp(activity, 8),
                UiStyles.dp(activity, 14), UiStyles.dp(activity, 8));

        TextView pathView = new TextView(activity);
        pathView.setTextSize(12);
        pathView.setTextColor(activity.getColor(R.color.secondary));
        root.addView(pathView);

        EditText filter = new EditText(activity);
        filter.setSingleLine(true);
        filter.setHint("过滤当前目录文件名…");
        filter.setTextSize(14);
        root.addView(filter);

        LinearLayout list = new LinearLayout(activity);
        list.setOrientation(LinearLayout.VERTICAL);
        ScrollView scroll = new ScrollView(activity);
        scroll.addView(list);
        root.addView(scroll, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, UiStyles.dp(activity, 380)));

        AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle(R.string.browse_files)
                .setView(root)
                .setNegativeButton(R.string.close, null)
                .create();
        dialog.show();

        final String[] currentPath = {initialPath == null ? "" : initialPath};
        final List<JSONObject> currentEntries = new ArrayList<>();

        Runnable[] renderRef = new Runnable[1];
        Runnable[] loadRef = new Runnable[1];

        renderRef[0] = () -> {
            list.removeAllViews();
            pathView.setText(currentPath[0].isEmpty() ? "工作区根目录" : currentPath[0]);
            if (!currentPath[0].isEmpty()) {
                Button up = new Button(activity);
                up.setText("↩ " + activity.getString(R.string.parent_directory));
                up.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
                UiStyles.button(up);
                up.setOnClickListener(v -> {
                    int slash = currentPath[0].lastIndexOf('/');
                    currentPath[0] = slash < 0 ? "" : currentPath[0].substring(0, slash);
                    filter.setText("");
                    loadRef[0].run();
                });
                LinearLayout.LayoutParams upLp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                upLp.bottomMargin = UiStyles.dp(activity, 6);
                list.addView(up, upLp);
            }
            String q = filter.getText().toString().trim().toLowerCase(Locale.ROOT);
            int shown = 0;
            for (JSONObject entry : currentEntries) {
                String name = entry.optString("name", "");
                if (name.isEmpty()) continue;
                if (!q.isEmpty() && !name.toLowerCase(Locale.ROOT).contains(q)) continue;
                boolean isDir = "directory".equals(entry.optString("type"));
                long size = entry.optLong("size", -1);
                String childPath = currentPath[0].isEmpty() ? name : (currentPath[0] + "/" + name);

                Button row = new Button(activity);
                row.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
                row.setText((isDir ? "📁 " : "📄 ") + name + (!isDir && size >= 0 ? "  (" + MultipartParser.formatBytes(size) + ")" : ""));
                UiStyles.button(row);
                row.setOnClickListener(v -> {
                    if (isDir) {
                        currentPath[0] = childPath;
                        filter.setText("");
                        loadRef[0].run();
                    } else {
                        previewWorkspaceFile(activity, client, worker, handler, sessionId, childPath);
                    }
                });
                LinearLayout.LayoutParams rowLp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                rowLp.bottomMargin = UiStyles.dp(activity, 6);
                list.addView(row, rowLp);
                shown++;
            }
            if (shown == 0) {
                TextView empty = new TextView(activity);
                empty.setText(q.isEmpty() ? "该目录为空" : "没有匹配的文件");
                empty.setTextColor(activity.getColor(R.color.secondary));
                empty.setPadding(0, UiStyles.dp(activity, 12), 0, UiStyles.dp(activity, 12));
                list.addView(empty);
            }
        };

        loadRef[0] = () -> {
            list.removeAllViews();
            TextView loading = new TextView(activity);
            loading.setText("正在加载目录…");
            loading.setTextColor(activity.getColor(R.color.secondary));
            list.addView(loading);
            String target = currentPath[0];
            worker.execute(() -> {
                try {
                    JSONObject result = client.rpc("workspaceFiles/list",
                            new JSONObject().put("workspaceFileScopeId", sessionId).put("path", target));
                    JSONArray raw = result.optJSONArray("entries");
                    List<JSONObject> sorted = new ArrayList<>();
                    if (raw != null) {
                        for (int i = 0; i < raw.length(); i++) {
                            JSONObject item = raw.optJSONObject(i);
                            if (item != null) sorted.add(item);
                        }
                    }
                    Collections.sort(sorted, (a, b) -> {
                        boolean da = "directory".equals(a.optString("type"));
                        boolean db = "directory".equals(b.optString("type"));
                        if (da != db) return da ? -1 : 1;
                        return a.optString("name").compareToIgnoreCase(b.optString("name"));
                    });
                    handler.post(() -> {
                        if (!dialog.isShowing()) return;
                        currentEntries.clear();
                        currentEntries.addAll(sorted);
                        renderRef[0].run();
                    });
                } catch (Exception failure) {
                    handler.post(() -> {
                        if (!dialog.isShowing()) return;
                        list.removeAllViews();
                        TextView err = new TextView(activity);
                        err.setText("读取目录失败：" + failure.getMessage());
                        err.setTextColor(activity.getColor(R.color.danger));
                        list.addView(err);
                    });
                }
            });
        };

        filter.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) { renderRef[0].run(); }
            @Override public void afterTextChanged(Editable s) {}
        });
        loadRef[0].run();
    }

    static void previewWorkspaceFile(Activity activity, RemoteClient client, ExecutorService worker,
                                     Handler handler, String sessionId, String path) {
        AlertDialog loading = new AlertDialog.Builder(activity)
                .setTitle("正在读取文件…")
                .setMessage(path)
                .setCancelable(true)
                .create();
        loading.show();

        worker.execute(() -> {
            try {
                RemoteClient.WorkspaceFileBytes file = client.readWorkspaceFileBytes(sessionId, path);
                handler.post(() -> {
                    if (loading.isShowing()) loading.dismiss();
                    if (activity.isFinishing()) return;
                    String lower = file.name.toLowerCase(Locale.ROOT);
                    if (lower.endsWith(".png") || lower.endsWith(".jpg") || lower.endsWith(".jpeg")
                            || lower.endsWith(".webp") || lower.endsWith(".gif")) {
                        Bitmap bitmap = BitmapFactory.decodeByteArray(file.data, 0, file.data.length);
                        if (bitmap != null) {
                            showImageViewer(activity, bitmap, file.name, file.data);
                            return;
                        }
                    }
                    if (looksLikeText(file.data)) {
                        int maxChars = 120_000;
                        String text = new String(file.data, StandardCharsets.UTF_8);
                        boolean truncated = text.length() > maxChars;
                        String display = truncated ? text.substring(0, maxChars) + "\n\n…（内容较长，预览已截断，请点击分享导出完整文件）" : text;
                        TextView codeView = new TextView(activity);
                        codeView.setText(display);
                        codeView.setTextSize(12);
                        codeView.setTypeface(Typeface.MONOSPACE);
                        codeView.setTextColor(activity.getColor(R.color.primary));
                        codeView.setTextIsSelectable(true);
                        codeView.setPadding(UiStyles.dp(activity, 12), UiStyles.dp(activity, 10),
                                UiStyles.dp(activity, 12), UiStyles.dp(activity, 10));

                        ScrollView vScroll = new ScrollView(activity);
                        HorizontalScrollView hScroll = new HorizontalScrollView(activity);
                        hScroll.addView(codeView);
                        vScroll.addView(hScroll);

                        new AlertDialog.Builder(activity)
                                .setTitle(file.name + " (" + MultipartParser.formatBytes(file.data.length) + ")")
                                .setView(vScroll)
                                .setPositiveButton("分享/导出", (d, w) -> shareBytes(activity, file.name, file.data, "text/plain"))
                                .setNeutralButton("复制全文", (d, w) -> copyText(activity, text))
                                .setNegativeButton(R.string.close, null)
                                .show();
                    } else {
                        new AlertDialog.Builder(activity)
                                .setTitle(file.name)
                                .setMessage("二进制文件，大小 " + MultipartParser.formatBytes(file.data.length) + "。\n可导出后用系统其他应用打开。")
                                .setPositiveButton("分享/打开", (d, w) -> shareBytes(activity, file.name, file.data, null))
                                .setNegativeButton(R.string.close, null)
                                .show();
                    }
                });
            } catch (Exception failure) {
                handler.post(() -> {
                    if (loading.isShowing()) loading.dismiss();
                    Toast.makeText(activity, "读取文件失败：" + failure.getMessage(), Toast.LENGTH_LONG).show();
                });
            }
        });
    }

    static void showChangesDialog(Activity activity, RemoteClient client, ExecutorService worker,
                                  Handler handler, String sessionId, long seq, List<String> deliverables) {
        LinearLayout body = new LinearLayout(activity);
        body.setOrientation(LinearLayout.VERTICAL);
        body.setPadding(UiStyles.dp(activity, 14), UiStyles.dp(activity, 8),
                UiStyles.dp(activity, 14), UiStyles.dp(activity, 8));

        TextView loading = new TextView(activity);
        loading.setText("正在加载文件变更…");
        loading.setTextColor(activity.getColor(R.color.secondary));
        body.addView(loading);

        ScrollView scroll = new ScrollView(activity);
        scroll.addView(body);
        AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle(R.string.view_changes)
                .setView(scroll)
                .setNegativeButton(R.string.close, null)
                .create();
        dialog.show();

        worker.execute(() -> {
            try {
                JSONObject summary = client.readChangeDocument("/api/changes.summary", sessionId, seq, null);
                JSONArray files = summary.optJSONArray("files");
                int added = summary.optInt("added", 0);
                int deleted = summary.optInt("deleted", 0);
                int total = summary.optInt("total", files == null ? 0 : files.length());
                Set<String> deliverableSet = deliverables == null ? Collections.emptySet() : new HashSet<>(deliverables);

                handler.post(() -> {
                    if (!dialog.isShowing()) return;
                    body.removeAllViews();
                    TextView stats = new TextView(activity);
                    stats.setText(String.format(Locale.US, "共 %d 个文件 · +%d / -%d", total, added, deleted));
                    stats.setTextSize(13);
                    stats.setTypeface(null, Typeface.BOLD);
                    stats.setTextColor(activity.getColor(R.color.primary));
                    stats.setPadding(0, 0, 0, UiStyles.dp(activity, 10));
                    body.addView(stats);

                    if (files == null || files.length() == 0) {
                        TextView empty = new TextView(activity);
                        empty.setText("本轮无文件变更");
                        empty.setTextColor(activity.getColor(R.color.secondary));
                        body.addView(empty);
                        return;
                    }
                    for (int i = 0; i < files.length(); i++) {
                        JSONObject file = files.optJSONObject(i);
                        if (file == null) continue;
                        int idx = i;
                        String filePath = file.optString("path", "");
                        String display = file.optString("display", filePath);
                        int fAdd = file.optInt("added", 0);
                        int fDel = file.optInt("deleted", 0);

                        LinearLayout card = new LinearLayout(activity);
                        card.setOrientation(LinearLayout.VERTICAL);
                        UiStyles.secondaryCard(card, 12);
                        card.setPadding(UiStyles.dp(activity, 12), UiStyles.dp(activity, 10),
                                UiStyles.dp(activity, 12), UiStyles.dp(activity, 10));
                        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                        lp.bottomMargin = UiStyles.dp(activity, 8);

                        TextView name = new TextView(activity);
                        name.setText(display);
                        name.setTextSize(13);
                        name.setTypeface(Typeface.MONOSPACE, Typeface.BOLD);
                        name.setTextColor(activity.getColor(R.color.primary));
                        card.addView(name);

                        LinearLayout meta = new LinearLayout(activity);
                        meta.setOrientation(LinearLayout.HORIZONTAL);
                        meta.setPadding(0, UiStyles.dp(activity, 4), 0, 0);
                        TextView delta = new TextView(activity);
                        delta.setText(String.format(Locale.US, "+%d  -%d", fAdd, fDel));
                        delta.setTextSize(12);
                        delta.setTextColor(activity.getColor(R.color.success));
                        meta.addView(delta);
                        if (deliverableSet.contains(filePath)) {
                            TextView tag = UiStyles.badge(activity, "交付文件", R.color.accent_soft, R.color.accent);
                            LinearLayout.LayoutParams tlp = new LinearLayout.LayoutParams(
                                    LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                            tlp.leftMargin = UiStyles.dp(activity, 8);
                            meta.addView(tag, tlp);
                        }
                        card.addView(meta);
                        card.setOnClickListener(v -> showFileDiffDialog(activity, client, worker, handler, sessionId, seq, idx, filePath));
                        body.addView(card, lp);
                    }
                });
            } catch (Exception failure) {
                handler.post(() -> {
                    if (!dialog.isShowing()) return;
                    body.removeAllViews();
                    TextView err = new TextView(activity);
                    err.setText(failure.getMessage() != null ? failure.getMessage() : "无法读取文件变更");
                    err.setTextColor(activity.getColor(R.color.danger));
                    body.addView(err);
                });
            }
        });
    }

    private static void showFileDiffDialog(Activity activity, RemoteClient client, ExecutorService worker,
                                           Handler handler, String sessionId, long seq, int index, String fallbackPath) {
        LinearLayout body = new LinearLayout(activity);
        body.setOrientation(LinearLayout.VERTICAL);
        body.setPadding(UiStyles.dp(activity, 10), UiStyles.dp(activity, 8),
                UiStyles.dp(activity, 10), UiStyles.dp(activity, 8));

        TextView loading = new TextView(activity);
        loading.setText("正在加载差异详情…");
        loading.setTextColor(activity.getColor(R.color.secondary));
        body.addView(loading);

        ScrollView vScroll = new ScrollView(activity);
        HorizontalScrollView hScroll = new HorizontalScrollView(activity);
        hScroll.addView(body);
        vScroll.addView(hScroll);

        AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle(fallbackPath)
                .setView(vScroll)
                .setPositiveButton("查看原文件", (d, w) -> previewWorkspaceFile(activity, client, worker, handler, sessionId, fallbackPath))
                .setNegativeButton(R.string.close, null)
                .create();
        dialog.show();

        worker.execute(() -> {
            try {
                JSONObject diff = client.readChangeDocument("/api/changes.diff", sessionId, seq, index);
                String kind = diff.optString("kind", "text");
                JSONArray hunks = diff.optJSONArray("hunks");
                handler.post(() -> {
                    if (!dialog.isShowing()) return;
                    body.removeAllViews();
                    if (!"text".equals(kind)) {
                        TextView note = new TextView(activity);
                        note.setText("binary".equals(kind) ? "二进制文件，无文本差异" : "文件过大，暂不展示逐行差异，请点击「查看原文件」");
                        note.setTextColor(activity.getColor(R.color.secondary));
                        body.addView(note);
                        return;
                    }
                    if (hunks == null || hunks.length() == 0) {
                        TextView empty = new TextView(activity);
                        empty.setText("无文本内容变化");
                        empty.setTextColor(activity.getColor(R.color.secondary));
                        body.addView(empty);
                        return;
                    }
                    for (int h = 0; h < hunks.length(); h++) {
                        JSONObject hunk = hunks.optJSONObject(h);
                        if (hunk == null) continue;
                        int oldLine = hunk.optInt("oldStart", 1);
                        int newLine = hunk.optInt("newStart", 1);
                        TextView hdr = new TextView(activity);
                        hdr.setText(String.format(Locale.US, "@@ -%d,%d +%d,%d @@",
                                oldLine, hunk.optInt("oldLines"), newLine, hunk.optInt("newLines")));
                        hdr.setTypeface(Typeface.MONOSPACE);
                        hdr.setTextSize(11);
                        hdr.setTextColor(activity.getColor(R.color.accent));
                        hdr.setBackgroundColor(activity.getColor(R.color.accent_soft));
                        hdr.setPadding(UiStyles.dp(activity, 6), UiStyles.dp(activity, 3),
                                UiStyles.dp(activity, 6), UiStyles.dp(activity, 3));
                        body.addView(hdr);

                        JSONArray lines = hunk.optJSONArray("lines");
                        if (lines == null) continue;
                        for (int l = 0; l < lines.length(); l++) {
                            String raw = lines.optString(l, "");
                            TextView row = new TextView(activity);
                            row.setTypeface(Typeface.MONOSPACE);
                            row.setTextSize(11);
                            row.setPadding(UiStyles.dp(activity, 6), 2, UiStyles.dp(activity, 8), 2);
                            if (raw.startsWith("+")) {
                                row.setText(String.format(Locale.US, "    %4d %s", newLine++, raw));
                                row.setTextColor(activity.getColor(R.color.success));
                                row.setBackgroundColor(activity.getColor(R.color.success_soft));
                            } else if (raw.startsWith("-")) {
                                row.setText(String.format(Locale.US, "%4d     %s", oldLine++, raw));
                                row.setTextColor(activity.getColor(R.color.danger));
                                row.setBackgroundColor(activity.getColor(R.color.danger_soft));
                            } else {
                                row.setText(String.format(Locale.US, "%4d %4d %s", oldLine++, newLine++, raw));
                                row.setTextColor(activity.getColor(R.color.primary));
                            }
                            body.addView(row);
                        }
                    }
                });
            } catch (Exception failure) {
                handler.post(() -> {
                    if (!dialog.isShowing()) return;
                    body.removeAllViews();
                    TextView err = new TextView(activity);
                    err.setText("无法加载差异：" + failure.getMessage());
                    err.setTextColor(activity.getColor(R.color.danger));
                    body.addView(err);
                });
            }
        });
    }

    static void showProcessDetails(Activity activity, ChatProjection.Line turnLine, String reasoningText,
                                   Map<String, String> liveJobOutputs) {
        LinearLayout content = new LinearLayout(activity);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(UiStyles.dp(activity, 14), UiStyles.dp(activity, 8),
                UiStyles.dp(activity, 14), UiStyles.dp(activity, 8));

        if (reasoningText != null && !reasoningText.trim().isEmpty()) {
            LinearLayout card = new LinearLayout(activity);
            card.setOrientation(LinearLayout.VERTICAL);
            UiStyles.secondaryCard(card, 12);
            card.setPadding(UiStyles.dp(activity, 12), UiStyles.dp(activity, 10),
                    UiStyles.dp(activity, 12), UiStyles.dp(activity, 10));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            lp.bottomMargin = UiStyles.dp(activity, 10);

            TextView label = new TextView(activity);
            label.setText("思考过程");
            label.setTypeface(null, Typeface.BOLD);
            label.setTextSize(13);
            label.setTextColor(activity.getColor(R.color.secondary));
            card.addView(label);

            TextView body = new TextView(activity);
            body.setText(reasoningText.trim());
            body.setTextSize(13);
            body.setTextColor(activity.getColor(R.color.primary));
            body.setTextIsSelectable(true);
            body.setPadding(0, UiStyles.dp(activity, 4), 0, 0);
            card.addView(body);
            content.addView(card, lp);
        }

        if (turnLine != null && !turnLine.activities.isEmpty()) {
            TextView heading = new TextView(activity);
            heading.setText("工具执行记录（" + turnLine.activities.size() + "）");
            heading.setTypeface(null, Typeface.BOLD);
            heading.setTextSize(13);
            heading.setTextColor(activity.getColor(R.color.secondary));
            heading.setPadding(0, 0, 0, UiStyles.dp(activity, 6));
            content.addView(heading);

            for (ChatProjection.ToolActivity act : turnLine.activities) {
                LinearLayout card = new LinearLayout(activity);
                card.setOrientation(LinearLayout.VERTICAL);
                UiStyles.secondaryCard(card, 12);
                card.setPadding(UiStyles.dp(activity, 10), UiStyles.dp(activity, 8),
                        UiStyles.dp(activity, 10), UiStyles.dp(activity, 8));
                LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                lp.bottomMargin = UiStyles.dp(activity, 8);

                LinearLayout top = new LinearLayout(activity);
                top.setOrientation(LinearLayout.HORIZONTAL);
                top.setGravity(Gravity.CENTER_VERTICAL);
                TextView title = new TextView(activity);
                title.setText(act.category + " · " + act.name);
                title.setTypeface(null, Typeface.BOLD);
                title.setTextSize(13);
                title.setTextColor(activity.getColor(R.color.primary));
                top.addView(title, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));

                TextView stateBadge = UiStyles.badge(
                        activity,
                        !act.finished ? "执行中" : (act.failed ? "失败" : (act.cancelled ? "已取消" : "完成")),
                        !act.finished ? R.color.accent_soft : (act.failed ? R.color.danger_soft : R.color.success_soft),
                        !act.finished ? R.color.accent : (act.failed ? R.color.danger : R.color.success));
                top.addView(stateBadge);
                card.addView(top);

                if (act.detail != null && !act.detail.isEmpty() && !act.detail.equals(act.name)) {
                    TextView detail = new TextView(activity);
                    detail.setText(act.detail);
                    detail.setTypeface(Typeface.MONOSPACE);
                    detail.setTextSize(11);
                    detail.setTextColor(activity.getColor(R.color.secondary));
                    detail.setPadding(0, UiStyles.dp(activity, 4), 0, 0);
                    card.addView(detail);
                }

                StringBuilder liveBuf = new StringBuilder();
                if (liveJobOutputs != null) {
                    for (String jid : act.jobIds) {
                        String chunk = liveJobOutputs.get(jid);
                        if (chunk != null && !chunk.isEmpty()) {
                            if (liveBuf.length() > 0) liveBuf.append("\n");
                            liveBuf.append(chunk);
                        }
                    }
                }
                String output = liveBuf.length() > 0 ? liveBuf.toString() : act.output;
                if (output != null && !output.trim().isEmpty()) {
                    String preview = output.length() > 2500 ? output.substring(0, 2500) + "\n…（输出较长已截断）" : output;
                    TextView outView = new TextView(activity);
                    outView.setText(preview);
                    outView.setTypeface(Typeface.MONOSPACE);
                    outView.setTextSize(11);
                    outView.setTextColor(activity.getColor(R.color.primary));
                    outView.setBackgroundColor(activity.getColor(R.color.surface));
                    outView.setPadding(UiStyles.dp(activity, 8), UiStyles.dp(activity, 6),
                            UiStyles.dp(activity, 8), UiStyles.dp(activity, 6));
                    outView.setTextIsSelectable(true);
                    LinearLayout.LayoutParams olp = new LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                    olp.topMargin = UiStyles.dp(activity, 6);
                    card.addView(outView, olp);

                    Button copyBtn = new Button(activity);
                    copyBtn.setText("复制输出");
                    UiStyles.compactActionButton(copyBtn, R.color.accent);
                    copyBtn.setOnClickListener(v -> copyText(activity, output));
                    LinearLayout.LayoutParams clp = new LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                    clp.topMargin = UiStyles.dp(activity, 4);
                    card.addView(copyBtn, clp);
                }
                content.addView(card, lp);
            }
        }

        ScrollView scroll = new ScrollView(activity);
        scroll.addView(content);
        new AlertDialog.Builder(activity)
                .setTitle(R.string.reasoning)
                .setView(scroll)
                .setNegativeButton(R.string.close, null)
                .show();
    }

    private static boolean looksLikeText(byte[] data) {
        int inspect = Math.min(data.length, 8192);
        for (int i = 0; i < inspect; i++) {
            if (data[i] == 0) return false;
        }
        return true;
    }
}
