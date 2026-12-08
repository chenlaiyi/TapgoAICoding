package com.tapgo.terminal;

import android.content.Context;
import android.graphics.drawable.GradientDrawable;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

/** Shared modern light/dark card, pill, badge, and button styling matching iOS visual polish. */
final class UiStyles {
    private UiStyles() {}

    static int dp(Context context, int value) {
        return Math.round(value * context.getResources().getDisplayMetrics().density);
    }

    static GradientDrawable rounded(Context context, int fillColorRes, int strokeColorRes, int radiusDp) {
        GradientDrawable drawable = new GradientDrawable();
        drawable.setColor(context.getColor(fillColorRes));
        if (strokeColorRes != 0) {
            drawable.setStroke(Math.max(1, dp(context, 1)), context.getColor(strokeColorRes));
        }
        drawable.setCornerRadius(dp(context, radiusDp));
        return drawable;
    }

    static void card(View view, int radiusDp) {
        view.setBackground(rounded(view.getContext(), R.color.surface, R.color.border, radiusDp));
    }

    static void secondaryCard(View view, int radiusDp) {
        view.setBackground(rounded(view.getContext(), R.color.surface_secondary, R.color.border, radiusDp));
    }

    static void button(Button button) {
        Context context = button.getContext();
        button.setBackground(rounded(context, R.color.surface, R.color.border, 12));
        button.setElevation(0);
        button.setStateListAnimator(null);
        button.setAllCaps(false);
        button.setTextColor(context.getColor(R.color.primary));
        button.setMinHeight(dp(context, 44));
        button.setMinimumHeight(dp(context, 44));
        button.setPadding(dp(context, 12), dp(context, 6), dp(context, 12), dp(context, 6));
    }

    static void primaryButton(Button button) {
        Context context = button.getContext();
        button.setBackground(rounded(context, R.color.accent, 0, 14));
        button.setElevation(0);
        button.setStateListAnimator(null);
        button.setAllCaps(false);
        button.setTextColor(0xFFFFFFFF);
        button.setMinHeight(dp(context, 46));
        button.setMinimumHeight(dp(context, 46));
        button.setPadding(dp(context, 16), dp(context, 8), dp(context, 16), dp(context, 8));
    }

    static void pillButton(Button button, boolean active) {
        Context context = button.getContext();
        button.setBackground(rounded(context, active ? R.color.accent : R.color.surface,
                active ? 0 : R.color.border, 20));
        button.setElevation(0);
        button.setStateListAnimator(null);
        button.setAllCaps(false);
        button.setTextSize(12);
        button.setTextColor(active ? 0xFFFFFFFF : context.getColor(R.color.primary));
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        button.setMinHeight(dp(context, 36));
        button.setMinimumHeight(dp(context, 36));
        button.setPadding(dp(context, 12), dp(context, 4), dp(context, 12), dp(context, 4));
    }

    static void compactActionButton(Button button, int textColorRes) {
        Context context = button.getContext();
        button.setBackground(rounded(context, R.color.surface_secondary, 0, 10));
        button.setElevation(0);
        button.setStateListAnimator(null);
        button.setAllCaps(false);
        button.setTextSize(12);
        button.setTextColor(context.getColor(textColorRes));
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        button.setMinHeight(dp(context, 36));
        button.setMinimumHeight(dp(context, 36));
        button.setPadding(dp(context, 10), dp(context, 4), dp(context, 10), dp(context, 4));
    }

    static TextView badge(Context context, String label, int bgRes, int fgRes) {
        TextView view = new TextView(context);
        view.setText(label);
        view.setTextSize(11);
        view.setTextColor(context.getColor(fgRes));
        view.setBackground(rounded(context, bgRes, 0, 12));
        view.setPadding(dp(context, 8), dp(context, 2), dp(context, 8), dp(context, 2));
        view.setSingleLine(true);
        return view;
    }

    static View statusDot(Context context, int colorRes, int sizeDp) {
        View dot = new View(context);
        GradientDrawable circle = new GradientDrawable();
        circle.setShape(GradientDrawable.OVAL);
        circle.setColor(context.getColor(colorRes));
        dot.setBackground(circle);
        int px = dp(context, sizeDp);
        dot.setLayoutParams(new LinearLayout.LayoutParams(px, px));
        return dot;
    }

    static LinearLayout banner(Context context, String text, int bgRes, int fgRes, String actionLabel, Runnable action, Runnable dismiss) {
        LinearLayout row = new LinearLayout(context);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setBackground(rounded(context, bgRes, 0, 14));
        row.setPadding(dp(context, 12), dp(context, 8), dp(context, 8), dp(context, 8));
        TextView msg = new TextView(context);
        msg.setText(text);
        msg.setTextSize(12);
        msg.setTextColor(context.getColor(fgRes));
        row.addView(msg, new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1));
        if (actionLabel != null && action != null) {
            Button btn = new Button(context);
            btn.setText(actionLabel);
            compactActionButton(btn, fgRes);
            btn.setOnClickListener(v -> action.run());
            row.addView(btn);
        }
        if (dismiss != null) {
            Button close = new Button(context);
            close.setText("×");
            close.setBackground(null);
            close.setElevation(0);
            close.setStateListAnimator(null);
            close.setTextColor(context.getColor(R.color.secondary));
            close.setMinWidth(dp(context, 36));
            close.setMinimumWidth(dp(context, 36));
            close.setMinHeight(dp(context, 36));
            close.setMinimumHeight(dp(context, 36));
            close.setPadding(0, 0, 0, 0);
            close.setOnClickListener(v -> dismiss.run());
            row.addView(close);
        }
        return row;
    }
}
