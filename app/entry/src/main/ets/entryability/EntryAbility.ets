import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import horizonBridge from 'libhorizon_bridge.so';

const DOMAIN = 0x1234;

export default class EntryAbility extends UIAbility {
  private applyLaunchParams(want: Want): void {
    const params = want.parameters;
    const autoStart = params ? params['autoStart'] : undefined;
    AppStorage.setOrCreate<boolean>(
      'horizonAutoStart',
      autoStart === true || autoStart === 'true'
    );
    const initialTab = params ? params['initialTab'] : undefined;
    if (typeof initialTab === 'string' && initialTab.length > 0) {
      AppStorage.setOrCreate<string>('horizonInitialTab', initialTab);
    }
    if (!params) {
      return;
    }
    const raw = params['graphicsApi'];
    if (typeof raw !== 'string') {
      return;
    }
    const api = raw.trim();
    const horizonDir = `${this.context.filesDir}/horizon`;
    const cfgPath = `${horizonDir}/graphics_api.txt`;
    try {
      if (!fs.accessSync(horizonDir)) {
        fs.mkdirSync(horizonDir, true);
      }
      if (api.length === 0 || api === 'auto') {
        if (fs.accessSync(cfgPath)) {
          fs.unlinkSync(cfgPath);
        }
        hilog.info(DOMAIN, 'HorizonAbility', 'Cleared graphics_api override');
        return;
      }
      const file = fs.openSync(cfgPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(file.fd, api);
      fs.closeSync(file);
      hilog.info(DOMAIN, 'HorizonAbility', 'Set graphics_api override=%{public}s', api);
    } catch (err) {
      hilog.error(DOMAIN, 'HorizonAbility', 'Failed writing graphics_api.txt: %{public}s', JSON.stringify(err));
    }
  }

  private ensureWasmStd(): void {
    const horizonDir = `${this.context.filesDir}/horizon`;
    const dstPath = `${horizonDir}/horizon-wasm-std.wasm`;
    try {
      const content = this.context.resourceManager.getRawFileContentSync('horizon-wasm-std.wasm');
      if (content.byteLength === 0) {
        return;
      }
      if (!fs.accessSync(horizonDir)) {
        fs.mkdirSync(horizonDir, true);
      }
      if (fs.accessSync(dstPath)) {
        try {
          const st = fs.statSync(dstPath);
          if (st.size === content.byteLength) {
            return;
          }
        } catch (_ignore) {
          // Rewrite if stat fails.
        }
      }
      const f = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, content.buffer.slice(content.byteOffset, content.byteOffset + content.byteLength));
      fs.closeSync(f);
      hilog.info(DOMAIN, 'HorizonAbility', 'Installed horizon-wasm-std.wasm (%{public}d bytes)', content.byteLength);
    } catch (err) {
      hilog.warn(DOMAIN, 'HorizonAbility', 'horizon-wasm-std.wasm extract skipped: %{public}s', JSON.stringify(err));
    }
  }

  private ensureLocalClientId(): void {
    // Loads optional gitignored rawfile/msa_client_id.local.txt into sandbox
    // so open-source builds never hardcode a Client ID in tracked source.
    try {
      const bytes = this.context.resourceManager.getRawFileContentSync('msa_client_id.local.txt');
      if (bytes.byteLength === 0) {
        return;
      }
      let text = '';
      for (let i = 0; i < bytes.byteLength; i++) {
        text += String.fromCharCode(bytes[i]);
      }
      const clientId = text.trim();
      if (clientId.length < 8) {
        return;
      }
      const horizonDir = `${this.context.filesDir}/horizon`;
      if (!fs.accessSync(horizonDir)) {
        fs.mkdirSync(horizonDir, true);
      }
      const dstPath = `${horizonDir}/msa_client_id.txt`;
      let existing = '';
      try {
        if (fs.accessSync(dstPath)) {
          existing = fs.readTextSync(dstPath).trim();
        }
      } catch (_ignore) {
        existing = '';
      }
      if (existing === clientId) {
        return;
      }
      const f = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, clientId);
      fs.closeSync(f);
      hilog.info(DOMAIN, 'HorizonAbility', 'Installed local msa_client_id.txt');
    } catch (_err) {
      // Optional file absent in open-source builds.
    }
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
      AppStorage.setOrCreate<string>('horizonFilesDir', this.context.filesDir);
      this.ensureWasmStd();
      this.ensureLocalClientId();
      this.applyLaunchParams(want);
    } catch (err) {
      hilog.error(DOMAIN, 'HorizonAbility', 'Failed onCreate setup. Cause: %{public}s', JSON.stringify(err));
    }
    hilog.info(DOMAIN, 'HorizonAbility', 'onCreate filesDir=%{public}s', this.context.filesDir);
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.applyLaunchParams(want);
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'HorizonAbility', 'onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, 'HorizonAbility', 'onWindowStageCreate');
    windowStage.getMainWindow((err, win): void => {
      if (!err.code && win) {
        try {
          AppStorage.setOrCreate<window.Window>('horizonMainWindow', win);
          win.setWindowLayoutFullScreen(true);
          win.setWindowSystemBarEnable([]);
        } catch (e) {
          hilog.warn(DOMAIN, 'HorizonAbility', 'fullscreen setup failed: %{public}s', JSON.stringify(e));
        }
      }
    });
    windowStage.loadContent('pages/Index', (err): void => {
      if (err.code) {
        hilog.error(DOMAIN, 'HorizonAbility', 'Failed to load content: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'HorizonAbility', 'Loaded pages/Index');
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, 'HorizonAbility', 'onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, 'HorizonAbility', 'onForeground');
    try {
      horizonBridge.setFocus(true);
    } catch (_err) {
      // Bridge may not be loaded yet on first foreground.
    }
  }

  onBackground(): void {
    hilog.info(DOMAIN, 'HorizonAbility', 'onBackground');
    try {
      horizonBridge.setFocus(false);
    } catch (_err) {
      // Ignore if bridge unavailable.
    }
  }
}
