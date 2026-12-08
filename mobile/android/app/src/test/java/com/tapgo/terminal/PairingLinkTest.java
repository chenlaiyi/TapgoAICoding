package com.tapgo.terminal;

import org.junit.Test;
import static org.junit.Assert.*;

public class PairingLinkTest {
    @Test
    public void directAndDeepLinksPreserveOriginAndName() {
        PairingLink link = PairingLink.parse("https://work.example:8443/?token=fixture&name=Office%20PC");
        assertEquals("https://work.example:8443", link.origin);
        assertEquals("Office PC", link.name);
        assertEquals(link.url, PairingLink.parse("dsh-mobile://?url=https%3A%2F%2Fwork.example%3A8443%2F%3Ftoken%3Dfixture%26name%3DOffice%2520PC").url);
    }

    @Test
    public void refusesUntrustedPairingForms() {
        String[] invalid = {
                "http://work.example/?token=fixture",
                "https://user@work.example/?token=fixture",
                "https://work.example/path?token=fixture",
                "https://work.example/?token=",
                "https://work.example/?token=a&token=b",
                "https://work.example/?token=x#fragment",
                "javascript:alert(1)",
                "dsh-mobile://?url=ftp%3A%2F%2Fwork.example"
        };
        for (String value : invalid) {
            try {
                PairingLink.parse(value);
                fail(value);
            } catch (IllegalArgumentException expected) {
                // Expected rejection.
            }
        }
    }

    @Test
    public void navigationComparesAuthority() {
        assertTrue(PairingLink.sameOrigin("https://work.example", "https://work.example:443/api"));
        assertFalse(PairingLink.sameOrigin("https://work.example", "https://work.example.evil.test/"));
        assertFalse(PairingLink.sameOrigin("https://work.example", "https://work.example:8443/"));
        assertFalse(PairingLink.sameOrigin("https://work.example", "https://user@work.example/"));
        assertFalse(PairingLink.sameOrigin("https://work.example", "file:///tmp/data"));
    }

    @Test
    public void supportsLanHttpAndHttpsFallbackDualRoute() {
        String raw = "http://192.168.31.100:19389/?token=lan123&name=Home%20Mac&fallback=https%3A%2F%2Fabc.remote.itapgo.com%2F%3Ftoken%3Drelay456";
        PairingLink link = PairingLink.parse(raw);
        assertEquals("http://192.168.31.100:19389", link.origin);
        assertEquals("Home Mac", link.name);
        assertEquals("https://abc.remote.itapgo.com/?token=relay456", link.fallbackUrl);
        assertTrue(PairingLink.sameOrigin("http://192.168.31.100:19389", "http://192.168.31.100:19389/api/session/list"));
        assertFalse(PairingLink.sameOrigin("http://192.168.31.100:19389", "https://192.168.31.100:19389/"));
        assertEquals("ws://192.168.31.100:19389", PairingLink.webSocketOrigin("http://192.168.31.100:19389"));
        assertEquals("wss://abc.remote.itapgo.com", PairingLink.webSocketOrigin("https://abc.remote.itapgo.com"));
    }

    @Test
    public void recognizesPrivateAndLocalHostsOnly() {
        assertTrue(PairingLink.isLocalNetworkHost("192.168.1.5"));
        assertTrue(PairingLink.isLocalNetworkHost("10.0.2.2"));
        assertTrue(PairingLink.isLocalNetworkHost("172.16.0.9"));
        assertTrue(PairingLink.isLocalNetworkHost("127.0.0.1"));
        assertTrue(PairingLink.isLocalNetworkHost("macbook.local"));
        assertFalse(PairingLink.isLocalNetworkHost("172.32.0.1"));
        assertFalse(PairingLink.isLocalNetworkHost("example.com"));
        assertFalse(PairingLink.isLocalNetworkHost("139.9.61.199"));
    }
}
