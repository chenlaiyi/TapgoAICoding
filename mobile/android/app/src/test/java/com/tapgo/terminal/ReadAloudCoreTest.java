package com.tapgo.terminal;

import org.json.JSONObject;
import org.junit.Test;
import static org.junit.Assert.*;

public class ReadAloudCoreTest {
    @Test
    public void parsesStatusVoicesAndReadingPlan() throws Exception {
        ReadAloudCore.Status status = ReadAloudCore.Status.parse(new JSONObject(
                "{\"state\":\"ready\",\"synthesis\":{\"voices\":[\"stella\",\"tide\"],\"voice\":\"tide\",\"sampleRate\":24000}}"));
        assertNotNull(status);
        assertTrue(status.isReady());
        assertEquals("tide", status.voice);
        assertEquals("海星（女声）", ReadAloudCore.Status.localizedVoiceName("stella"));
        assertEquals("暗潮（男声）", ReadAloudCore.Status.localizedVoiceName("tide"));

        ReadAloudCore.ReadingPlan plan = ReadAloudCore.ReadingPlan.parse(new JSONObject(
                "{\"seq\":5,\"segments\":[{\"start\":0,\"end\":40},{\"start\":40,\"end\":95}],\"dispatchBelowMs\":12000,\"sampleRate\":24000,\"voice\":\"stella\"}"));
        assertNotNull(plan);
        assertEquals(2, plan.segments.size());
        JSONObject req = plan.segmentRequest("sess-1", "msg-1", plan.segments.get(1));
        assertEquals(40, req.getInt("start"));
        assertEquals(95, req.getInt("end"));
        assertEquals("stella", req.getString("voice"));
    }

    @Test
    public void classifiesPassingAndPermanentFailures() {
        ReadAloudCore.Failure passing = ReadAloudCore.Failure.classify("readAloud/synthesis-failed", "rate-limited");
        assertTrue(passing.resumable);
        ReadAloudCore.Failure permanent = ReadAloudCore.Failure.classify("readAloud/synthesis-failed", "quota-exceeded");
        assertFalse(permanent.resumable);
        assertTrue(ReadAloudCore.PcmMath.shouldDispatchNext(10_000, 15_000));
        assertFalse(ReadAloudCore.PcmMath.shouldDispatchNext(20_000, 15_000));
        assertEquals(1000.0, ReadAloudCore.PcmMath.durationMs(48_000, 24_000), 0.01);
    }
}
