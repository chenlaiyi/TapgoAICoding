package com.tapgo.terminal;

import android.app.AlertDialog;
import android.graphics.Typeface;
import android.view.View;
import android.widget.CheckBox;
import android.widget.CompoundButton;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import java.util.ArrayList;
import java.util.List;

/** Explicit allow/reject/defer and complete question answers, delivered before dismissing. */
final class InteractionDialog {
    static void show(MainActivity activity, JSONObject event, InteractionStream stream) {
        String id = event.optString("eventId");
        JSONObject request = event.optJSONObject("request");
        if (request == null) return;
        int dp16 = UiStyles.dp(activity, 16);

        if ("approval/request".equals(event.optString("event"))) {
            JSONObject reason = request.optJSONObject("displayReason");
            String toolName = request.optString("toolName");
            String reasonText = reason == null
                    ? request.optString("reason")
                    : reason.optString("zh", request.optString("reason"));
            String message = toolName + (reasonText.isEmpty() ? "" : "\n\n" + reasonText);
            AlertDialog dialog = new AlertDialog.Builder(activity)
                    .setTitle(R.string.approval)
                    .setMessage(message)
                    .setCancelable(false)
                    .setPositiveButton(R.string.allow_once, null)
                    .setNegativeButton(R.string.reject, null)
                    .setNeutralButton(R.string.defer, null)
                    .create();
            dialog.setOnShowListener(v -> {
                dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(x -> send(stream, id, "allowed-once", dialog));
                dialog.getButton(AlertDialog.BUTTON_NEGATIVE).setOnClickListener(x -> send(stream, id, "rejected", dialog));
                dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(x -> defer(stream, id, dialog));
            });
            stream.dialog = dialog;
            dialog.show();
            return;
        }

        JSONArray questions = request.optJSONArray("questions");
        if (questions == null || questions.length() == 0) return;

        LinearLayout content = new LinearLayout(activity);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(dp16, UiStyles.dp(activity, 8), dp16, UiStyles.dp(activity, 8));

        List<List<CompoundButton>> options = new ArrayList<>();
        List<EditText> custom = new ArrayList<>();
        List<CheckBox> skips = new ArrayList<>();

        for (int i = 0; i < questions.length(); i++) {
            JSONObject question = questions.optJSONObject(i);
            if (question == null) return;

            LinearLayout card = new LinearLayout(activity);
            card.setOrientation(LinearLayout.VERTICAL);
            UiStyles.secondaryCard(card, 14);
            card.setPadding(UiStyles.dp(activity, 12), UiStyles.dp(activity, 10), UiStyles.dp(activity, 12), UiStyles.dp(activity, 10));
            LinearLayout.LayoutParams cardLp = new LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
            cardLp.bottomMargin = UiStyles.dp(activity, 10);

            TextView title = new TextView(activity);
            title.setText(question.optString("question"));
            title.setTextSize(16);
            title.setTypeface(null, Typeface.BOLD);
            title.setTextColor(activity.getColor(R.color.primary));
            card.addView(title);

            String detailText = question.optString("detail", "");
            if (!detailText.isEmpty()) {
                TextView detail = new TextView(activity);
                detail.setText(detailText);
                detail.setTextSize(13);
                detail.setTextColor(activity.getColor(R.color.secondary));
                detail.setPadding(0, UiStyles.dp(activity, 4), 0, UiStyles.dp(activity, 6));
                card.addView(detail);
            }

            List<CompoundButton> choices = new ArrayList<>();
            boolean multiple = question.optBoolean("multiSelect");
            RadioGroup radios = new RadioGroup(activity);
            JSONArray declared = question.optJSONArray("options");
            if (declared != null) {
                for (int j = 0; j < declared.length(); j++) {
                    JSONObject option = declared.optJSONObject(j);
                    if (option == null) continue;
                    CompoundButton button = multiple ? new CheckBox(activity) : new RadioButton(activity);
                    button.setId(View.generateViewId());
                    button.setText(option.optString("label"));
                    button.setTextColor(activity.getColor(R.color.primary));
                    choices.add(button);
                    if (multiple) card.addView(button);
                    else radios.addView(button);
                }
            }
            if (!multiple) card.addView(radios);
            options.add(choices);

            EditText other = new EditText(activity);
            other.setHint(R.string.other_answer);
            other.setTextSize(14);
            card.addView(other);
            custom.add(other);

            CheckBox skip = new CheckBox(activity);
            skip.setText(R.string.skip_question);
            skip.setTextColor(activity.getColor(R.color.secondary));
            card.addView(skip);
            skips.add(skip);

            skip.setOnCheckedChangeListener((button, checked) -> {
                for (CompoundButton choice : choices) {
                    if (checked) choice.setChecked(false);
                    choice.setEnabled(!checked);
                }
                other.setEnabled(!checked);
                if (checked) other.setText("");
            });
            content.addView(card, cardLp);
        }

        ScrollView scroll = new ScrollView(activity);
        scroll.addView(content);
        AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle(R.string.question)
                .setView(scroll)
                .setCancelable(false)
                .setPositiveButton(R.string.submit, null)
                .setNeutralButton(R.string.defer, null)
                .create();
        dialog.setOnShowListener(v -> {
            dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(x -> defer(stream, id, dialog));
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(x -> {
                try {
                    JSONArray answers = new JSONArray();
                    for (int i = 0; i < questions.length(); i++) {
                        JSONArray selected = new JSONArray();
                        for (CompoundButton option : options.get(i)) {
                            if (option.isChecked()) selected.put(option.getText().toString());
                        }
                        String other = custom.get(i).getText().toString().trim();
                        if (selected.length() == 0 && other.isEmpty() && !skips.get(i).isChecked()) {
                            custom.get(i).setError(activity.getString(R.string.required_answer));
                            return;
                        }
                        JSONObject answer = new JSONObject()
                                .put("id", questions.getJSONObject(i).getString("id"))
                                .put("selected", selected);
                        if (!other.isEmpty()) answer.put("custom", other);
                        answers.put(answer);
                    }
                    stream.answer(id, new JSONObject().put("kind", "result")
                            .put("value", new JSONObject().put("answers", answers)), dialog::dismiss);
                } catch (JSONException exception) {
                    Toast.makeText(activity, R.string.delivery_error, Toast.LENGTH_LONG).show();
                }
            });
        });
        stream.dialog = dialog;
        dialog.show();
    }

    private static void send(InteractionStream stream, String id, String result, AlertDialog dialog) {
        try {
            stream.answer(id, new JSONObject().put("kind", "result").put("value", result), dialog::dismiss);
        } catch (JSONException exception) {
            throw new IllegalStateException(exception);
        }
    }

    private static void defer(InteractionStream stream, String id, AlertDialog dialog) {
        try {
            stream.answer(id, new JSONObject().put("kind", "next"), dialog::dismiss);
        } catch (JSONException exception) {
            throw new IllegalStateException(exception);
        }
    }
}
