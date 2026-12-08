package com.tapgo.terminal;

import java.net.URI;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;

/** Authenticated HTTPS or LAN HTTP pairing link with optional HTTPS fallback route; never log raw URLs. */
public final class PairingLink {
    public final String origin;
    public final String url;
    public final String name;
    /** Optional HTTPS relay pairing URL carried in `?fallback=...` when primary is LAN HTTP. */
    public final String fallbackUrl;

    private PairingLink(String origin, String url, String name, String fallbackUrl) {
        this.origin = origin;
        this.url = url;
        this.name = name;
        this.fallbackUrl = fallbackUrl;
    }

    /** Parse an authenticated HTTPS or LAN HTTP link, or a dsh-mobile:// deep link. */
    public static PairingLink parse(String value) {
        try {
            URI uri = new URI(value.trim());
            if ("dsh-mobile".equals(uri.getScheme())) {
                String nested = query(uri).get("url");
                if (nested == null) throw new IllegalArgumentException();
                uri = new URI(nested);
            }
            if (!isSupportedOriginUri(uri)) throw new IllegalArgumentException();
            Map<String, String> params = query(uri);
            String token = params.get("token");
            if (token == null || token.trim().isEmpty()) throw new IllegalArgumentException();
            String origin = canonicalOrigin(uri);
            String name = params.getOrDefault("name", uri.getHost()).trim();
            if (name.isEmpty()) name = uri.getHost();
            if (name.length() > 80) name = name.substring(0, 80);

            String fallback = null;
            String rawFallback = params.get("fallback");
            if (rawFallback != null && !rawFallback.trim().isEmpty()) {
                try {
                    URI fbUri = new URI(rawFallback.trim());
                    if (isSupportedOriginUri(fbUri) && !uri.getHost().equalsIgnoreCase(fbUri.getHost())) {
                        fallback = fbUri.toASCIIString();
                    }
                } catch (Exception ignoredInvalidFallback) {
                    // Ignore malformed fallback parameter rather than rejecting a valid primary pairing link.
                }
            }
            return new PairingLink(origin, uri.toASCIIString(), name, fallback);
        } catch (Exception exception) {
            throw new IllegalArgumentException("Invalid pairing link");
        }
    }

    /** Whether a URI uses HTTPS anywhere, or plain HTTP strictly on a local-network host. */
    public static boolean isSupportedOriginUri(URI uri) {
        if (uri == null || uri.getHost() == null || uri.getHost().isEmpty()
                || uri.getUserInfo() != null || uri.getFragment() != null
                || uri.getPort() == 0 || uri.getPort() > 65535
                || !(uri.getPath().isEmpty() || uri.getPath().equals("/"))) {
            return false;
        }
        String scheme = uri.getScheme();
        if ("https".equals(scheme)) return true;
        return "http".equals(scheme) && isLocalNetworkHost(uri.getHost());
    }

    /** Whether a hostname targets loopback, RFC1918 private IPv4, link-local IPv4, .local, or ULA/link-local IPv6. */
    public static boolean isLocalNetworkHost(String hostname) {
        if (hostname == null || hostname.isEmpty()) return false;
        String host = hostname.toLowerCase(Locale.ROOT);
        if (host.equals("localhost") || host.equals("[::1]") || host.equals("::1")) return true;
        if (host.endsWith(".local")) return true;
        String[] parts = host.split("\\.");
        if (parts.length == 4) {
            try {
                int a = Integer.parseInt(parts[0]);
                int b = Integer.parseInt(parts[1]);
                int c = Integer.parseInt(parts[2]);
                int d = Integer.parseInt(parts[3]);
                if (a < 0 || a > 255 || b < 0 || b > 255 || c < 0 || c > 255 || d < 0 || d > 255) return false;
                if (a == 10 || a == 127) return true;
                if (a == 192 && b == 168) return true;
                if (a == 169 && b == 254) return true;
                if (a == 172 && b >= 16 && b <= 31) return true;
            } catch (NumberFormatException ignoredNonNumeric) {
                return false;
            }
            return false;
        }
        if (host.startsWith("[") && host.endsWith("]")) {
            String literal = host.substring(1, host.length() - 1);
            return literal.startsWith("fc") || literal.startsWith("fd")
                    || literal.startsWith("fe8") || literal.startsWith("fe9")
                    || literal.startsWith("fea") || literal.startsWith("feb");
        }
        return false;
    }

    /** Canonical scheme://host[:port] identity for a validated pairing URI. */
    public static String canonicalOrigin(URI uri) {
        try {
            return new URI(uri.getScheme().toLowerCase(Locale.ROOT), null,
                    uri.getHost().toLowerCase(Locale.ROOT), uri.getPort(), "", null, null).toString();
        } catch (Exception exception) {
            throw new IllegalArgumentException("Invalid origin", exception);
        }
    }

    /** Extracts origin from any pairing URL string, or returns fallbackOrigin when unparseable. */
    public static String originOf(String url, String fallbackOrigin) {
        try {
            return canonicalOrigin(new URI(url));
        } catch (Exception exception) {
            return fallbackOrigin;
        }
    }

    /** Converts http(s)://... origin to ws(s)://... for /api/remote.mux WebSockets. */
    public static String webSocketOrigin(String origin) {
        if (origin != null && origin.startsWith("http://")) {
            return "ws://" + origin.substring("http://".length());
        }
        if (origin != null && origin.startsWith("https://")) {
            return "wss://" + origin.substring("https://".length());
        }
        return origin;
    }

    /** Compare scheme, host and effective port without trusting a string prefix. */
    public static boolean sameOrigin(String origin, String destination) {
        try {
            URI a = URI.create(origin);
            URI b = URI.create(destination);
            if (a.getScheme() == null || b.getScheme() == null || !a.getScheme().equalsIgnoreCase(b.getScheme())) {
                return false;
            }
            if (!"https".equalsIgnoreCase(b.getScheme()) && !("http".equalsIgnoreCase(b.getScheme()) && isLocalNetworkHost(b.getHost()))) {
                return false;
            }
            int defaultPort = "http".equalsIgnoreCase(a.getScheme()) ? 80 : 443;
            int portA = a.getPort() < 0 ? defaultPort : a.getPort();
            int portB = b.getPort() < 0 ? defaultPort : b.getPort();
            return b.getUserInfo() == null
                    && a.getHost() != null && b.getHost() != null
                    && a.getHost().equalsIgnoreCase(b.getHost())
                    && portA == portB;
        } catch (Exception exception) {
            return false;
        }
    }

    private static Map<String, String> query(URI uri) throws java.io.UnsupportedEncodingException {
        Map<String, String> values = new LinkedHashMap<>();
        if (uri.getRawQuery() == null) return values;
        for (String part : uri.getRawQuery().split("&")) {
            if (part.isEmpty()) continue;
            String[] pair = part.split("=", 2);
            String key = URLDecoder.decode(pair[0], StandardCharsets.UTF_8.name());
            if (values.containsKey(key)) throw new IllegalArgumentException();
            values.put(key, pair.length == 2 ? URLDecoder.decode(pair[1], StandardCharsets.UTF_8.name()) : "");
        }
        return values;
    }
}
