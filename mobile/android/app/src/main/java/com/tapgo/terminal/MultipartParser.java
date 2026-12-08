package com.tapgo.terminal;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Calendar;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;

/** Multipart/form-data response parser and concise Chinese formatting utilities. */
final class MultipartParser {
    private MultipartParser() {}

    static Map<String, byte[]> parse(byte[] body, String contentType) {
        if (body == null || contentType == null) return null;
        String boundary = extractBoundary(contentType);
        if (boundary == null || boundary.isEmpty()) return null;
        byte[] marker = ("--" + boundary).getBytes(StandardCharsets.US_ASCII);
        Map<String, byte[]> parts = new LinkedHashMap<>();
        int pos = indexOf(body, marker, 0);
        if (pos < 0) return null;
        while (pos >= 0) {
            pos += marker.length;
            if (pos + 2 <= body.length && body[pos] == '-' && body[pos + 1] == '-') break;
            if (pos + 2 <= body.length && body[pos] == '\r' && body[pos + 1] == '\n') pos += 2;
            int headerEnd = indexOf(body, new byte[]{'\r', '\n', '\r', '\n'}, pos);
            if (headerEnd < 0) return null;
            String headers = new String(body, pos, headerEnd - pos, StandardCharsets.UTF_8);
            String name = extractPartName(headers);
            int contentStart = headerEnd + 4;
            int nextMarker = indexOf(body, marker, contentStart);
            if (nextMarker < 0) return null;
            int contentEnd = nextMarker;
            if (contentEnd >= 2 && body[contentEnd - 2] == '\r' && body[contentEnd - 1] == '\n') {
                contentEnd -= 2;
            }
            if (name != null && !name.isEmpty() && contentEnd >= contentStart) {
                parts.put(name, Arrays.copyOfRange(body, contentStart, contentEnd));
            }
            pos = nextMarker;
        }
        return parts;
    }

    private static String extractBoundary(String contentType) {
        for (String segment : contentType.split(";")) {
            String trimmed = segment.trim();
            if (trimmed.toLowerCase(Locale.ROOT).startsWith("boundary=")) {
                String value = trimmed.substring("boundary=".length()).trim();
                if (value.startsWith("\"") && value.endsWith("\"") && value.length() >= 2) {
                    value = value.substring(1, value.length() - 1);
                }
                return value;
            }
        }
        return null;
    }

    private static String extractPartName(String headers) {
        for (String line : headers.split("\r\n")) {
            if (line.toLowerCase(Locale.ROOT).startsWith("content-disposition:")) {
                for (String token : line.split(";")) {
                    String trimmed = token.trim();
                    if (trimmed.toLowerCase(Locale.ROOT).startsWith("name=")) {
                        String val = trimmed.substring("name=".length()).trim();
                        if (val.startsWith("\"") && val.endsWith("\"") && val.length() >= 2) {
                            return val.substring(1, val.length() - 1);
                        }
                        return val;
                    }
                }
            }
        }
        return null;
    }

    private static int indexOf(byte[] haystack, byte[] needle, int from) {
        outer:
        for (int i = Math.max(0, from); i <= haystack.length - needle.length; i++) {
            for (int j = 0; j < needle.length; j++) {
                if (haystack[i + j] != needle[j]) continue outer;
            }
            return i;
        }
        return -1;
    }

    static String formatBytes(long bytes) {
        long safe = Math.max(0, bytes);
        if (safe < 1024) return safe + " B";
        if (safe < 1024 * 1024) return String.format(Locale.US, "%.1f KB", safe / 1024.0);
        return String.format(Locale.US, "%.1f MB", safe / (1024.0 * 1024.0));
    }

    static String formatDuration(long seconds) {
        long safe = Math.max(0, seconds);
        if (safe < 60) return safe + " 秒";
        long minutes = safe / 60;
        long rem = safe % 60;
        if (minutes < 60) return rem == 0 ? (minutes + " 分") : (minutes + " 分 " + rem + " 秒");
        long hours = minutes / 60;
        long remMin = minutes % 60;
        return remMin == 0 ? (hours + " 小时") : (hours + " 小时 " + remMin + " 分");
    }

    static String relativeTime(double updatedAtMs, long nowMs) {
        if (Double.isNaN(updatedAtMs) || Double.isInfinite(updatedAtMs) || updatedAtMs <= 0) return "";
        long diffMs = Math.max(0, nowMs - (long) updatedAtMs);
        long minutes = diffMs / 60_000;
        if (minutes < 1) return "刚刚";
        if (minutes < 60) return minutes + " 分钟前";
        long hours = minutes / 60;
        if (hours < 24) return hours + " 小时前";
        Calendar target = Calendar.getInstance();
        target.setTimeInMillis((long) updatedAtMs);
        Calendar now = Calendar.getInstance();
        now.setTimeInMillis(nowMs);
        if (now.get(Calendar.YEAR) == target.get(Calendar.YEAR)) {
            return String.format(Locale.US, "%d/%d", target.get(Calendar.MONTH) + 1, target.get(Calendar.DAY_OF_MONTH));
        }
        return String.format(Locale.US, "%d/%d/%d", target.get(Calendar.YEAR), target.get(Calendar.MONTH) + 1, target.get(Calendar.DAY_OF_MONTH));
    }
}
