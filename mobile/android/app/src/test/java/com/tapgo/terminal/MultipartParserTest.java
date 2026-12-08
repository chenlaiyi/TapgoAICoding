package com.tapgo.terminal;

import org.junit.Test;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import static org.junit.Assert.*;

public class MultipartParserTest {
    @Test
    public void parsesMultipartMetadataAndBinaryPart() {
        String boundary = "----TapgoBoundary123";
        String payload = "--" + boundary + "\r\n"
                + "Content-Disposition: form-data; name=\"metadata\"\r\n\r\n"
                + "{\"ok\":true}\r\n"
                + "--" + boundary + "\r\n"
                + "Content-Disposition: form-data; name=\"file0\"\r\n\r\n"
                + "hello world\r\n"
                + "--" + boundary + "--\r\n";
        Map<String, byte[]> parts = MultipartParser.parse(
                payload.getBytes(StandardCharsets.UTF_8),
                "multipart/form-data; boundary=" + boundary);
        assertNotNull(parts);
        assertEquals("{\"ok\":true}", new String(parts.get("metadata"), StandardCharsets.UTF_8));
        assertEquals("hello world", new String(parts.get("file0"), StandardCharsets.UTF_8));
    }

    @Test
    public void formatsSizesDurationsAndRelativeTimes() {
        assertEquals("512 B", MultipartParser.formatBytes(512));
        assertEquals("2.0 KB", MultipartParser.formatBytes(2048));
        assertEquals("45 秒", MultipartParser.formatDuration(45));
        assertEquals("2 分 5 秒", MultipartParser.formatDuration(125));
        long now = 1_700_000_000_000L;
        assertEquals("刚刚", MultipartParser.relativeTime(now - 20_000L, now));
        assertEquals("5 分钟前", MultipartParser.relativeTime(now - 300_000L, now));
        assertEquals("3 小时前", MultipartParser.relativeTime(now - 10_800_000L, now));
    }
}
