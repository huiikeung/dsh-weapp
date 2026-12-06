export { Logger } from './src/main/ets/common/Logger';
export { PreferencesStore } from './src/main/ets/common/PreferencesStore';
export { DraftStore } from './src/main/ets/common/DraftStore';
export { StatusAppearance } from './src/main/ets/common/StatusAppearance';
export type { StatusAppearanceOption } from './src/main/ets/common/StatusAppearance';
export { NotificationService } from './src/main/ets/common/NotificationService';
export { MergedConnectorAdapter } from './src/main/ets/connectors/DeviceConnectors';
export { pickDocuments, pickImages } from './src/main/ets/common/AttachmentPicker';
export type { PickedAttachment } from './src/main/ets/common/AttachmentPicker';
export { uploadAttachment, downloadAttachment, importDeepSeekArchive } from './src/main/ets/common/AttachmentTransfer';
export type { UploadResult, DownloadResult } from './src/main/ets/common/AttachmentTransfer';
export { AttachmentCache } from './src/main/ets/common/AttachmentCache';
export { AttachmentImageCache } from './src/main/ets/common/AttachmentImageCache';
export { buildSendImagePayload, isGatewayImageName } from './src/main/ets/common/SendImage';
export type { SendImagePayload } from './src/main/ets/common/SendImage';
export { VoiceDictation } from './src/main/ets/common/VoiceDictation';
export { SpeechInput, SpeechFailure } from './src/main/ets/common/SpeechInput';
export type { SpeechLimits } from './src/main/ets/common/SpeechInput';
export type { AttachmentCacheEntry } from './src/main/ets/common/AttachmentCache';
export { ThemeManager } from './src/main/ets/common/ThemeManager';
export type { ThemeMode } from './src/main/ets/common/ThemeManager';
export { AppState, KEY_CONNECTION, KEY_WORKSPACE } from './src/main/ets/common/AppState';
export { GatewayClient, ConnectionState } from './src/main/ets/network/GatewayClient';
export type { GatewayProfile, RtcSocketPlan } from './src/main/ets/network/GatewayClient';
export { SessionStore, goalPhaseLabel, emptySessionGoal } from './src/main/ets/state/SessionStore';
export type { GatewayFrame } from './src/main/ets/protocol/GatewayDtos';
export {
  PI_NS, PI_PREFIX, buildProviderRows, protocolLabel, formatTokenCount, modelMeta,
  parseNamespace, appendModelsMutation, removeModelMutation, editModelMutation,
  providerCreateMutation, providerRemoveMutation, parseDiscoveredModels, discoveredModelPayload,
  PROVIDER_PROTOCOLS, validateProviderId, isValidProviderBaseURL, credentialRefFor, buildProviderConfig
} from './src/main/ets/state/ModelSettingsStore';
export type { ProviderRow, ModelRow, ReasoningLevel, PluginNamespace, DiscoveredModel,
  ProviderProtocol, ProviderConfigDraft } from './src/main/ets/state/ModelSettingsStore';
export type { PresetOption, ModelOption, PermissionOption, DiagnosticRow } from './src/main/ets/state/SessionStore';
export { OceanBackground } from './src/main/ets/components/OceanBackground.ets';
export { WHALE_PIXELS_IOS } from './src/main/ets/core/WhalePixelsIOS';
export { renderBrandFlow, renderBotFlow } from './src/main/ets/core/BrandFlow';
export { prepareBrandFlow, prepareBotFlow } from './src/main/ets/core/BrandFlowWorker';
export { BOT_PALETTES, BOT_BG_DEFAULT, botPalette } from './src/main/ets/core/BotPalettes';
export type { BotPalette } from './src/main/ets/core/BotPalettes';
export { WHALE_PIXELS_PAD } from './src/main/ets/core/WhalePixelsPad';
export { ParticleBackground } from './src/main/ets/components/ParticleBackground.ets';
export { GlassCard } from './src/main/ets/components/GlassCard.ets';
export { ScheduleStore, parseScheduleTask } from './src/main/ets/state/ScheduleStore';
export type { ScheduleTask } from './src/main/ets/state/ScheduleStore';
export {
  SCHEDULE_RULES, SCHEDULE_INTERVAL_UNITS, SCHEDULE_INTERVAL_UNIT_TITLES,
  SCHEDULE_RULE_AT, SCHEDULE_RULE_EVERY, SCHEDULE_RULE_DAILY, SCHEDULE_RULE_WEEKDAYS,
  SCHEDULE_RULE_WEEKLY, SCHEDULE_RULE_CRON,
  makeScheduleDraft, buildScheduleChange, validateScheduleDraft,
  shortScheduleRule, fullScheduleRule, scheduleDurationText,
  formatScheduleDate, parseScheduleIsoMs, localTimeZone, todayDateText,
  weekDayShortName, pad2
} from './src/main/ets/common/ScheduleFormat';
export type { ScheduleDraft, ScheduleRuleOption } from './src/main/ets/common/ScheduleFormat';
export { PluginStore } from './src/main/ets/state/PluginStore';
export type { PluginItem, OfficialPluginItem, CatalogEntry, CatalogRow } from './src/main/ets/state/PluginStore';
export { EventProjector } from './src/main/ets/state/EventProjector';
export type { ProjTurn, ProjStep, ProjTool, TraceRow, TraceBand, TraceOverview } from './src/main/ets/state/EventProjector';
export { CredentialStore } from './src/main/ets/state/CredentialStore';
export type { SavedGateway } from './src/main/ets/state/CredentialStore';
export type { DirEntry, DirCrumb, SessionRow, SessionSummary, QueueItem, WorkspaceRow, SessionGoalView } from './src/main/ets/state/SessionStore';
export { GatewayRequests } from './src/main/ets/protocol/GatewayRequests';
export { GatewayRequestFactory, GatewayRequestLanePolicy } from './src/main/ets/protocol/GatewayRequest';
export type { GatewayRequest, GatewayGoalReference } from './src/main/ets/protocol/GatewayRequest';
export {
  box as naclBox, boxOpen as naclBoxOpen, boxKeyPair, boxBeforenm, randomBytes as naclRandomBytes,
  selfTest as sodiumSelfTest
} from './src/main/ets/crypto/Sodium';
export type { BoxKeyPair } from './src/main/ets/crypto/Sodium';
export { RelaySession } from './src/main/ets/crypto/RelaySession';
export { sha512, verifyEd25519, utf8Encode, utf8Decode, base64Decode, concatBytes } from './src/main/ets/crypto/DshCrypto';
export { parsePairingPayload } from './src/main/ets/protocol/PairingPayload';
export type { EasyTierPairingInfo } from './src/main/ets/protocol/PairingPayload';
export type { PairingResult } from './src/main/ets/protocol/PairingPayload';

// 协议层（自旧原生工程迁入）：DTO 与 fail-closed 帧解码
export * from './src/main/ets/protocol/GatewayDtos';
// DS-Bot 模式：数据模型与状态层（对齐 dsh-mobile SharedBotStore）
export * from './src/main/ets/protocol/BotDtos';
export { BotStore } from './src/main/ets/state/BotStore';
export { BotImageCache } from './src/main/ets/state/BotImageCache';
export {
  GatewayFrameError, isObj, asRec, str, num, bool, arr, field, isNullValue,
  decodeFrame, normalizeEventSource, normalizeRawSessionEvent
} from './src/main/ets/protocol/GatewayFrameCodec';
export * from './src/main/ets/domain/ApprovalReducer';
export * from './src/main/ets/domain/QuestionReducer';
export * from './src/main/ets/domain/SessionListReducer';
export * from './src/main/ets/domain/SessionControlReducer';
export { SharedMviSubscription, SharedMviEventEmitter, SharedMviEventValidator, SharedMviEventConsumer } from './src/main/ets/facade/SharedMviEvents';
export type { SharedMviEvent, SharedMviDispatchResult } from './src/main/ets/facade/SharedMviEvents';
export * from './src/main/ets/sync/HistoryReducer';
export * from './src/main/ets/sync/HistorySyncEngine';
export * from './src/main/ets/sync/AssistantStreamState';
export * from './src/main/ets/projection/ConversationProjection';
export * from './src/main/ets/projection/TrajectoryProjection';
export * from './src/main/ets/projection/ToolActivitySummary';
export * from './src/main/ets/projection/ConversationFeed';
export { WorkStepPresentation } from './src/main/ets/projection/WorkStepPresentation';
export type { WorkStepOption, WorkStepPolicy } from './src/main/ets/projection/WorkStepPresentation';
export type { ToolFace } from './src/main/ets/projection/ConversationFeed';
export { ConversationFeedEntryModel } from './src/main/ets/components/ConversationFeedModel';
export type { ModelMenuItem, ModelEffortEntry } from './src/main/ets/components/ConversationFeedModel';
export { MarkdownLite } from './src/main/ets/components/MarkdownLite';
export type { MarkdownBlock, InlineSpan } from './src/main/ets/components/MarkdownLite';
export * from './src/main/ets/stores/SharedStoreKernel';
export * from './src/main/ets/stores/SharedConversationStore';
export * from './src/main/ets/stores/SharedHistoryStore';
export * from './src/main/ets/stores/SharedQuestionStore';
export * from './src/main/ets/stores/SharedApprovalStore';
export * from './src/main/ets/stores/SharedQueueStore';
export * from './src/main/ets/stores/SharedSessionListStore';
export * from './src/main/ets/stores/SharedTrajectoryStore';
export * from './src/main/ets/stores/SharedSessionControlStore';
export * from './src/main/ets/stores/SharedTurnTimingStore';
export * from './src/main/ets/stores/SharedVoiceInputStore';
export * from './src/main/ets/stores/SharedSlashCommandStore';
export * from './src/main/ets/stores/SharedTeamStore';
export * from './src/main/ets/state/TeamStore';
export * from './src/main/ets/stores/SharedFileUploadStore';
export * from './src/main/ets/stores/SharedWorkspaceFileStore';
export * from './src/main/ets/stores/SharedSessionAgentPresetStore';
export * from './src/main/ets/stores/SharedMobileStore';
export * from './src/main/ets/cache/ChatCacheWindowPolicy';
export * from './src/main/ets/cache/ChatMemoryCache';
export * from './src/main/ets/cache/ChatCacheDiagnostics';
export * from './src/main/ets/cache/ChatPrefetchPolicy';
export * from './src/main/ets/cache/SharedChatHistoryCache';
export * from './src/main/ets/transport/GatewayTransportPolicy';
export * from './src/main/ets/transport/MgwCodec';
export * from './src/main/ets/transport/RtcUpgradeMachine';
export * from './src/main/ets/transport/RtcDiagnostics';
export * from './src/main/ets/transport/RtcSelectedPath';
export * from './src/main/ets/tailscale/TailscalePlatformStatus';
export * from './src/main/ets/diagnostics/NetworkDiagnosticsStore';
export * from './src/main/ets/connectors/DeviceConnectors';
export { locationConnector } from './src/main/ets/connectors/LocationConnector';
export { calendarConnector } from './src/main/ets/connectors/CalendarConnector';
export { remindersConnector } from './src/main/ets/connectors/RemindersConnector';
export { photosConnector } from './src/main/ets/connectors/PhotosConnector';
export { alarmsConnector } from './src/main/ets/connectors/AlarmsConnector';
export { musicConnector } from './src/main/ets/connectors/MusicConnector';
export { healthConnector } from './src/main/ets/connectors/HealthConnector';
export { mapsConnector } from './src/main/ets/connectors/MapsConnector';
export { mapMarkersConnector } from './src/main/ets/connectors/MapMarkersConnector';
export { aeadSeal, aeadOpen, blake2s, hmacBlake2s, chacha20Xor, wireGuardSelfTest } from './src/main/ets/crypto/WireGuardCrypto';
export { WireGuardTunnel } from './src/main/ets/crypto/WireGuardTunnel';
export type { WireGuardPeerConfig } from './src/main/ets/crypto/WireGuardTunnel';

export { GenuiBlockParser, GenuiSegmentState } from './src/main/ets/projection/GenuiSegments';
export type { MarkdownSegment, GenuiSegment, ConversationSegmentLike } from './src/main/ets/projection/GenuiSegments';
export { GenuiActionCodec, decodeGenuiAction, GenuiActionType } from './src/main/ets/projection/GenuiAction';
export type { GenuiAction } from './src/main/ets/projection/GenuiAction';
export type { GenuiFeedPart } from './src/main/ets/projection/ConversationFeed';
// DS-Bot 动态头像：引擎（avatar/）的门面与组件
export { LiveMarkView } from './src/main/ets/components/LiveMarkView.ets';
export { markStateOf, liveWorkState, seedOf, characterDef, setShown as setAvatarShown, noteInput as noteAvatarInput } from './src/main/ets/avatar/live';
export type { MarkLook, MarkStateInputs } from './src/main/ets/avatar/live';
