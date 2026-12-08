package com.tapgo.terminal;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Set;

/** Projects session/follow snapshots, streaming chunks, subagent catalogs, attachments, changes, and deliverables. */
final class ChatProjection {
    static final class AttachmentRef {
        final String kind; // "image" or "file"
        final String name;
        final String mediaType;
        final long bytes;
        final JSONObject wire;
        final String attachmentId;

        AttachmentRef(String kind, String name, String mediaType, long bytes, JSONObject wire, String attachmentId) {
            this.kind = kind;
            this.name = name;
            this.mediaType = mediaType;
            this.bytes = bytes;
            this.wire = wire;
            this.attachmentId = attachmentId;
        }
    }

    static final class ToolActivity {
        final String callId;
        final String name;
        final String category;
        final String detail;
        final String arguments;
        boolean finished;
        boolean failed;
        boolean cancelled;
        String output;
        final List<String> jobIds = new ArrayList<>();

        ToolActivity(String callId, String name, String category, String detail, String arguments) {
            this.callId = callId;
            this.name = name;
            this.category = category;
            this.detail = detail;
            this.arguments = arguments;
        }
    }

    static final class Line {
        final String role;
        String text;
        String reasoning = "";
        final LinkedHashMap<String, String> tools = new LinkedHashMap<>();
        final List<ToolActivity> activities = new ArrayList<>();
        final List<AttachmentRef> attachments = new ArrayList<>();
        final List<String> deliverables = new ArrayList<>();
        long seq;
        int turn = -1;
        String messageId;
        double timestamp;
        double startedAt;
        double endedAt;
        String endReason;
        long changesSequence = -1;
        long endSequence = -1;
        boolean interrupted;

        Line(String role, String text) {
            this.role = role;
            this.text = text;
        }
    }

    final List<Line> lines = new ArrayList<>();
    final Set<Long> seen = new HashSet<>();
    String live = "", reasoning = "", activity = "";
    boolean running;
    boolean hasOlderHistory;
    long oldestSeq = Long.MAX_VALUE;
    boolean isFork;
    String liveSubagentMode;
    final List<SubagentCore.Entry> subagents = new ArrayList<>();
    final NextPrompts nextPrompts = new NextPrompts();
    final ComposerState composerState = new ComposerState();
    JSONObject projections = new JSONObject();
    Line currentTurn;
    String liveReasoning = "";
    String ownerSessionId;

    String process(Line line) {
        StringBuilder value = new StringBuilder(line.reasoning);
        for (String tool : line.tools.values()) value.append("\n").append(tool);
        if (line == currentTurn && !liveReasoning.isEmpty()) value.append("\n").append(liveReasoning);
        return value.toString().trim();
    }

    /** Builds a concise counted Chinese process summary matching iOS MobileProcessLabel. */
    String processSummary(Line turnLine) {
        if (turnLine == null) return "思考过程与工具活动";
        int reads = 0, searches = 0, edits = 0, commands = 0, web = 0, other = 0;
        ToolActivity runningTool = null;
        for (ToolActivity act : turnLine.activities) {
            if (!act.finished) runningTool = act;
            switch (act.category) {
                case "读取文件": reads++; break;
                case "搜索代码": searches++; break;
                case "修改文件": edits++; break;
                case "运行命令":
                case "运行代码": commands++; break;
                case "访问网页": web++; break;
                default: other++; break;
            }
        }
        List<String> parts = new ArrayList<>();
        if (reads > 0) parts.add("已浏览 " + reads + " 个文件");
        if (searches > 0) parts.add("执行了 " + searches + " 次搜索");
        if (edits > 0) parts.add("修改了 " + edits + " 处文件");
        if (commands > 0) parts.add("运行了 " + commands + " 条命令");
        if (web > 0) parts.add("访问了 " + web + " 次网页");
        if (other > 0) parts.add("调用了 " + other + " 个工具");
        String base = parts.isEmpty()
                ? (turnLine == currentTurn && running ? "正在思考" : "已思考")
                : String.join(" · ", parts);
        if (runningTool != null) {
            return base + " · 正在" + runningTool.category + "：" + runningTool.detail;
        }
        return base;
    }

    List<ToolActivity> allActivities() {
        List<ToolActivity> all = new ArrayList<>();
        for (Line line : lines) {
            if (!line.activities.isEmpty()) all.addAll(line.activities);
        }
        return all;
    }

    boolean isSubagentRunning(SubagentCore.Entry entry) {
        for (ToolActivity act : allActivities()) {
            if (SubagentCore.isDelegation(act.name) && !act.finished && matchesSubagent(entry, act)) {
                return true;
            }
        }
        return false;
    }

    boolean hasSubagentFailed(SubagentCore.Entry entry) {
        for (ToolActivity act : allActivities()) {
            if (SubagentCore.isDelegation(act.name) && act.failed && matchesSubagent(entry, act)) {
                return true;
            }
        }
        return false;
    }

    private static boolean matchesSubagent(SubagentCore.Entry entry, ToolActivity act) {
        try {
            JSONObject obj = new JSONObject(act.arguments);
            List<String> candidates = new ArrayList<>();
            for (String key : new String[]{"description", "label", "name"}) {
                String v = obj.optString(key, "");
                if (!v.isEmpty()) candidates.add(v);
            }
            if (entry.name != null && candidates.contains(entry.name)) return true;
            if (entry.label != null && candidates.contains(entry.label)) return true;
            return candidates.isEmpty();
        } catch (Exception ignoredNonJson) {
            return false;
        }
    }

    private void recordedReasoning(String value) {
        if (value.isEmpty()) return;
        if (!liveReasoning.isEmpty() && reasoning.endsWith(liveReasoning)) {
            reasoning = reasoning.substring(0, reasoning.length() - liveReasoning.length());
        }
        reasoning += value;
        if (currentTurn != null) currentTurn.reasoning += value;
        liveReasoning = "";
    }

    void receive(JSONObject value) throws JSONException {
        if (value.optString("type").equals("snapshot")) {
            nextPrompts.reset();
            composerState.reset();
            projections = new JSONObject();
            lines.clear();
            seen.clear();
            subagents.clear();
            reasoning = "";
            activity = "";
            live = "";
            running = false;
            currentTurn = null;
            liveReasoning = "";
            oldestSeq = Long.MAX_VALUE;
            hasOlderHistory = value.optBoolean("hasMore", false);
            JSONObject header = value.optJSONObject("header");
            isFork = header != null && header.optBoolean("isSeeded", false);

            JSONArray records = value.optJSONArray("records");
            if (records != null) {
                for (int i = 0; i < records.length(); i++) {
                    JSONObject event = records.getJSONObject(i).optJSONObject("event");
                    if (event != null && event.has("seq")) {
                        oldestSeq = Math.min(oldestSeq, event.optLong("seq", oldestSeq));
                    }
                    consume(event, lines, false);
                }
            }
            JSONObject assistant = value.optJSONObject("assistantStream");
            JSONObject attempt = assistant == null ? null : assistant.optJSONObject("activeAttempt");
            if (attempt != null) {
                running = true;
                live = streamText(attempt.optJSONArray("stream"), "text");
                liveReasoning = streamText(attempt.optJSONArray("stream"), "reasoning");
                reasoning += liveReasoning;
            }
            JSONObject p = value.optJSONObject("projections");
            if (p != null && p.optJSONObject("values") != null) {
                projections = p.getJSONObject("values");
                composerState.restoreFromProjectionValues(projections);
                subagents.clear();
                subagents.addAll(SubagentCore.parseCatalog(projections.optJSONArray("subagentCatalog")));
                JSONObject subInfo = projections.optJSONObject("subagent");
                if (subInfo != null) {
                    String m = subInfo.optString("mode", "");
                    if (!m.isEmpty()) liveSubagentMode = m;
                }
            }
            nextPrompts.restore(projections.optJSONObject("nextPrompts"), running);
        } else if (value.optJSONObject("event") != null) {
            consume(value.getJSONObject("event"), lines, false);
        } else if (value.optString("type").equals("assistant-stream") && value.optJSONObject("frame") != null) {
            JSONObject stream = value.getJSONObject("frame");
            String type = stream.optString("type");
            if (type.equals("start")) {
                live = "";
                running = true;
            } else if (type.equals("chunk")) {
                JSONObject chunk = stream.optJSONObject("chunk");
                if (chunk != null) {
                    if (chunk.optString("type").equals("text-delta")) live += chunk.optString("text");
                    if (chunk.optString("type").equals("reasoning-delta")) {
                        String valueText = chunk.optString("text");
                        reasoning += valueText;
                        liveReasoning += valueText;
                    }
                }
            } else if (type.equals("end")) {
                JSONObject outcome = stream.optJSONObject("outcome");
                if (outcome != null && outcome.optString("kind").equals("abandoned")) {
                    live = "";
                    running = false;
                }
            }
        }
    }

    /** Prepends an older page returned by `session/events` ahead of existing transcript lines. */
    int prependOlderPage(JSONObject page) throws JSONException {
        if (page == null) return 0;
        JSONArray records = page.optJSONArray("records");
        hasOlderHistory = page.optBoolean("hasMore", false);
        if (records == null || records.length() == 0) {
            hasOlderHistory = false;
            return 0;
        }
        List<Line> older = new ArrayList<>();
        Line savedTurn = currentTurn;
        currentTurn = null;
        for (int i = 0; i < records.length(); i++) {
            JSONObject event = records.getJSONObject(i).optJSONObject("event");
            if (event != null && event.has("seq")) {
                oldestSeq = Math.min(oldestSeq, event.optLong("seq", oldestSeq));
            }
            consume(event, older, true);
        }
        currentTurn = savedTurn;
        if (!older.isEmpty()) {
            lines.addAll(0, older);
        }
        return older.size();
    }

    private void consume(JSONObject event, List<Line> target, boolean historicalPage) throws JSONException {
        if (event == null || !event.has("seq") || !seen.add(event.getLong("seq"))) return;
        long seq = event.getLong("seq");
        String type = event.optString("type");
        JSONObject data = event.optJSONObject("data");
        if (data == null) return;
        if (!historicalPage) {
            nextPrompts.consume(type, data);
        }
        if (type.equals("subagent/catalog")) {
            List<SubagentCore.Entry> updated = SubagentCore.upsert(subagents, data);
            subagents.clear();
            subagents.addAll(updated);
            return;
        }
        if (type.equals("model/selection")) {
            projections.put("modelSelection", new JSONObject().put("next", data));
            return;
        }
        if (type.equals("turn/start")) {
            if (!historicalPage) running = true;
            Line turnLine = new Line("turn", "");
            turnLine.seq = seq;
            turnLine.turn = data.optInt("turn", -1);
            turnLine.startedAt = event.optDouble("time", 0);
            currentTurn = turnLine;
            target.add(turnLine);
            return;
        }
        if (type.equals("turn/end")) {
            if (!historicalPage) {
                running = false;
                live = "";
            }
            int turnNum = data.optInt("turn", -1);
            Line match = findTurn(target, turnNum);
            if (match != null) {
                match.endSequence = seq;
                match.endedAt = event.optDouble("time", 0);
                JSONObject reason = data.optJSONObject("reason");
                match.endReason = reason == null ? null : reason.optString("kind", null);
                if (!historicalPage) match.reasoning += liveReasoning;
            }
            if (!historicalPage) liveReasoning = "";
            return;
        }
        if (type.equals("workspace/changes")) {
            Line match = findTurn(target, data.optInt("turn", -1));
            if (match != null) match.changesSequence = seq;
            return;
        }
        if (type.equals("deliverables/presented")) {
            Line match = findTurn(target, data.optInt("turn", -1));
            JSONArray files = data.optJSONArray("files");
            if (match != null && files != null) {
                for (int i = 0; i < files.length(); i++) {
                    JSONObject f = files.optJSONObject(i);
                    String path = f == null ? "" : f.optString("path", "");
                    if (!path.isEmpty() && !match.deliverables.contains(path)) match.deliverables.add(path);
                }
            }
            return;
        }
        if (type.equals("job/registered")) {
            if (ownerSessionId != null && !ownerSessionId.equals(data.optString("owner"))) return;
            String jobId = data.optString("jobId", "");
            JSONObject toolCall = data.optJSONObject("toolCall");
            String rootCallId = toolCall == null ? "" : toolCall.optString("rootCallId", "");
            if (!jobId.isEmpty() && !rootCallId.isEmpty()) {
                for (int i = target.size() - 1; i >= 0; i--) {
                    for (ToolActivity act : target.get(i).activities) {
                        if (act.callId.equals(rootCallId) && !act.jobIds.contains(jobId)) {
                            act.jobIds.add(jobId);
                            return;
                        }
                    }
                }
            }
            return;
        }
        if (type.equals("tool/call")) {
            String name = data.optString("name");
            String callId = data.optString("callId", Long.toString(seq));
            String argsStr = data.optString("arguments", "");
            if (!historicalPage) activity += name + "\n";
            Line turnLine = findTurn(target, data.optInt("turn", -1));
            if (turnLine != null) {
                turnLine.tools.put(callId, "… " + name);
                turnLine.activities.add(new ToolActivity(callId, name, activityCategory(name), extractToolDetail(name, argsStr), argsStr));
            }
            return;
        }
        if (type.equals("tool/result")) {
            JSONObject message = data.optJSONObject("message");
            if (message != null) {
                JSONObject source = message.optJSONObject("source");
                String id = source == null ? message.optString("toolCallId") : source.optString("callId", message.optString("toolCallId"));
                for (int i = target.size() - 1; i >= 0; i--) {
                    Line turnLine = target.get(i);
                    String previous = turnLine.tools.get(id);
                    if (previous != null) {
                        boolean failed = message.optBoolean("isError");
                        boolean cancelled = "aborted".equals(data.optString("status")) || "cancelled".equals(data.optString("status"));
                        StringBuilder out = new StringBuilder();
                        JSONArray blocks = message.optJSONArray("content");
                        if (blocks != null) {
                            for (int j = 0; j < blocks.length(); j++) {
                                JSONObject block = blocks.optJSONObject(j);
                                if (block == null) continue;
                                failed |= block.optBoolean("isError");
                                if ("text".equals(block.optString("type"))) {
                                    if (out.length() > 0) out.append("\n");
                                    out.append(block.optString("text", ""));
                                }
                            }
                        }
                        turnLine.tools.put(id, (failed ? "! " : "✓ ") + previous.substring(2));
                        for (ToolActivity act : turnLine.activities) {
                            if (act.callId.equals(id)) {
                                act.finished = true;
                                act.failed = failed;
                                act.cancelled = cancelled;
                                if (out.length() > 0) act.output = out.toString();
                                break;
                            }
                        }
                        break;
                    }
                }
            }
            return;
        }
        if (type.equals("assistant/attempt")) {
            if (!historicalPage) recordedReasoning(streamText(data.optJSONArray("stream"), "reasoning"));
            return;
        }
        if (!type.equals("user/message") && !type.equals("assistant/message")) return;
        JSONObject source = data.optJSONObject("source");
        if (type.equals("user/message") && source != null && !source.optString("kind").equals("user")) return;
        JSONObject message = type.equals("user/message") ? data : data.optJSONObject("message");
        if (message == null) return;
        JSONArray blocks = message.optJSONArray("content");
        StringBuilder text = new StringBuilder();
        List<AttachmentRef> attachments = new ArrayList<>();
        if (blocks != null) {
            for (int i = 0; i < blocks.length(); i++) {
                JSONObject block = blocks.optJSONObject(i);
                if (block == null) continue;
                String blockType = block.optString("type");
                if ("text".equals(blockType)) {
                    if (text.length() > 0) text.append("\n\n");
                    text.append(block.optString("text"));
                } else if ("reasoning".equals(blockType)) {
                    if (!historicalPage) recordedReasoning(block.optString("text"));
                } else if ("image".equals(blockType)) {
                    JSONObject att = block.optJSONObject("attachment");
                    String attId = att != null ? att.optString("attachmentId", att.optString("id", "")) : block.optString("attachmentId", "");
                    String name = block.optString("name", att != null ? att.optString("name", "图片.jpg") : "图片.jpg");
                    long size = att != null ? att.optLong("bytes", att.optLong("size", 0)) : block.optLong("bytes", 0);
                    String media = block.optString("mediaType", att != null ? att.optString("mediaType", "image/jpeg") : "image/jpeg");
                    attachments.add(new AttachmentRef("image", name, media, size, att != null ? att : block, attId));
                } else if ("file".equals(blockType)) {
                    String name = block.optString("name", block.optString("filename", "附件文件"));
                    long size = block.optLong("bytes", block.optLong("size", 0));
                    attachments.add(new AttachmentRef("file", name, block.optString("mediaType", ""), size, block, block.optString("receiptId", "")));
                }
            }
        }
        if (!historicalPage) recordedReasoning(streamText(data.optJSONArray("stream"), "reasoning"));
        if (text.length() > 0 || !attachments.isEmpty()) {
            Line line = new Line(type.equals("user/message") ? "user" : "assistant", text.toString());
            line.seq = seq;
            line.turn = data.optInt("turn", currentTurn != null ? currentTurn.turn : -1);
            line.messageId = message.isNull("id") ? null : message.optString("id", null);
            line.timestamp = event.optDouble("time", 0);
            line.interrupted = data.optBoolean("interrupted", false);
            line.attachments.addAll(attachments);
            target.add(line);
        }
        if (type.equals("assistant/message") && !historicalPage) live = "";
    }

    private Line findTurn(List<Line> target, int turnNum) {
        if (turnNum >= 0) {
            for (int i = target.size() - 1; i >= 0; i--) {
                Line l = target.get(i);
                if ("turn".equals(l.role) && l.turn == turnNum) return l;
            }
        }
        return currentTurn;
    }

    private static String extractToolDetail(String name, String argsStr) {
        try {
            JSONObject obj = new JSONObject(argsStr);
            for (String key : new String[]{"title", "description", "command", "cmd", "file_path", "path", "query", "pattern"}) {
                String value = obj.optString(key, "");
                if (!value.isEmpty()) return value.length() > 120 ? value.substring(0, 120) : value;
            }
        } catch (Exception ignoredNonJson) {
            // Fall back to tool name.
        }
        return name;
    }

    private static String activityCategory(String name) {
        if ("read".equals(name) || "read_image".equals(name)) return "读取文件";
        if ("grep".equals(name) || "glob".equals(name) || name.endsWith("_inspect")) return "搜索代码";
        if ("write".equals(name) || "edit".equals(name) || "apply_patch".equals(name)) return "修改文件";
        if ("bash".equals(name) || "pwsh".equals(name) || "exec_command".equals(name)
                || "write_stdin".equals(name) || name.startsWith("terminal_")) return "运行命令";
        if ("run_code".equals(name)) return "运行代码";
        if ("web_search".equals(name) || "web_fetch".equals(name)) return "访问网页";
        return "调用工具";
    }

    private static String streamText(JSONArray stream, String kind) {
        StringBuilder text = new StringBuilder();
        if (stream != null) {
            for (int i = 0; i < stream.length(); i++) {
                JSONObject item = stream.optJSONObject(i);
                if (item == null) continue;
                String type = item.optString("type");
                if (type.equals(kind + "-delta")) text.append(item.optString("text"));
                else if (type.equals(kind + "-chunks")) {
                    JSONArray values = item.optJSONArray("texts");
                    if (values != null) {
                        for (int j = 0; j < values.length(); j++) text.append(values.optString(j));
                    }
                }
            }
        }
        return text.toString();
    }
}
