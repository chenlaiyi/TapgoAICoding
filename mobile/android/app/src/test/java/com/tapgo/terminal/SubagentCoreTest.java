package com.tapgo.terminal;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;
import java.util.List;
import static org.junit.Assert.*;

public class SubagentCoreTest {
    @Test
    public void parsesUpsertsAndBuildsSubagentWireArgs() throws Exception {
        List<SubagentCore.Entry> entries = SubagentCore.parseCatalog(new JSONArray(
                "[{\"childId\":\"c-1\",\"name\":\"Code Reviewer\",\"mode\":\"continuable\",\"childCreatedAt\":1000},"
                + "{\"childId\":\"c-2\",\"label\":\"One Shot\",\"mode\":\"one-shot\"},"
                + "{\"childId\":\"c-3\",\"label\":\"External\",\"mode\":\"external\"}]"));
        assertEquals(3, entries.size());
        assertEquals("Code Reviewer", entries.get(0).displayName());

        SubagentCore.Context continuable = SubagentCore.Context.from(entries.get(0), "parent-1");
        assertNotNull(continuable);
        assertTrue(continuable.isContinuable());
        assertFalse(continuable.isReadOnly());
        assertEquals("子智能体 · 可续接", continuable.headerBadge());

        SubagentCore.Context oneShot = SubagentCore.Context.from(entries.get(1), "parent-1");
        assertNotNull(oneShot);
        assertTrue(oneShot.isReadOnly());
        assertTrue(oneShot.readOnlyNotice().contains("单次任务"));

        assertNull(SubagentCore.Context.from(entries.get(2), "parent-1"));

        List<SubagentCore.Entry> updated = SubagentCore.upsert(entries,
                new JSONObject("{\"childId\":\"c-1\",\"name\":\"Renamed Reviewer\",\"mode\":\"one-shot\"}"));
        assertEquals(3, updated.size());
        assertEquals("Renamed Reviewer", updated.get(0).displayName());
        assertEquals("one-shot", updated.get(0).mode);

        JSONObject promptArgs = SubagentCore.promptArgs("c-1", "req-1", "steer",
                new JSONArray("[{\"type\":\"text\",\"text\":\"继续\"}]"), "Asia/Shanghai");
        assertEquals("c-1", promptArgs.getJSONObject("request").getString("childSessionId"));
        assertEquals("steer", promptArgs.getJSONObject("request").getString("delivery"));
    }
}
