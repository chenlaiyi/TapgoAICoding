package com.tapgo.terminal;

import android.content.Context;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.text.InputType;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.View;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import androidx.appcompat.content.res.AppCompatResources;
import java.util.Locale;

/** Shared input card, persistent lower toolbar, and live voice recording bar. */
final class MobileComposer extends LinearLayout {
    final EditText input;
    final Button plus, model, permission, voice, send, stop;
    final TextView balance;

    private final LinearLayout modeBar;
    private final TextView modeLabel;
    private final Button modeClear;
    private final LinearLayout recordingBar;
    private final TextView recordingBadge;
    private final TextView recordingMeter;
    private final Button recCancel, recStop, recSend;

    MobileComposer(Context context, int addLabel, Runnable add, Runnable chooseModel,
                   Runnable choosePermission, Runnable submit, Runnable cancel) {
        this(context, addLabel, add, chooseModel, choosePermission, null, null, null, null, submit, cancel);
    }

    MobileComposer(Context context, int addLabel, Runnable add, Runnable chooseModel,
                   Runnable choosePermission, Runnable toggleVoice, Runnable cancelVoice,
                   Runnable stopVoiceToDraft, Runnable stopVoiceAndSend,
                   Runnable submit, Runnable cancel) {
        super(context);
        setOrientation(VERTICAL);
        int inset = dp(10);
        setPadding(inset, dp(8), inset, dp(6));
        GradientDrawable background = new GradientDrawable();
        background.setColor(context.getColor(R.color.surface));
        background.setStroke(Math.max(1, dp(1)), context.getColor(R.color.border));
        background.setCornerRadius(dp(22));
        setBackground(background);

        modeBar = new LinearLayout(context);
        modeBar.setOrientation(HORIZONTAL);
        modeBar.setGravity(Gravity.CENTER_VERTICAL);
        modeBar.setPadding(dp(4), 0, dp(4), dp(4));
        modeBar.setVisibility(GONE);
        modeLabel = UiStyles.badge(context, "", R.color.accent_soft, R.color.accent);
        modeBar.addView(modeLabel);
        modeClear = new Button(context);
        modeClear.setText("×");
        modeClear.setBackground(null);
        modeClear.setElevation(0);
        modeClear.setStateListAnimator(null);
        modeClear.setTextColor(context.getColor(R.color.secondary));
        modeClear.setMinWidth(dp(32));
        modeClear.setMinimumWidth(dp(32));
        modeClear.setMinHeight(dp(28));
        modeClear.setMinimumHeight(dp(28));
        modeClear.setPadding(dp(4), 0, dp(4), 0);
        modeBar.addView(modeClear);
        addView(modeBar);

        input = new EditText(context);
        input.setHint(R.string.message_hint);
        input.setHintTextColor(context.getColor(R.color.secondary));
        input.setTextColor(context.getColor(R.color.primary));
        input.setTextSize(15);
        input.setMinLines(1);
        input.setMaxLines(6);
        input.setPadding(dp(6), dp(6), dp(6), dp(6));
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
        input.setBackground(null);
        addView(input);

        LinearLayout toolbar = new LinearLayout(context);
        toolbar.setGravity(Gravity.CENTER_VERTICAL);
        addView(toolbar);

        plus = icon(addLabel, android.R.drawable.ic_input_add, add, R.color.primary);
        toolbar.addView(plus, new LayoutParams(dp(40), dp(44)));

        permission = icon(R.string.permission, android.R.drawable.ic_lock_lock, choosePermission, R.color.primary);
        toolbar.addView(permission, new LayoutParams(dp(40), dp(44)));

        LinearLayout metadata = new LinearLayout(context);
        metadata.setGravity(Gravity.CENTER_VERTICAL);
        metadata.setPadding(dp(4), 0, dp(4), 0);
        toolbar.addView(metadata, new LayoutParams(0, dp(44), 1));

        model = new Button(context);
        model.setText(R.string.model);
        model.setTextSize(12);
        model.setTextColor(context.getColor(R.color.secondary));
        model.setAllCaps(false);
        model.setMinWidth(0);
        model.setMinimumWidth(0);
        model.setPadding(0, 0, dp(6), 0);
        model.setBackground(null);
        model.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        model.setSingleLine();
        model.setEllipsize(TextUtils.TruncateAt.END);
        model.setOnClickListener(v -> chooseModel.run());
        metadata.addView(model, new LayoutParams(0, LayoutParams.MATCH_PARENT, 1));

        balance = new TextView(context);
        balance.setTextSize(11);
        balance.setTextColor(context.getColor(R.color.secondary));
        balance.setSingleLine();
        balance.setEllipsize(TextUtils.TruncateAt.END);
        metadata.addView(balance);

        voice = icon(R.string.voice_input, android.R.drawable.ic_btn_speak_now,
                toggleVoice != null ? toggleVoice : () -> {}, R.color.accent);
        voice.setVisibility(toggleVoice != null ? VISIBLE : GONE);
        toolbar.addView(voice, new LayoutParams(dp(40), dp(44)));

        send = icon(R.string.send, android.R.drawable.ic_menu_send, submit, R.color.accent);
        toolbar.addView(send, new LayoutParams(dp(40), dp(44)));

        stop = icon(R.string.stop, android.R.drawable.ic_media_pause, cancel, R.color.danger);
        toolbar.addView(stop, new LayoutParams(dp(40), dp(44)));
        stop.setVisibility(GONE);

        recordingBar = new LinearLayout(context);
        recordingBar.setOrientation(HORIZONTAL);
        recordingBar.setGravity(Gravity.CENTER_VERTICAL);
        recordingBar.setBackground(UiStyles.rounded(context, R.color.accent_soft, R.color.accent, 14));
        recordingBar.setPadding(dp(10), dp(6), dp(8), dp(6));
        recordingBar.setVisibility(GONE);
        LayoutParams recLp = new LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT);
        recLp.topMargin = dp(6);

        recordingBadge = new TextView(context);
        recordingBadge.setTextSize(11);
        recordingBadge.setTypeface(null, Typeface.BOLD);
        recordingBadge.setTextColor(context.getColor(R.color.accent));
        recordingBadge.setSingleLine(true);
        recordingBar.addView(recordingBadge);

        recordingMeter = new TextView(context);
        recordingMeter.setTextSize(12);
        recordingMeter.setTextColor(context.getColor(R.color.primary));
        recordingMeter.setPadding(dp(8), 0, dp(8), 0);
        recordingMeter.setSingleLine(true);
        recordingBar.addView(recordingMeter, new LayoutParams(0, LayoutParams.WRAP_CONTENT, 1));

        recCancel = new Button(context);
        recCancel.setText("取消");
        UiStyles.compactActionButton(recCancel, R.color.secondary);
        if (cancelVoice != null) recCancel.setOnClickListener(v -> cancelVoice.run());
        recordingBar.addView(recCancel);

        recStop = new Button(context);
        recStop.setText("完成");
        UiStyles.compactActionButton(recStop, R.color.primary);
        if (stopVoiceToDraft != null) recStop.setOnClickListener(v -> stopVoiceToDraft.run());
        LayoutParams stopLp = new LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT);
        stopLp.leftMargin = dp(4);
        recordingBar.addView(recStop, stopLp);

        recSend = new Button(context);
        recSend.setText("发送");
        UiStyles.compactActionButton(recSend, R.color.accent);
        if (stopVoiceAndSend != null) recSend.setOnClickListener(v -> stopVoiceAndSend.run());
        LayoutParams sendLp = new LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT);
        sendLp.leftMargin = dp(4);
        recordingBar.addView(recSend, sendLp);

        addView(recordingBar, recLp);
    }

    void running(boolean running) {
        send.setVisibility(VISIBLE);
        stop.setVisibility(running ? VISIBLE : GONE);
        stop.setEnabled(running);
    }

    void setMode(ComposerState.Mode mode, Runnable onClear) {
        if (mode == null || mode == ComposerState.Mode.MESSAGE) {
            modeBar.setVisibility(GONE);
        } else {
            modeLabel.setText(mode == ComposerState.Mode.PLAN ? "方案模式" : "追求目标");
            modeClear.setOnClickListener(v -> {
                if (onClear != null) onClear.run();
            });
            modeBar.setVisibility(VISIBLE);
        }
    }

    void setRecordingState(boolean starting, boolean recording, boolean finalizing, String sourceLabel) {
        if (!starting && !recording && !finalizing) {
            recordingBar.setVisibility(GONE);
            voice.setEnabled(true);
            return;
        }
        recordingBar.setVisibility(VISIBLE);
        recordingBadge.setText(sourceLabel == null ? "语音识别" : sourceLabel);
        if (starting) {
            recordingMeter.setText("准备麦克风…");
        } else if (finalizing) {
            recordingMeter.setText("正在转写文字…");
        } else {
            recordingMeter.setText("00:00  ▁▂▃");
        }
        recCancel.setEnabled(true);
        recStop.setEnabled(recording);
        recSend.setEnabled(recording);
        voice.setEnabled(!finalizing);
    }

    void updateRecordingLevel(float level, int elapsedSeconds) {
        int mins = elapsedSeconds / 60;
        int secs = elapsedSeconds % 60;
        int bars = Math.max(1, Math.min(6, Math.round(level * 6)));
        StringBuilder meter = new StringBuilder();
        char[] glyphs = {'▁', '▂', '▃', '▅', '▆', '▇'};
        for (int i = 0; i < bars; i++) meter.append(glyphs[i]);
        recordingMeter.setText(String.format(Locale.US, "%02d:%02d  %s", mins, secs, meter));
    }

    void hideKeyboard() {
        InputMethodManager imm = (InputMethodManager) getContext().getSystemService(Context.INPUT_METHOD_SERVICE);
        if (imm != null) imm.hideSoftInputFromWindow(input.getWindowToken(), 0);
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private Button icon(int label, int drawableRes, Runnable action, int tintColorRes) {
        Button button = new Button(getContext());
        String desc = getContext().getString(label);
        button.setContentDescription(desc);
        button.setTooltipText(desc);
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        button.setPadding(dp(8), dp(10), dp(8), dp(10));
        button.setBackground(null);
        Drawable image = AppCompatResources.getDrawable(getContext(), drawableRes);
        if (image != null) {
            image = image.mutate();
            image.setTint(getContext().getColor(tintColorRes));
        }
        button.setCompoundDrawablesWithIntrinsicBounds(image, null, null, null);
        button.setOnClickListener(v -> action.run());
        return button;
    }
}
