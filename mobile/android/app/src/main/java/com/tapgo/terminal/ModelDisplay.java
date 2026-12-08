package com.tapgo.terminal;

import java.util.Locale;

/** Compact model name and optional provider/effort formatting matching iOS. */
final class ModelDisplay {
    private ModelDisplay() {}

    static String name(String display, String modelId) {
        String[] words = display.trim().split("\\s+");
        for (int i = 0; i < words.length; i++) {
            if (words[i].matches("[vV][0-9].*")) {
                StringBuilder value = new StringBuilder();
                for (int j = i; j < words.length; j++) {
                    if (value.length() > 0) value.append(' ');
                    value.append(words[j]);
                }
                return value.toString();
            }
        }
        String[] parts = modelId.split("-");
        StringBuilder value = new StringBuilder();
        for (int i = 0; i < parts.length; i++) {
            String part = parts[i];
            if (i == 0 && part.equalsIgnoreCase("deepseek")) continue;
            if (part.isEmpty()) continue;
            if (value.length() > 0) value.append(' ');
            value.append(part.matches("[vV][0-9].*")
                    ? part.toUpperCase(Locale.ROOT)
                    : part.substring(0, 1).toUpperCase(Locale.ROOT) + part.substring(1));
        }
        return value.length() == 0 ? display : value.toString();
    }

    static String nameWithEffort(String display, String modelId, String effort) {
        String base = name(display, modelId);
        if (effort == null || effort.isEmpty() || "default".equalsIgnoreCase(effort) || "medium".equalsIgnoreCase(effort)) {
            return base;
        }
        return base + " · " + effortLabel(effort);
    }

    static String effortLabel(String effort) {
        if (effort == null) return "";
        switch (effort.toLowerCase(Locale.ROOT)) {
            case "none":
            case "off": return "关闭思考";
            case "low": return "轻度思考";
            case "medium": return "标准思考";
            case "high": return "深度思考";
            case "max":
            case "xhigh": return "极致思考";
            default: return effort;
        }
    }

    static String providerTag(String provider) {
        if ("deepseek-account".equals(provider)) return "账号";
        if ("deepseek".equals(provider) || "deepseek-api".equals(provider)) return "API";
        return provider == null ? "" : provider;
    }
}
