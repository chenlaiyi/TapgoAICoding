package com.tapgo.terminal;

import org.json.JSONObject;
import org.junit.Test;
import static org.junit.Assert.*;

public class ComposerStateTest {
    @Test
    public void foldsProjectionsAndValidatesModes() throws Exception {
        ComposerState cs = new ComposerState();
        cs.restoreFromProjectionValues(new JSONObject("{"
                + "\"title\":\"架构设计\","
                + "\"planMode\":{\"active\":true,\"pending\":false},"
                + "\"goal\":{\"objective\":\"修复全部测试\",\"phase\":\"active\",\"roundsStarted\":2,\"maxRounds\":5},"
                + "\"conversationContinuation\":{\"eligible\":true,\"endingSeq\":42},"
                + "\"contextPressure\":{\"projectedTokens\":85000,\"contextWindow\":100000},"
                + "\"imageLimits\":{\"maxImagesPerMessage\":6,\"maxImageBytes\":5242880,\"maxTotalImageBytes\":15728640}"
                + "}"));
        assertEquals("架构设计", cs.sessionTitle);
        assertTrue(cs.planActive);
        assertEquals("修复全部测试", cs.goalObjective);
        assertEquals(Integer.valueOf(42), cs.continuationEnding);
        assertNotNull(cs.contextUsage);
        assertTrue(cs.contextUsage.isLow());
        assertEquals(15, cs.contextUsage.remainingPercent);
        assertEquals(6, cs.maxImagesPerMessage);

        assertNotNull(ComposerState.validateModeInput(ComposerState.Mode.GOAL, "clear"));
        assertNotNull(ComposerState.validateModeInput(ComposerState.Mode.PLAN, "off"));
        assertNull(ComposerState.validateModeInput(ComposerState.Mode.GOAL, "实现移动端语音朗读"));
    }

    @Test
    public void decodesQueueSnapshotAndLocalizesHostErrors() throws Exception {
        ComposerState.QueueSnapshot snap = ComposerState.QueueSnapshot.parse(new JSONObject("{"
                + "\"running\":true,\"queue\":["
                + "{\"id\":\"q1\",\"placement\":\"queued\",\"content\":[{\"type\":\"text\",\"text\":\"补充一条\"}]},"
                + "{\"id\":\"q2\",\"placement\":\"steering\",\"content\":[{\"type\":\"image\"}]}"
                + "]}"));
        assertNotNull(snap);
        assertTrue(snap.running);
        assertEquals(2, snap.items.size());
        assertFalse(snap.items.get(0).steering);
        assertTrue(snap.items.get(0).editable);
        assertTrue(snap.items.get(1).steering);
        assertFalse(snap.items.get(1).editable);

        assertTrue(ComposerState.localizedHostError("subagent/attachment-invalid", "model does not support image")
                .contains("不支持图片"));
        assertTrue(ComposerState.localizedHostError("session/steer-unavailable", null).contains("未插话"));
    }
}
