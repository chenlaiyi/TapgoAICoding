import XCTest
import Foundation

let cases: [(String, () -> (XCTestCase, () throws -> Void))] = [
    ("catalog/keeps-levels", {
        let t = MobileModelCatalogTests()
        return (t, { t.testCatalogKeepsReasoningLevelsAndDescriptions() })
    }),
    ("catalog/skips-incomplete", {
        let t = MobileModelCatalogTests()
        return (t, { t.testCatalogSkipsIncompleteRoutes() })
    }),
    ("catalog/real-changes", {
        let t = MobileModelCatalogTests()
        return (t, { t.testSelectionNeedsARequestOnlyForRealChanges() })
    }),
    ("catalog/no-levels", {
        let t = MobileModelCatalogTests()
        return (t, { t.testRouteWithoutReasoningIgnoresLevels() })
    }),
    ("catalog/effort-name", {
        let t = MobileModelCatalogTests()
        return (t, { t.testEffortNameRequiresADeclaredLevel() })
    }),
    ("submission/can-retry", {
        let t = MobilePendingSubmissionTests()
        return (t, { t.testCanRetryOrdinaryPromptAfterDispatch() })
    }),
    ("submission/plan-goal-retry", {
        let t = MobilePendingSubmissionTests()
        return (t, { t.testPlanAndGoalCanRetryOnlyBeforeDispatch() })
    }),
    ("submission/prep-vs-unknown", {
        let t = MobilePendingSubmissionTests()
        return (t, { t.testPreparationFailureIsDistinctFromUnknownDelivery() })
    }),
    ("preference/round-trip", {
        let t = MobileModelPreferenceTests()
        return (t, { t.testEffortRoundTripsWithTheRoute() })
    }),
    ("preference/clears-stale", {
        let t = MobileModelPreferenceTests()
        return (t, { t.testSavingWithoutEffortClearsAStaleLevel() })
    }),
    ("preference/per-computer", {
        let t = MobileModelPreferenceTests()
        return (t, { t.testComputersKeepSeparateSelections() })
    }),
    ("thumbnail/downsample", {
        let t = MobileImageThumbnailTests()
        return (t, { t.testDownsamplesTheLongestEdgeAndKeepsTheAspectRatio() })
    }),
    ("thumbnail/small", {
        let t = MobileImageThumbnailTests()
        return (t, { t.testSmallImagesKeepTheirSize() })
    }),
    ("thumbnail/unreadable", {
        let t = MobileImageThumbnailTests()
        return (t, { t.testUnreadableBytesAreRejected() })
    }),
    ("address/https-and-lan", {
        let t = MobileConnectionAddressTests()
        return (t, { try t.testAcceptsHTTPSAnywhereAndHTTPOnTheLocalNetwork() })
    }),
    ("address/public-http", {
        let t = MobileConnectionAddressTests()
        return (t, { try t.testRejectsPublicHTTPAndMalformedPaths() })
    }),
    ("address/identity", {
        let t = MobileConnectionAddressTests()
        return (t, { try t.testIdentityKeepsTheSchemeAndPort() })
    }),
    ("address/ws-scheme", {
        let t = MobileConnectionAddressTests()
        return (t, { try t.testWebSocketSchemeFollowsTheOrigin() })
    }),
    ("failover/route-failures", {
        let t = MobileFailoverTests()
        return (t, { t.testTransportFailuresSwitchRoutes() })
    }),
    ("failover/protocol-keeps-route", {
        let t = MobileFailoverTests()
        return (t, { t.testProtocolAndAuthFailuresKeepTheRoute() })
    }),
    ("code/short", {
        let t = MobileCodePreviewTests()
        return (t, { t.testShortBlocksStayWhole() })
    }),
    ("code/collapse", {
        let t = MobileCodePreviewTests()
        return (t, { t.testLongBlocksCollapseAndExpand() })
    }),
    ("code/limit", {
        let t = MobileCodePreviewTests()
        return (t, { t.testZeroLimitDisablesCollapsing() })
    }),
    ("holdback/fence", {
        let t = MobileStreamFenceTests()
        return (t, { t.testPipesInsideAnOpenCodeFenceAreNotHeld() })
    }),
    ("holdback/closed-fence", {
        let t = MobileStreamFenceTests()
        return (t, { t.testClosedFenceThenTableStillHolds() })
    }),
    ("holdback/unfinished", {
        let t = MobileStreamTableHoldbackTests()
        return (t, { t.testHoldsBackAnUnfinishedTrailingTable() })
    }),
    ("holdback/complete", {
        let t = MobileStreamTableHoldbackTests()
        return (t, { t.testShowsACompletedTableAfterABlankLine() })
    }),
    ("holdback/newline", {
        let t = MobileStreamTableHoldbackTests()
        return (t, { t.testSingleTrailingNewlineKeepsTheTableHeld() })
    }),
    ("holdback/whole", {
        let t = MobileStreamTableHoldbackTests()
        return (t, { t.testWholeTableWaitsForItsBlock() })
    }),
    ("preview/short", {
        let t = MobileStreamPreviewTests()
        return (t, { t.testShortTextIsUnchanged() })
    }),
    ("preview/tail", {
        let t = MobileStreamPreviewTests()
        return (t, { t.testLongTextKeepsTheNewestTail() })
    }),
    ("preview/limit", {
        let t = MobileStreamPreviewTests()
        return (t, { t.testNonPositiveLimitDisablesBounding() })
    }),
    ("changes/categories", {
        let t = MobileChangesFilterTests()
        return (t, { t.testAllFilesAndDeliverablesAreSeparated() })
    }),
    ("changes/search", {
        let t = MobileChangesFilterTests()
        return (t, { t.testSearchFiltersOnPathAndDisplay() })
    }),
    ("changes/suffix", {
        let t = MobileChangesFilterTests()
        return (t, { t.testDeliverableMatchingAcceptsAbsoluteSuffixes() })
    }),
    ("voice-punctuation/pause", {
        let t = MobileVoicePunctuationTests()
        return (t, { t.testPauseBecomesCommaAndEndsWithFullStop() })
    }),
    ("voice-punctuation/keep", {
        let t = MobileVoicePunctuationTests()
        return (t, { t.testKeepsRecognizerPunctuation() })
    }),
    ("voice-punctuation/fallback", {
        let t = MobileVoicePunctuationTests()
        return (t, { t.testFallbackGetsOnlyFinalStop() })
    }),
    ("deliverables/same-file", {
        let t = MobileDeliverablesTests()
        return (t, { t.testDeduplicatesAbsoluteDeliverableAgainstRelativeLink() })
    }),
    ("deliverables/list", {
        let t = MobileDeliverablesTests()
        return (t, { t.testDeduplicatesAndNamesDeliverables() })
    }),
    ("deliverables/links", {
        let t = MobileDeliverablesTests()
        return (t, { t.testExtractsLocalMarkdownFileLinks() })
    }),
    ("deliverables/merge", {
        let t = MobileDeliverablesTests()
        return (t, { t.testMergesDeliverablesWithLinksAndSkipsNonFiles() })
    }),
    ("subagent/catalog", {
        let t = MobileSubagentCatalogTests()
        return (t, { t.testParsesProjectionRowsAndLiveCatalogEvents() })
    }),
    ("subagent/running", {
        let t = MobileSubagentCatalogTests()
        return (t, { t.testDelegationRunningMatchesTheDescription() })
    }),
    ("notification/preview", {
        let t = MobileNotificationTextTests()
        return (t, { t.testPreviewCollapsesWhitespaceAndTruncates() })
    }),
    ("notification/completed", {
        let t = MobileNotificationTextTests()
        return (t, { t.testCompletedUsesReplyOrFallback() })
    }),
    ("notification/context", {
        let t = MobileNotificationTextTests()
        return (t, { t.testFailedAndApprovalHaveContext() })
    }),
    ("duration/text", {
        let t = MobileDurationTests()
        return (t, { t.testFormatsSecondsMinutesAndHours() })
    }),
    ("process/symbol", {
        let t = MobileProcessLabelTests()
        return (t, { t.testSymbolUsesTheDominantCategory() })
    }),
    ("process/running-analysis", {
        let t = MobileProcessLabelTests()
        return (t, { t.testRunningWithoutToolsShowsAnalysis() })
    }),
    ("process/computer", {
        let t = MobileProcessLabelTests()
        return (t, { t.testComputerUseToolsUseHumanLabels() })
    }),
    ("process/counted", {
        let t = MobileProcessLabelTests()
        return (t, { t.testCountedTitleAggregatesSearchesAndCommands() })
    }),
    ("process/counted-running", {
        let t = MobileProcessLabelTests()
        return (t, { t.testCountedTitleKeepsCountsAndAppendsRunningCommand() })
    }),
    ("process/counted-fallback", {
        let t = MobileProcessLabelTests()
        return (t, { t.testCountedTitleFallsBackWhenNothingRan() })
    }),
    ("next-prompts/actionable", {
        let t = MobileNextPromptsTests()
        return (t, { t.testPicksOneActionableNonQuestionPrompt() })
    }),
    ("next-prompts/echo", {
        let t = MobileNextPromptsTests()
        return (t, { t.testEchoedUserMessageIsNotPrefilled() })
    }),
    ("next-prompts/prefill", {
        let t = MobileNextPromptsTests()
        return (t, { t.testPrefillOnceAndSwitchWithoutDuplicatingRecommendations() })
    }),
    ("next-prompts/turn", {
        let t = MobileNextPromptsTests()
        return (t, { t.testRecommendationsFollowTheirTurnAndNeverReplaceDraftText() })
    }),
    ("next-prompts/inline", {
        let t = MobileNextPromptsTests()
        return (t, { t.testInlineSuggestionPrefersActionableAndSkipsEchoes() })
    }),
    ("composer/pending", {
        let t = MobileComposerStateTests()
        return (t, { t.testPlanPendingAndGoalRoundsAreProjected() })
    }),
    ("browser/labels", {
        let t = MobileFileBrowserTests()
        return (t, { t.testBuildsReadableEntryLabels() })
    }),
    ("browser/filter", {
        let t = MobileFileBrowserTests()
        return (t, { t.testFiltersByNameAndMapsHostCodes() })
    }),
    ("browser/paths", {
        let t = MobileFileBrowserTests()
        return (t, { t.testJoinsAndWalksPaths() })
    }),
    ("browser/sort", {
        let t = MobileFileBrowserTests()
        return (t, { t.testSortsDirectoriesBeforeFilesByName() })
    }),
    ("browser/decode", {
        let t = MobileFileBrowserTests()
        return (t, { try t.testDecodesTheHostListing() })
    }),
    ("code-expansion/round-trip", {
        let t = MobileCodeExpansionStoreTests()
        return (t, { t.testRoundTripsPerConversation() })
    }),
    ("code-expansion/cap", {
        let t = MobileCodeExpansionStoreTests()
        return (t, { t.testKeepsABoundedNumberOfBlocks() })
    }),
    ("code-expansion/clear", {
        let t = MobileCodeExpansionStoreTests()
        return (t, { t.testClearingRemovesTheKey() })
    }),
    ("collapse/round-trip", {
        let t = MobileProjectCollapseStoreTests()
        return (t, { t.testRoundTripsPerComputer() })
    }),
    ("collapse/clears", {
        let t = MobileProjectCollapseStoreTests()
        return (t, { t.testEmptySetClearsTheKey() })
    }),
    ("collapse/isolated", {
        let t = MobileProjectCollapseStoreTests()
        return (t, { t.testClearRemovesOnlyOneComputer() })
    }),
    ("process/categories", {
        let t = MobileProcessLabelTests()
        return (t, { t.testMapsToolNamesToCategories() })
    }),
    ("process/running-reasoning", {
        let t = MobileProcessLabelTests()
        return (t, { t.testRunningReasoningUsesTheDSHRunningLabel() })
    }),
    ("process/titles", {
        let t = MobileProcessLabelTests()
        return (t, { t.testBuildsClosedTitlesLikeDSH() })
    }),
    ("process/running", {
        let t = MobileProcessLabelTests()
        return (t, { t.testRunningTitleCarriesTheCommandDetail() })
    }),
    ("expansion/round-trip", {
        let t = MobileExpansionStoreTests()
        return (t, { t.testRoundTripsPerStep() })
    }),
    ("expansion/cap", {
        let t = MobileExpansionStoreTests()
        return (t, { t.testKeepsOnlyTheNewestSteps() })
    }),
    ("expansion/clear", {
        let t = MobileExpansionStoreTests()
        return (t, { t.testIgnoresLegacyTurnOnlyEntriesAndClears() })
    }),
    ("order/merge-process", {
        let t = MobileTranscriptOrderTests()
        return (t, { t.testMergesOnlyAdjacentProcessRowsInTheSameTurn() })
    }),
    ("order/live-text", {
        let t = MobileTranscriptOrderTests()
        return (t, { t.testLiveTextSitsAboveTheProcessRow() })
    }),
    ("order/inserts", {
        let t = MobileTranscriptOrderTests()
        return (t, { t.testInsertsAfterTheLastEarlierRow() })
    }),
    ("order/fallback", {
        let t = MobileTranscriptOrderTests()
        return (t, { t.testFallsBackToTheTopAndSkipsSynthesizedRows() })
    }),
    ("multipart/parts", {
        let t = MobileMultipartTests()
        return (t, { try t.testParsesMetadataAndBinaryParts() })
    }),
    ("multipart/boundary", {
        let t = MobileMultipartTests()
        return (t, { try t.testParsesQuotedBoundary() })
    }),
    ("multipart/rejects", {
        let t = MobileMultipartTests()
        return (t, { t.testRejectsMissingBoundaryOrFraming() })
    }),
    ("multipart/name", {
        let t = MobileMultipartTests()
        return (t, { t.testDerivesPreviewNames() })
    }),
    ("multipart/size", {
        let t = MobileMultipartTests()
        return (t, { t.testFormatsSizes() })
    }),
    ("reading/round-trip", {
        let t = MobileReadingPositionTests()
        return (t, { t.testRoundTripsOneAnchorPerConversation() })
    }),
    ("reading/clears", {
        let t = MobileReadingPositionTests()
        return (t, { t.testClearingAndEmptyAnchorsRemoveTheKey() })
    }),
    ("reading/isolated", {
        let t = MobileReadingPositionTests()
        return (t, { t.testComputersAndSessionsDoNotShareAnchors() })
    }),
    ("draft/round-trip", {
        let t = MobileDraftStoreTests()
        return (t, { try t.testRoundTripsFullTextModeAndAttachments() })
    }),
    ("draft/legacy-migrate", {
        let t = MobileDraftStoreTests()
        return (t, { try t.testLegacyDraftSurvivesAndMigrates() })
    }),
    ("draft/isolated", {
        let t = MobileDraftStoreTests()
        return (t, { try t.testComputersSessionsAndNewConversationsDoNotShareDrafts() })
    }),
    ("draft/pending-retry", {
        let t = MobileDraftStoreTests()
        return (t, { try t.testPendingOriginalSurvivesWithEditedDraftAndCreatedSession() })
    }),
    ("draft/known-delivery", {
        let t = MobileDraftStoreTests()
        return (t, { try t.testKnownDeliveryClearsTheSubmittedDraftAndLeavesOtherDrafts() })
    }),
    ("activity/live-line", {
        let t = MobileChatActivityTests()
        return (t, { t.testLiveLineNamesTheRunningCommand() })
    }),
    ("saved/legacy-decode", {
        let t = SavedComputerTests()
        return (t, { try t.testLegacyRecordWithoutRoutesStillDecodes() })
    }),
    ("saved/fallback-origin", {
        let t = SavedComputerTests()
        return (t, { t.testFallbackRouteChangesTheDialedOrigin() })
    }),
    ("saved/preferred-port", {
        let t = SavedComputerTests()
        return (t, { t.testPreferredOriginKeepsItsPort() })
    }),
    ("export/file-name", {
        let t = MobileImageExportTests()
        return (t, { t.testNameKeepsTheLeafAndAddsTheMediaExtension() })
    }),
    ("export/write", {
        let t = MobileImageExportTests()
        return (t, { try t.testWritePlacesTheBytesUnderThatName() })
    }),
    ("queue/edit-wire", {
        let t = MobileQueueStateTests()
        return (t, { t.testEditActionCarriesTextOnlyContent() })
    }),
    ("queue/remove-steer-wire", {
        let t = MobileQueueStateTests()
        return (t, { t.testRemoveAndSteerActionsCarryOnlyTheirKind() })
    }),
    ("queue/refusals", {
        let t = MobileQueueStateTests()
        return (t, { t.testHostRefusalCodesMapToReadableMessages() })
    }),
    ("queue/decodes", {
        let t = MobileQueueStateTests()
        return (t, { t.testDecodesQueuedAndSteeringItems() })
    }),
    ("queue/image-item", {
        let t = MobileQueueStateTests()
        return (t, { t.testImageOnlyQueuedItemIsVisibleButNotEditable() })
    }),
    ("queue/malformed", {
        let t = MobileQueueStateTests()
        return (t, { t.testMalformedStateIsRejectedInsteadOfInventingAnEmptyQueue() })
    }),
    ("format/units", {
        let t = MobileAttachmentFormatTests()
        return (t, { t.testBytesUseTheLargestSmallUnit() })
    }),
    ("format/negative", {
        let t = MobileAttachmentFormatTests()
        return (t, { t.testNegativeBytesClampToZero() })
    }),
    ("silence/short", {
        let t = MobileSilenceLabelTests()
        return (t, { t.testShortWaitsStayInSeconds() })
    }),
    ("silence/minutes", {
        let t = MobileSilenceLabelTests()
        return (t, { t.testLongerWaitsReadAsMinutesAndSeconds() })
    }),
    ("silence/hours", {
        let t = MobileSilenceLabelTests()
        return (t, { t.testHourlyWaitsDropTheSeconds() })
    }),
    ("silence/clamped", {
        let t = MobileSilenceLabelTests()
        return (t, { t.testNegativeInputClampsToZero() })
    }),
    ("preferences/migrate", {
        let t = MobilePreferencesTests()
        return (t, { t.testMigratesLegacyFollowUpFalseToSteerAndRemovesDeadKeys() })
    }),
    ("preferences/keep-explicit", {
        let t = MobilePreferencesTests()
        return (t, { t.testMigrationDoesNotOverwriteExplicitNewerDeliveryPreference() })
    }),
    ("preferences/should-steer", {
        let t = MobilePreferencesTests()
        return (t, { t.testShouldSteerRequiresBothRunningTurnAndSteerPreference() })
    }),
    ("context/decode", {
        let t = MobileContextUsageTests()
        return (t, { t.testDecodesRemainingTokensPercentAndLowWarning() })
    }),
    ("context/clamps", {
        let t = MobileContextUsageTests()
        return (t, { t.testClampsOverflowAndRejectsMalformedPayloads() })
    }),
    ("context/compact", {
        let t = MobileContextUsageTests()
        return (t, { t.testFormatsCompactTokenCountsAcrossScales() })
    }),
    ("relative-time/formats", {
        let t = MobileRelativeTimeTests()
        return (t, { t.testFormatsRecentMinutesHoursYesterdayAndDates() })
    }),
    ("relative-time/invalid", {
        let t = MobileRelativeTimeTests()
        return (t, { t.testRejectsZeroNegativeAndNonFiniteTimestamps() })
    }),
    ("normalizer/downsample", {
        let t = MobileImageNormalizerTests()
        return (t, { try t.testDownsamplesOversizedImageAndNormalizesFilenameToJPEG() })
    }),
    ("normalizer/limits", {
        let t = MobileImageNormalizerTests()
        return (t, { try t.testRejectsUnreadableBytesAndEnforcesCountAndTotalByteLimits() })
    }),
    ("normalizer/names", {
        let t = MobileImageNormalizerTests()
        return (t, { t.testJpegNameHandlesEmptyExistingAndOtherExtensions() })
    }),
    ("composer/continuation", {
        let t = MobileComposerStateTests()
        return (t, { t.testContinuationEndingRestoresUpdatesAndClears() })
    }),
    ("activity/images", {
        let t = MobileChatActivityTests()
        return (t, { t.testToolResultRetainsReturnedImageReferences() })
    }),
    ("resume/foreground", {
        let t = MobileResumePolicyTests()
        return (t, { t.testForegroundWithoutBackgroundKeepsTheSocket(); t.testBriefInterruptionKeepsTheSocket(); t.testLongerBackgroundReplacesTheSocket() })
    }),
    ("resume/composer-refresh", {
        let t = MobileResumePolicyTests()
        return (t, { t.testVisibleRefreshAlwaysReadsComposerSettings(); t.testQuietPollReadsMissingCatalogImmediately(); t.testQuietPollThrottlesComposerSettings() })
    }),
    ("balance/precision", {
        let t = MobileBalanceTests()
        return (t, { t.testCredentialSelectionAndCurrencyPrecision() })
    }),
    ("stream/chunks", {
        let t = MobileAssistantStreamTests()
        return (t, { t.testDenseChunksKeepUnicodeAndSeparateTextBlocks() })
    }),
    ("stream/reconnect", {
        let t = MobileAssistantStreamTests()
        return (t, { t.testReconnectRestoresCompactPrefixAndRejectsGapsWithoutCorruptingIt() })
    }),
    ("stream/settlement", {
        let t = MobileAssistantStreamTests()
        return (t, { t.testSettlementMatchesOnlyItsOwnStepAndAppend() })
    }),
    ("tool-output/offsets", {
        let t = MobileToolOutputTests()
        return (t, { t.testOffsetsResumeWithoutDuplicateUnicodeOrPartialLines() })
    }),
    ("tool-output/retention", {
        let t = MobileToolOutputTests()
        return (t, { t.testRetentionAndServerGapsAreVisibleWithoutCorruptingUnicode() })
    }),
    ("tool-output/malformed", {
        let t = MobileToolOutputTests()
        return (t, { t.testMalformedOrForeignFramesDoNotReplaceTrustedOutput() })
    }),
    ("tool-output/undrained", {
        let t = MobileToolOutputTests()
        return (t, { t.testTerminalStatusReportsAnUndrainedTailAsPartial() })
    }),
    ("diff-lines/numbers", {
        let t = MobileDiffLinesTests()
        return (t, { t.testAssignsOldAndNewLineNumbersAcrossMixedChanges() })
    }),
    ("diff-lines/gutter", {
        let t = MobileDiffLinesTests()
        return (t, { t.testFormatsGutterCellsAndWidths() })
    }),
    ("transcript-search/match", {
        let t = MobileTranscriptSearchTests()
        return (t, { t.testMatchesCaseInsensitivelyAndIgnoresBlankQuery() })
    }),
    ("transcript-search/step", {
        let t = MobileTranscriptSearchTests()
        return (t, { t.testStepsWithWrapAroundAndFormatsCounter() })
    }),
    ("browser/breadcrumbs-symbols", {
        let t = MobileFileBrowserTests()
        return (t, { t.testBuildsBreadcrumbsAndSemanticSymbols() })
    }),
    ("saved/legacy-connected-state", {
        let t = SavedComputerTests()
        return (t, { try t.testLegacyStateConnectsOnlyActiveComputerAndHidesSingleShortcutBar() })
    }),
    ("saved/connected-shortcuts", {
        let t = SavedComputerTests()
        return (t, { t.testConnectedComputersDriveShortcutBarAndToggles() })
    }),
    ("syntax/swift-tokens", {
        let t = MobileSyntaxTokenizerTests()
        return (t, { t.testTokenizesSwiftKeywordsTypesStringsNumbersAndComments() })
    }),
    ("syntax/language-comments", {
        let t = MobileSyntaxTokenizerTests()
        return (t, { t.testRespectsLanguageSpecificComments() })
    }),
    ("syntax/empty", {
        let t = MobileSyntaxTokenizerTests()
        return (t, { t.testEmptyInputProducesNoTokens() })
    }),
    ("preferences/voice-engine", {
        let t = MobilePreferencesTests()
        return (t, { t.testVoiceEngineDefaultsToAutoAndParsesStoredValues() })
    }),
    ("speech/catalog-routes", {
        let t = MobileSpeechCatalogTests()
        return (t, { try t.testParsesCatalogAndResolvesAutoHostAndOnDeviceRoutes() })
    }),
    ("speech/wave-encoder", {
        let t = MobileSpeechCatalogTests()
        return (t, { try t.testWaveEncoderProducesCanonical16kHzMonoPCM16AndRespectsCaps() })
    }),
    ("speech/failure-codes", {
        let t = MobileSpeechCatalogTests()
        return (t, { t.testMapsSpeechFailureCodesToActionableChinese() })
    }),
    ("read-aloud/status-and-plan", {
        let t = MobileReadAloudCoreTests()
        return (t, { try t.testParsesStatusVoicesAndReadingPlanWithSegmentRequests() })
    }),
    ("read-aloud/failures", {
        let t = MobileReadAloudCoreTests()
        return (t, { t.testClassifiesTransientResumableAndPermanentFailures() })
    }),
    ("read-aloud/pcm-math", {
        let t = MobileReadAloudCoreTests()
        return (t, { t.testPCMFrameMathComputesDurationPacingAndDecodesLittleEndianInt16() })
    }),
    ("subagent-context/modes", {
        let t = MobileSubagentContextTests()
        return (t, { try t.testBuildsContinuableAndReadOnlyContextsAndRejectsExternalRuns() })
    }),
    ("subagent-context/wire", {
        let t = MobileSubagentContextTests()
        return (t, { try t.testBuildsSubagentPromptInterruptAndModelSelectionWireArguments() })
    }),
    ("plugins/alpha3-catalog", {
        let t = MobilePluginCatalogTests()
        return (t, { t.testLocalizesAlpha3VoiceReadAloudImAndConnectorBundles() })
    }),
    ("plugins/im-install-offer", {
        let t = MobilePluginCatalogTests()
        return (t, { t.testOffersImInstallOnlyWhenImBundleIsAbsent() })
    }),
]

for (name, make) in cases {
    let (test, run) = make()
    let checksBefore = harnessChecks
    let failuresBefore = harnessFailures
    test.setUp()
    do { try test.setUpWithError() } catch { XCTFail("setUpWithError threw \(error)") }
    do { try run() } catch { XCTFail("threw \(error)") }
    do { try test.tearDownWithError() } catch { XCTFail("tearDownWithError threw \(error)") }
    test.tearDown()
    let ran = harnessChecks - checksBefore
    let failed = harnessFailures - failuresBefore
    print("\(failed == 0 ? "ok  " : "FAIL") \(name) (\(ran) checks)")
}

var asyncFinished = false
Task { @MainActor in
    let asyncCases: [(String, () async throws -> Void)] = [
        ("balance/api-fallback", {
            let t = MobileBalanceTests()
            await t.testApiReadsContinueWhenAccountIsUnavailable()
        }),
        ("submission/file-and-photo", {
            let t = MobileComposerSubmissionTests()
            try await t.setUp()
            try await t.testFileReceiptAndPhotoReachThePromptInSelectionOrder()
            try await t.tearDown()
        }),
        ("submission/plan-and-goal", {
            let t = MobileComposerSubmissionTests()
            try await t.setUp()
            try await t.testPlanAndGoalUseCommandsWithAttachments()
            try await t.tearDown()
        }),
        ("submission/rejected-command", {
            let t = MobileComposerSubmissionTests()
            try await t.setUp()
            try await t.testRejectedCommandAndUploadDoNotFallThroughToPrompt()
            try await t.tearDown()
        }),
        ("submission/control-text", {
            let t = MobileComposerSubmissionTests()
            try await t.setUp()
            try await t.testModeSelectionCannotExecuteControlTextAsAnObjective()
            try await t.tearDown()
        }),
        ("submission/continuation-and-errors", {
            let t = MobileComposerSubmissionTests()
            try await t.setUp()
            try await t.testContinueGenerationAndTypedHostErrorMapping()
            try await t.tearDown()
        }),
        ("submission/subagent-speech-readaloud-plugins", {
            let t = MobileComposerSubmissionTests()
            try await t.setUp()
            try await t.testSubagentPromptInterruptModelAndSpeechReadAloudEndpoints()
            try await t.tearDown()
        }),
    ]
    for (name, run) in asyncCases {
        let checksBefore = harnessChecks
        let failuresBefore = harnessFailures
        do { try await run() } catch { XCTFail("threw \(error)") }
        let ran = harnessChecks - checksBefore
        let failed = harnessFailures - failuresBefore
        print("\(failed == 0 ? "ok  " : "FAIL") \(name) (\(ran) checks)")
    }
    asyncFinished = true
}
while !asyncFinished {
    RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
}

print("checks=\(harnessChecks) failures=\(harnessFailures)")
exit(harnessFailures == 0 ? 0 : 1)
