package com.tapgo.terminal;

import org.json.JSONArray;
import org.json.JSONObject;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/** Composer mode, queue state, plan/goal projections, context budget, and Host error localization. */
final class ComposerState {
    enum Mode {
        MESSAGE("普通对话", null),
        PLAN("方案模式", "plan"),
        GOAL("追求目标", "goal");

        final String title;
        final String command;
        Mode(String title, String command) { this.title = title; this.command = command; }
    }

    enum Delivery {
        QUEUE("queue", "排队发送"),
        STEER("steer", "插话发送");

        final String rawValue;
        final String title;
        Delivery(String rawValue, String title) { this.rawValue = rawValue; this.title = title; }

        static Delivery fromRaw(String raw) {
            return "steer".equals(raw) ? STEER : QUEUE;
        }
    }

    static final class QueuedItem {
        final String id;
        final String text;
        final boolean steering;
        final boolean editable;
        final int attachmentCount;

        QueuedItem(String id, String text, boolean steering, boolean editable, int attachmentCount) {
            this.id = id;
            this.text = text;
            this.steering = steering;
            this.editable = editable;
            this.attachmentCount = attachmentCount;
        }
    }

    static final class QueueSnapshot {
        final boolean running;
        final List<QueuedItem> items;

        QueueSnapshot(boolean running, List<QueuedItem> items) {
            this.running = running;
            this.items = items;
        }

        static QueueSnapshot parse(JSONObject wire) {
            if (wire == null || !wire.has("running")) return null;
            boolean running = wire.optBoolean("running", false);
            JSONArray raw = wire.optJSONArray("queue");
            if (raw == null) raw = wire.optJSONArray("items");
            List<QueuedItem> items = new ArrayList<>();
            if (raw != null) {
                for (int i = 0; i < raw.length(); i++) {
                    JSONObject row = raw.optJSONObject(i);
                    if (row == null) continue;
                    String id = row.optString("id", "");
                    if (id.isEmpty()) continue;
                    boolean steering = "steering".equals(row.optString("placement"))
                            || "steer".equals(row.optString("mode"))
                            || row.optBoolean("steering", false);
                    JSONArray content = row.optJSONArray("content");
                    StringBuilder text = new StringBuilder();
                    int attachments = 0;
                    if (content != null) {
                        for (int j = 0; j < content.length(); j++) {
                            JSONObject part = content.optJSONObject(j);
                            if (part == null) continue;
                            String type = part.optString("type");
                            if ("text".equals(type)) {
                                if (text.length() > 0) text.append("\n");
                                text.append(part.optString("text", ""));
                            } else {
                                attachments++;
                            }
                        }
                    } else {
                        text.append(row.optString("text", ""));
                    }
                    items.add(new QueuedItem(id, text.toString().trim(), steering, attachments == 0, attachments));
                }
            }
            return new QueueSnapshot(running, items);
        }
    }

    static final class ContextUsage {
        final long projectedTokens;
        final long contextWindow;
        final long remainingTokens;
        final int remainingPercent;

        ContextUsage(long projectedTokens, long contextWindow) {
            this.contextWindow = contextWindow;
            this.projectedTokens = Math.max(0, Math.min(projectedTokens, contextWindow));
            this.remainingTokens = Math.max(0, contextWindow - this.projectedTokens);
            this.remainingPercent = contextWindow > 0
                    ? (int) Math.max(0, Math.min(100, Math.round((remainingTokens * 100.0) / contextWindow)))
                    : 0;
        }

        boolean isLow() { return remainingPercent <= 20; }

        String compactText() {
            return String.format(Locale.US, "剩余上下文 %d%% (%s)", remainingPercent, formatCompact(remainingTokens));
        }

        static ContextUsage parse(JSONObject wire) {
            if (wire == null) return null;
            long window = wire.optLong("contextWindow", 0);
            if (window <= 0) return null;
            long projected = wire.optLong("projectedTokens", -1);
            if (projected < 0) return null;
            return new ContextUsage(projected, window);
        }

        static String formatCompact(long value) {
            if (value >= 1_000_000) return String.format(Locale.US, "%.1fM", value / 1_000_000.0);
            if (value >= 1_000) return String.format(Locale.US, "%.1fk", value / 1_000.0);
            return Long.toString(value);
        }
    }

    boolean planActive;
    boolean planPending;
    String goalObjective;
    String goalPhase;
    int goalRoundsStarted;
    int goalMaxRounds;
    Integer continuationEnding;
    String sessionTitle;
    ContextUsage contextUsage;
    int maxImagesPerMessage = 10;
    int maxImageBytes = 10 * 1024 * 1024;
    int maxTotalImageBytes = 25 * 1024 * 1024;

    void reset() {
        planActive = false;
        planPending = false;
        goalObjective = null;
        goalPhase = null;
        goalRoundsStarted = 0;
        goalMaxRounds = 0;
        continuationEnding = null;
        sessionTitle = null;
        contextUsage = null;
    }

    void restoreFromProjectionValues(JSONObject values) {
        if (values == null) return;
        applyKey("title", values.opt("title"));
        applyKey("planMode", values.opt("planMode"));
        applyKey("goal", values.opt("goal"));
        applyKey("conversationContinuation", values.opt("conversationContinuation"));
        applyKey("contextPressure", values.opt("contextPressure"));
        applyKey("imageLimits", values.opt("imageLimits"));
    }

    void consumeProjectionChange(JSONObject change) {
        if (change == null) return;
        applyKey(change.optString("key", ""), change.opt("val"));
    }

    private void applyKey(String key, Object val) {
        if (key == null || key.isEmpty()) return;
        switch (key) {
            case "title":
                if (val instanceof String && !((String) val).trim().isEmpty()) {
                    sessionTitle = ((String) val).trim();
                }
                break;
            case "planMode":
                if (val instanceof JSONObject) {
                    JSONObject obj = (JSONObject) val;
                    planActive = obj.optBoolean("active", false);
                    planPending = obj.optBoolean("pending", false);
                } else {
                    planActive = false;
                    planPending = false;
                }
                break;
            case "goal":
                if (val instanceof JSONObject) {
                    JSONObject obj = (JSONObject) val;
                    String objective = obj.optString("objective", "");
                    goalObjective = objective.isEmpty() ? null : objective;
                    goalPhase = obj.optString("phase", null);
                    goalRoundsStarted = obj.optInt("roundsStarted", 0);
                    goalMaxRounds = obj.optInt("maxRounds", 0);
                } else {
                    goalObjective = null;
                    goalPhase = null;
                    goalRoundsStarted = 0;
                    goalMaxRounds = 0;
                }
                break;
            case "conversationContinuation":
                if (val instanceof JSONObject) {
                    JSONObject obj = (JSONObject) val;
                    if (obj.optBoolean("eligible", false) && obj.has("endingSeq")) {
                        continuationEnding = obj.optInt("endingSeq");
                    } else if (obj.has("ending") && !obj.isNull("ending")) {
                        continuationEnding = obj.optInt("ending");
                    } else {
                        continuationEnding = null;
                    }
                } else {
                    continuationEnding = null;
                }
                break;
            case "contextPressure":
                contextUsage = val instanceof JSONObject ? ContextUsage.parse((JSONObject) val) : null;
                break;
            case "imageLimits":
                if (val instanceof JSONObject) {
                    JSONObject obj = (JSONObject) val;
                    maxImagesPerMessage = Math.max(1, obj.optInt("maxImagesPerMessage", maxImagesPerMessage));
                    maxImageBytes = Math.max(256 * 1024, obj.optInt("maxImageBytes", maxImageBytes));
                    maxTotalImageBytes = Math.max(maxImageBytes, obj.optInt("maxTotalImageBytes", maxTotalImageBytes));
                }
                break;
            default:
                break;
        }
    }

    static String validateModeInput(Mode mode, String text) {
        String trimmed = text == null ? "" : text.trim();
        if (mode == Mode.GOAL) {
            String lower = trimmed.toLowerCase(Locale.ROOT);
            if (trimmed.isEmpty()
                    || lower.equals("clear") || lower.equals("pause") || lower.equals("resume") || lower.equals("edit")
                    || lower.startsWith("edit ")) {
                return "请填写具体目标，目标不能只包含控制命令";
            }
        }
        if (mode == Mode.PLAN && trimmed.equals("off")) {
            return "请填写具体方案要求；退出方案模式请使用退出按钮";
        }
        return null;
    }

    static String localizedHostError(String code, String fallback) {
        if (code == null) return fallback != null ? fallback : "连接不可用或此电脑不支持该操作";
        switch (code) {
            case "session/steer-unavailable": return "当前回合已结束，未插话；可重新发送";
            case "session/agent-busy": return "当前回合已不再支持此操作，请刷新后重试";
            case "session/model-unavailable": return "当前模型不可用，请先切换可用模型";
            case "session/attachment-invalid":
            case "subagent/attachment-invalid":
                if (fallback != null && fallback.toLowerCase(Locale.ROOT).contains("does not support image")) {
                    return "当前模型不支持图片输入，请切换支持视觉的模型或移除图片";
                }
                return fallback != null ? fallback : "附件超出限制或格式不受支持";
            case "subagent/not-resumable": return "此子智能体不支持继续对话";
            case "subagent/unauthorized": return "无权向该子智能体发送消息";
            case "subagent/delivery-unavailable": return "子智能体当前无法接收消息，请稍后重试";
            case "subagent/model-unavailable": return "该模型不可用于此子智能体，请切换其他模型";
            case "subagent/model-selection-unavailable": return "当前子智能体暂不支持切换模型";
            case "subagent/model-selection-unconfirmed": return "模型切换结果未确认，请刷新查看当前模型";
            default: return fallback != null && !fallback.isEmpty() ? fallback : "连接不可用或此电脑不支持该操作";
        }
    }
}
