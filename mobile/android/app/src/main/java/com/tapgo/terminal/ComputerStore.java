package com.tapgo.terminal;

import android.content.Context;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import org.json.JSONArray;
import org.json.JSONObject;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.ArrayList;
import java.util.List;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/** Device-local pairing records encrypted with a non-exportable Android Keystore key, with LAN/relay route state. */
final class ComputerStore {
    static final class Computer {
        /** Preferred origin; stable identity for preferences and saved lists. */
        final String origin;
        /** Preferred pairing URL (often LAN HTTP on port 19389). */
        final String url;
        final String sourceName;
        /** Optional HTTPS relay pairing URL carrying the same token. */
        final String fallbackUrl;
        /** Active dialed URL when failed over to fallback; null keeps preferred route. */
        String activeUrl;
        String customName;

        Computer(PairingLink link, String customName, String fallbackUrlOverride, String activeUrl) {
            this.origin = link.origin;
            this.url = link.url;
            this.sourceName = link.name;
            this.customName = customName;
            this.fallbackUrl = fallbackUrlOverride != null ? fallbackUrlOverride : link.fallbackUrl;
            this.activeUrl = activeUrl;
        }

        Computer(PairingLink link, String customName) {
            this(link, customName, link.fallbackUrl, null);
        }

        String name() { return customName == null ? sourceName : customName; }

        /** The pairing URL dialed right now (fallback if switched, otherwise preferred). */
        String connectionUrl() { return activeUrl != null ? activeUrl : url; }

        /** Origin matching connectionUrl(). */
        String activeOrigin() { return PairingLink.originOf(connectionUrl(), origin); }

        boolean usingFallback() { return activeUrl != null; }

        boolean switchToFallback() {
            if (usingFallback() || fallbackUrl == null || fallbackUrl.equals(url)) return false;
            activeUrl = fallbackUrl;
            return true;
        }

        boolean restorePreferred() {
            if (!usingFallback()) return false;
            activeUrl = null;
            return true;
        }
    }

    final List<Computer> computers = new ArrayList<>();
    String active;
    private final Context context;
    private static final String KEY = "tapgo.pairing.v1";

    ComputerStore(Context context) throws Exception {
        this.context = context;
        String encoded = context.getSharedPreferences("connections", 0).getString("encrypted", null);
        if (encoded == null) return;
        JSONObject envelope = new JSONObject(encoded);
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(128, Base64.decode(envelope.getString("iv"), Base64.NO_WRAP)));
        JSONObject data = new JSONObject(new String(cipher.doFinal(Base64.decode(envelope.getString("data"), Base64.NO_WRAP)), StandardCharsets.UTF_8));
        JSONArray rows = data.getJSONArray("computers");
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.getJSONObject(i);
            PairingLink parsed = PairingLink.parse(row.getString("url"));
            String customName = row.isNull("name") ? null : row.optString("name", null);
            String fallback = row.isNull("fallbackUrl") ? parsed.fallbackUrl : row.optString("fallbackUrl", parsed.fallbackUrl);
            String activeUrl = row.isNull("activeUrl") ? null : row.optString("activeUrl", null);
            computers.add(new Computer(parsed, customName, fallback, activeUrl));
        }
        active = data.isNull("active") ? null : data.optString("active", null);
        if (current() == null) active = null;
    }

    Computer current() {
        for (Computer c : computers) if (c.origin.equals(active)) return c;
        return null;
    }

    void pair(PairingLink link) throws Exception {
        Computer previous = null;
        for (Computer c : computers) if (c.origin.equals(link.origin)) previous = c;
        computers.remove(previous);
        computers.add(new Computer(link, previous == null ? null : previous.customName));
        active = link.origin;
        save();
    }

    void save() throws Exception {
        JSONArray rows = new JSONArray();
        for (Computer c : computers) {
            rows.put(new JSONObject()
                    .put("url", c.url)
                    .put("name", c.customName == null ? JSONObject.NULL : c.customName)
                    .put("fallbackUrl", c.fallbackUrl == null ? JSONObject.NULL : c.fallbackUrl)
                    .put("activeUrl", c.activeUrl == null ? JSONObject.NULL : c.activeUrl));
        }
        byte[] plain = new JSONObject()
                .put("active", active == null ? JSONObject.NULL : active)
                .put("computers", rows)
                .toString()
                .getBytes(StandardCharsets.UTF_8);
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key());
        String encoded = new JSONObject()
                .put("iv", Base64.encodeToString(cipher.getIV(), Base64.NO_WRAP))
                .put("data", Base64.encodeToString(cipher.doFinal(plain), Base64.NO_WRAP))
                .toString();
        if (!context.getSharedPreferences("connections", 0).edit().putString("encrypted", encoded).commit()) {
            throw new java.io.IOException("Pairing persistence failed");
        }
    }

    private SecretKey key() throws Exception {
        KeyStore store = KeyStore.getInstance("AndroidKeyStore");
        store.load(null);
        if (store.containsAlias(KEY)) return (SecretKey) store.getKey(KEY, null);
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build());
        return generator.generateKey();
    }
}
