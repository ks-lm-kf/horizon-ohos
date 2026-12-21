import { common, Want } from '@kit.AbilityKit';
import { taskpool } from '@kit.ArkTS';
import { display, uiObserver, window } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import horizonBridge from 'libhorizon_bridge.so';
import { AccountStore, SavedAccountEntry } from '../services/AccountStore';
import { clearCachesTask, computeCacheBytesTask } from '../services/CacheTasks';
import {
  BrowserManifestRecord,
  formatBytes,
  formatTime,
  GameDataStore,
  GraphicsSummary,
  InstanceEntry,
  LogSummary,
  ModEntry,
  PackEntry,
  ScreenshotEntry,
  TouchConfig,
  WorldEntry
} from '../services/GameDataStore';
import { ModBrowserService, ModrinthHit } from '../services/ModBrowserService';
import { ServerEntry, ServersDatStore } from '../services/ServersDatStore';
import { HorizonRegistryService, RegistryProject, RegistryVerifiedMeta } from '../services/HorizonRegistryService';
import { GitHubModsService, GitHubReleaseAsset } from '../services/GitHubModsService';
import { CurseForgeHit, CurseForgeService } from '../services/CurseForgeService';

const IME_DOMAIN = 0x1234;
const IME_TAG = 'HorizonIME';
const KEY_ENTER = 15;
const KEY_BACKSPACE = 16;

// Horizon signature palette (aligned with upstream packaging/icons/horizon.svg)
interface ThemePalette {
  bg: string;
  sidebar: string;
  card: string;
  cardAlt: string;
  border: string;
  accent: string;
  accentBtn: string;
}

const THEME_HORIZON: ThemePalette = {
  bg: '#12141A',
  sidebar: '#0E1015',
  card: '#1A1D26',
  cardAlt: '#222633',
  border: '#2B3040',
  accent: '#9A86FF',
  accentBtn: '#7C6EF6'
};

const THEME_OLED: ThemePalette = {
  bg: '#000000',
  sidebar: '#050608',
  card: '#0E1014',
  cardAlt: '#161922',
  border: '#232734',
  accent: '#9A86FF',
  accentBtn: '#7C6EF6'
};

// Inspired by upstream launcher/src/themes.rs NORD_DARK and OVERWORLD_DARK
const THEME_NORD: ThemePalette = {
  bg: '#2E3440',
  sidebar: '#292E39',
  card: '#3B4252',
  cardAlt: '#434C5E',
  border: '#4C566A',
  accent: '#88C0D0',
  accentBtn: '#5E81AC'
};

const THEME_FOREST: ThemePalette = {
  bg: '#070C1C',
  sidebar: '#050916',
  card: '#101A2E',
  cardAlt: '#18243C',
  border: '#253B38',
  accent: '#9FDC6E',
  accentBtn: '#4A9130'
};

function themePalette(id: string): ThemePalette {
  if (id === 'oled') {
    return THEME_OLED;
  }
  if (id === 'nord') {
    return THEME_NORD;
  }
  if (id === 'forest') {
    return THEME_FOREST;
  }
  return THEME_HORIZON;
}
const C_TEXT = '#ECEDF3';
const C_MUTED = '#8E93A6';
const C_OK = '#4ADE80';
const C_WARN = '#FBBF24';
const C_ERR = '#F87171';

interface AuthProfile {
  name: string;
  uuid: string;
  xuid: string;
  skin_url: string;
  owns_java: boolean;
  mc_expires_at: number;
  checked_at: number;
}

interface AuthState {
  phase: string;
  client_id_configured: boolean;
  user_code: string;
  verification_uri: string;
  message: string;
  error: string;
  profile: AuthProfile | null;
  secret_pending: boolean;
}

interface DownloadState {
  phase: string;
  done: number;
  total: number;
  bytes_done: number;
  message: string;
  error: string;
  mojang_ready: boolean;
  resources_ready: boolean;
}

interface ImportState {
  phase: string;
  done: number;
  total: number;
  message: string;
  error: string;
}

@Entry
@Component
struct Index {
  @Env(SystemProperties.BREAK_POINT) breakpoint: uiObserver.WindowSizeLayoutBreakpointInfo;

  @State activeTab: string = 'play';
  @State lang: string = 'zh';
  @State inGame: boolean = false;
  @State engineStatus: string = 'idle';
  @State lastEngineNotice: string = '';
  @State safeTop: number = 36;
  @State safeLeft: number = 0;
  @State safeRight: number = 0;
  @State safeBottom: number = 0;
  @State filesDir: string = '';

  @State imeActive: boolean = false;
  @State imeBuffer: string = '';

  // Account state
  @State clientIdInput: string = '';
  @State clientIdConfigured: boolean = false;
  @State authPhase: string = 'idle';
  @State authUserCode: string = '';
  @State authUri: string = '';
  @State authMessage: string = '';
  @State authError: string = '';
  @State accountName: string = '';
  @State accountUuid: string = '';
  @State ownsJava: boolean = false;

  // Resources & import state
  @State dlPhase: string = 'idle';
  @State dlDone: number = 0;
  @State dlTotal: number = 0;
  @State dlBytesDone: number = 0;
  @State dlMessage: string = '';
  @State dlError: string = '';
  @State mojangReady: boolean = false;
  @State resourcesReady: boolean = false;
  @State importPhase: string = 'idle';
  @State importMessage: string = '';
  @State importError: string = '';

  // Touch & Graphics/Perf state
  @State touchScheme: string = 'crosshair';
  @State touchLeftHanded: boolean = false;
  @State touchDynamicJoystick: boolean = false;
  @State touchSprintJoystick: boolean = false;
  @State touchButtonScale: number = 1.0;
  @State touchSensitivity: number = 1.0;
  @State gfxPreset: string = 'custom';
  @State gfxApiLabel: string = 'vulkan';
  @State gfxLod: string = '128';
  @State gfxHdr: boolean = false;
  @State gfxResScale: string = '100';
  @State gfxWorkers: string = 'auto';

  // Data tabs
  @State worlds: Array<WorldEntry> = [];
  @State backupCount: number = 0;
  @State mods: Array<ModEntry> = [];
  @State resourcePacks: Array<PackEntry> = [];
  @State shaderPacks: Array<PackEntry> = [];
  @State screenshots: Array<ScreenshotEntry> = [];
  @State hasServers: boolean = false;
  @State logText: string = '';
  @State logLineCount: number = 0;
  @State logCrashCount: number = 0;
  @State logArchiveCount: number = 0;
  @State logFilter: string = '';
  @State packSubTab: string = 'mods';

  // Online browser state (Horizon registry SHA-256 + Modrinth SHA-512)
  @State browseSource: string = 'horizon';
  @State browseQuery: string = '';
  @State browseKind: string = 'resourcepack';
  @State browseOnly263: boolean = true;
  @State browseWorld: string = '';
  @State browseHits: Array<ModrinthHit> = [];
  @State browseLoading: boolean = false;
  @State browseError: string = '';
  @State browseInstallingId: string = '';

  // Horizon official registry state
  @State regProjects: Array<RegistryProject> = [];
  @State regKind: string = 'mod';
  @State regLoading: boolean = false;
  @State regError: string = '';
  @State regInstallingId: string = '';
  @State regVerified: boolean = false;
  @State regEpoch: number = 0;
  @State regSeq: number = 0;

  // On-device Java .jar content converter & .mrpack importer state
  @State portPhase: string = 'idle';
  @State portKind: string = '';
  @State portMessage: string = '';
  @State portError: string = '';

  // Multi-instance & multi-account state
  @State instances: Array<InstanceEntry> = [];
  @State activeInstanceId: string = 'default';
  @State showInstancesPanel: boolean = false;
  @State newInstanceName: string = '';
  @State savedAccounts: Array<SavedAccountEntry> = [];

  // Multiplayer servers.dat (uncompressed NBT) state
  @State worldsSubTab: string = 'worlds';
  @State servers: Array<ServerEntry> = [];
  @State showServerForm: boolean = false;
  @State serverEditIndex: number = -1;
  @State serverNameInput: string = '';
  @State serverIpInput: string = '';
  @State serverAcceptTextures: number = -1;
  @State friendsRelayInput: string = '';
  @State wasmBuilderUrlInput: string = '';
  @State hostedIndexUrlInput: string = '';
  @State cacheSizeBytes: number = 0;
  @State cacheMeasuring: boolean = false;
  @State cacheMeasured: boolean = false;
  @State cacheClearing: boolean = false;
  @State browserManifest: Array<BrowserManifestRecord> = [];
  @State themeId: string = 'horizon';
  @State instanceExporting: boolean = false;

  // GitHub direct release mods state
  @State ghRepoInput: string = '';
  @State ghAssets: Array<GitHubReleaseAsset> = [];
  @State ghLoading: boolean = false;
  @State ghError: string = '';
  @State ghInstallingName: string = '';

  // CurseForge (user-supplied API key) state
  @State cfApiKeyInput: string = '';
  @State cfKind: 'resourcepack' | 'shader' | 'datapack' = 'resourcepack';
  @State cfHits: Array<CurseForgeHit> = [];
  @State cfLoading: boolean = false;
  @State cfError: string = '';
  @State cfInstallingId: number = 0;

  private pollTimerId: number = -1;
  private imeTimerId: number = -1;
  private lastSavedProfileJson: string = '';
  private savingSecret: boolean = false;
  private engineEverStarted: boolean = false;
  private imeCommitted: string = '';
  private imeResetting: boolean = false;
  private imeController: TextInputController = new TextInputController();
  private imeFocusTimerId: number = -1;
  private avoidAreaListener: ((opts: window.AvoidAreaOptions) => void) | null = null;
  private keyboardListener: ((heightPx: number) => void) | null = null;

  private t(zh: string, en: string): string {
    return this.lang === 'en' ? en : zh;
  }

  private cBg(): string {
    return themePalette(this.themeId).bg;
  }

  private cSidebar(): string {
    return themePalette(this.themeId).sidebar;
  }

  private cCard(): string {
    return themePalette(this.themeId).card;
  }

  private cCardAlt(): string {
    return themePalette(this.themeId).cardAlt;
  }

  private cBorder(): string {
    return themePalette(this.themeId).border;
  }

  private cAccent(): string {
    return themePalette(this.themeId).accent;
  }

  private cAccentBtn(): string {
    return themePalette(this.themeId).accentBtn;
  }

  private selectTheme(id: string): void {
    this.themeId = id;
    GameDataStore.writeTheme(this.filesDir, id);
  }

  private isWideLayout(): boolean {
    const bp = this.breakpoint.widthBreakpoint;
    return bp === WidthBreakpoint.WIDTH_MD ||
      bp === WidthBreakpoint.WIDTH_LG ||
      bp === WidthBreakpoint.WIDTH_XL;
  }

  private updateAvoidAreas(win: window.Window): void {
    try {
      const uiCtx = this.getUIContext();
      const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const topPx: number = Math.max(cutout.topRect.height, sys.topRect.height);
      const leftPx: number = Math.max(cutout.leftRect.width, sys.leftRect.width);
      const rightPx: number = Math.max(cutout.rightRect.width, sys.rightRect.width);
      const bottomPx: number = Math.max(cutout.bottomRect.height, sys.bottomRect.height);
      this.safeTop = uiCtx.px2vp(topPx);
      this.safeLeft = uiCtx.px2vp(leftPx);
      this.safeRight = uiCtx.px2vp(rightPx);
      this.safeBottom = uiCtx.px2vp(bottomPx);
    } catch (_err) {
      // Keep defaults when avoid area query is unavailable.
    }
  }

  private bindWindowListeners(): void {
    const win = AppStorage.get<window.Window>('horizonMainWindow');
    if (!win) {
      return;
    }
    this.updateAvoidAreas(win);
    const listener = (_opts: window.AvoidAreaOptions): void => {
      this.updateAvoidAreas(win);
    };
    this.avoidAreaListener = listener;
    try {
      win.on('avoidAreaChange', listener);
    } catch (_err) {
      this.avoidAreaListener = null;
    }
    const kbListener = (heightPx: number): void => {
      try {
        horizonBridge.setKeyboardHeight(heightPx > 0 ? heightPx : 0);
      } catch (_err) {
        // Ignore bridge call error during teardown.
      }
    };
    this.keyboardListener = kbListener;
    try {
      win.on('keyboardHeightChange', kbListener);
    } catch (_err) {
      this.keyboardListener = null;
    }
  }

  private pollImeState(): void {
    if (!this.inGame) {
      if (this.imeActive) {
        this.imeActive = false;
        this.imeResetting = true;
        this.imeBuffer = '';
        this.imeCommitted = '';
        this.imeResetting = false;
      }
      return;
    }
    let want = false;
    try {
      want = horizonBridge.isImeWanted();
    } catch (_err) {
      want = false;
    }
    if (want && !this.imeActive) {
      this.imeActive = true;
      this.imeResetting = true;
      this.imeBuffer = ' ';
      this.imeCommitted = ' ';
      this.imeResetting = false;
      hilog.info(IME_DOMAIN, IME_TAG, 'IME requested -> mounting sink');
      if (this.imeFocusTimerId !== -1) {
        clearTimeout(this.imeFocusTimerId);
      }
      this.imeFocusTimerId = setTimeout((): void => {
        this.imeFocusTimerId = -1;
        if (!this.imeActive) {
          return;
        }
        try {
          this.getUIContext().getFocusController().requestFocus('horizon_ime_sink');
          this.imeController.caretPosition(this.imeCommitted.length);
          hilog.info(IME_DOMAIN, IME_TAG, 'requestFocus(horizon_ime_sink) issued');
        } catch (err) {
          hilog.error(IME_DOMAIN, IME_TAG, 'requestFocus failed: %{public}s', JSON.stringify(err));
        }
      }, 60);
    } else if (!want && this.imeActive) {
      hilog.info(IME_DOMAIN, IME_TAG, 'IME dismissed -> stopping editing');
      if (this.imeFocusTimerId !== -1) {
        clearTimeout(this.imeFocusTimerId);
        this.imeFocusTimerId = -1;
      }
      try {
        this.imeController.stopEditing();
      } catch (_err) {
        // Ignore stopEditing error if already torn down.
      }
      try {
        horizonBridge.setKeyboardHeight(0);
      } catch (_err) {
        // Ignore during teardown.
      }
      this.imeActive = false;
      this.imeResetting = true;
      this.imeBuffer = '';
      this.imeCommitted = '';
      this.imeResetting = false;
      try {
        this.getUIContext().getFocusController().clearFocus();
      } catch (_err) {
        // Ignore blur error.
      }
    }
  }

  private resetImeBuffer(): void {
    this.imeResetting = true;
    this.imeBuffer = ' ';
    this.imeCommitted = ' ';
    this.imeResetting = false;
    setTimeout((): void => {
      if (this.imeActive) {
        try {
          this.imeController.caretPosition(this.imeCommitted.length);
        } catch (_err) {
          // Ignore caret sync failure.
        }
      }
    }, 0);
  }

  private handleImeChange(value: string, previewText?: PreviewText): void {
    if (!this.imeActive || this.imeResetting) {
      return;
    }
    if (previewText && previewText.value.length > 0) {
      return;
    }
    const prev = this.imeCommitted;
    let common = 0;
    const minLen = Math.min(prev.length, value.length);
    while (common < minLen && prev.charAt(common) === value.charAt(common)) {
      common++;
    }
    const deleted = prev.length - common;
    for (let i = 0; i < deleted; i++) {
      try {
        horizonBridge.sendKey(KEY_BACKSPACE, true);
        horizonBridge.sendKey(KEY_BACKSPACE, false);
      } catch (_err) {
        break;
      }
    }
    const added = value.substring(common);
    if (added.length > 0) {
      try {
        horizonBridge.sendText(added);
      } catch (_err) {
        // Ignore during teardown.
      }
    }
    this.imeCommitted = value;
    this.imeBuffer = value;
    if (value.length === 0) {
      this.resetImeBuffer();
    }
  }

  private refreshLocalData(): void {
    if (this.filesDir.length === 0) {
      return;
    }
    const tc: TouchConfig = GameDataStore.readTouchConfig(this.filesDir);
    this.touchScheme = tc.scheme;
    this.touchLeftHanded = tc.leftHanded;
    this.touchDynamicJoystick = tc.dynamicJoystick;
    this.touchSprintJoystick = tc.sprintWithJoystick;
    this.touchButtonScale = tc.buttonScale;
    this.touchSensitivity = tc.sensitivity;

    GameDataStore.migratePerfPresetIfNeeded(this.filesDir);
    const gfx: GraphicsSummary = GameDataStore.readGraphicsSummary(this.filesDir);
    this.gfxPreset = gfx.preset;
    this.gfxApiLabel = gfx.api;
    this.gfxLod = gfx.lodDistance;
    this.gfxHdr = gfx.hdr;
    this.gfxResScale = gfx.resolutionScale;
    this.gfxWorkers = gfx.workers;

    this.worlds = GameDataStore.listWorlds(this.filesDir, this.activeTab === 'worlds');
    if (this.browseWorld.length === 0 && this.worlds.length > 0) {
      this.browseWorld = this.worlds[0].folder;
    } else if (this.browseWorld.length > 0 && !this.worlds.some((w: WorldEntry): boolean => w.folder === this.browseWorld)) {
      this.browseWorld = this.worlds.length > 0 ? this.worlds[0].folder : '';
    }
    this.backupCount = GameDataStore.countBackups(this.filesDir);
    this.mods = GameDataStore.listMods(this.filesDir);
    this.resourcePacks = GameDataStore.listResourcePacks(this.filesDir);
    this.shaderPacks = GameDataStore.listShaderPacks(this.filesDir);
    this.browserManifest = GameDataStore.readBrowserManifest(this.filesDir);
    if (this.activeTab === 'packs' && this.packSubTab === 'shots') {
      this.screenshots = GameDataStore.listScreenshots(this.filesDir);
    }
    this.instances = GameDataStore.listInstances(this.filesDir);
    this.activeInstanceId = GameDataStore.getActiveInstanceId(this.filesDir);
    this.savedAccounts = AccountStore.listAccounts(this.filesDir);
    this.servers = ServersDatStore.load(GameDataStore.gameDir(this.filesDir));
    this.hasServers = GameDataStore.hasServersDat(this.filesDir);
    this.friendsRelayInput = GameDataStore.readFriendsRelay(this.filesDir);
    this.wasmBuilderUrlInput = GameDataStore.readWasmBuilderUrl(this.filesDir);
    this.hostedIndexUrlInput = GameDataStore.readHostedWasmIndexUrl(this.filesDir);
    if (this.activeTab === 'settings' && !this.cacheMeasured && !this.cacheMeasuring) {
      this.refreshCacheSizeAsync();
    }
    const regMeta: RegistryVerifiedMeta = HorizonRegistryService.readVerifiedMeta(this.filesDir);
    this.regVerified = regMeta.verified;
    this.regEpoch = regMeta.epoch;
    this.regSeq = regMeta.seq;

    if (this.activeTab === 'logs') {
      const logs: LogSummary = GameDataStore.readLatestLog(this.filesDir, 220);
      this.logText = logs.text;
      this.logLineCount = logs.lineCount;
      this.logCrashCount = logs.crashCount;
      this.logArchiveCount = logs.archiveCount;
    }
  }

  private async refreshCacheSizeAsync(): Promise<void> {
    if (this.cacheMeasuring || this.filesDir.length === 0) {
      return;
    }
    this.cacheMeasuring = true;
    try {
      const gameDir = GameDataStore.gameDir(this.filesDir);
      const bytes = await taskpool.execute(computeCacheBytesTask, gameDir, this.filesDir) as number;
      this.cacheSizeBytes = bytes;
      this.cacheMeasured = true;
    } catch (_err) {
      // Keep prior value if background scan fails.
    } finally {
      this.cacheMeasuring = false;
    }
  }

  private async clearCachesAsync(): Promise<void> {
    if (this.cacheClearing || this.filesDir.length === 0) {
      return;
    }
    this.cacheClearing = true;
    try {
      const gameDir = GameDataStore.gameDir(this.filesDir);
      const freed = await taskpool.execute(clearCachesTask, gameDir, this.filesDir) as number;
      this.cacheSizeBytes = 0;
      this.cacheMeasured = true;
      this.toast(this.t(`已清理 ${formatBytes(freed)} 缓存`, `Cleared ${formatBytes(freed)}`));
    } catch (_err) {
      this.toast(this.t('清理缓存失败', 'Failed clearing cache'));
    } finally {
      this.cacheClearing = false;
    }
  }

  private isFileInstalledLocally(fileName: string, kind: string): boolean {
    if (fileName.length === 0) {
      return false;
    }
    if (kind === 'resourcepack') {
      return this.resourcePacks.some((p: PackEntry): boolean => p.name === fileName);
    }
    if (kind === 'shader' || kind === 'shaderpack') {
      return this.shaderPacks.some((p: PackEntry): boolean => p.name === fileName);
    }
    if (kind === 'datapack') {
      return this.worlds.some((w: WorldEntry): boolean =>
        (this.browseWorld.length === 0 || w.folder === this.browseWorld) && w.dataPacks.indexOf(fileName) !== -1
      );
    }
    return this.mods.some((m: ModEntry): boolean => m.fileName === fileName);
  }

  private installedStateForRegistry(proj: RegistryProject): string {
    for (let i = 0; i < this.browserManifest.length; i++) {
      const e = this.browserManifest[i];
      if (e.project_id !== proj.id) {
        continue;
      }
      if (proj.kind === 'datapack' && this.browseWorld.length > 0 && e.world !== this.browseWorld) {
        continue;
      }
      if (this.isFileInstalledLocally(e.file, proj.kind)) {
        if (e.version.length > 0 && proj.version.length > 0 && e.version !== proj.version) {
          return 'update';
        }
        return 'installed';
      }
    }
    if (this.isFileInstalledLocally(proj.hostedFile, proj.kind) ||
      this.isFileInstalledLocally(proj.fileName, proj.kind) ||
      ((proj.kind === 'mod' || proj.kind === 'native-mod') &&
        this.mods.some((m: ModEntry): boolean => m.modId === proj.id))) {
      return 'installed';
    }
    return 'none';
  }

  private isModrinthInstalled(projectId: string, kind: string): boolean {
    for (let i = 0; i < this.browserManifest.length; i++) {
      const e = this.browserManifest[i];
      if (e.source === 'modrinth' && e.project_id === projectId) {
        if (kind === 'datapack' && this.browseWorld.length > 0 && e.world !== this.browseWorld) {
          continue;
        }
        if (this.isFileInstalledLocally(e.file, kind)) {
          return true;
        }
      }
    }
    return false;
  }

  private saveTouchConfig(): void {
    const cfg: TouchConfig = {
      scheme: this.touchScheme,
      leftHanded: this.touchLeftHanded,
      dynamicJoystick: this.touchDynamicJoystick,
      sprintWithJoystick: this.touchSprintJoystick,
      buttonScale: this.touchButtonScale,
      sensitivity: this.touchSensitivity
    };
    GameDataStore.writeTouchConfig(this.filesDir, cfg);
  }

  private selectTouchScheme(scheme: string): void {
    this.touchScheme = scheme;
    if (scheme === 'tap') {
      this.touchDynamicJoystick = true;
    } else if (scheme === 'crosshair') {
      this.touchDynamicJoystick = false;
    }
    this.saveTouchConfig();
    this.toast(this.t(`触控方案已切换：${this.touchSchemeLabel(scheme)}`, `Touch scheme: ${this.touchSchemeLabel(scheme)}`));
  }

  private touchSchemeLabel(scheme: string): string {
    if (scheme === 'tap') {
      return this.t('基岩点按', 'Bedrock Tap');
    }
    if (scheme === 'dpad_tap') {
      return this.t('十字键点按', 'D-Pad Tap');
    }
    if (scheme === 'dpad_split') {
      return this.t('十字键准星', 'D-Pad Crosshair');
    }
    return this.t('摇杆准星', 'Crosshair');
  }

  private perfPresetLabel(preset: string): string {
    if (preset === 'battery') {
      return this.t('省电模式', 'Battery Saver');
    }
    if (preset === 'balanced') {
      return this.t('平衡流畅', 'Balanced');
    }
    if (preset === 'quality') {
      return this.t('高画质', 'Quality');
    }
    return this.t('自定义（游戏内）', 'Custom (in-game)');
  }

  private applyPerfPreset(preset: string): void {
    const ok = GameDataStore.applyPerfPreset(this.filesDir, preset);
    this.refreshLocalData();
    if (ok) {
      this.toast(this.t(`已应用预设：${this.perfPresetLabel(preset)}`, `Applied: ${this.perfPresetLabel(preset)}`));
    } else {
      this.toast(this.t('预设写入失败', 'Failed applying preset'));
    }
  }

  private returnToLauncher(reason: string): void {
    this.inGame = false;
    this.imeActive = false;
    this.imeBuffer = '';
    this.imeCommitted = '';
    try {
      horizonBridge.setKeyboardHeight(0);
    } catch (_err) {
      // Ignore during teardown.
    }
    this.lastEngineNotice = reason === 'exited'
      ? this.t('游戏已正常退出。', 'Horizon exited cleanly.')
      : reason;
    AppStorage.setOrCreate<boolean>('horizonAutoStart', false);
    this.setLandscape(false);
    this.refreshLocalData();
  }

  aboutToAppear(): void {
    const dir: string = AppStorage.get<string>('horizonFilesDir') ?? '/data/storage/el2/base/haps/entry/files';
    this.filesDir = dir;
    const autoStart: boolean = AppStorage.get<boolean>('horizonAutoStart') ?? false;
    this.lang = GameDataStore.readLauncherLang(dir);
    this.themeId = GameDataStore.readTheme(dir);
    this.cfApiKeyInput = GameDataStore.readCurseForgeKey(dir);
    GameDataStore.ensureDefaultGameLang(dir);
    const initialTab: string = AppStorage.get<string>('horizonInitialTab') ?? '';
    if (initialTab === 'worlds' || initialTab === 'packs' || initialTab === 'logs' || initialTab === 'settings') {
      this.activeTab = initialTab;
      AppStorage.setOrCreate<string>('horizonInitialTab', '');
    }
    this.clientIdInput = AccountStore.readClientId(dir);
    this.bindWindowListeners();
    this.refreshLocalData();

    try {
      const scaleFactor: number = display.getDefaultDisplaySync().densityPixels;
      horizonBridge.configure(dir, scaleFactor > 0 ? scaleFactor : 3.0, autoStart);
      if (this.clientIdInput.length > 0) {
        horizonBridge.authSetClientId(this.clientIdInput);
      }
      if (autoStart) {
        this.engineEverStarted = true;
        this.inGame = true;
        this.setLandscape(true);
      }
    } catch (_err) {
      this.engineStatus = 'ERR: configure failed';
    }

    this.restoreSession();
    this.pollState();
    this.pollTimerId = setInterval((): void => {
      this.pollState();
    }, 500);
    this.imeTimerId = setInterval((): void => {
      this.pollImeState();
    }, 150);
  }

  aboutToDisappear(): void {
    if (this.pollTimerId !== -1) {
      clearInterval(this.pollTimerId);
      this.pollTimerId = -1;
    }
    if (this.imeTimerId !== -1) {
      clearInterval(this.imeTimerId);
      this.imeTimerId = -1;
    }
    if (this.imeFocusTimerId !== -1) {
      clearTimeout(this.imeFocusTimerId);
      this.imeFocusTimerId = -1;
    }
    const win = AppStorage.get<window.Window>('horizonMainWindow');
    if (win && this.avoidAreaListener) {
      try {
        win.off('avoidAreaChange', this.avoidAreaListener);
      } catch (_err) {
        // Ignore listener teardown failure.
      }
      this.avoidAreaListener = null;
    }
    if (win && this.keyboardListener) {
      try {
        win.off('keyboardHeightChange', this.keyboardListener);
      } catch (_err) {
        // Ignore listener teardown failure.
      }
      this.keyboardListener = null;
    }
  }

  private async restoreSession(): Promise<void> {
    const profileJson = AccountStore.loadPublicProfile(this.filesDir);
    if (profileJson.length === 0) {
      return;
    }
    const secretsJson = await AccountStore.loadSecrets();
    if (secretsJson.length === 0) {
      return;
    }
    try {
      horizonBridge.authRestore(profileJson, secretsJson);
    } catch (_err) {
      // Ignore restore errors; user can re-sign in.
    }
  }

  private async persistPendingSecrets(): Promise<void> {
    if (this.savingSecret) {
      return;
    }
    this.savingSecret = true;
    try {
      const secretsJson = horizonBridge.authTakeSecrets();
      if (secretsJson.length > 0) {
        await AccountStore.saveSecrets(secretsJson);
        const profileJson = AccountStore.loadPublicProfile(this.filesDir);
        if (profileJson.length > 0) {
          await AccountStore.upsertAccount(this.filesDir, profileJson, secretsJson);
          this.savedAccounts = AccountStore.listAccounts(this.filesDir);
        }
      }
    } catch (_err) {
      // Ignore transient bridge errors.
    } finally {
      this.savingSecret = false;
    }
  }

  private pollState(): void {
    try {
      const status = horizonBridge.getStatus();
      this.engineStatus = status;
      if (this.inGame && (status === 'exited' || status.startsWith('ERR:') || status.startsWith('PANIC:'))) {
        this.returnToLauncher(status);
        return;
      }
    } catch (_err) {
      // Ignore before native library init.
    }
    if (this.inGame) {
      return;
    }

    try {
      const authRaw = horizonBridge.authGetState();
      if (authRaw.length > 0) {
        const auth = JSON.parse(authRaw) as AuthState;
        this.authPhase = auth.phase;
        this.clientIdConfigured = auth.client_id_configured;
        this.authUserCode = auth.user_code;
        this.authUri = auth.verification_uri;
        this.authMessage = auth.message;
        this.authError = auth.error;
        if (auth.profile) {
          this.accountName = auth.profile.name;
          this.accountUuid = auth.profile.uuid;
          this.ownsJava = auth.profile.owns_java;
          const profileJson = JSON.stringify(auth.profile);
          if (profileJson !== this.lastSavedProfileJson) {
            this.lastSavedProfileJson = profileJson;
            AccountStore.savePublicProfile(this.filesDir, profileJson);
          }
        } else {
          this.accountName = '';
          this.accountUuid = '';
          this.ownsJava = false;
          this.lastSavedProfileJson = '';
        }
        if (auth.secret_pending) {
          this.persistPendingSecrets();
        }
      }
    } catch (_err) {
      // Ignore malformed state json.
    }

    try {
      const dlRaw = horizonBridge.dlGetState();
      if (dlRaw.length > 0) {
        const dl = JSON.parse(dlRaw) as DownloadState;
        this.dlPhase = dl.phase;
        this.dlDone = dl.done;
        this.dlTotal = dl.total;
        this.dlBytesDone = dl.bytes_done;
        this.dlMessage = dl.message;
        this.dlError = dl.error;
        this.mojangReady = dl.mojang_ready;
        this.resourcesReady = dl.resources_ready;
      }
    } catch (_err) {
      // Ignore malformed dl state json.
    }

    try {
      const impRaw = horizonBridge.importGetState();
      if (impRaw.length > 0) {
        const imp = JSON.parse(impRaw) as ImportState;
        const wasBusy = this.importPhase === 'running';
        this.importPhase = imp.phase;
        this.importMessage = imp.message;
        this.importError = imp.error;
        if (wasBusy && imp.phase === 'done') {
          this.refreshLocalData();
        }
      }
    } catch (_err) {
      // Ignore malformed import state json.
    }

    try {
      const portRaw = horizonBridge.portGetState();
      if (portRaw.length > 0) {
        const pst = JSON.parse(portRaw) as Record<string, Object>;
        const phase = typeof pst['phase'] === 'string' ? pst['phase'] as string : 'idle';
        const wasBusy = this.portPhase === 'running';
        this.portPhase = phase;
        this.portKind = typeof pst['kind'] === 'string' ? pst['kind'] as string : '';
        this.portMessage = typeof pst['message'] === 'string' ? pst['message'] as string : '';
        this.portError = typeof pst['error'] === 'string' ? pst['error'] as string : '';
        if (wasBusy && (phase === 'done' || phase === 'error')) {
          this.refreshLocalData();
          if (phase === 'done' && this.portMessage.length > 0) {
            this.toast(this.portMessage);
          }
        }
      }
    } catch (_err) {
      // Ignore malformed port state json.
    }
  }

  private setLandscape(enable: boolean): void {
    const win = AppStorage.get<window.Window>('horizonMainWindow');
    if (!win) {
      return;
    }
    try {
      if (enable) {
        win.setPreferredOrientation(window.Orientation.AUTO_ROTATION_LANDSCAPE);
        win.setWindowSystemBarEnable([]);
        win.setWindowLayoutFullScreen(true);
      } else {
        win.setPreferredOrientation(window.Orientation.PORTRAIT);
        win.setWindowSystemBarEnable(['status', 'navigation']);
        win.setWindowLayoutFullScreen(true);
      }
    } catch (_err) {
      // Ignore orientation error on 2in1 / unsupported windows.
    }
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message, duration: 2200 });
    } catch (_err) {
      // Ignore toast failure during teardown.
    }
  }

  private copyText(text: string): void {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const board = pasteboard.getSystemPasteboard();
      board.setDataSync(data);
      this.toast(this.t('已复制到剪贴板', 'Copied to clipboard'));
    } catch (_err) {
      this.toast(this.t('复制失败', 'Copy failed'));
    }
  }

  private openBrowser(url: string): void {
    if (url.length === 0) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const want: Want = {
      action: 'ohos.want.action.viewData',
      uri: url
    };
    ctx.startAbility(want).catch((): void => {
      this.toast(this.t('无法打开浏览器', 'Failed to open browser'));
    });
  }

  private async pickAndImportZip(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      opts.fileSuffixFilters = ['.zip'];
      const uris: Array<string> = await docPicker.select(opts);
      if (uris.length === 0) {
        return;
      }
      const tmpDir = `${this.filesDir}/horizon`;
      if (!fs.accessSync(tmpDir)) {
        fs.mkdirSync(tmpDir, true);
      }
      const dstPath = `${tmpDir}/import_tmp.zip`;
      this.importPhase = 'running';
      this.importError = '';
      this.importMessage = this.t('正在复制资源包...', 'Copying archive...');

      const srcFile = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
      const dstFile = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      const buf = new ArrayBuffer(65536);
      while (true) {
        const read = fs.readSync(srcFile.fd, buf);
        if (read <= 0) {
          break;
        }
        fs.writeSync(dstFile.fd, buf, { length: read });
      }
      fs.closeSync(srcFile);
      fs.closeSync(dstFile);

      const rc = horizonBridge.importResourcesZip(dstPath);
      if (rc !== 0) {
        this.importPhase = 'error';
        this.importError = this.t(`导入任务未能启动 (${rc})`, `Import rejected (${rc})`);
      }
    } catch (err) {
      this.importPhase = 'error';
      this.importError = `${this.t('导入失败', 'Import failed')}: ${JSON.stringify(err)}`;
    }
  }

  private async pickAndImportMod(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      opts.fileSuffixFilters = ['.hmod'];
      const uris: Array<string> = await docPicker.select(opts);
      if (uris.length === 0) {
        return;
      }
      const entry = GameDataStore.importModFromUri(this.filesDir, uris[0]);
      if (entry) {
        const realId = await GameDataStore.resolveHmodIdAndEnable(this.filesDir, entry.fileName, entry.modId);
        this.refreshLocalData();
        this.toast(this.t(`已导入并启用模组：${realId}`, `Imported & enabled: ${realId}`));
      } else {
        this.refreshLocalData();
        this.toast(this.t('导入模组失败', 'Failed importing mod'));
      }
    } catch (_err) {
      this.toast(this.t('导入模组失败', 'Failed importing mod'));
    }
  }

  private async pickAndAddDataPack(worldFolder: string): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      opts.fileSuffixFilters = ['.zip'];
      const uris: Array<string> = await docPicker.select(opts);
      if (uris.length === 0) {
        return;
      }
      const saved = GameDataStore.addDataPackFromUri(this.filesDir, worldFolder, uris[0]);
      this.refreshLocalData();
      this.toast(saved.length > 0 ? this.t(`已添加数据包：${saved}`, `Added datapack: ${saved}`) : this.t('添加数据包失败', 'Failed adding datapack'));
    } catch (_err) {
      this.toast(this.t('添加数据包失败', 'Failed adding datapack'));
    }
  }

  private activeInstanceName(): string {
    for (let i = 0; i < this.instances.length; i++) {
      if (this.instances[i].id === this.activeInstanceId) {
        return this.instances[i].name;
      }
    }
    return this.t('默认实例 (26.3)', 'Default (26.3)');
  }

  private switchInstance(id: string): void {
    if (GameDataStore.setActiveInstanceId(this.filesDir, id)) {
      this.activeInstanceId = id;
      this.browseWorld = '';
      this.refreshLocalData();
      this.toast(this.t(`已切换实例：${this.activeInstanceName()}`, `Switched instance: ${this.activeInstanceName()}`));
    }
  }

  private createInstance(): void {
    const created = GameDataStore.createInstance(this.filesDir, this.newInstanceName);
    if (!created) {
      this.toast(this.t('请输入有效的实例名称', 'Enter a valid instance name'));
      return;
    }
    this.newInstanceName = '';
    GameDataStore.setActiveInstanceId(this.filesDir, created.id);
    this.refreshLocalData();
    this.toast(this.t(`已创建并切换实例：${created.name}`, `Created & selected: ${created.name}`));
  }

  private deleteInstance(inst: InstanceEntry): void {
    this.confirmAction(
      this.t('删除实例', 'Delete Instance'),
      this.t(`确定永久删除实例「${inst.name}」及其存档、模组和配置？`, `Delete instance "${inst.name}" and all its data?`),
      (): void => {
        GameDataStore.deleteInstance(this.filesDir, inst.id);
        this.refreshLocalData();
      }
    );
  }

  private async exportActiveInstance(): Promise<void> {
    if (this.instanceExporting) {
      return;
    }
    this.instanceExporting = true;
    try {
      const zipPath = await GameDataStore.exportActiveInstanceZip(this.filesDir);
      const fileName = zipPath.substring(zipPath.lastIndexOf('/') + 1);
      try {
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
        const docPicker = new picker.DocumentViewPicker(ctx);
        const opts = new picker.DocumentSaveOptions();
        opts.newFileNames = [fileName];
        opts.fileSuffixChoices = ['.zip'];
        const uris: Array<string> = await docPicker.save(opts);
        if (uris.length > 0 && GameDataStore.copyFilePathToUri(zipPath, uris[0])) {
          this.toast(this.t(`已导出实例：${fileName}`, `Exported: ${fileName}`));
          return;
        }
      } catch (_saveErr) {
        // Fallback: keep archive in internal exports directory.
      }
      this.toast(this.t(`已保存至 horizon/exports/${fileName}`, `Saved to horizon/exports/${fileName}`));
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.toast(`${this.t('导出实例失败', 'Export failed')}: ${msg}`);
    } finally {
      this.instanceExporting = false;
    }
  }

  private async runGitHubLookup(): Promise<void> {
    if (this.ghLoading) {
      return;
    }
    this.ghLoading = true;
    this.ghError = '';
    try {
      this.ghAssets = await GitHubModsService.listReleaseAssets(this.ghRepoInput);
      if (this.ghAssets.length === 0) {
        this.ghError = this.t('最新 Release 中未找到 .hmod / .hshader / .zip 附件。', 'No .hmod / .hshader / .zip assets found in latest release.');
      }
    } catch (err) {
      this.ghError = err instanceof Error ? err.message : String(err);
      this.ghAssets = [];
    } finally {
      this.ghLoading = false;
    }
  }

  private async installGitHubAsset(asset: GitHubReleaseAsset): Promise<void> {
    if (this.ghInstallingName.length > 0) {
      return;
    }
    this.ghInstallingName = asset.name;
    try {
      const res = await GitHubModsService.installAsset(this.filesDir, asset);
      this.refreshLocalData();
      this.toast(this.t(`已安装：${res}`, `Installed: ${res}`));
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.toast(`${this.t('安装失败', 'Install failed')}: ${msg}`);
    } finally {
      this.ghInstallingName = '';
    }
  }

  private async runCurseForgeSearch(): Promise<void> {
    if (this.cfLoading) {
      return;
    }
    this.cfLoading = true;
    this.cfError = '';
    try {
      this.cfHits = await CurseForgeService.search(this.cfApiKeyInput, this.browseQuery, this.cfKind);
    } catch (err) {
      this.cfError = err instanceof Error ? err.message : String(err);
      this.cfHits = [];
    } finally {
      this.cfLoading = false;
    }
  }

  private async installCurseForgeHit(hit: CurseForgeHit): Promise<void> {
    if (this.cfInstallingId !== 0) {
      return;
    }
    if (hit.kind === 'datapack' && this.browseWorld.length === 0) {
      this.toast(this.t('请先创建至少一个存档世界', 'Create a world first'));
      return;
    }
    this.cfInstallingId = hit.id;
    try {
      const file = await CurseForgeService.install(this.filesDir, hit, this.browseWorld);
      this.refreshLocalData();
      this.toast(this.t(`已安装：${file}`, `Installed: ${file}`));
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.toast(`${this.t('安装失败', 'Install failed')}: ${msg}`);
    } finally {
      this.cfInstallingId = 0;
    }
  }

  private async switchSavedAccount(uuid: string): Promise<void> {
    const session = await AccountStore.switchAccount(this.filesDir, uuid);
    if (!session) {
      this.toast(this.t('账号凭据读取失败，请重新登录', 'Could not restore account; sign in again'));
      return;
    }
    try {
      horizonBridge.authRestore(session.profileJson, session.secretsJson);
      this.toast(this.t('已切换账号', 'Switched account'));
    } catch (_err) {
      this.toast(this.t('切换账号失败', 'Failed switching account'));
    }
  }

  private async removeSavedAccount(acc: SavedAccountEntry): Promise<void> {
    await AccountStore.removeAccount(this.filesDir, acc.uuid);
    if (this.accountUuid === acc.uuid) {
      horizonBridge.authSignOut();
      AccountStore.clearPublicProfile(this.filesDir);
      await AccountStore.clearSecrets();
    }
    this.savedAccounts = AccountStore.listAccounts(this.filesDir);
    this.toast(this.t(`已移除账号：${acc.name}`, `Removed: ${acc.name}`));
  }

  private openAddServerForm(): void {
    this.serverEditIndex = -1;
    this.serverNameInput = '';
    this.serverIpInput = '';
    this.serverAcceptTextures = -1;
    this.showServerForm = true;
  }

  private openEditServerForm(idx: number): void {
    if (idx < 0 || idx >= this.servers.length) {
      return;
    }
    const s = this.servers[idx];
    this.serverEditIndex = idx;
    this.serverNameInput = s.name;
    this.serverIpInput = s.ip;
    this.serverAcceptTextures = s.acceptTextures;
    this.showServerForm = true;
  }

  private saveServerForm(): void {
    const ip = this.serverIpInput.trim();
    if (!ServersDatStore.isValidAddress(ip)) {
      this.toast(this.t('服务器地址无效（支持 host 或 host:port）', 'Invalid server address'));
      return;
    }
    const name = this.serverNameInput.trim().length > 0 ? this.serverNameInput.trim() : ip;
    const next: Array<ServerEntry> = this.servers.slice();
    if (this.serverEditIndex >= 0 && this.serverEditIndex < next.length) {
      const old = next[this.serverEditIndex];
      next[this.serverEditIndex] = {
        name,
        ip,
        acceptTextures: this.serverAcceptTextures,
        icon: old.icon,
        acceptedCodeOfConduct: old.acceptedCodeOfConduct
      };
    } else {
      next.push({
        name,
        ip,
        acceptTextures: this.serverAcceptTextures,
        icon: '',
        acceptedCodeOfConduct: 0
      });
    }
    if (ServersDatStore.save(GameDataStore.gameDir(this.filesDir), next)) {
      this.showServerForm = false;
      this.refreshLocalData();
      this.toast(this.t('已保存 servers.dat', 'Saved servers.dat'));
    } else {
      this.toast(this.t('保存 servers.dat 失败', 'Failed saving servers.dat'));
    }
  }

  private moveServer(idx: number, delta: number): void {
    const target = idx + delta;
    if (idx < 0 || idx >= this.servers.length || target < 0 || target >= this.servers.length) {
      return;
    }
    const next: Array<ServerEntry> = this.servers.slice();
    const tmp = next[idx];
    next[idx] = next[target];
    next[target] = tmp;
    if (ServersDatStore.save(GameDataStore.gameDir(this.filesDir), next)) {
      this.refreshLocalData();
    }
  }

  private deleteServer(idx: number): void {
    if (idx < 0 || idx >= this.servers.length) {
      return;
    }
    const s = this.servers[idx];
    this.confirmAction(
      this.t('删除服务器', 'Delete Server'),
      `${s.name} (${s.ip})`,
      (): void => {
        const next: Array<ServerEntry> = this.servers.filter((_e: ServerEntry, i: number): boolean => i !== idx);
        ServersDatStore.save(GameDataStore.gameDir(this.filesDir), next);
        this.refreshLocalData();
      }
    );
  }

  private acceptTexturesLabel(val: number): string {
    if (val === 1) {
      return this.t('已启用', 'Enabled');
    }
    if (val === 0) {
      return this.t('已禁用', 'Disabled');
    }
    return this.t('询问', 'Prompt');
  }

  private async pickAndPortJar(): Promise<void> {
    if (this.portPhase === 'running') {
      return;
    }
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      opts.fileSuffixFilters = ['.jar'];
      const uris: Array<string> = await docPicker.select(opts);
      if (uris.length === 0) {
        return;
      }
      const tmpDir = `${this.filesDir}/horizon`;
      if (!fs.accessSync(tmpDir)) {
        fs.mkdirSync(tmpDir, true);
      }
      const dstPath = `${tmpDir}/port_tmp.jar`;
      const srcFile = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
      const dstFile = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      const buf = new ArrayBuffer(65536);
      while (true) {
        const read = fs.readSync(srcFile.fd, buf);
        if (read <= 0) {
          break;
        }
        fs.writeSync(dstFile.fd, buf, { length: read });
      }
      fs.closeSync(srcFile);
      fs.closeSync(dstFile);
      this.portPhase = 'running';
      this.portKind = 'jar';
      this.portMessage = this.t('正在提取并转换 Java 模组内容...', 'Converting Java mod content...');
      this.portError = '';
      const rc = horizonBridge.portJar(dstPath);
      if (rc !== 0) {
        this.portPhase = 'error';
        this.portError = `${this.t('转换启动失败', 'Port start failed')} (${rc})`;
      }
    } catch (err) {
      this.portPhase = 'error';
      this.portError = `${this.t('读取 .jar 失败', 'Failed reading .jar')}: ${err instanceof Error ? err.message : String(err)}`;
    }
  }

  private async pickAndImportMrpack(): Promise<void> {
    if (this.portPhase === 'running') {
      return;
    }
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      opts.fileSuffixFilters = ['.mrpack', '.zip'];
      const uris: Array<string> = await docPicker.select(opts);
      if (uris.length === 0) {
        return;
      }
      const tmpDir = `${this.filesDir}/horizon`;
      if (!fs.accessSync(tmpDir)) {
        fs.mkdirSync(tmpDir, true);
      }
      const dstPath = `${tmpDir}/mrpack_tmp.mrpack`;
      const srcFile = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
      const dstFile = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      const buf = new ArrayBuffer(65536);
      while (true) {
        const read = fs.readSync(srcFile.fd, buf);
        if (read <= 0) {
          break;
        }
        fs.writeSync(dstFile.fd, buf, { length: read });
      }
      fs.closeSync(srcFile);
      fs.closeSync(dstFile);
      this.portPhase = 'running';
      this.portKind = 'mrpack';
      this.portMessage = this.t('正在解析整合包并创建隔离实例...', 'Importing .mrpack into instance...');
      this.portError = '';
      const rc = horizonBridge.importMrpack(dstPath);
      if (rc !== 0) {
        this.portPhase = 'error';
        this.portError = `${this.t('导入启动失败', 'Import start failed')} (${rc})`;
      }
    } catch (err) {
      this.portPhase = 'error';
      this.portError = `${this.t('读取 .mrpack 失败', 'Failed reading .mrpack')}: ${err instanceof Error ? err.message : String(err)}`;
    }
  }

  private async loadHorizonRegistry(forceRefresh: boolean): Promise<void> {
    if (this.regLoading) {
      return;
    }
    this.regLoading = true;
    this.regError = '';
    try {
      this.regProjects = await HorizonRegistryService.fetchProjects(this.filesDir, forceRefresh);
      const meta = HorizonRegistryService.readVerifiedMeta(this.filesDir);
      this.regVerified = meta.verified;
      this.regEpoch = meta.epoch;
      this.regSeq = meta.seq;
    } catch (err) {
      this.regError = `${this.t('Ed25519 签名验证 / 获取失败', 'Verified sync failed')}: ${err instanceof Error ? err.message : String(err)}`;
    } finally {
      this.regLoading = false;
    }
  }

  private filteredRegistryProjects(): Array<RegistryProject> {
    const q = this.browseQuery.trim().toLowerCase();
    const out: Array<RegistryProject> = [];
    for (let i = 0; i < this.regProjects.length; i++) {
      const p = this.regProjects[i];
      if (this.regKind === 'shader') {
        if (p.kind !== 'shader' && p.kind !== 'shaderpack') {
          continue;
        }
      } else if (p.kind !== this.regKind) {
        continue;
      }
      if (q.length > 0) {
        const hay = `${p.id} ${p.name} ${p.summary} ${p.authors}`.toLowerCase();
        if (hay.indexOf(q) === -1) {
          continue;
        }
      }
      out.push(p);
      if (out.length >= 30) {
        break;
      }
    }
    return out;
  }

  private async installRegistryProject(proj: RegistryProject): Promise<void> {
    if (this.regInstallingId.length > 0) {
      return;
    }
    const hasHosted = proj.hostedUrl.length > 0 && proj.hostedSha256.length === 64;
    const useBuilder = !hasHosted && this.wasmBuilderUrlInput.trim().length > 0 &&
      (proj.kind === 'native-mod' || proj.kind === 'mod');
    if (proj.compatStatus === 'unsupported') {
      this.toast(this.t(`暂不支持：${proj.compatReason}`, `Unsupported: ${proj.compatReason}`));
      return;
    }
    if (!hasHosted && !proj.supportedOnOhos && !useBuilder) {
      this.toast(this.t('该模组尚在等待 GitHub 托管构建，也可在设置中配置本地编译服务', 'Waiting for hosted build or local builder'));
      return;
    }
    if (proj.kind === 'datapack' && this.browseWorld.length === 0) {
      this.toast(this.t('请先创建至少一个存档世界', 'Create a world first'));
      return;
    }
    this.regInstallingId = proj.id;
    try {
      const file = await HorizonRegistryService.installProject(
        this.filesDir,
        proj,
        this.browseWorld,
        this.wasmBuilderUrlInput
      );
      this.refreshLocalData();
      this.toast(useBuilder
        ? this.t(`已转码编译并启用：${file}`, `Built & enabled: ${file}`)
        : this.t(`SHA-256 校验通过并已安装：${file}`, `SHA-256 verified & installed: ${file}`));
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      if (msg === 'SHA256_MISMATCH') {
        this.toast(this.t('SHA-256 校验失败，已拒绝安装', 'SHA-256 mismatch; aborted'));
      } else {
        this.toast(`${this.t('安装失败', 'Install failed')}: ${msg}`);
      }
    } finally {
      this.regInstallingId = '';
    }
  }

  private async runModrinthSearch(): Promise<void> {
    if (this.browseLoading) {
      return;
    }
    this.browseLoading = true;
    this.browseError = '';
    try {
      this.browseHits = await ModBrowserService.searchModrinth(
        this.browseQuery,
        this.browseKind,
        this.browseOnly263,
        15
      );
    } catch (err) {
      this.browseError = `${this.t('搜索失败（请检查网络）', 'Search failed')}: ${err instanceof Error ? err.message : String(err)}`;
      this.browseHits = [];
    } finally {
      this.browseLoading = false;
    }
  }

  private async installModrinthHit(hit: ModrinthHit): Promise<void> {
    if (this.browseInstallingId.length > 0) {
      return;
    }
    if (this.browseKind === 'datapack' && this.browseWorld.length === 0) {
      this.toast(this.t('请先创建至少一个存档世界', 'Create a world first'));
      return;
    }
    this.browseInstallingId = hit.projectId;
    try {
      const file = await ModBrowserService.installFromModrinth(
        this.filesDir,
        hit.projectId,
        this.browseKind,
        this.browseOnly263,
        this.browseWorld
      );
      this.refreshLocalData();
      this.toast(this.t(`校验通过并已安装：${file}`, `Verified & installed: ${file}`));
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      if (msg === 'NO_26_3_VERSION') {
        this.toast(this.t('暂无 26.3 版本，可关闭「仅 26.3」再试', 'No 26.3 version found'));
      } else if (msg === 'SHA512_MISMATCH') {
        this.toast(this.t('SHA-512 校验失败，已拒绝安装', 'SHA-512 mismatch; aborted'));
      } else {
        this.toast(`${this.t('安装失败', 'Install failed')}: ${msg}`);
      }
    } finally {
      this.browseInstallingId = '';
    }
  }

  private async pickAndAddPack(kind: string): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      opts.fileSuffixFilters = kind === 'shader' ? ['.zip', '.hshader'] : ['.zip'];
      const uris: Array<string> = await docPicker.select(opts);
      if (uris.length === 0) {
        return;
      }
      const savedName = GameDataStore.copyPackFromUri(this.filesDir, kind, uris[0]);
      if (kind === 'resource') {
        GameDataStore.toggleResourcePack(this.filesDir, savedName, true);
      }
      this.refreshLocalData();
      this.toast(this.t(`已添加：${savedName}`, `Added: ${savedName}`));
    } catch (_err) {
      this.toast(this.t('添加包失败', 'Failed adding pack'));
    }
  }

  private confirmAction(title: string, message: string, onConfirm: () => void): void {
    try {
      this.getUIContext().showAlertDialog({
        title,
        message,
        primaryButton: {
          value: this.t('取消', 'Cancel'),
          action: (): void => {
          }
        },
        secondaryButton: {
          value: this.t('删除', 'Delete'),
          fontColor: C_ERR,
          action: onConfirm
        }
      });
    } catch (_err) {
      onConfirm();
    }
  }

  private launchGame(): void {
    this.lastEngineNotice = '';
    GameDataStore.ensureDefaultGameLang(this.filesDir);
    if (this.engineEverStarted || this.engineStatus === 'exited' || this.engineStatus.startsWith('ERR:') || this.engineStatus.startsWith('PANIC:')) {
      try {
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
        const want: Want = {
          bundleName: 'com.horizon.ohos',
          abilityName: 'EntryAbility',
          parameters: {
            autoStart: true
          }
        };
        ctx.getApplicationContext().restartApp(want);
        return;
      } catch (_err) {
        this.lastEngineNotice = this.t('请重新打开应用以再次启动游戏。', 'Please reopen Horizon to launch again.');
        return;
      }
    }
    this.engineEverStarted = true;
    try {
      const scaleFactor: number = display.getDefaultDisplaySync().densityPixels;
      horizonBridge.configure(this.filesDir, scaleFactor > 0 ? scaleFactor : 3.0, true);
    } catch (_err) {
      // Fall back to starting right after XComponent mounts.
    }
    this.inGame = true;
    this.setLandscape(true);
  }

  onBackPress(): boolean {
    if (this.inGame) {
      try {
        horizonBridge.sendKey(9, true);
        horizonBridge.sendKey(9, false);
      } catch (_err) {
        // Ignore bridge errors.
      }
      return true;
    }
    if (this.activeTab !== 'play') {
      this.activeTab = 'play';
      return true;
    }
    return false;
  }

  private isDownloading(): boolean {
    return this.dlPhase === 'manifest' ||
      this.dlPhase === 'client_jar' ||
      this.dlPhase === 'asset_index' ||
      this.dlPhase === 'assets';
  }

  private navLabel(tab: string): string {
    if (tab === 'worlds') {
      return this.t('世界', 'Worlds');
    }
    if (tab === 'packs') {
      return this.t('模组', 'Mods');
    }
    if (tab === 'logs') {
      return this.t('日志', 'Console');
    }
    if (tab === 'settings') {
      return this.t('设置', 'Settings');
    }
    return this.t('开始', 'Play');
  }

  @Builder
  private GameHud() {
    Stack({ alignContent: Alignment.TopEnd }) {
      if (this.engineStatus !== 'running' && this.engineStatus !== 'idle' && this.engineStatus !== 'exited') {
        Text(this.engineStatus)
          .fontSize(11)
          .fontColor('#E2E8F0')
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .borderRadius(8)
          .backgroundColor('#AA000000')
          .margin({
            right: Math.max(12, this.safeRight + 8),
            top: Math.max(16, this.safeTop + 8)
          })
      }
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Transparent)
  }

  @Builder
  private SidebarItem(tab: string) {
    Row({ space: 10 }) {
      Circle({ width: 6, height: 6 })
        .fill(this.activeTab === tab ? this.cAccent() : 'transparent')
      Text(this.navLabel(tab))
        .fontSize(14)
        .fontWeight(this.activeTab === tab ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.activeTab === tab ? C_TEXT : C_MUTED)
    }
    .width('100%')
    .height(42)
    .padding({ left: 12, right: 12 })
    .borderRadius(10)
    .backgroundColor(this.activeTab === tab ? this.cCardAlt() : 'transparent')
    .onClick((): void => {
      this.activeTab = tab;
      this.refreshLocalData();
    })
  }

  @Builder
  private BottomTabItem(tab: string) {
    Column({ space: 4 }) {
      Text(this.navLabel(tab))
        .fontSize(12)
        .fontWeight(this.activeTab === tab ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.activeTab === tab ? this.cAccent() : C_MUTED)
      Rect()
        .width(20)
        .height(2)
        .borderRadius(1)
        .fill(this.activeTab === tab ? this.cAccent() : 'transparent')
    }
    .layoutWeight(1)
    .height(52)
    .justifyContent(FlexAlign.Center)
    .onClick((): void => {
      this.activeTab = tab;
      this.refreshLocalData();
    })
  }

  @Builder
  private StatusBadge(label: string, color: string) {
    Text(label)
      .fontSize(11)
      .fontWeight(FontWeight.Medium)
      .fontColor(color)
      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
      .borderRadius(999)
      .backgroundColor(this.cCardAlt())
  }

  @Builder
  private PlayTab() {
    Column({ space: 14 }) {
      // Hero Banner
      Column({ space: 12 }) {
        Row({ space: 12 }) {
          Image($r('app.media.horizon_logo'))
            .width(44)
            .height(44)
            .borderRadius(10)
          Column({ space: 2 }) {
            Text('Horizon')
              .fontSize(26)
              .fontWeight(FontWeight.Bold)
              .fontColor(C_TEXT)
            Text('Minecraft: Java Edition 26.3 · Rust')
              .fontSize(12)
              .fontColor(C_MUTED)
          }
          .alignItems(HorizontalAlign.Start)
          Blank()
          this.StatusBadge(
            this.resourcesReady ? this.t('已就绪', 'Ready') : (this.mojangReady ? this.t('已下载', 'Downloaded') : this.t('未准备', 'Missing')),
            this.resourcesReady ? C_OK : (this.mojangReady ? this.cAccent() : C_WARN)
          )
        }
        .width('100%')

        Row({ space: 8 }) {
          Text(this.ownsJava && this.accountName.length > 0
            ? `${this.t('账号', 'Account')}: ${this.accountName}`
            : this.t('未登录正版账号（可在设置中登录）', 'No Microsoft account signed in'))
            .fontSize(12)
            .fontColor(C_MUTED)
            .layoutWeight(1)
            .onClick((): void => {
              this.activeTab = 'settings';
            })
          Text(this.perfPresetLabel(this.gfxPreset))
            .fontSize(11)
            .fontColor(this.cAccent())
        }
        .width('100%')

        if (this.lastEngineNotice.length > 0) {
          Text(this.lastEngineNotice)
            .fontSize(12)
            .fontColor(C_TEXT)
            .width('100%')
            .padding({ left: 10, right: 10, top: 7, bottom: 7 })
            .borderRadius(8)
            .backgroundColor(this.cCardAlt())
        }

        Button(this.resourcesReady ? this.t('开始游戏', 'Play') : this.t('启动 Horizon', 'Launch Horizon'))
          .width('100%')
          .height(48)
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
          .backgroundColor(this.cAccentBtn())
          .borderRadius(12)
          .onClick((): void => {
            this.launchGame();
          })
      }
      .width('100%')
      .padding(18)
      .borderRadius(16)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Multi-Instance Card
      Column({ space: 10 }) {
        Row() {
          Column({ space: 2 }) {
            Text(this.t('当前实例', 'Active Instance'))
              .fontSize(12)
              .fontColor(C_MUTED)
            Text(this.activeInstanceName())
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(C_TEXT)
          }
          .alignItems(HorizontalAlign.Start)
          Blank()
          Button(this.showInstancesPanel ? this.t('收起', 'Hide') : `${this.t('管理', 'Manage')} (${this.instances.length})`)
            .height(32)
            .fontSize(12)
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              this.showInstancesPanel = !this.showInstancesPanel;
            })
        }
        .width('100%')

        if (this.showInstancesPanel) {
          Text(this.t(
            '各实例独立保存存档、模组、资源包、光影、服务器列表与设置；26.3 资源与正版账号共享。切换后下次启动游戏生效。',
            'Each instance isolates saves, mods, packs, servers, and settings while sharing 26.3 files and account.'
          ))
            .fontSize(11)
            .fontColor(C_MUTED)
            .width('100%')

          ForEach(this.instances, (inst: InstanceEntry): void => {
            Row({ space: 8 }) {
              Column({ space: 2 }) {
                Text(inst.name)
                  .fontSize(13)
                  .fontWeight(inst.id === this.activeInstanceId ? FontWeight.Bold : FontWeight.Normal)
                  .fontColor(inst.id === this.activeInstanceId ? this.cAccent() : C_TEXT)
                Text(inst.id)
                  .fontSize(10)
                  .fontColor(C_MUTED)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Button(inst.id === this.activeInstanceId ? this.t('当前', 'Active') : this.t('切换', 'Use'))
                .height(28)
                .fontSize(11)
                .backgroundColor(inst.id === this.activeInstanceId ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => {
                  this.switchInstance(inst.id);
                })
              if (inst.id !== 'default') {
                Button(this.t('删', 'Del'))
                  .height(28)
                  .fontSize(11)
                  .fontColor(C_ERR)
                  .backgroundColor('#2B1D21')
                  .onClick((): void => {
                    this.deleteInstance(inst);
                  })
              }
            }
            .width('100%')
            .padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .borderRadius(8)
            .backgroundColor(this.cSidebar())
          }, (inst: InstanceEntry): string => `${inst.id}_${this.activeInstanceId}`)

          Row({ space: 8 }) {
            TextInput({ text: this.newInstanceName, placeholder: this.t('新实例名称（如 生存服 / 测试）', 'New instance name') })
              .layoutWeight(1)
              .height(36)
              .fontSize(12)
              .fontColor(C_TEXT)
              .placeholderColor(C_MUTED)
              .backgroundColor(this.cSidebar())
              .border({ width: 1, color: this.cBorder() })
              .borderRadius(8)
              .onChange((val: string): void => {
                this.newInstanceName = val;
              })
            Button(this.t('新建', 'Create'))
              .height(36)
              .fontSize(12)
              .backgroundColor(this.cAccentBtn())
              .onClick((): void => {
                this.createInstance();
              })
          }
          .width('100%')

          Button(this.portPhase === 'running' && this.portKind === 'mrpack'
            ? this.t('正在导入整合包...', 'Importing .mrpack...')
            : this.t('导入 .mrpack 整合包为新实例', 'Import .mrpack as Instance'))
            .width('100%')
            .height(36)
            .fontSize(12)
            .enabled(this.portPhase !== 'running')
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              this.pickAndImportMrpack();
            })

          Button(this.instanceExporting
            ? this.t('正在打包实例...', 'Exporting instance...')
            : this.t('导出当前实例 (.zip)', 'Export Active Instance (.zip)'))
            .width('100%')
            .height(36)
            .fontSize(12)
            .enabled(!this.instanceExporting)
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              this.exportActiveInstance();
            })

          if (this.portKind === 'mrpack' && this.portMessage.length > 0) {
            Text(this.portMessage).fontSize(11).fontColor(this.portPhase === 'done' ? C_OK : C_MUTED).width('100%')
          }
          if (this.portKind === 'mrpack' && this.portError.length > 0) {
            Text(this.portError).fontSize(11).fontColor(C_ERR).width('100%')
          }
        }
      }
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Resources Card
      Column({ space: 10 }) {
        Row() {
          Text(this.t('游戏资源 (26.3)', 'Game Files (26.3)'))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
          Blank()
          Text(this.resourcesReady ? this.t('资源完整', 'Prepared') : this.t('需要准备', 'Required'))
            .fontSize(12)
            .fontColor(this.resourcesReady ? C_OK : C_WARN)
        }
        .width('100%')

        Text(this.dlMessage.length > 0
          ? this.dlMessage
          : (this.resourcesReady
            ? this.t('已检测到 horizon-resources.json，可以直接进入游戏。', 'Prepared resources (horizon-resources.json) are ready.')
            : this.t('登录正版账号后可直接从 Mojang 官方下载，或导入电脑导出的 26.3 资源 zip。', 'Sign in to download from Mojang, or import a prepared 26.3 resource zip.')))
          .fontSize(12)
          .fontColor(C_MUTED)
          .width('100%')

        if (this.isDownloading() && this.dlTotal > 0) {
          Progress({ value: this.dlDone, total: this.dlTotal, type: ProgressType.Linear })
            .width('100%')
            .color(this.cAccent())
        }
        if (this.dlError.length > 0) {
          Text(this.dlError).fontSize(12).fontColor(C_ERR).width('100%')
        }
        if (this.importMessage.length > 0) {
          Text(this.importMessage).fontSize(12).fontColor(C_OK).width('100%')
        }
        if (this.importError.length > 0) {
          Text(this.importError).fontSize(12).fontColor(C_ERR).width('100%')
        }

        Row({ space: 10 }) {
          if (this.isDownloading()) {
            Button(this.t('取消下载', 'Cancel'))
              .layoutWeight(1)
              .height(40)
              .fontSize(13)
              .backgroundColor('#7F1D1D')
              .onClick((): void => {
                horizonBridge.dlCancel();
              })
          } else {
            Button(this.mojangReady ? this.t('重新校验下载', 'Re-verify Mojang') : this.t('从 Mojang 下载', 'Download 26.3'))
              .layoutWeight(1)
              .height(40)
              .fontSize(13)
              .enabled(this.ownsJava)
              .backgroundColor(this.ownsJava ? this.cAccentBtn() : this.cCardAlt())
              .onClick((): void => {
                horizonBridge.dlStart();
              })
          }

          Button(this.importPhase === 'running' ? this.t('导入中...', 'Importing...') : this.t('导入资源 (.zip)', 'Import (.zip)'))
            .layoutWeight(1)
            .height(40)
            .fontSize(13)
            .enabled(this.importPhase !== 'running')
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              this.pickAndImportZip();
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(16)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Overview Stats Grid
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Text(`${this.worlds.length}`)
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_TEXT)
          Text(this.t('存档世界', 'Worlds'))
            .fontSize(11)
            .fontColor(C_MUTED)
        }
        .layoutWeight(1)
        .padding(14)
        .borderRadius(12)
        .backgroundColor(this.cCard())
        .border({ width: 1, color: this.cBorder() })
        .onClick((): void => {
          this.activeTab = 'worlds';
          this.refreshLocalData();
        })

        Column({ space: 4 }) {
          Text(`${this.mods.length + this.resourcePacks.length + this.shaderPacks.length}`)
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_TEXT)
          Text(this.t('模组 / 包', 'Mods / Packs'))
            .fontSize(11)
            .fontColor(C_MUTED)
        }
        .layoutWeight(1)
        .padding(14)
        .borderRadius(12)
        .backgroundColor(this.cCard())
        .border({ width: 1, color: this.cBorder() })
        .onClick((): void => {
          this.activeTab = 'packs';
          this.refreshLocalData();
        })

        Column({ space: 4 }) {
          Text(this.gfxApiLabel.toUpperCase())
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.cAccent())
          Text(this.t('游戏内图形后端', 'In-game API'))
            .fontSize(11)
            .fontColor(C_MUTED)
        }
        .layoutWeight(1)
        .padding(14)
        .borderRadius(12)
        .backgroundColor(this.cCard())
        .border({ width: 1, color: this.cBorder() })
        .onClick((): void => {
          this.activeTab = 'settings';
          this.refreshLocalData();
        })
      }
      .width('100%')

      // Quick Touch & Tip Card
      Column({ space: 8 }) {
        Row() {
          Text(this.t('快捷操作', 'Quick Info'))
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
          Blank()
          Text(`${this.t('触控', 'Touch')}: ${this.touchSchemeLabel(this.touchScheme)}`)
            .fontSize(12)
            .fontColor(this.cAccent())
            .onClick((): void => {
              this.activeTab = 'settings';
            })
        }
        .width('100%')
        Text(this.t(
          '图形后端（Vulkan / OpenGL ES）与分辨率等均可在游戏内「选项 → 图形设置」中直接修改。',
          'Graphics backend (Vulkan / OpenGL ES) and rendering options are configured in-game under Options -> Graphics.'
        ))
          .fontSize(12)
          .fontColor(C_MUTED)
          .width('100%')
      }
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })
    }
    .width('100%')
  }

  @Builder
  private WorldsTab() {
    Column({ space: 12 }) {
      Row() {
        Column({ space: 2 }) {
          Text(this.worldsSubTab === 'servers' ? this.t('多人服务器', 'Servers') : this.t('世界存档', 'Worlds'))
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_TEXT)
          Text(this.worldsSubTab === 'servers'
            ? `${this.t('已保存服务器', 'Saved servers')}: ${this.servers.length} · servers.dat (NBT)`
            : `${this.t('备份数', 'Backups')}: ${this.backupCount} · ${this.t('服务器', 'Servers')}: ${this.servers.length}`)
            .fontSize(12)
            .fontColor(C_MUTED)
        }
        .alignItems(HorizontalAlign.Start)
        Blank()
        if (this.worldsSubTab === 'servers') {
          Button(this.t('添加', 'Add'))
            .height(34)
            .fontSize(12)
            .backgroundColor(this.cAccentBtn())
            .onClick((): void => {
              this.openAddServerForm();
            })
        } else {
          Button(this.t('刷新', 'Refresh'))
            .height(34)
            .fontSize(12)
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              this.refreshLocalData();
            })
        }
      }
      .width('100%')

      Row({ space: 8 }) {
        Button(`${this.t('世界存档', 'Worlds')} (${this.worlds.length})`)
          .layoutWeight(1)
          .height(34)
          .fontSize(12)
          .backgroundColor(this.worldsSubTab === 'worlds' ? this.cAccentBtn() : this.cCardAlt())
          .onClick((): void => {
            this.worldsSubTab = 'worlds';
          })
        Button(`${this.t('多人服务器', 'Servers')} (${this.servers.length})`)
          .layoutWeight(1)
          .height(34)
          .fontSize(12)
          .backgroundColor(this.worldsSubTab === 'servers' ? this.cAccentBtn() : this.cCardAlt())
          .onClick((): void => {
            this.worldsSubTab = 'servers';
          })
      }
      .width('100%')

      if (this.worldsSubTab === 'servers') {
        if (this.showServerForm) {
          Column({ space: 10 }) {
            Text(this.serverEditIndex >= 0 ? this.t('编辑服务器', 'Edit Server') : this.t('添加服务器', 'Add Server'))
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(C_TEXT)
              .width('100%')
            TextInput({ text: this.serverNameInput, placeholder: this.t('服务器名称', 'Server Name') })
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .placeholderColor(C_MUTED)
              .backgroundColor(this.cSidebar())
              .border({ width: 1, color: this.cBorder() })
              .borderRadius(8)
              .onChange((val: string): void => {
                this.serverNameInput = val;
              })
            TextInput({ text: this.serverIpInput, placeholder: this.t('地址（如 play.example.com:25565）', 'Address (host or host:port)') })
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .placeholderColor(C_MUTED)
              .backgroundColor(this.cSidebar())
              .border({ width: 1, color: this.cBorder() })
              .borderRadius(8)
              .onChange((val: string): void => {
                this.serverIpInput = val;
              })
            Row({ space: 6 }) {
              Text(this.t('服务器资源包:', 'Server packs:')).fontSize(12).fontColor(C_MUTED)
              Button(this.t('询问', 'Prompt'))
                .height(28).fontSize(11)
                .backgroundColor(this.serverAcceptTextures === -1 ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.serverAcceptTextures = -1; })
              Button(this.t('启用', 'Yes'))
                .height(28).fontSize(11)
                .backgroundColor(this.serverAcceptTextures === 1 ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.serverAcceptTextures = 1; })
              Button(this.t('禁用', 'No'))
                .height(28).fontSize(11)
                .backgroundColor(this.serverAcceptTextures === 0 ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.serverAcceptTextures = 0; })
            }
            .width('100%')
            Row({ space: 8 }) {
              Button(this.t('取消', 'Cancel'))
                .layoutWeight(1).height(34).fontSize(12).backgroundColor(this.cCardAlt())
                .onClick((): void => { this.showServerForm = false; })
              Button(this.t('保存', 'Save'))
                .layoutWeight(1).height(34).fontSize(12).backgroundColor(this.cAccentBtn())
                .onClick((): void => { this.saveServerForm(); })
            }
            .width('100%')
          }
          .width('100%')
          .padding(14)
          .borderRadius(14)
          .backgroundColor(this.cCard())
          .border({ width: 1, color: this.cBorder() })
        }

        if (this.servers.length === 0) {
          Column({ space: 6 }) {
            Text(this.t('暂无多人服务器', 'No saved servers'))
              .fontSize(14).fontColor(C_TEXT)
            Text(this.t('点击右上角「添加」即可直接写入游戏原版 servers.dat（保留隐藏记录）。', 'Tap Add to write directly to standard uncompressed servers.dat NBT.'))
              .fontSize(12).fontColor(C_MUTED)
          }
          .width('100%')
          .padding(24)
          .borderRadius(14)
          .backgroundColor(this.cCard())
          .border({ width: 1, color: this.cBorder() })
        } else {
          ForEach(this.servers, (srv: ServerEntry, idx: number): void => {
            Column({ space: 8 }) {
              Row({ space: 10 }) {
                Column({ space: 2 }) {
                  Text(srv.name).fontSize(15).fontWeight(FontWeight.Medium).fontColor(C_TEXT).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(srv.ip).fontSize(12).fontFamily('monospace').fontColor(this.cAccent()).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                this.StatusBadge(this.acceptTexturesLabel(srv.acceptTextures), C_MUTED)
              }
              .width('100%')
              Row({ space: 6 }) {
                Button(this.t('上移', 'Up'))
                  .layoutWeight(1).height(30).fontSize(11).backgroundColor(this.cCardAlt())
                  .enabled(idx > 0)
                  .onClick((): void => { this.moveServer(idx, -1); })
                Button(this.t('下移', 'Down'))
                  .layoutWeight(1).height(30).fontSize(11).backgroundColor(this.cCardAlt())
                  .enabled(idx < this.servers.length - 1)
                  .onClick((): void => { this.moveServer(idx, 1); })
                Button(this.t('编辑', 'Edit'))
                  .layoutWeight(1).height(30).fontSize(11).backgroundColor(this.cCardAlt())
                  .onClick((): void => { this.openEditServerForm(idx); })
                Button(this.t('删', 'Del'))
                  .height(30).fontSize(11).fontColor(C_ERR).backgroundColor('#2B1D21')
                  .onClick((): void => { this.deleteServer(idx); })
              }
              .width('100%')
            }
            .width('100%')
            .padding(14)
            .borderRadius(14)
            .backgroundColor(this.cCard())
            .border({ width: 1, color: this.cBorder() })
          }, (srv: ServerEntry, idx: number): string => `srv_${idx}_${srv.ip}_${srv.name}`)
        }

        Column({ space: 8 }) {
          Text(this.t('好友联机（Play with Friends · 免 VPN）', 'Play with Friends (No VPN Needed)'))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
            .width('100%')
          Text(this.t(
            '已接入上游 horizon-friends：世界内暂停菜单点击「好友」即可生成加密邀请码（STUN + UPnP/NAT-PMP/PCP + SPAKE2/ChaCha20-Poly1305）；标题页地球图标可输入邀请码直连，无需 Tailscale 或系统 VPN。',
            'Built-in horizon-friends: Pause -> Friends generates an encrypted invite code (STUN + UPnP/NAT-PMP/PCP + SPAKE2/ChaCha20-Poly1305). Title screen globe joins via code — no Tailscale or VPN required.'
          ))
            .fontSize(11)
            .fontColor(C_MUTED)
            .width('100%')
          Text(this.t('可选自建 horizon-relay 中继地址（双端 CGNAT 时填 host:port，留空仅直连）', 'Optional horizon-relay address (host:port for dual-CGNAT)'))
            .fontSize(10)
            .fontColor(C_MUTED)
            .width('100%')
          Row({ space: 8 }) {
            TextInput({ text: this.friendsRelayInput, placeholder: 'relay.example.com:7000' })
              .layoutWeight(1)
              .height(36)
              .fontSize(12)
              .fontColor(C_TEXT)
              .placeholderColor(C_MUTED)
              .backgroundColor(this.cCard())
              .border({ width: 1, color: this.cBorder() })
              .borderRadius(8)
              .onChange((val: string): void => {
                this.friendsRelayInput = val;
              })
            Button(this.t('保存', 'Save'))
              .height(36)
              .fontSize(12)
              .backgroundColor(this.cAccentBtn())
              .onClick((): void => {
                const ok = GameDataStore.writeFriendsRelay(this.filesDir, this.friendsRelayInput);
                this.toast(ok ? this.t('已保存中继地址（重启游戏生效）', 'Saved friendsRelay') : this.t('保存失败', 'Save failed'));
              })
          }
          .width('100%')
          Text(this.t(
            '注：horizon-server 独立服守护进程（RCON/MCP/Discord）与 Tailscale 系统级 VPN 守护进程仍需桌面 OS 权限。',
            'Note: headless horizon-server supervisor and Tailscale VPN daemon remain desktop-only.'
          ))
            .fontSize(10)
            .fontColor('#6E7488')
            .width('100%')
        }
        .width('100%')
        .padding(12)
        .borderRadius(12)
        .backgroundColor(this.cSidebar())
        .border({ width: 1, color: this.cBorder() })
      } else if (this.worlds.length === 0) {
        Column({ space: 6 }) {
          Text(this.t('暂无存档世界', 'No worlds yet'))
            .fontSize(14)
            .fontColor(C_TEXT)
          Text(this.t('进入游戏创建世界后，这里会支持备份、复制与删除。', 'Create a world in-game to back up, copy, or delete it here.'))
            .fontSize(12)
            .fontColor(C_MUTED)
        }
        .width('100%')
        .padding(24)
        .borderRadius(14)
        .backgroundColor(this.cCard())
        .border({ width: 1, color: this.cBorder() })
      } else {
        ForEach(this.worlds, (w: WorldEntry): void => {
          Column({ space: 10 }) {
            Row({ space: 12 }) {
              if (w.hasIcon) {
                Image(w.iconUri)
                  .width(48)
                  .height(48)
                  .borderRadius(8)
              } else {
                Column() {
                  Text(w.folder.substring(0, 1).toUpperCase())
                    .fontSize(20)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(this.cAccent())
                }
                .width(48)
                .height(48)
                .borderRadius(8)
                .justifyContent(FlexAlign.Center)
                .backgroundColor(this.cCardAlt())
              }
              Column({ space: 3 }) {
                Text(w.folder)
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(C_TEXT)
                Text(`${formatBytes(w.sizeBytes)} · ${formatTime(w.mtimeMs)}`)
                  .fontSize(12)
                  .fontColor(C_MUTED)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
            }
            .width('100%')

            Row({ space: 8 }) {
              Button(this.t('备份', 'Backup'))
                .layoutWeight(1)
                .height(34)
                .fontSize(12)
                .backgroundColor(this.cAccentBtn())
                .onClick((): void => {
                  GameDataStore.backupWorld(this.filesDir, w.folder)
                    .then((): void => {
                      this.refreshLocalData();
                      this.toast(this.t(`已备份：${w.folder}`, `Backed up: ${w.folder}`));
                    })
                    .catch((): void => {
                      this.toast(this.t('备份失败', 'Backup failed'));
                    });
                })
              Button(this.t('复制', 'Copy'))
                .layoutWeight(1)
                .height(34)
                .fontSize(12)
                .backgroundColor(this.cCardAlt())
                .onClick((): void => {
                  const dst = GameDataStore.copyWorld(this.filesDir, w.folder);
                  this.refreshLocalData();
                  this.toast(dst.length > 0 ? this.t(`已复制为：${dst}`, `Copied to: ${dst}`) : this.t('复制失败', 'Copy failed'));
                })
              Button(this.t('删除', 'Delete'))
                .layoutWeight(1)
                .height(34)
                .fontSize(12)
                .fontColor(C_ERR)
                .backgroundColor('#2B1D21')
                .onClick((): void => {
                  this.confirmAction(
                    this.t('删除世界', 'Delete World'),
                    this.t(`确定永久删除「${w.folder}」？建议先备份。`, `Permanently delete "${w.folder}"?`),
                    (): void => {
                      GameDataStore.deleteWorld(this.filesDir, w.folder);
                      this.refreshLocalData();
                    }
                  );
                })
            }
            .width('100%')

            // World Data Packs row
            Row() {
              Text(`${this.t('数据包', 'Data packs')}: ${w.dataPacks.length}`)
                .fontSize(12)
                .fontColor(C_MUTED)
              Blank()
              Button(this.t('添加数据包 (.zip)', 'Add Data Pack'))
                .height(28)
                .fontSize(11)
                .backgroundColor(this.cCardAlt())
                .onClick((): void => {
                  this.pickAndAddDataPack(w.folder);
                })
            }
            .width('100%')

            if (w.dataPacks.length > 0) {
              Column({ space: 6 }) {
                ForEach(w.dataPacks, (dp: string): void => {
                  Row({ space: 8 }) {
                    Text(dp)
                      .fontSize(12)
                      .fontColor(C_TEXT)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                    Button(this.t('删', 'Del'))
                      .height(24)
                      .fontSize(10)
                      .fontColor(C_ERR)
                      .backgroundColor('#2B1D21')
                      .onClick((): void => {
                        GameDataStore.deleteDataPack(this.filesDir, w.folder, dp);
                        this.refreshLocalData();
                      })
                  }
                  .width('100%')
                }, (dp: string): string => `${w.folder}_${dp}`)
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 8, bottom: 8 })
              .borderRadius(8)
              .backgroundColor(this.cSidebar())
            }
          }
          .width('100%')
          .padding(14)
          .borderRadius(14)
          .backgroundColor(this.cCard())
          .border({ width: 1, color: this.cBorder() })
        }, (w: WorldEntry): string => `${w.folder}_${w.mtimeMs}`)
      }
    }
    .width('100%')
  }

  @Builder
  private PacksTab() {
    Column({ space: 12 }) {
      Row() {
        Text(this.t('模组、包与截图', 'Mods, Packs & Shots'))
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor(C_TEXT)
        Blank()
        if (this.packSubTab === 'mods') {
          Row({ space: 6 }) {
            Button(this.portPhase === 'running' && this.portKind === 'jar'
              ? this.t('转换中...', 'Porting...')
              : this.t('转换 .jar', 'Port .jar'))
              .height(34)
              .fontSize(11)
              .enabled(this.portPhase !== 'running')
              .backgroundColor(this.cCardAlt())
              .onClick((): void => {
                this.pickAndPortJar();
              })
            Button(this.t('导入 .hmod', 'Import .hmod'))
              .height(34)
              .fontSize(11)
              .backgroundColor(this.cAccentBtn())
              .onClick((): void => {
                this.pickAndImportMod();
              })
          }
        } else if (this.packSubTab === 'resource' || this.packSubTab === 'shader') {
          Button(this.packSubTab === 'shader' ? this.t('添加光影包', 'Add Shader') : this.t('添加资源包', 'Add Pack'))
            .height(34)
            .fontSize(12)
            .backgroundColor(this.cAccentBtn())
            .onClick((): void => {
              this.pickAndAddPack(this.packSubTab);
            })
        }
      }
      .width('100%')

      Row({ space: 6 }) {
        Button(`${this.t('模组', 'Mods')} (${this.mods.length})`)
          .layoutWeight(1)
          .height(32)
          .fontSize(11)
          .padding({ left: 4, right: 4 })
          .backgroundColor(this.packSubTab === 'mods' ? this.cAccentBtn() : this.cCardAlt())
          .onClick((): void => {
            this.packSubTab = 'mods';
          })
        Button(this.t('浏览', 'Browse'))
          .layoutWeight(1)
          .height(32)
          .fontSize(11)
          .padding({ left: 4, right: 4 })
          .backgroundColor(this.packSubTab === 'browse' ? this.cAccentBtn() : this.cCardAlt())
          .onClick((): void => {
            this.packSubTab = 'browse';
            if (this.browseSource === 'horizon') {
              if (this.regProjects.length === 0 && !this.regLoading) {
                this.loadHorizonRegistry(false);
              }
            } else if (this.browseSource === 'modrinth') {
              if (this.browseHits.length === 0 && !this.browseLoading) {
                this.runModrinthSearch();
              }
            }
          })
        Button(`${this.t('资源', 'Res')} (${this.resourcePacks.length})`)
          .layoutWeight(1)
          .height(32)
          .fontSize(11)
          .padding({ left: 4, right: 4 })
          .backgroundColor(this.packSubTab === 'resource' ? this.cAccentBtn() : this.cCardAlt())
          .onClick((): void => {
            this.packSubTab = 'resource';
          })
        Button(`${this.t('光影', 'Shd')} (${this.shaderPacks.length})`)
          .layoutWeight(1)
          .height(32)
          .fontSize(11)
          .padding({ left: 4, right: 4 })
          .backgroundColor(this.packSubTab === 'shader' ? this.cAccentBtn() : this.cCardAlt())
          .onClick((): void => {
            this.packSubTab = 'shader';
          })
        Button(`${this.t('截图', 'Shot')} (${this.screenshots.length})`)
          .layoutWeight(1)
          .height(32)
          .fontSize(11)
          .padding({ left: 4, right: 4 })
          .backgroundColor(this.packSubTab === 'shots' ? this.cAccentBtn() : this.cCardAlt())
          .onClick((): void => {
            this.packSubTab = 'shots';
          })
      }
      .width('100%')

      if (this.packSubTab === 'mods') {
        Column({ space: 8 }) {
          Text(this.t(
            '已接入 Wasmtime Pulley64 便携字节码解释器（零 JIT / 零 PROT_EXEC，兼容鸿蒙签名沙箱）：可加载纯内容与 Wasm 逻辑 .hmod（若需运行依赖标准库的 Wasm 模组，请确保存在 horizon-wasm-std.wasm）。同时内置 horizon-port-pack（纯 Rust 无 JVM）提取 Java .jar 内容；原生 .so 仍受代码签名限制仅桌面可用。',
            'Embedded Wasmtime Pulley64 bytecode interpreter (zero JIT / zero PROT_EXEC, signed HarmonyOS compatible) runs content & Wasm .hmod mods (requires horizon-wasm-std.wasm). Built-in horizon-port-pack converts Java .jar content with no JVM; native .so remains desktop-only.'
          ))
            .fontSize(11)
            .fontColor(C_MUTED)
            .width('100%')
          if (this.portKind === 'jar' && this.portMessage.length > 0) {
            Text(this.portMessage).fontSize(11).fontColor(this.portPhase === 'done' ? C_OK : C_MUTED).width('100%')
          }
          if (this.portKind === 'jar' && this.portError.length > 0) {
            Text(this.portError).fontSize(11).fontColor(C_ERR).width('100%')
          }
        }
        .width('100%')
        .padding(12)
        .borderRadius(12)
        .backgroundColor(this.cSidebar())
        .border({ width: 1, color: this.cBorder() })

        if (this.mods.length === 0) {
          Text(this.t('暂无已安装模组，点击右上角导入 .hmod 文件。', 'No content mods installed yet.'))
            .fontSize(12)
            .fontColor(C_MUTED)
            .width('100%')
            .padding(20)
            .borderRadius(14)
            .backgroundColor(this.cCard())
            .border({ width: 1, color: this.cBorder() })
        } else {
          ForEach(this.mods, (m: ModEntry): void => {
            Row({ space: 10 }) {
              Column({ space: 2 }) {
                Text(m.modId).fontSize(14).fontWeight(FontWeight.Medium).fontColor(C_TEXT)
                Text(`${m.fileName} · ${formatBytes(m.sizeBytes)}`).fontSize(11).fontColor(C_MUTED).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: m.enabled })
                .selectedColor(this.cAccent())
                .onChange((isOn: boolean): void => {
                  GameDataStore.toggleMod(this.filesDir, m.modId, isOn);
                  this.refreshLocalData();
                })
              Button(this.t('删', 'Del'))
                .height(30)
                .fontSize(11)
                .fontColor(C_ERR)
                .backgroundColor('#2B1D21')
                .onClick((): void => {
                  this.confirmAction(this.t('删除模组', 'Delete Mod'), m.fileName, (): void => {
                    GameDataStore.deleteMod(this.filesDir, m.fileName, m.modId);
                    this.refreshLocalData();
                  });
                })
            }
            .width('100%')
            .padding(12)
            .borderRadius(12)
            .backgroundColor(this.cCard())
            .border({ width: 1, color: this.cBorder() })
          }, (m: ModEntry): string => `mod_${m.fileName}_${m.enabled}`)
        }
      } else if (this.packSubTab === 'browse') {
        Column({ space: 10 }) {
          Row({ space: 8 }) {
            Button(this.t('Horizon 官方仓库', 'Horizon Registry'))
              .layoutWeight(1)
              .height(34)
              .fontSize(12)
              .backgroundColor(this.browseSource === 'horizon' ? this.cAccentBtn() : this.cCardAlt())
              .onClick((): void => {
                this.browseSource = 'horizon';
                if (this.regProjects.length === 0 && !this.regLoading) {
                  this.loadHorizonRegistry(false);
                }
              })
            Button('Modrinth')
              .layoutWeight(1)
              .height(34)
              .fontSize(12)
              .backgroundColor(this.browseSource === 'modrinth' ? this.cAccentBtn() : this.cCardAlt())
              .onClick((): void => {
                this.browseSource = 'modrinth';
                if (this.browseHits.length === 0 && !this.browseLoading) {
                  this.runModrinthSearch();
                }
              })
          }
          .width('100%')

          Row({ space: 8 }) {
            Button('GitHub Release')
              .layoutWeight(1)
              .height(34)
              .fontSize(12)
              .backgroundColor(this.browseSource === 'github' ? this.cAccentBtn() : this.cCardAlt())
              .onClick((): void => {
                this.browseSource = 'github';
              })
            Button('CurseForge')
              .layoutWeight(1)
              .height(34)
              .fontSize(12)
              .backgroundColor(this.browseSource === 'curseforge' ? this.cAccentBtn() : this.cCardAlt())
              .onClick((): void => {
                this.browseSource = 'curseforge';
              })
          }
          .width('100%')

          Row({ space: 8 }) {
            TextInput({
              text: this.browseSource === 'github' ? this.ghRepoInput : this.browseQuery,
              placeholder: this.browseSource === 'horizon'
                ? this.t('筛选 Horizon 仓库（名称 / 作者）...', 'Filter Horizon registry...')
                : (this.browseSource === 'github'
                  ? this.t('owner/repo 或 Release 链接...', 'owner/repo or release URL...')
                  : (this.browseSource === 'curseforge'
                    ? this.t('搜索 CurseForge（需自备 API Key）...', 'Search CurseForge...')
                    : this.t('搜索 Modrinth（如 Faithful）...', 'Search Modrinth...')))
            })
              .layoutWeight(1)
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .placeholderColor(C_MUTED)
              .backgroundColor(this.cCard())
              .border({ width: 1, color: this.cBorder() })
              .borderRadius(10)
              .onChange((val: string): void => {
                if (this.browseSource === 'github') {
                  this.ghRepoInput = val;
                } else {
                  this.browseQuery = val;
                }
              })
              .onSubmit((): void => {
                if (this.browseSource === 'modrinth') {
                  this.runModrinthSearch();
                } else if (this.browseSource === 'github') {
                  this.runGitHubLookup();
                } else if (this.browseSource === 'curseforge') {
                  this.runCurseForgeSearch();
                }
              })
            Button(this.browseSource === 'horizon'
              ? (this.regLoading ? '...' : this.t('刷新', 'Sync'))
              : (this.browseSource === 'github'
                ? (this.ghLoading ? '...' : this.t('查询', 'Fetch'))
                : (this.browseSource === 'curseforge'
                  ? (this.cfLoading ? '...' : this.t('搜索', 'Search'))
                  : (this.browseLoading ? '...' : this.t('搜索', 'Search')))))
              .height(38)
              .fontSize(12)
              .backgroundColor(this.cAccentBtn())
              .onClick((): void => {
                if (this.browseSource === 'horizon') {
                  this.loadHorizonRegistry(true);
                } else if (this.browseSource === 'github') {
                  this.runGitHubLookup();
                } else if (this.browseSource === 'curseforge') {
                  this.runCurseForgeSearch();
                } else {
                  this.runModrinthSearch();
                }
              })
          }
          .width('100%')

          if (this.browseSource === 'horizon') {
            Row({ space: 6 }) {
              Button(this.t('内容模组', 'Mods'))
                .layoutWeight(1).height(30).fontSize(10).padding({ left: 2, right: 2 })
                .backgroundColor(this.regKind === 'mod' ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.regKind = 'mod'; })
              Button(this.t('资源包', 'Res'))
                .layoutWeight(1).height(30).fontSize(10).padding({ left: 2, right: 2 })
                .backgroundColor(this.regKind === 'resourcepack' ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.regKind = 'resourcepack'; })
              Button(this.t('光影', 'Shd'))
                .layoutWeight(1).height(30).fontSize(10).padding({ left: 2, right: 2 })
                .backgroundColor(this.regKind === 'shader' ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.regKind = 'shader'; })
              Button(this.t('数据包', 'Data'))
                .layoutWeight(1).height(30).fontSize(10).padding({ left: 2, right: 2 })
                .backgroundColor(this.regKind === 'datapack' ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.regKind = 'datapack'; })
              Button(this.t('源码模组', 'Source'))
                .layoutWeight(1).height(30).fontSize(10).padding({ left: 2, right: 2 })
                .backgroundColor(this.regKind === 'native-mod' ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.regKind = 'native-mod'; })
            }
            .width('100%')

            Text(this.regVerified
              ? this.t(
                `Ed25519 签名链已验证（epoch=${this.regEpoch}, seq=${this.regSeq}）。绿色：可用；黄色：待编译；红色：暂不支持。托管索引每日自动同步上游更新。提示：Wasm 模组经 Pulley64 字节码解释运行，叠加多个每帧回调模组可能明显降低帧率。`,
                `Ed25519 verified (epoch=${this.regEpoch}, seq=${this.regSeq}). Hosted index updates daily. Note: Pulley64 interprets Wasm without JIT; stacking per-frame mods can reduce FPS.`
              )
              : this.t(
                '同步时将调用内置 horizon-release-sign 执行 Ed25519 根钥与 roles 链防回滚校验，并校验索引与安装包 SHA-256。',
                'Sync runs built-in horizon-release-sign Ed25519 root/roles chain verification with anti-rollback checkpoint + SHA-256 checks.'
              ))
              .fontSize(10)
              .fontColor(this.regVerified ? C_OK : C_MUTED)
              .width('100%')

            if (this.regKind === 'datapack') {
              Text(this.browseWorld.length > 0
                ? `${this.t('安装目标世界', 'Target world')}: ${this.browseWorld}`
                : this.t('未找到世界存档，请先创建世界再安装数据包。', 'No world found yet.'))
                .fontSize(11)
                .fontColor(this.browseWorld.length > 0 ? this.cAccent() : C_WARN)
                .width('100%')
            }

            if (this.regError.length > 0) {
              Text(this.regError).fontSize(12).fontColor(C_ERR).width('100%')
            }

            if (this.regLoading) {
              Text(this.t('正在同步 Horizon 官方仓库索引（约 2.2 MB）...', 'Syncing Horizon registry index...')).fontSize(12).fontColor(C_MUTED).padding(16)
            } else if (this.filteredRegistryProjects().length === 0) {
              Text(this.t('暂无匹配项，可点击右上角「刷新」同步索引。', 'No matching projects.')).fontSize(12).fontColor(C_MUTED).padding(16)
            } else {
              ForEach(this.filteredRegistryProjects(), (proj: RegistryProject): void => {
                Row({ space: 10 }) {
                  Column({ space: 3 }) {
                    Row({ space: 6 }) {
                      Text(proj.name)
                        .fontSize(14)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(C_TEXT)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                      Text(proj.compatLabel)
                        .fontSize(9)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(proj.compatStatus === 'ready' ? '#22C55E' : (proj.compatStatus === 'unsupported' ? '#EF4444' : '#F59E0B'))
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(6)
                        .backgroundColor(proj.compatStatus === 'ready' ? '#132B1E' : (proj.compatStatus === 'unsupported' ? '#38181B' : '#33270F'))
                    }
                    .width('100%')
                    Text(proj.summary).fontSize(11).fontColor(C_MUTED).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(proj.compatReason.length > 0
                      ? `${proj.version} · ${proj.compatReason}`
                      : `${proj.version} · ${formatBytes(proj.fileSize)} · ${proj.downloads} ${this.t('次下载', 'dl')}`)
                      .fontSize(10)
                      .fontColor(proj.compatStatus === 'unsupported' ? '#F87171' : '#6E7488')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  if (this.installedStateForRegistry(proj) === 'installed') {
                    Button(this.t('已安装', 'Installed'))
                      .height(32)
                      .fontSize(11)
                      .enabled(false)
                      .fontColor('#86EFAC')
                      .backgroundColor('#132B1E')
                  } else if (this.installedStateForRegistry(proj) === 'update' && proj.compatStatus === 'ready') {
                    Button(this.regInstallingId === proj.id ? this.t('更新中', '...') : this.t('更新', 'Update'))
                      .height(32)
                      .fontSize(11)
                      .enabled(this.regInstallingId.length === 0)
                      .backgroundColor('#2563EB')
                      .onClick((): void => {
                        this.installRegistryProject(proj);
                      })
                  } else if (proj.compatStatus === 'ready') {
                    Button(this.regInstallingId === proj.id ? this.t('下载中', '...') : this.t('安装', 'Get'))
                      .height(32)
                      .fontSize(11)
                      .enabled(this.regInstallingId.length === 0)
                      .backgroundColor('#16A34A')
                      .onClick((): void => {
                        this.installRegistryProject(proj);
                      })
                  } else if (proj.compatStatus === 'pending' && (proj.supportedOnOhos || this.wasmBuilderUrlInput.trim().length > 0)) {
                    Button(this.regInstallingId === proj.id
                      ? this.t('编译中', '...')
                      : (this.wasmBuilderUrlInput.trim().length > 0 ? this.t('编译安装', 'Build') : this.t('尝试安装', 'Try')))
                      .height(32)
                      .fontSize(11)
                      .enabled(this.regInstallingId.length === 0)
                      .backgroundColor('#B45309')
                      .onClick((): void => {
                        this.installRegistryProject(proj);
                      })
                  } else if (proj.compatStatus === 'pending') {
                    Text(this.t('待托管', 'Queued'))
                      .fontSize(10)
                      .fontColor('#F59E0B')
                      .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                      .borderRadius(8)
                      .backgroundColor('#33270F')
                  } else {
                    Text(this.t('暂不支持', 'N/A'))
                      .fontSize(10)
                      .fontColor('#EF4444')
                      .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                      .borderRadius(8)
                      .backgroundColor('#38181B')
                  }
                }
                .width('100%')
                .padding(12)
                .borderRadius(12)
                .backgroundColor(this.cCard())
                .border({ width: 1, color: this.cBorder() })
              }, (proj: RegistryProject): string => `reg_${proj.id}_${proj.version}_${this.installedStateForRegistry(proj)}_${this.regInstallingId === proj.id}`)
            }
          } else if (this.browseSource === 'modrinth') {
          Row({ space: 8 }) {
            Button(this.t('资源包', 'Resource'))
              .height(30)
              .fontSize(11)
              .backgroundColor(this.browseKind === 'resourcepack' ? this.cAccentBtn() : this.cCardAlt())
              .onClick((): void => {
                this.browseKind = 'resourcepack';
                this.runModrinthSearch();
              })
            Button(this.t('数据包', 'Data Pack'))
              .height(30)
              .fontSize(11)
              .backgroundColor(this.browseKind === 'datapack' ? this.cAccentBtn() : this.cCardAlt())
              .onClick((): void => {
                this.browseKind = 'datapack';
                this.runModrinthSearch();
              })
            Blank()
            Text(this.t('仅 26.3', '26.3 only')).fontSize(11).fontColor(C_MUTED)
            Toggle({ type: ToggleType.Switch, isOn: this.browseOnly263 })
              .selectedColor(this.cAccent())
              .onChange((v: boolean): void => {
                this.browseOnly263 = v;
                this.runModrinthSearch();
              })
          }
          .width('100%')

          if (this.browseKind === 'datapack') {
            Text(this.browseWorld.length > 0
              ? `${this.t('安装目标世界', 'Target world')}: ${this.browseWorld}`
              : this.t('未找到世界存档，请先创建世界再安装数据包。', 'No world found yet.'))
              .fontSize(11)
              .fontColor(this.browseWorld.length > 0 ? this.cAccent() : C_WARN)
              .width('100%')
          }

          Text(this.t(
            '直连 Modrinth 公共 API（cdn.modrinth.com + SHA-512 严格校验）。Java 模组需经电脑端 horizon-port-pack 转换后以 .hmod 导入。',
            'Direct Modrinth API (cdn.modrinth.com + SHA-512 verified). Java mods require horizon-port-pack conversion to .hmod.'
          ))
            .fontSize(10)
            .fontColor(C_MUTED)
            .width('100%')

          if (this.browseError.length > 0) {
            Text(this.browseError).fontSize(12).fontColor(C_ERR).width('100%')
          }

          if (this.browseLoading) {
            Text(this.t('正在搜索 Modrinth...', 'Searching Modrinth...')).fontSize(12).fontColor(C_MUTED).padding(16)
          } else if (this.browseHits.length === 0) {
            Text(this.t('暂无匹配结果（可尝试关闭「仅 26.3」）。', 'No matching results.')).fontSize(12).fontColor(C_MUTED).padding(16)
          } else {
            ForEach(this.browseHits, (hit: ModrinthHit): void => {
              Row({ space: 10 }) {
                Column({ space: 3 }) {
                  Text(hit.title).fontSize(14).fontWeight(FontWeight.Medium).fontColor(C_TEXT).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(hit.description).fontSize(11).fontColor(C_MUTED).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(`${hit.author} · ${hit.downloads} ${this.t('次下载', 'dl')}`).fontSize(10).fontColor('#6E7488')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                if (this.isModrinthInstalled(hit.projectId, this.browseKind)) {
                  Button(this.t('已安装', 'Installed'))
                    .height(32)
                    .fontSize(11)
                    .enabled(false)
                    .fontColor('#86EFAC')
                    .backgroundColor('#132B1E')
                } else {
                  Button(this.browseInstallingId === hit.projectId ? this.t('校验中', '...') : this.t('安装', 'Get'))
                    .height(32)
                    .fontSize(11)
                    .enabled(this.browseInstallingId.length === 0)
                    .backgroundColor(this.cAccentBtn())
                    .onClick((): void => {
                      this.installModrinthHit(hit);
                    })
                }
              }
              .width('100%')
              .padding(12)
              .borderRadius(12)
              .backgroundColor(this.cCard())
              .border({ width: 1, color: this.cBorder() })
            }, (hit: ModrinthHit): string => `${hit.projectId}_${this.browseKind}_${this.isModrinthInstalled(hit.projectId, this.browseKind)}_${this.browseInstallingId === hit.projectId}`)
          }
          } else if (this.browseSource === 'github') {
            Text(this.t(
              '直连 GitHub Release（仅允许 github.com 与 githubusercontent.com 域名）。第三方仓库未经官方审核，请自行核对作者与 SHA-256。',
              'Fetches GitHub Releases directly. Third-party repositories are unreviewed; verify author and SHA-256 before installing.'
            ))
              .fontSize(10)
              .fontColor(C_WARN)
              .width('100%')

            if (this.ghError.length > 0) {
              Text(this.ghError).fontSize(12).fontColor(C_ERR).width('100%')
            }

            if (this.ghLoading) {
              Text(this.t('正在读取 Release 附件...', 'Fetching release assets...')).fontSize(12).fontColor(C_MUTED).padding(16)
            } else if (this.ghAssets.length === 0) {
              Text(this.t('输入 owner/repo 或 Release 链接后点击查询。', 'Enter owner/repo or a release URL and tap Fetch.')).fontSize(12).fontColor(C_MUTED).padding(16)
            } else {
              ForEach(this.ghAssets, (asset: GitHubReleaseAsset): void => {
                Row({ space: 10 }) {
                  Column({ space: 3 }) {
                    Text(asset.name).fontSize(13).fontWeight(FontWeight.Medium).fontColor(C_TEXT).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${asset.repoSlug} · ${asset.tagName} · ${formatBytes(asset.size)} · ${asset.kind}`).fontSize(10).fontColor(C_MUTED)
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  if (this.isFileInstalledLocally(asset.name, asset.kind)) {
                    Button(this.t('已安装', 'Installed'))
                      .height(32)
                      .fontSize(11)
                      .enabled(false)
                      .fontColor('#86EFAC')
                      .backgroundColor('#132B1E')
                  } else {
                    Button(this.ghInstallingName === asset.name ? this.t('下载中', '...') : this.t('安装', 'Get'))
                      .height(32)
                      .fontSize(11)
                      .enabled(this.ghInstallingName.length === 0)
                      .backgroundColor(this.cAccentBtn())
                      .onClick((): void => {
                        this.installGitHubAsset(asset);
                      })
                  }
                }
                .width('100%')
                .padding(12)
                .borderRadius(12)
                .backgroundColor(this.cCard())
                .border({ width: 1, color: this.cBorder() })
              }, (asset: GitHubReleaseAsset): string => `${asset.repoSlug}_${asset.tagName}_${asset.name}_${this.isFileInstalledLocally(asset.name, asset.kind)}`)
            }
          } else if (this.browseSource === 'curseforge') {
            Row({ space: 6 }) {
              Button(this.t('资源包', 'Resource'))
                .layoutWeight(1).height(30).fontSize(11)
                .backgroundColor(this.cfKind === 'resourcepack' ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.cfKind = 'resourcepack'; })
              Button(this.t('光影', 'Shader'))
                .layoutWeight(1).height(30).fontSize(11)
                .backgroundColor(this.cfKind === 'shader' ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.cfKind = 'shader'; })
              Button(this.t('数据包', 'Data Pack'))
                .layoutWeight(1).height(30).fontSize(11)
                .backgroundColor(this.cfKind === 'datapack' ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => { this.cfKind = 'datapack'; })
            }
            .width('100%')

            Text(this.cfApiKeyInput.trim().length > 0
              ? this.t('仅支持资源包 / 光影 / 数据包（forgecdn.net 直链）。', 'Supports resource packs, shaders, and data packs via forgecdn.net.')
              : this.t('请先在「设置 -> CurseForge API Key」填入你自己的 API Key。', 'Set your own CurseForge API Key in Settings first.'))
              .fontSize(10)
              .fontColor(this.cfApiKeyInput.trim().length > 0 ? C_MUTED : C_WARN)
              .width('100%')

            if (this.cfKind === 'datapack') {
              Text(this.browseWorld.length > 0
                ? `${this.t('安装目标世界', 'Target world')}: ${this.browseWorld}`
                : this.t('未找到世界存档，请先创建世界再安装数据包。', 'No world found yet.'))
                .fontSize(11)
                .fontColor(this.browseWorld.length > 0 ? this.cAccent() : C_WARN)
                .width('100%')
            }

            if (this.cfError.length > 0) {
              Text(this.cfError).fontSize(12).fontColor(C_ERR).width('100%')
            }

            if (this.cfLoading) {
              Text(this.t('正在搜索 CurseForge...', 'Searching CurseForge...')).fontSize(12).fontColor(C_MUTED).padding(16)
            } else if (this.cfHits.length === 0) {
              Text(this.t('输入关键字并点击搜索。', 'Enter a query and tap Search.')).fontSize(12).fontColor(C_MUTED).padding(16)
            } else {
              ForEach(this.cfHits, (hit: CurseForgeHit): void => {
                Row({ space: 10 }) {
                  Column({ space: 3 }) {
                    Text(hit.name).fontSize(14).fontWeight(FontWeight.Medium).fontColor(C_TEXT).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(hit.summary).fontSize(11).fontColor(C_MUTED).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${hit.fileName} · ${formatBytes(hit.fileLength)} · ${hit.downloadCount} ${this.t('次下载', 'dl')}`).fontSize(10).fontColor('#6E7488').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  if (this.isFileInstalledLocally(hit.fileName, hit.kind)) {
                    Button(this.t('已安装', 'Installed'))
                      .height(32)
                      .fontSize(11)
                      .enabled(false)
                      .fontColor('#86EFAC')
                      .backgroundColor('#132B1E')
                  } else {
                    Button(this.cfInstallingId === hit.id ? this.t('下载中', '...') : this.t('安装', 'Get'))
                      .height(32)
                      .fontSize(11)
                      .enabled(this.cfInstallingId === 0)
                      .backgroundColor(this.cAccentBtn())
                      .onClick((): void => {
                        this.installCurseForgeHit(hit);
                      })
                  }
                }
                .width('100%')
                .padding(12)
                .borderRadius(12)
                .backgroundColor(this.cCard())
                .border({ width: 1, color: this.cBorder() })
              }, (hit: CurseForgeHit): string => `cf_${hit.id}_${hit.kind}_${this.isFileInstalledLocally(hit.fileName, hit.kind)}`)
            }
          }
        }
        .width('100%')
      } else if (this.packSubTab === 'resource') {
        if (this.resourcePacks.length === 0) {
          Text(this.t('暂无第三方资源包，点击右上角添加 .zip 文件。', 'No resource packs installed yet.'))
            .fontSize(12)
            .fontColor(C_MUTED)
            .width('100%')
            .padding(20)
            .borderRadius(14)
            .backgroundColor(this.cCard())
            .border({ width: 1, color: this.cBorder() })
        } else {
          ForEach(this.resourcePacks, (p: PackEntry): void => {
            Row({ space: 10 }) {
              Column({ space: 2 }) {
                Text(p.name).fontSize(14).fontColor(C_TEXT).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(formatBytes(p.sizeBytes)).fontSize(11).fontColor(C_MUTED)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: p.enabled })
                .selectedColor(this.cAccent())
                .onChange((isOn: boolean): void => {
                  GameDataStore.toggleResourcePack(this.filesDir, p.name, isOn);
                  this.refreshLocalData();
                })
              Button(this.t('删', 'Del'))
                .height(30)
                .fontSize(11)
                .fontColor(C_ERR)
                .backgroundColor('#2B1D21')
                .onClick((): void => {
                  this.confirmAction(this.t('删除资源包', 'Delete Pack'), p.name, (): void => {
                    GameDataStore.deletePack(this.filesDir, 'resource', p.name);
                    this.refreshLocalData();
                  });
                })
            }
            .width('100%')
            .padding(12)
            .borderRadius(12)
            .backgroundColor(this.cCard())
            .border({ width: 1, color: this.cBorder() })
          }, (p: PackEntry): string => `res_${p.name}_${p.enabled}`)
        }
      } else if (this.packSubTab === 'shader') {
        if (this.shaderPacks.length === 0) {
          Text(this.t('暂无光影包，点击右上角添加 .zip / .hshader 文件。', 'No shader packs installed yet.'))
            .fontSize(12)
            .fontColor(C_MUTED)
            .width('100%')
            .padding(20)
            .borderRadius(14)
            .backgroundColor(this.cCard())
            .border({ width: 1, color: this.cBorder() })
        } else {
          ForEach(this.shaderPacks, (p: PackEntry): void => {
            Row({ space: 10 }) {
              Column({ space: 2 }) {
                Text(p.name).fontSize(14).fontColor(C_TEXT).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(formatBytes(p.sizeBytes)).fontSize(11).fontColor(C_MUTED)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Button(p.enabled ? this.t('已启用', 'Active') : this.t('启用', 'Use'))
                .height(30)
                .fontSize(11)
                .backgroundColor(p.enabled ? this.cAccentBtn() : this.cCardAlt())
                .onClick((): void => {
                  GameDataStore.selectShaderPack(this.filesDir, p.enabled ? '' : p.name);
                  this.refreshLocalData();
                })
              Button(this.t('删', 'Del'))
                .height(30)
                .fontSize(11)
                .fontColor(C_ERR)
                .backgroundColor('#2B1D21')
                .onClick((): void => {
                  this.confirmAction(this.t('删除光影包', 'Delete Shader'), p.name, (): void => {
                    GameDataStore.deletePack(this.filesDir, 'shader', p.name);
                    this.refreshLocalData();
                  });
                })
            }
            .width('100%')
            .padding(12)
            .borderRadius(12)
            .backgroundColor(this.cCard())
            .border({ width: 1, color: this.cBorder() })
          }, (p: PackEntry): string => `shd_${p.name}_${p.enabled}`)
        }
      } else {
        if (this.screenshots.length === 0) {
          Text(this.t('暂无游戏截图（游戏内按 F2 保存）。', 'No screenshots yet (saved with F2 in-game).'))
            .fontSize(12)
            .fontColor(C_MUTED)
            .width('100%')
            .padding(20)
            .borderRadius(14)
            .backgroundColor(this.cCard())
            .border({ width: 1, color: this.cBorder() })
        } else {
          ForEach(this.screenshots, (s: ScreenshotEntry): void => {
            Row({ space: 10 }) {
              Image(s.uri)
                .width(64)
                .height(36)
                .borderRadius(6)
              Column({ space: 2 }) {
                Text(s.name).fontSize(13).fontColor(C_TEXT).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(`${formatBytes(s.sizeBytes)} · ${formatTime(s.mtimeMs)}`).fontSize(11).fontColor(C_MUTED)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Button(this.t('删', 'Del'))
                .height(30)
                .fontSize(11)
                .fontColor(C_ERR)
                .backgroundColor('#2B1D21')
                .onClick((): void => {
                  this.confirmAction(this.t('删除截图', 'Delete Screenshot'), s.name, (): void => {
                    GameDataStore.deleteScreenshot(this.filesDir, s.name);
                    this.refreshLocalData();
                  });
                })
            }
            .width('100%')
            .padding(10)
            .borderRadius(12)
            .backgroundColor(this.cCard())
            .border({ width: 1, color: this.cBorder() })
          }, (s: ScreenshotEntry): string => `${s.name}_${s.mtimeMs}`)
        }
      }
    }
    .width('100%')
  }

  private filteredLogText(): string {
    if (this.logText.length === 0) {
      return this.t('（暂无 latest.log 日志，运行一次游戏后会显示）', '(No latest.log yet. Launch the game once to populate.)');
    }
    const q = this.logFilter.trim().toLowerCase();
    if (q.length === 0) {
      return this.logText;
    }
    return this.logText
      .split('\n')
      .filter((line: string): boolean => line.toLowerCase().indexOf(q) !== -1)
      .join('\n');
  }

  @Builder
  private LogsTab() {
    Column({ space: 12 }) {
      Row() {
        Column({ space: 2 }) {
          Text(this.t('控制台与日志', 'Console & Logs'))
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_TEXT)
          Text(`${this.t('行数', 'Lines')}: ${this.logLineCount} · ${this.t('归档', 'Archives')}: ${this.logArchiveCount} · ${this.t('崩溃报告', 'Crashes')}: ${this.logCrashCount}`)
            .fontSize(12)
            .fontColor(this.logCrashCount > 0 ? C_WARN : C_MUTED)
        }
        .alignItems(HorizontalAlign.Start)
        Blank()
        Button(this.t('复制', 'Copy'))
          .height(34)
          .fontSize(12)
          .backgroundColor(this.cCardAlt())
          .margin({ right: 6 })
          .onClick((): void => {
            this.copyText(this.filteredLogText());
          })
        Button(this.t('刷新', 'Refresh'))
          .height(34)
          .fontSize(12)
          .backgroundColor(this.cAccentBtn())
          .onClick((): void => {
            this.refreshLocalData();
          })
      }
      .width('100%')

      TextInput({ text: this.logFilter, placeholder: this.t('关键词过滤日志...', 'Filter log lines...') })
        .height(38)
        .fontSize(13)
        .fontColor(C_TEXT)
        .placeholderColor(C_MUTED)
        .backgroundColor(this.cCard())
        .border({ width: 1, color: this.cBorder() })
        .borderRadius(10)
        .onChange((val: string): void => {
          this.logFilter = val;
        })

      Scroll() {
        Text(this.filteredLogText())
          .fontSize(11)
          .fontFamily('monospace')
          .fontColor('#CBD5E1')
          .width('100%')
          .padding(12)
      }
      .width('100%')
      .constraintSize({ minHeight: 260, maxHeight: 520 })
      .backgroundColor('#0B0D12')
      .borderRadius(12)
      .border({ width: 1, color: this.cBorder() })
    }
    .width('100%')
  }

  @Builder
  private SettingsTab() {
    Column({ space: 12 }) {
      Text(this.t('设置', 'Settings'))
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor(C_TEXT)
        .width('100%')

      // Account Card
      Column({ space: 10 }) {
        Row() {
          Text(this.t('Microsoft 正版账号', 'Microsoft Account'))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
          Blank()
          this.StatusBadge(
            this.ownsJava ? this.t('已验证', 'Verified') : (this.authPhase === 'awaiting_code' ? this.t('等待授权', 'Waiting') : this.t('未登录', 'Signed out')),
            this.ownsJava ? C_OK : C_MUTED
          )
        }
        .width('100%')

        if (this.ownsJava && this.accountName.length > 0) {
          Row({ space: 8 }) {
            Text(this.accountName).fontSize(15).fontWeight(FontWeight.Medium).fontColor(C_TEXT)
            Text(this.accountUuid.substring(0, 8)).fontSize(11).fontColor(C_MUTED)
            Blank()
            Button(this.t('退出', 'Sign out'))
              .height(30)
              .fontSize(12)
              .backgroundColor(this.cCardAlt())
              .onClick((): void => {
                horizonBridge.authSignOut();
                AccountStore.clearPublicProfile(this.filesDir);
                AccountStore.clearSecrets();
              })
          }
          .width('100%')
        } else {
          if (this.clientIdInput.length === 0) {
            Text(this.t('未配置构建期 Client ID（开源构建请在打包前放入 msa_client_id.local.txt）', 'Built-in Client ID not configured at build time'))
              .fontSize(11)
              .fontColor(C_WARN)
              .width('100%')
          }

          if (this.authPhase === 'awaiting_code' && this.authUserCode.length > 0) {
            Column({ space: 6 }) {
              Text(this.authUserCode)
                .fontSize(20)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.cAccent())
                .width('100%')
                .textAlign(TextAlign.Center)
              Row({ space: 8 }) {
                Button(this.t('复制授权码', 'Copy Code'))
                  .layoutWeight(1)
                  .height(34)
                  .fontSize(12)
                  .backgroundColor(this.cCardAlt())
                  .onClick((): void => {
                    this.copyText(this.authUserCode);
                  })
                Button(this.t('打开网页授权', 'Open Link'))
                  .layoutWeight(1)
                  .height(34)
                  .fontSize(12)
                  .backgroundColor(this.cAccentBtn())
                  .onClick((): void => {
                    this.openBrowser(this.authUri);
                  })
              }
              .width('100%')
            }
            .width('100%')
            .padding(10)
            .borderRadius(10)
            .backgroundColor(this.cSidebar())
          }

          if (this.authError.length > 0) {
            Text(this.authError).fontSize(12).fontColor(C_ERR).width('100%')
          }
        }

        Button(this.ownsJava && this.accountName.length > 0
          ? this.t('添加 / 登录其他 Microsoft 账号', 'Add Another Microsoft Account')
          : this.t('使用 Microsoft 账号登录', 'Sign in with Microsoft'))
          .width('100%')
          .height(40)
          .fontSize(13)
          .backgroundColor(this.ownsJava && this.accountName.length > 0 ? this.cCardAlt() : this.cAccentBtn())
          .enabled(this.clientIdInput.length > 0)
          .onClick((): void => {
            horizonBridge.authStart();
          })

        if (this.savedAccounts.length > 0) {
          Column({ space: 6 }) {
            Text(this.t('已保存账号（快速切换）', 'Saved Accounts'))
              .fontSize(11)
              .fontColor(C_MUTED)
              .width('100%')
            ForEach(this.savedAccounts, (acc: SavedAccountEntry): void => {
              Row({ space: 8 }) {
                Column({ space: 1 }) {
                  Text(acc.name)
                    .fontSize(13)
                    .fontColor(acc.uuid === this.accountUuid ? this.cAccent() : C_TEXT)
                  Text(acc.uuid.substring(0, 8))
                    .fontSize(10)
                    .fontColor(C_MUTED)
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Button(acc.uuid === this.accountUuid ? this.t('当前', 'Active') : this.t('切换', 'Switch'))
                  .height(28)
                  .fontSize(11)
                  .backgroundColor(acc.uuid === this.accountUuid ? this.cAccentBtn() : this.cCardAlt())
                  .onClick((): void => {
                    this.switchSavedAccount(acc.uuid);
                  })
                Button(this.t('删', 'Del'))
                  .height(28)
                  .fontSize(11)
                  .fontColor(C_ERR)
                  .backgroundColor('#2B1D21')
                  .onClick((): void => {
                    this.removeSavedAccount(acc);
                  })
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .borderRadius(8)
              .backgroundColor(this.cSidebar())
            }, (acc: SavedAccountEntry): string => `acc_${acc.uuid}_${this.accountUuid}`)
          }
          .width('100%')
        }
      }
      .width('100%')
      .padding(16)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Graphics & Mobile Performance Presets Card (NO backend override!)
      Column({ space: 10 }) {
        Row() {
          Text(this.t('图形与移动性能预设', 'Graphics & Mobile Performance'))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
          Blank()
          this.StatusBadge(this.gfxApiLabel.toUpperCase(), this.cAccent())
        }
        .width('100%')

        Text(this.t(
          `当前参数：LOD ${this.gfxLod} · 分辨率 ${this.gfxResScale}% · HDR ${this.gfxHdr ? '开' : '关'} · 工作线程 ${this.gfxWorkers}。\n图形后端（Vulkan / OpenGL ES）请在游戏内「选项 → 图形设置」中修改。`,
          `Current: LOD ${this.gfxLod} · Scale ${this.gfxResScale}% · HDR ${this.gfxHdr ? 'ON' : 'OFF'} · Workers ${this.gfxWorkers}.\nSwitch Vulkan / OpenGL ES inside the game under Options -> Graphics.`
        ))
          .fontSize(11)
          .fontColor(C_MUTED)
          .width('100%')

        if (this.gfxHdr && Number(this.gfxLod) >= 100) {
          Text(this.t(
            '检测到当前仍是桌面高开销默认值（HDR 开 + LOD 128）。手机游玩建议点击「平衡流畅」以降低发热和内存占用。',
            'Desktop defaults detected (HDR ON + LOD 128). Tap Balanced for cooler thermals and lower RAM usage.'
          ))
            .fontSize(11)
            .fontColor(C_WARN)
            .width('100%')
        }

        Row({ space: 8 }) {
          Button(this.t('省电模式', 'Battery'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.gfxPreset === 'battery' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => {
              this.applyPerfPreset('battery');
            })
          Button(this.t('平衡流畅', 'Balanced'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.gfxPreset === 'balanced' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => {
              this.applyPerfPreset('balanced');
            })
          Button(this.t('高画质', 'Quality'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.gfxPreset === 'quality' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => {
              this.applyPerfPreset('quality');
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(16)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Touch Controls Card
      Column({ space: 10 }) {
        Text(this.t('触控交互（参考基岩版）', 'Touch Controls (Bedrock Style)'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(C_TEXT)
          .width('100%')

        Row({ space: 8 }) {
          Button(this.t('摇杆准星', 'Crosshair'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.touchScheme === 'crosshair' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => {
              this.selectTouchScheme('crosshair');
            })
          Button(this.t('基岩点按', 'Bedrock Tap'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.touchScheme === 'tap' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => {
              this.selectTouchScheme('tap');
            })
        }
        .width('100%')

        Row({ space: 8 }) {
          Button(this.t('十字键点按', 'D-Pad Tap'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.touchScheme === 'dpad_tap' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => {
              this.selectTouchScheme('dpad_tap');
            })
          Button(this.t('十字键准星', 'D-Pad Crosshair'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.touchScheme === 'dpad_split' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => {
              this.selectTouchScheme('dpad_split');
            })
        }
        .width('100%')

        Row() {
          Text(this.t('左手模式', 'Left-handed')).fontSize(13).fontColor(C_TEXT)
          Blank()
          Toggle({ type: ToggleType.Switch, isOn: this.touchLeftHanded })
            .selectedColor(this.cAccent())
            .onChange((v: boolean): void => {
              this.touchLeftHanded = v;
              this.saveTouchConfig();
            })
        }
        .width('100%')

        Row() {
          Text(this.t('动态摇杆', 'Dynamic Joystick')).fontSize(13).fontColor(C_TEXT)
          Blank()
          Toggle({ type: ToggleType.Switch, isOn: this.touchDynamicJoystick })
            .selectedColor(this.cAccent())
            .onChange((v: boolean): void => {
              this.touchDynamicJoystick = v;
              this.saveTouchConfig();
            })
        }
        .width('100%')

        Row() {
          Text(this.t('摇杆推满自动疾跑', 'Sprint with Joystick')).fontSize(13).fontColor(C_TEXT)
          Blank()
          Toggle({ type: ToggleType.Switch, isOn: this.touchSprintJoystick })
            .selectedColor(this.cAccent())
            .onChange((v: boolean): void => {
              this.touchSprintJoystick = v;
              this.saveTouchConfig();
            })
        }
        .width('100%')

        Column({ space: 2 }) {
          Row() {
            Text(this.t('按钮缩放', 'Button Scale')).fontSize(12).fontColor(C_MUTED)
            Blank()
            Text(`${Math.round(this.touchButtonScale * 100)}%`).fontSize(12).fontColor(C_TEXT)
          }
          .width('100%')
          Slider({ value: this.touchButtonScale, min: 0.6, max: 1.6, step: 0.05 })
            .selectedColor(this.cAccent())
            .onChange((v: number): void => {
              this.touchButtonScale = v;
              this.saveTouchConfig();
            })
        }
        .width('100%')

        Column({ space: 2 }) {
          Row() {
            Text(this.t('视角灵敏度', 'Look Sensitivity')).fontSize(12).fontColor(C_MUTED)
            Blank()
            Text(`${this.touchSensitivity.toFixed(2)}x`).fontSize(12).fontColor(C_TEXT)
          }
          .width('100%')
          Slider({ value: this.touchSensitivity, min: 0.5, max: 2.0, step: 0.05 })
            .selectedColor(this.cAccent())
            .onChange((v: number): void => {
              this.touchSensitivity = v;
              this.saveTouchConfig();
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(16)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Hosted GitHub Wasm Index & Optional Auto-Build Service Card
      Column({ space: 10 }) {
        Text(this.t('托管 Wasm 模组索引与编译服务', 'Hosted Wasm Index & Builder'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(C_TEXT)
          .width('100%')
        Text(this.t(
          '默认读取 GitHub Releases 托管的预编译 Wasm 模组索引（ohos-wasm-index.json），可自行替换为镜像或自建地址。',
          'Defaults to GitHub Releases hosted ohos-wasm-index.json; override with any mirror or self-hosted index.'
        ))
          .fontSize(11)
          .fontColor(C_MUTED)
          .width('100%')
        Row({ space: 8 }) {
          TextInput({ text: this.hostedIndexUrlInput, placeholder: GameDataStore.DEFAULT_HOSTED_WASM_INDEX })
            .layoutWeight(1)
            .height(38)
            .fontSize(11)
            .fontColor(C_TEXT)
            .placeholderColor(C_MUTED)
            .backgroundColor(this.cSidebar())
            .border({ width: 1, color: this.cBorder() })
            .borderRadius(8)
            .onChange((val: string): void => {
              this.hostedIndexUrlInput = val.trim();
            })
          Button(this.t('保存', 'Save'))
            .height(38)
            .fontSize(12)
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              GameDataStore.writeHostedWasmIndexUrl(this.filesDir, this.hostedIndexUrlInput);
              this.toast(this.t('已保存托管索引地址', 'Saved hosted index URL'));
            })
          Button(this.t('默认', 'Reset'))
            .height(38)
            .fontSize(12)
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              this.hostedIndexUrlInput = GameDataStore.DEFAULT_HOSTED_WASM_INDEX;
              GameDataStore.writeHostedWasmIndexUrl(this.filesDir, '');
              this.toast(this.t('已恢复 GitHub 默认托管地址', 'Restored default GitHub index'));
            })
        }
        .width('100%')

        Text(this.t(
          '可选本地/局域网编译服务（用于尚未进入托管索引的黄色待编译模组；USB 可用 hdc rport tcp:8787 tcp:8787 填 http://127.0.0.1:8787）。',
          'Optional wasm-build-server.py URL for yellow pending mods.'
        ))
          .fontSize(11)
          .fontColor(C_MUTED)
          .width('100%')
        Row({ space: 8 }) {
          TextInput({ text: this.wasmBuilderUrlInput, placeholder: 'http://127.0.0.1:8787' })
            .layoutWeight(1)
            .height(38)
            .fontSize(12)
            .fontColor(C_TEXT)
            .placeholderColor(C_MUTED)
            .backgroundColor(this.cSidebar())
            .border({ width: 1, color: this.cBorder() })
            .borderRadius(8)
            .onChange((val: string): void => {
              this.wasmBuilderUrlInput = val.trim();
            })
          Button(this.t('保存', 'Save'))
            .height(38)
            .fontSize(12)
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              GameDataStore.writeWasmBuilderUrl(this.filesDir, this.wasmBuilderUrlInput);
              this.toast(this.wasmBuilderUrlInput.length > 0
                ? this.t('已保存编译服务地址', 'Saved Wasm builder URL')
                : this.t('已清除编译服务地址', 'Cleared Wasm builder URL'));
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(16)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Optional CurseForge API Key Card
      Column({ space: 10 }) {
        Text(this.t('CurseForge API Key（可选）', 'CurseForge API Key (Optional)'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(C_TEXT)
          .width('100%')
        Text(this.t(
          '如需在浏览页搜索 CurseForge 资源包 / 光影 / 数据包，请填入你自己的 API Key，仅保存在本机沙盒。',
          'Optional user-supplied key for CurseForge resource packs, shaders, and data packs. Stored locally only.'
        ))
          .fontSize(11)
          .fontColor(C_MUTED)
          .width('100%')
        Row({ space: 8 }) {
          TextInput({ text: this.cfApiKeyInput, placeholder: '$2a$10$...' })
            .layoutWeight(1)
            .height(38)
            .fontSize(12)
            .type(InputType.Password)
            .fontColor(C_TEXT)
            .placeholderColor(C_MUTED)
            .backgroundColor(this.cSidebar())
            .border({ width: 1, color: this.cBorder() })
            .borderRadius(8)
            .onChange((val: string): void => {
              this.cfApiKeyInput = val.trim();
            })
          Button(this.t('保存', 'Save'))
            .height(38)
            .fontSize(12)
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              GameDataStore.writeCurseForgeKey(this.filesDir, this.cfApiKeyInput);
              this.toast(this.cfApiKeyInput.length > 0
                ? this.t('已保存 CurseForge Key', 'Saved CurseForge key')
                : this.t('已清除 CurseForge Key', 'Cleared CurseForge key'));
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(16)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Launcher Theme Picker Card
      Column({ space: 10 }) {
        Text(this.t('启动器外观主题', 'Launcher Theme'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(C_TEXT)
          .width('100%')
        Row({ space: 8 }) {
          Button(this.t('Horizon 暗紫', 'Horizon'))
            .layoutWeight(1).height(36).fontSize(12)
            .backgroundColor(this.themeId === 'horizon' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => { this.selectTheme('horizon'); })
          Button(this.t('OLED 纯黑', 'OLED'))
            .layoutWeight(1).height(36).fontSize(12)
            .backgroundColor(this.themeId === 'oled' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => { this.selectTheme('oled'); })
        }
        .width('100%')
        Row({ space: 8 }) {
          Button(this.t('Nord 冰蓝', 'Nord'))
            .layoutWeight(1).height(36).fontSize(12)
            .backgroundColor(this.themeId === 'nord' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => { this.selectTheme('nord'); })
          Button(this.t('Forest 苔绿', 'Forest'))
            .layoutWeight(1).height(36).fontSize(12)
            .backgroundColor(this.themeId === 'forest' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => { this.selectTheme('forest'); })
        }
        .width('100%')
      }
      .width('100%')
      .padding(16)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Storage & Cache Cleanup Card
      Column({ space: 10 }) {
        Row() {
          Text(this.t('存储与缓存清理', 'Storage & Cache'))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
          Blank()
          Text(this.cacheMeasuring
            ? this.t('计算中...', 'Measuring...')
            : (this.cacheMeasured ? formatBytes(this.cacheSizeBytes) : this.t('未统计', 'Tap refresh')))
            .fontSize(12)
            .fontColor(C_MUTED)
        }
        .width('100%')
        Text(this.t(
          '清理 .horizon-cache 覆盖层与历史归档日志（后台线程执行，不卡界面），不影响 26.3 资源、存档世界、模组与设置。',
          'Clears .horizon-cache overlays and archived logs asynchronously without touching resources, worlds, mods, or settings.'
        ))
          .fontSize(11)
          .fontColor(C_MUTED)
          .width('100%')
        Row({ space: 8 }) {
          Button(this.cacheMeasuring ? this.t('计算中...', '...') : this.t('刷新大小', 'Measure'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .enabled(!this.cacheMeasuring && !this.cacheClearing)
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              this.refreshCacheSizeAsync();
            })
          Button(this.cacheClearing ? this.t('清理中...', 'Clearing...') : this.t('清理缓存', 'Clear Cache'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .enabled(!this.cacheClearing)
            .backgroundColor(this.cCardAlt())
            .onClick((): void => {
              this.clearCachesAsync();
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(16)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })

      // Language & About Card
      Column({ space: 10 }) {
        Text(this.t('语言与关于', 'Language & About'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(C_TEXT)
          .width('100%')

        Row({ space: 8 }) {
          Button('简体中文')
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.lang === 'zh' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => {
              this.lang = 'zh';
              GameDataStore.writeLauncherLang(this.filesDir, 'zh');
            })
          Button('English')
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.lang === 'en' ? this.cAccentBtn() : this.cCardAlt())
            .onClick((): void => {
              this.lang = 'en';
              GameDataStore.writeLauncherLang(this.filesDir, 'en');
            })
        }
        .width('100%')

        Text(this.t(
          'Horizon (LGPL-3.0-or-later) · 支持手机 / 平板 / 2in1 电脑一多响应式布局。',
          'Horizon (LGPL-3.0-or-later) · Adaptive multi-device layout for phone, tablet, and 2in1 PC.'
        ))
          .fontSize(11)
          .fontColor(C_MUTED)
          .width('100%')
        Text(`${this.t('数据目录', 'Data folder')}: ${this.filesDir}/horizon`)
          .fontSize(10)
          .fontFamily('monospace')
          .fontColor('#64748B')
          .width('100%')
      }
      .width('100%')
      .padding(16)
      .borderRadius(14)
      .backgroundColor(this.cCard())
      .border({ width: 1, color: this.cBorder() })
    }
    .width('100%')
  }

  @Builder
  private ActiveTabContent() {
    if (this.activeTab === 'worlds') {
      this.WorldsTab()
    } else if (this.activeTab === 'packs') {
      this.PacksTab()
    } else if (this.activeTab === 'logs') {
      this.LogsTab()
    } else if (this.activeTab === 'settings') {
      this.SettingsTab()
    } else {
      this.PlayTab()
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      if (this.inGame) {
        XComponent({
          id: 'horizon_surface',
          type: XComponentType.SURFACE,
          libraryname: 'horizon_bridge'
        })
          .width('100%')
          .height('100%')
          .overlay(this.GameHud(), { align: Alignment.TopStart })

        // Sibling TextInput outside XComponent.overlay() so ArkUI FocusController
        // reliably focuses it and summons the native HarmonyOS system keyboard.
        if (this.imeActive) {
          TextInput({ text: this.imeBuffer, placeholder: '', controller: this.imeController })
            .id('horizon_ime_sink')
            .width(1)
            .height(1)
            .opacity(0.01)
            .position({ x: 0, y: 0 })
            .hitTestBehavior(HitTestMode.None)
            .focusable(true)
            .defaultFocus(true)
            .enableKeyboardOnFocus(true)
            .enterKeyType(EnterKeyType.Send)
            .onFocus((): void => {
              hilog.info(IME_DOMAIN, IME_TAG, 'horizon_ime_sink focused');
              try {
                this.imeController.caretPosition(this.imeCommitted.length);
              } catch (_err) {
                // Ignore caret sync error.
              }
            })
            .onBlur((): void => {
              hilog.info(IME_DOMAIN, IME_TAG, 'horizon_ime_sink blurred');
            })
            .onChange((val: string, previewText?: PreviewText): void => {
              this.handleImeChange(val, previewText);
            })
            .onSubmit((): void => {
              if (!this.imeActive) {
                return;
              }
              hilog.info(IME_DOMAIN, IME_TAG, 'horizon_ime_sink submitted');
              try {
                horizonBridge.sendKey(KEY_ENTER, true);
                horizonBridge.sendKey(KEY_ENTER, false);
              } catch (_err) {
                // Ignore during teardown.
              }
              this.resetImeBuffer();
            })
        }
      } else if (this.isWideLayout()) {
        // Tablet / Foldable / 2in1 PC: upstream desktop-style sidebar + main panel
        Row() {
          Column({ space: 6 }) {
            Row({ space: 10 }) {
              Image($r('app.media.horizon_logo'))
                .width(28)
                .height(28)
                .borderRadius(6)
              Text('Horizon')
                .fontSize(18)
                .fontWeight(FontWeight.Bold)
                .fontColor(C_TEXT)
            }
            .width('100%')
            .padding({ left: 8, top: Math.max(16, this.safeTop + 8), bottom: 16 })

            this.SidebarItem('play')
            this.SidebarItem('worlds')
            this.SidebarItem('packs')
            this.SidebarItem('logs')
            this.SidebarItem('settings')

            Blank()
            Text('26.3 · arm64-v8a')
              .fontSize(11)
              .fontColor('#52586B')
              .padding({ left: 10, bottom: Math.max(16, this.safeBottom + 8) })
              .width('100%')
          }
          .width(204)
          .height('100%')
          .padding({ left: Math.max(12, this.safeLeft + 6), right: 12 })
          .backgroundColor(this.cSidebar())
          .border({ width: { right: 1 }, color: this.cBorder() })

          Scroll() {
            Column() {
              this.ActiveTabContent()
            }
            .width('100%')
            .constraintSize({ maxWidth: 820 })
            .padding({
              left: 24,
              right: Math.max(24, this.safeRight + 16),
              top: Math.max(20, this.safeTop + 12),
              bottom: Math.max(24, this.safeBottom + 16)
            })
          }
          .layoutWeight(1)
          .height('100%')
          .align(Alignment.Top)
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.cBg())
      } else {
        // Phone portrait: compact top content + bottom tab bar
        Column() {
          Scroll() {
            Column() {
              this.ActiveTabContent()
            }
            .width('100%')
            .padding({
              left: 14,
              right: 14,
              top: Math.max(16, this.safeTop + 8),
              bottom: 16
            })
          }
          .layoutWeight(1)
          .width('100%')
          .align(Alignment.Top)

          Row() {
            this.BottomTabItem('play')
            this.BottomTabItem('worlds')
            this.BottomTabItem('packs')
            this.BottomTabItem('logs')
            this.BottomTabItem('settings')
          }
          .width('100%')
          .padding({
            left: 4,
            right: 4,
            bottom: Math.max(8, this.safeBottom)
          })
          .backgroundColor(this.cSidebar())
          .border({ width: { top: 1 }, color: this.cBorder() })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.cBg())
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.cBg())
  }
}
