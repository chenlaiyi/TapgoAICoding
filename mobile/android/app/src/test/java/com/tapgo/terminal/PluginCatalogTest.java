package com.tapgo.terminal;

import org.junit.Test;
import java.util.Collections;
import static org.junit.Assert.*;

public class PluginCatalogTest {
    @Test
    public void mapsOfficialBundlesAndImInstallOffer() {
        PluginCatalog.Presentation voice = PluginCatalog.presentation(PluginCatalog.VOICE_INPUT_BUNDLE, "");
        assertEquals(PluginCatalog.Category.VOICE_AND_SPEECH, voice.category);
        assertTrue(voice.experimental);

        PluginCatalog.Presentation im = PluginCatalog.presentation(PluginCatalog.IM_BUNDLE, "");
        assertEquals(PluginCatalog.Category.IM_AND_CONNECTORS, im.category);
        assertNotNull(im.configHint);
        assertTrue(im.configHint.contains("DSH_FEISHU_APP_ID"));

        assertTrue(PluginCatalog.shouldOfferImInstall(Collections.emptySet()));
        assertFalse(PluginCatalog.shouldOfferImInstall(Collections.singleton(PluginCatalog.IM_BUNDLE)));
    }
}
