package com.tapgo.terminal;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import java.util.ArrayList;
import java.util.List;

/** Pure-logic subagent catalog, navigation context, and wire argument builders matching DSH alpha.3. */
final class SubagentCore {
    static final class Entry {
        final String id;
        final String name;
        final String label;
        final String mode;
        final double createdAt;

        Entry(String id, String name, String label, String mode, double createdAt) {
            this.id = id;
            this.name = name;
            this.label = label;
            this.mode = mode;
            this.createdAt = createdAt;
        }

        String displayName() {
            if (name != null && !name.isEmpty()) return name;
            if (label != null && !label.isEmpty()) return label;
            return id;
        }
    }

    static final class Context {
        final String parentSessionId;
        final String childSessionId;
        final String mode;
        final String displayName;

        Context(String parentSessionId, String childSessionId, String mode, String displayName) {
            this.parentSessionId = parentSessionId;
            this.childSessionId = childSessionId;
            this.mode = mode;
            this.displayName = displayName;
        }

        boolean isContinuable() { return "continuable".equals(mode); }
        boolean isReadOnly() { return !isContinuable(); }
        boolean isLocalOpenable() { return !"external".equals(mode); }
        String modeLabel() { return localizedMode(mode); }
        String headerBadge() { return "子智能体 · " + modeLabel(); }

        String readOnlyNotice() {
            if ("one-shot".equals(mode)) return "此单次任务子智能体仅支持查看执行记录";
            return "当前子智能体模式仅支持查看记录";
        }

        Context withMode(String updatedMode) {
            if (updatedMode == null || updatedMode.isEmpty() || updatedMode.equals(mode)) return this;
            return new Context(parentSessionId, childSessionId, updatedMode, displayName);
        }

        static Context from(Entry entry, String parentSessionId) {
            if (entry == null || "external".equals(entry.mode)) return null;
            return new Context(parentSessionId, entry.id, entry.mode, entry.displayName());
        }
    }

    private SubagentCore() {}

    static boolean isDelegation(String toolName) {
        return "subagent".equals(toolName) || (toolName != null && toolName.startsWith("subagent_"));
    }

    static String localizedMode(String mode) {
        if (mode == null) return "未知模式";
        switch (mode) {
            case "continuable":
            case "persistent": return "可续接";
            case "one-shot": return "单次任务";
            case "external": return "外部执行";
            case "unknown": return "未知模式";
            default: return mode;
        }
    }

    static List<Entry> parseCatalog(JSONArray array) {
        List<Entry> result = new ArrayList<>();
        if (array == null) return result;
        for (int i = 0; i < array.length(); i++) {
            Entry entry = parseEntry(array.optJSONObject(i));
            if (entry != null) result.add(entry);
        }
        return result;
    }

    static List<Entry> upsert(List<Entry> existing, JSONObject data) {
        Entry next = parseEntry(data);
        if (next == null) return existing;
        List<Entry> updated = new ArrayList<>(existing);
        for (int i = 0; i < updated.size(); i++) {
            if (updated.get(i).id.equals(next.id)) {
                updated.set(i, next);
                return updated;
            }
        }
        updated.add(next);
        return updated;
    }

    private static Entry parseEntry(JSONObject wire) {
        if (wire == null) return null;
        String id = wire.optString("childId", "");
        if (id.isEmpty()) id = wire.optString("id", "");
        if (id.isEmpty()) return null;
        String name = wire.isNull("name") ? null : wire.optString("name", null);
        String label = wire.isNull("label") ? null : wire.optString("label", null);
        String mode = wire.optString("mode", "one-shot");
        double createdAt = wire.has("childCreatedAt") ? wire.optDouble("childCreatedAt", 0) : wire.optDouble("createdAt", 0);
        return new Entry(id, name, label, mode, createdAt);
    }

    static JSONObject promptArgs(String childSessionId, String requestId, String delivery,
                                 JSONArray content, String timeZoneId) throws JSONException {
        return new JSONObject().put("request", new JSONObject()
                .put("requestId", requestId)
                .put("childSessionId", childSessionId)
                .put("delivery", delivery)
                .put("content", content)
                .put("clientTimeZone", timeZoneId));
    }

    static JSONObject interruptArgs(String childSessionId) throws JSONException {
        return new JSONObject().put("childSessionId", childSessionId);
    }

    static JSONObject selectModelArgs(String childSessionId, String provider, String model, String effort) throws JSONException {
        JSONObject req = new JSONObject()
                .put("childSessionId", childSessionId)
                .put("provider", provider)
                .put("model", model);
        if (effort != null && !effort.isEmpty()) req.put("reasoningEffort", effort);
        return new JSONObject().put("request", req);
    }
}
