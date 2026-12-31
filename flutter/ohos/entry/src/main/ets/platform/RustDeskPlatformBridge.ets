import { abilityAccessCtrl, bundleManager, common, Context, Permissions, wantAgent, WantAgent } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { i18n } from '@kit.LocalizationKit';
import { display, window } from '@kit.ArkUI';
import { inputDevice, pointer } from '@kit.InputKit';
import { image } from '@kit.ImageKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import {
  AbilityAware,
  AbilityPluginBinding,
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { RustDeskSessionLaunch, RustDeskSessionWindows } from './RustDeskSessionWindows';
import { disableImePreviewText, RustDeskKeyboardVisibility } from './RustDeskSoftKeyboard';
import { RustDeskVideoTextures } from './RustDeskVideoTexture';
import { RustDeskCameraStreamer } from './RustDeskCameraStreamer';
import { RustDeskMicStreamer } from './RustDeskMicStreamer';

const METHOD_CHANNEL_NAME = 'com.carriez.flutter_hbb/platform';

export default class RustDeskPlatformBridge implements FlutterPlugin, MethodCallHandler, AbilityAware {
  private channel: MethodChannel | null = null;
  private context: Context | null = null;
  /// External video textures of the engine this plugin is attached to; `null`
  /// until an engine attaches and again once it detached.
  private videoTextures: RustDeskVideoTextures | null = null;
  private keyboardVisibility: RustDeskKeyboardVisibility | null = null;
  private abilityContext: common.UIAbilityContext | null = null;
  private readonly cameraStreamer: RustDeskCameraStreamer = new RustDeskCameraStreamer();
  private readonly micStreamer: RustDeskMicStreamer = new RustDeskMicStreamer();
  private continuousTaskId: number | null = null;
  private continuousTaskStart: Promise<void> | null = null;
  private sessionLaunch: RustDeskSessionLaunch | null;
  private sessionWindowId: string;
  private sessionWindowTitle: string;
  private sessionWindowWidth: number;
  private sessionWindowHeight: number;
  private sessionWindowAlign: string;
  private launchDelivered: boolean = false;
  private closingSelf: boolean = false;
  private pointerHidden: boolean = false;
  private keepPointerHidden: boolean = false;
  private lastPointerEnforceMs: number = 0;
  private customCursorPixelMap: image.PixelMap | null = null;
  private focusWindow: window.Window | null = null;
  private mouseDeltaBridgeLogCount: number = 0;
  private readonly onMouseRawDelta = (dx: number, dy: number): void => {
    if (this.mouseDeltaBridgeLogCount < 3) {
      console.warn(`ReskBridgeDelta #${this.mouseDeltaBridgeLogCount}: dx=${dx} dy=${dy} hasChannel=${this.channel !== null}`);
      this.mouseDeltaBridgeLogCount++;
    }
    this.channel?.invokeMethod('onMouseRawDelta', [dx, dy]);
  };
  private readonly onInputDeviceChange = (_listener: inputDevice.DeviceListener): void => {
    this.emitInputDeviceState();
  };

  private readInputDeviceState(): Promise<Array<boolean>> {
    return inputDevice.getDeviceIds()
      .then((ids: Array<number>) => {
        let hasKeyboard = false;
        let hasMouse = false;
        for (const id of ids) {
          try {
            const kt = inputDevice.getKeyboardTypeSync(id);
            if (kt === inputDevice.KeyboardType.ALPHABETIC_KEYBOARD ||
              kt === inputDevice.KeyboardType.DIGITAL_KEYBOARD) {
              hasKeyboard = true;
            }
          } catch (_) {
          }
          try {
            const info = inputDevice.getDeviceInfoSync(id);
            if (info.sources.includes('mouse')) {
              hasMouse = true;
            }
          } catch (_) {
          }
        }
        return [hasKeyboard, hasMouse];
      })
      .catch(() => [false, false]);
  }

  private emitInputDeviceState(): void {
    this.readInputDeviceState()
      .then((state: Array<boolean>) => {
        this.channel?.invokeMethod('onInputDeviceState', state);
      })
      .catch(() => {
      });
  }

  private readonly onWindowEvent = (event: window.WindowEventType): void => {
    if (event === window.WindowEventType.WINDOW_ACTIVE) {
      if (this.keepPointerHidden) {
        this.enforcePointerHidden();
      }
      this.channel?.invokeMethod('onWindowFocus', true);
    } else if (event === window.WindowEventType.WINDOW_INACTIVE ||
      event === window.WindowEventType.WINDOW_HIDDEN) {
      this.channel?.invokeMethod('onWindowFocus', false);
    }
  };

  constructor(launch: RustDeskSessionLaunch | null = null) {
    this.sessionLaunch = launch;
    this.sessionWindowId = launch?.windowId ?? '';
    this.sessionWindowTitle = launch?.title ?? '';
    this.sessionWindowWidth = launch?.width ?? 0;
    this.sessionWindowHeight = launch?.height ?? 0;
    this.sessionWindowAlign = launch?.align ?? '';
  }

  /// Resolves true only when the session may be torn down. A pending launch is
  /// released here because the window can be closed before Dart ever starts.
  requestWindowClose(): Promise<boolean> {
    if (this.closingSelf) {
      return Promise.resolve(true);
    }
    if (!this.launchDelivered) {
      this.sessionLaunch = null;
      return Promise.resolve(true);
    }
    const channel = this.channel;
    if (channel === null) return Promise.resolve(false);
    return new Promise<boolean>((resolve: (value: boolean) => void): void => {
      channel.invokeMethod('onWindowClose', null, {
        success: (value: Object | null): void => {
          resolve(value === true);
        },
        error: (code: string): void => {
          console.error(`RustDesk session close request failed: ${code}`);
          resolve(false);
        },
        notImplemented: (): void => {
          resolve(false);
        },
      });
    });
  }

  getUniqueClassName(): string {
    return 'RustDeskPlatformBridge';
  }

  private sanitizeTransferName(rawName: string): string {
    let base = rawName.replace(/[\\/:*?"'`<>|{}\[\]]/g, '_').trim();
    const parts = base.split('/');
    base = parts[parts.length - 1] ?? base;
    if (base.length === 0) {
      base = `resk_${Date.now()}`;
    }
    return base;
  }

  private uniqueFilePath(dir: string, filename: string): string {
    const clean = this.sanitizeTransferName(filename);
    const first = `${dir}/${clean}`;
    try {
      if (!fileIo.accessSync(first)) {
        return first;
      }
    } catch (_) {
      return first;
    }
    const dot = clean.lastIndexOf('.');
    const stem = dot > 0 ? clean.substring(0, dot) : clean;
    const ext = dot > 0 ? clean.substring(dot) : '';
    let idx = 1;
    while (idx < 10000) {
      const candidate = `${dir}/${stem} (${idx})${ext}`;
      try {
        if (!fileIo.accessSync(candidate)) {
          return candidate;
        }
      } catch (_) {
        return candidate;
      }
      idx++;
    }
    return `${dir}/${stem}_${Date.now()}${ext}`;
  }

  private copyUriToCache(uri: string, index: number): Map<string, Object> {
    const context = this.abilityContext ?? this.context;
    if (context === null) {
      throw new Error('HarmonyOS context is unavailable');
    }
    const uploadDir = `${context.cacheDir}/resk_upload`;
    try {
      if (!fileIo.accessSync(uploadDir)) {
        fileIo.mkdirSync(uploadDir);
      }
    } catch (_) {
      fileIo.mkdirSync(uploadDir);
    }
    let decodedName = `file_${Date.now()}_${index}`;
    try {
      const fUri = new fileUri.FileUri(uri);
      if (fUri.name && fUri.name.trim().length > 0) {
        decodedName = decodeURIComponent(fUri.name);
      }
    } catch (_) {
      const lastSlash = uri.lastIndexOf('/');
      if (lastSlash >= 0 && lastSlash < uri.length - 1) {
        try {
          decodedName = decodeURIComponent(uri.substring(lastSlash + 1));
        } catch (__) {
          decodedName = uri.substring(lastSlash + 1);
        }
      }
    }
    const safeName = this.sanitizeTransferName(decodedName);
    const destPath = this.uniqueFilePath(uploadDir, safeName);
    const srcFile = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    const dstFile = fileIo.openSync(destPath, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.copyFileSync(srcFile.fd, dstFile.fd);
    } finally {
      fileIo.closeSync(srcFile);
      fileIo.closeSync(dstFile);
    }
    const stat = fileIo.statSync(destPath);
    const entry = new Map<string, Object>();
    entry.set('path', destPath);
    entry.set('name', safeName);
    entry.set('size', stat.size);
    return entry;
  }

  private async pickGalleryMedia(): Promise<Array<Map<string, Object>>> {
    const options = new photoAccessHelper.PhotoSelectOptions();
    options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
    options.maxSelectNumber = 20;
    const pickerResult = await new photoAccessHelper.PhotoViewPicker().select(options);
    const out: Array<Map<string, Object>> = [];
    for (let i = 0; i < pickerResult.photoUris.length; i++) {
      out.push(this.copyUriToCache(pickerResult.photoUris[i], i));
    }
    return out;
  }

  private async pickDocuments(): Promise<Array<Map<string, Object>>> {
    const context = this.abilityContext;
    if (context === null) {
      throw new Error('HarmonyOS UIAbility context is unavailable');
    }
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 20;
    const uris = await new picker.DocumentViewPicker(context).select(options);
    const out: Array<Map<string, Object>> = [];
    for (let i = 0; i < uris.length; i++) {
      out.push(this.copyUriToCache(uris[i], i));
    }
    return out;
  }

  private async saveToReskDownloadDir(tempPath: string, filename: string): Promise<Map<string, Object>> {
    const baseDir = await this.getDownloadDirectory();
    const reskDir = `${baseDir}/Resk直传`;
    try {
      if (!fileIo.accessSync(reskDir)) {
        fileIo.mkdirSync(reskDir);
      }
    } catch (_) {
      fileIo.mkdirSync(reskDir);
    }
    const destPath = this.uniqueFilePath(reskDir, filename);
    const srcFile = fileIo.openSync(tempPath, fileIo.OpenMode.READ_ONLY);
    const dstFile = fileIo.openSync(destPath, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.copyFileSync(srcFile.fd, dstFile.fd);
    } finally {
      fileIo.closeSync(srcFile);
      fileIo.closeSync(dstFile);
    }
    try {
      fileIo.unlinkSync(tempPath);
    } catch (_) {
    }
    const finalName = destPath.substring(destPath.lastIndexOf('/') + 1);
    const res = new Map<string, Object>();
    res.set('ok', true);
    res.set('path', destPath);
    res.set('name', finalName);
    return res;
  }

  private async saveImageToGallery(tempPath: string, filename: string): Promise<Map<string, Object>> {
    const context = this.abilityContext;
    if (context === null) {
      throw new Error('HarmonyOS UIAbility context is unavailable');
    }
    const clean = this.sanitizeTransferName(filename);
    const dot = clean.lastIndexOf('.');
    const rawStem = dot > 0 ? clean.substring(0, dot) : clean;
    const ext = (dot > 0 ? clean.substring(dot + 1) : 'jpg').toLowerCase().replace(/[^a-z0-9]/g, '') || 'jpg';
    const safeTitle = rawStem.replace(/[^a-zA-Z0-9_\-\u4e00-\u9fa5]/g, '_').replace(/_+/g, '_').substring(0, 60);
    const title = safeTitle.length > 0 ? safeTitle : `resk_${Date.now()}`;
    const srcUri = fileUri.getUriFromPath(tempPath);
    console.warn(`ReskTransfer saveImageToGallery start: title=${title} ext=${ext} srcUri=${srcUri}`);
    const phHelper = photoAccessHelper.getPhotoAccessHelper(context);
    const config: photoAccessHelper.PhotoCreationConfig = {
      title: title,
      fileNameExtension: ext,
      photoType: photoAccessHelper.PhotoType.IMAGE,
      subtype: photoAccessHelper.PhotoSubtype.DEFAULT,
    };
    const desUris = await phHelper.showAssetsCreationDialog([srcUri], [config]);
    console.warn(`ReskTransfer showAssetsCreationDialog returned count=${desUris.length}`);
    const res = new Map<string, Object>();
    if (desUris.length === 0) {
      res.set('ok', false);
      res.set('cancelled', true);
      return res;
    }
    const srcFile = fileIo.openSync(tempPath, fileIo.OpenMode.READ_ONLY);
    const dstFile = fileIo.openSync(desUris[0], fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.copyFileSync(srcFile.fd, dstFile.fd);
    } finally {
      fileIo.closeSync(srcFile);
      fileIo.closeSync(dstFile);
    }
    try {
      fileIo.unlinkSync(tempPath);
    } catch (_) {
    }
    console.warn(`ReskTransfer saveImageToGallery OK: ${title}.${ext}`);
    res.set('ok', true);
    res.set('name', `${title}.${ext}`);
    return res;
  }

  private async getDownloadDirectory(): Promise<string> {
    const context = this.abilityContext;
    if (context === null) {
      throw new Error('HarmonyOS UIAbility context is unavailable');
    }
    const options = new picker.DocumentSaveOptions();
    options.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
    const uris = await new picker.DocumentViewPicker(context).save(options);
    if (uris.length === 0) {
      throw new Error('Application Download directory was not granted');
    }
    const path = new fileUri.FileUri(uris[0]).path;
    if (path.trim().length === 0) {
      throw new Error('Application Download directory has no filesystem path');
    }
    fileIo.listFileSync(path);
    return path;
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.context = binding.getApplicationContext();
    this.channel = new MethodChannel(binding.getBinaryMessenger(), METHOD_CHANNEL_NAME);
    this.channel.setMethodCallHandler(this);
    // Video textures belong to exactly this engine: its texture registry hands
    // out the surface and only this binding may unregister it again.
    this.videoTextures = new RustDeskVideoTextures(binding.getTextureRegistry());
    this.keyboardVisibility = new RustDeskKeyboardVisibility(
      binding.getBinaryMessenger(), (): window.Window => this.requireMainWindow());
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.stopObservingWindowFocus();
    this.setPointerVisible(true);
    this.cameraStreamer.stop(true).catch(() => {
    });
    this.cameraStreamer.setContext(null);
    this.micStreamer.stop().catch(() => {
    });
    this.micStreamer.setContext(null);
    this.landscapeMultiWindowEnabled = false;
    this.windowDecorHidden = false;
    this.cancelCaptionRetry();
    this.keyboardVisibility?.stop();
    this.keyboardVisibility = null;
    this.sessionLaunch = null;
    // Hand back every surface this engine still owns through the same
    // deinit -> unregister path. It must not block this thread on the decoder
    // barrier, and a release the core does not confirm is left registered.
    this.videoTextures?.dispose();
    this.videoTextures = null;
    this.channel?.setMethodCallHandler(null);
    this.channel = null;
    this.context = null;
  }

  onAttachedToAbility(binding: AbilityPluginBinding): void {
    this.abilityContext = binding.getAbility().context;
    this.cameraStreamer.setContext(this.abilityContext);
    this.micStreamer.setContext(this.abilityContext);
    this.abilityContext.eventHub.on('EVENT_OHOS_MOUSE_DELTA', this.onMouseRawDelta);
    try {
      inputDevice.on('change', this.onInputDeviceChange);
    } catch (_) {
    }
  }

  onDetachedFromAbility(): void {
    try {
      inputDevice.off('change', this.onInputDeviceChange);
    } catch (_) {
    }
    this.abilityContext?.eventHub.off('EVENT_OHOS_MOUSE_DELTA', this.onMouseRawDelta);
    this.stopObservingWindowFocus();
    this.setPointerVisible(true);
    this.cameraStreamer.stop(true).catch(() => {
    });
    this.cameraStreamer.setContext(null);
    this.micStreamer.stop().catch(() => {
    });
    this.micStreamer.setContext(null);
    // An explicitly started host survives Ability recreation, so its continuous-task indicator
    // must remain active until the local Stop service action tears both down.
    this.abilityContext = null;
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    try {
      switch (call.method) {
        case 'getWindowLaunchPayload':
          if (this.sessionWindowId.length === 0) {
            result.success(null);
          } else {
            this.launchDelivered = true;
            const launch = this.sessionLaunch;
            this.sessionLaunch = null;
            result.success({
              'windowId': this.sessionWindowId,
              'payload': launch?.payload ?? '',
            });
          }
          return;
        case 'openSessionWindow':
          const payload = (call.argument('payload') as string | null) ?? '';
          const title = (call.argument('title') as string | null) ?? '';
          const reqWidth = (call.argument('width') as number | null) ?? 0;
          const reqHeight = (call.argument('height') as number | null) ?? 0;
          const align = (call.argument('align') as string | null) ?? '';
          if (this.abilityContext === null || payload.length === 0) {
            result.error('OHOS_WINDOW_UNAVAILABLE', 'A window context and session payload are required', null);
            return;
          }
          RustDeskSessionWindows.open(this.abilityContext, payload, title, reqWidth, reqHeight, align)
            .then((windowId: string) => result.success(windowId))
            .catch(() => result.error('OHOS_WINDOW_START_FAILED', 'Unable to open a session window', null));
          return;
        case 'getFilesDir':
          result.success(this.abilityContext?.filesDir ?? this.context?.filesDir ?? '');
          return;
        case 'getDownloadDirectory':
          this.getDownloadDirectory()
            .then((path: string) => result.success(path))
            .catch((error: Error) =>
              result.error('OHOS_DOWNLOAD_DIRECTORY_ERROR', this.errorMessage(error), null));
          return;
        case 'getDeviceType':
          result.success(deviceInfo.deviceType);
          return;
        case 'getSystemLocale':
          result.success(i18n.System.getSystemLocale());
          return;
        case 'getDefaultDisplayInfo':
          const displayInfo = display.getDefaultDisplaySync();
          result.success({
            'displayId': displayInfo.id,
            'width': displayInfo.width,
            'height': displayInfo.height,
          });
          return;
        case 'getAudioInputDevices':
          result.success(this.getAudioDevices(audio.DeviceFlag.INPUT_DEVICES_FLAG));
          return;
        case 'getAudioOutputDevices':
          result.success(this.getAudioDevices(audio.DeviceFlag.OUTPUT_DEVICES_FLAG));
          return;
        case 'selectAudioInputDevice':
          this.selectAudioInputDevice(call, result);
          return;
        case 'prepareWindow':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            if (this.sessionWindowId.length > 0) {
              // The session window draws its own title bar, exactly like the main window.
              try {
                await this.syncWindowCaption(mainWindow);
                await mainWindow.setWindowTitle(this.sessionWindowTitle);
                if (this.sessionWindowWidth > 0 && this.sessionWindowHeight > 0) {
                  try {
                    const displayInfo = display.getDefaultDisplaySync();
                    const density = displayInfo.densityPixels || 1;
                    const wPx = Math.round(this.sessionWindowWidth * density);
                    const hPx = Math.round(this.sessionWindowHeight * density);
                    await mainWindow.resize(wPx, hPx);
                    if (this.sessionWindowAlign === 'topRight') {
                      const marginPx = Math.round(24 * density);
                      const x = Math.max(0, displayInfo.width - wPx - marginPx);
                      const y = marginPx;
                      try {
                        await mainWindow.moveWindowTo(x, y);
                      } catch (_) {
                      }
                    }
                  } catch (_) {
                  }
                }
                console.info(
                  `RustDesk session window prepared, decorHeight=${mainWindow.getWindowDecorHeight()}`);
              } catch (error) {
                console.error(
                  `RustDesk session window preparation failed: ${String(error)}`);
              }
              return null;
            }
            try {
              await this.syncWindowCaption(mainWindow);
              console.info(
                `RustDesk main window prepared, decorHeight=${mainWindow.getWindowDecorHeight()}`);
            } catch (error) {
              console.error(`RustDesk main window preparation failed: ${String(error)}`);
            }
            return null;
          });
          return;
        case 'getWindowStatus':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> =>
            this.windowStatusName(mainWindow));
          return;
        case 'watchWindowStatus':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            this.observeWindowMode(mainWindow);
            this.observeWindowFocus(mainWindow);
            return this.windowModePayload(mainWindow);
          });
          return;
        case 'isWindowMaximized':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> =>
            this.isMaximized(mainWindow));
          return;
        case 'minimizeWindow':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            await mainWindow.minimize();
            return null;
          });
          return;
        case 'resizeWindow': {
          const reqWidth = (call.argument('width') as number | null) ?? 0;
          const reqHeight = (call.argument('height') as number | null) ?? 0;
          const align = (call.argument('align') as string | null) ?? '';
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            if (reqWidth > 0 && reqHeight > 0) {
              const displayInfo = display.getDefaultDisplaySync();
              const density = displayInfo.densityPixels || 1;
              const wPx = Math.round(reqWidth * density);
              const hPx = Math.round(reqHeight * density);
              await mainWindow.resize(wPx, hPx);
              if (align === 'topRight') {
                const marginPx = Math.round(24 * density);
                const x = Math.max(0, displayInfo.width - wPx - marginPx);
                const y = marginPx;
                try {
                  await mainWindow.moveWindowTo(x, y);
                } catch (_) {
                }
              }
            }
            return null;
          });
          return;
        }
        case 'toggleMaximizeWindow':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            if (this.isMaximized(mainWindow)) {
              await mainWindow.recover();
              return false;
            }
            await mainWindow.maximize(window.MaximizePresentation.EXIT_IMMERSIVE);
            return true;
          });
          return;
        case 'startMovingWindow':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            await mainWindow.startMoving();
            return null;
          });
          return;
        case 'setKeepScreenOn':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            const enabled = (call.argument('enabled') as boolean | null) ?? false;
            await mainWindow.setWindowKeepScreenOn(enabled);
            return null;
          });
          return;
        case 'setPointerVisible': {
          const visible = (call.argument('visible') as boolean | null) ?? true;
          this.setPointerVisible(visible);
          result.success(null);
          return;
        }
        case 'setCustomCursor':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            const width = (call.argument('width') as number | null) ?? 0;
            const height = (call.argument('height') as number | null) ?? 0;
            const hotX = (call.argument('hotX') as number | null) ?? 0;
            const hotY = (call.argument('hotY') as number | null) ?? 0;
            const rgba = call.argument('rgba') as Uint8Array | null;
            if (rgba !== null && width > 0 && height > 0) {
              this.applyCustomCursor(mainWindow, width, height, hotX, hotY, rgba);
            }
            return null;
          });
          return;
        case 'clearCustomCursor':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            this.clearCustomCursor(mainWindow);
            return null;
          });
          return;
        case 'setFullscreen':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            const enabled = (call.argument('enabled') as boolean | null) ?? false;
            this.immersiveRequested = enabled;
            if (enabled) {
              await this.enterImmersive(mainWindow);
            } else {
              // Never bring the caption back: the app draws its own title bar and a re-shown
              // caption would sit above it after leaving fullscreen.
              await mainWindow.setWindowLayoutFullScreen(false);
              await this.setSystemBarsVisible(mainWindow, true);
              if (this.isMaximized(mainWindow)) {
                await mainWindow.recover();
              }
              await this.syncWindowCaption(mainWindow);
            }
            return null;
          });
          return;
        case 'setLandscapeMultiWindow':
          this.withMainWindow(result, async (mainWindow: window.Window): Promise<Object | null> => {
            const enabled = (call.argument('enabled') as boolean | null) ?? false;
            await this.setLandscapeMultiWindow(mainWindow, enabled);
            return null;
          });
          return;
        case 'checkHostPermissions':
          result.success(this.checkHostPermissions());
          return;
        case 'requestHostPermissionsOnSetting':
          this.requestHostPermissionsOnSetting()
            .then((status: Map<string, boolean>) => result.success(status))
            .catch((error: Error) => result.error('OHOS_PERMISSION_ERROR', this.errorMessage(error), null));
          return;
        case 'openSystemSettings':
          if (this.abilityContext === null) {
            result.success(false);
            return;
          }
          this.abilityContext.startAbility({
            bundleName: 'com.huawei.hmos.settings',
            abilityName: 'com.huawei.hmos.settings.MainAbility',
          })
            .then(() => result.success(true))
            .catch((error: Error) => {
              console.error(`RustDesk openSystemSettings failed: ${this.errorMessage(error)}`);
              result.success(false);
            });
          return;
        case 'getInputDeviceState':
          this.readInputDeviceState()
            .then((state: Array<boolean>) => result.success(state))
            .catch(() => result.success([false, false]));
          return;
        case 'disableImePreviewText':
          disableImePreviewText()
            .then(() => result.success(null))
            .catch((error: Error) => result.error('OHOS_IME_ERROR', this.errorMessage(error), null));
          return;
        case 'startCameraStream': {
          const host = (call.argument('host') as string | null) ?? '';
          const port = (call.argument('port') as number | null) ?? 21121;
          const baseUrl = (call.argument('baseUrl') as string | null) ?? '';
          const token = (call.argument('token') as string | null) ?? 'reboot-2026';
          const position = (call.argument('position') as string | null) ?? 'front';
          const quality = (call.argument('quality') as number | null) ?? 72;
          const minIntervalMs = (call.argument('minIntervalMs') as number | null) ?? 50;
          this.cameraStreamer.start({ host, port, baseUrl, token, position, quality, minIntervalMs })
            .then((ok: boolean) => result.success(ok))
            .catch((error: Error) => result.error('OHOS_CAMERA_ERROR', this.errorMessage(error), null));
          return;
        }
        case 'stopCameraStream':
          this.cameraStreamer.stop(true)
            .then(() => result.success(null))
            .catch((error: Error) => result.error('OHOS_CAMERA_ERROR', this.errorMessage(error), null));
          return;
        case 'switchCameraStream': {
          const position = (call.argument('position') as string | null) ?? 'front';
          this.cameraStreamer.switchPosition(position)
            .then((ok: boolean) => result.success(ok))
            .catch((error: Error) => result.error('OHOS_CAMERA_ERROR', this.errorMessage(error), null));
          return;
        }
        case 'getCameraStreamState':
          result.success(this.cameraStreamer.getState());
          return;
        case 'startMicStream': {
          const host = (call.argument('host') as string | null) ?? '';
          const port = (call.argument('port') as number | null) ?? 21123;
          const token = (call.argument('token') as string | null) ?? 'reboot-2026';
          this.micStreamer.start({ host, port, token })
            .then((ok: boolean) => result.success(ok))
            .catch((error: Error) => result.error('OHOS_MIC_ERROR', this.errorMessage(error), null));
          return;
        }
        case 'stopMicStream':
          this.micStreamer.stop()
            .then(() => result.success(null))
            .catch((error: Error) => result.error('OHOS_MIC_ERROR', this.errorMessage(error), null));
          return;
        case 'getMicStreamState':
          result.success(this.micStreamer.getState());
          return;
        case 'pickGalleryMedia':
          this.pickGalleryMedia()
            .then((items: Array<Map<string, Object>>) => result.success(items))
            .catch((error: Error) => result.error('OHOS_PICK_MEDIA_ERROR', this.errorMessage(error), null));
          return;
        case 'pickDocuments':
          this.pickDocuments()
            .then((items: Array<Map<string, Object>>) => result.success(items))
            .catch((error: Error) => result.error('OHOS_PICK_DOC_ERROR', this.errorMessage(error), null));
          return;
        case 'saveToDownloadDir': {
          const tempPath = (call.argument('tempPath') as string | null) ?? '';
          const filename = (call.argument('filename') as string | null) ?? 'file';
          this.saveToReskDownloadDir(tempPath, filename)
            .then((res: Map<string, Object>) => result.success(res))
            .catch((error: Error) => result.error('OHOS_SAVE_DOC_ERROR', this.errorMessage(error), null));
          return;
        }
        case 'saveImageToGallery': {
          const tempPath = (call.argument('tempPath') as string | null) ?? '';
          const filename = (call.argument('filename') as string | null) ?? 'image.jpg';
          this.saveImageToGallery(tempPath, filename)
            .then((res: Map<string, Object>) => result.success(res))
            .catch((error: Error) => result.error('OHOS_SAVE_IMG_ERROR', this.errorMessage(error), null));
          return;
        }
        case 'startContinuousTask':
          this.startContinuousTask(result);
          return;
        case 'stopContinuousTask':
          this.stopContinuousTask(result);
          return;
        case 'createVideoTexture':
          this.withVideoTextures(result, (textures: RustDeskVideoTextures): void =>
            textures.create(call, result));
          return;
        case 'registerVideoTexture':
          this.withVideoTextures(result, (textures: RustDeskVideoTextures): void =>
            textures.register(call, result));
          return;
        case 'detachVideoSurfaces':
          this.withVideoTextures(result, (textures: RustDeskVideoTextures): void =>
            textures.detachSession(call, result));
          return;
        case 'disposeVideoTexture':
          this.withVideoTextures(result, (textures: RustDeskVideoTextures): void =>
            textures.disposeTexture(call, result));
          return;
        case 'closeWindow':
          if (this.abilityContext === null) {
            result.error('OHOS_WINDOW_CONTEXT_MISSING', 'HarmonyOS UIAbility context is unavailable', null);
            return;
          }
          this.closingSelf = true;
          this.abilityContext.terminateSelf()
            .then(() => result.success(null))
            .catch((error: Error) => {
              console.error(`RustDesk terminateSelf failed: ${this.errorMessage(error)}`);
              result.error('OHOS_WINDOW_ERROR', this.errorMessage(error), null);
            });
          return;
        default:
          result.notImplemented();
      }
    } catch (error) {
      result.error('OHOS_PLATFORM_ERROR', this.errorMessage(error), null);
    }
  }

  /// Runs a video texture call against the engine this plugin is attached to.
  private withVideoTextures(result: MethodResult,
    action: (textures: RustDeskVideoTextures) => void): void {
    const textures = this.videoTextures;
    if (textures === null) {
      result.error('OHOS_VIDEO_ENGINE_DETACHED', 'the Flutter engine is not attached', null);
      return;
    }
    action(textures);
  }

  private requireMainWindow(): window.Window {
    const context = this.abilityContext;
    if (context === null) {
      throw new Error('HarmonyOS UIAbility context is unavailable');
    }
    return context.windowStage.getMainWindowSync();
  }

  private withMainWindow(
    result: MethodResult,
    action: (mainWindow: window.Window) => Promise<Object | null>,
  ): void {
    const context = this.abilityContext;
    if (context === null) {
      result.error('OHOS_WINDOW_CONTEXT_MISSING', 'HarmonyOS application context is unavailable', null);
      return;
    }
    Promise.resolve().then(() => action(context.windowStage.getMainWindowSync()))
      .then((value: Object | null) => result.success(value))
      .catch((error: Error) => result.error('OHOS_WINDOW_ERROR', this.errorMessage(error), null));
  }

  private startContinuousTask(result: MethodResult): void {
    if (this.abilityContext === null) {
      result.error('OHOS_BACKGROUND_CONTEXT_MISSING', 'HarmonyOS UIAbility context is unavailable', null);
      return;
    }
    if (this.continuousTaskId !== null) {
      result.success(null);
      return;
    }
    if (this.continuousTaskStart === null) {
      const context = this.abilityContext;
      const wantAgentInfo: wantAgent.WantAgentInfo = {
        wants: [{
          bundleName: context.abilityInfo.bundleName,
          abilityName: 'EntryAbility',
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
      };
      this.continuousTaskStart = wantAgent.getWantAgent(wantAgentInfo)
        .then((agent: WantAgent) => backgroundTaskManager.startBackgroundRunning(
          context,
          ['dataTransfer', 'audioRecording'],
          agent,
        ))
        .then((task: backgroundTaskManager.ContinuousTaskNotification) => {
          if (task.continuousTaskId === undefined) {
            throw new Error('HarmonyOS returned no continuous-task identity');
          }
          this.continuousTaskId = task.continuousTaskId;
        })
        .finally(() => {
          this.continuousTaskStart = null;
        });
    }
    this.continuousTaskStart
      .then(() => result.success(null))
      .catch((error: Error) =>
        result.error('OHOS_BACKGROUND_START_ERROR', this.errorMessage(error), null));
  }

  private stopContinuousTask(result: MethodResult): void {
    if (this.abilityContext === null) {
      result.error('OHOS_BACKGROUND_CONTEXT_MISSING', 'HarmonyOS UIAbility context is unavailable', null);
      return;
    }
    this.stopContinuousTaskInternal(this.abilityContext)
      .then(() => result.success(null))
      .catch((error: Error) =>
        result.error('OHOS_BACKGROUND_STOP_ERROR', this.errorMessage(error), null));
  }

  private async stopContinuousTaskInternal(context: common.UIAbilityContext): Promise<void> {
    // A Stop action may arrive while the OS is still creating the task.
    // Wait for its identity instead of losing a subsequently created task.
    if (this.continuousTaskStart !== null) {
      await this.continuousTaskStart;
    }
    const taskId = this.continuousTaskId;
    if (taskId === null) {
      return;
    }
    await backgroundTaskManager.stopBackgroundRunning(context, taskId);
    this.continuousTaskId = null;
  }

  private hasSelfPermission(permission: Permissions): boolean {
    try {
      const bundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      const tokenId = bundleInfo.appInfo.accessTokenId;
      const status = abilityAccessCtrl.createAtManager().checkAccessTokenSync(tokenId, permission);
      return status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (_) {
      return false;
    }
  }

  private checkHostPermissions(): Map<string, boolean> {
    const status = new Map<string, boolean>();
    status.set('controlDevice', this.hasSelfPermission('ohos.permission.CONTROL_DEVICE'));
    status.set('customScreenRecording', this.hasSelfPermission('ohos.permission.CUSTOM_SCREEN_RECORDING'));
    status.set('inputMonitoring', this.hasSelfPermission('ohos.permission.INPUT_MONITORING'));
    return status;
  }

  private async requestHostPermissionsOnSetting(): Promise<Map<string, boolean>> {
    const context = this.abilityContext;
    if (context === null || deviceInfo.deviceType !== '2in1') {
      return this.checkHostPermissions();
    }
    const missing: Array<Permissions> = [];
    if (!this.hasSelfPermission('ohos.permission.CONTROL_DEVICE')) {
      missing.push('ohos.permission.CONTROL_DEVICE');
    }
    if (!this.hasSelfPermission('ohos.permission.CUSTOM_SCREEN_RECORDING')) {
      missing.push('ohos.permission.CUSTOM_SCREEN_RECORDING');
    }
    if (missing.length > 0) {
      try {
        await abilityAccessCtrl.createAtManager().requestPermissionOnSetting(context, missing);
      } catch (error) {
        console.error(`RustDesk host permission setting request failed: ${this.errorMessage(error as Object)}`);
      }
    }
    return this.checkHostPermissions();
  }

  private usesCustomDesktopTitleBar(
    mainWindow: window.Window,
    freeWindowOverride?: boolean,
  ): boolean {
    if (deviceInfo.deviceType === '2in1' || this.sessionWindowId.length > 0) {
      return true;
    }
    const inFreeWindow = freeWindowOverride ?? this.isFreeWindowMode(mainWindow);
    return deviceInfo.deviceType !== 'phone' && inFreeWindow;
  }

  /// Keeps the system window decoration bar hidden whenever the Flutter desktop
  /// layout owns the title bar (2in1, session windows, and tablet free-multi-window
  /// / PC mode), and restores it if a tablet returns to non-freeform mobile mode.
  private async syncWindowCaption(
    mainWindow: window.Window,
    freeWindowOverride?: boolean,
  ): Promise<void> {
    if (this.usesCustomDesktopTitleBar(mainWindow, freeWindowOverride)) {
      await this.hideWindowCaption(mainWindow);
      this.windowDecorHidden = true;
      return;
    }
    this.cancelCaptionRetry();
    if (!this.windowDecorHidden) {
      return;
    }
    await this.restoreWindowCaption(mainWindow);
    this.windowDecorHidden = false;
  }

  private scheduleCaptionRetry(mainWindow: window.Window): void {
    this.cancelCaptionRetry();
    this.captionRetryTimer = setTimeout(() => {
      this.captionRetryTimer = -1;
      if (this.usesCustomDesktopTitleBar(mainWindow)) {
        this.hideWindowCaption(mainWindow);
      }
    }, 150);
  }

  private cancelCaptionRetry(): void {
    if (this.captionRetryTimer >= 0) {
      clearTimeout(this.captionRetryTimer);
      this.captionRetryTimer = -1;
    }
  }

  /// Asks the system to drop the window caption so the app can draw its own title bar.
  private async hideWindowCaption(mainWindow: window.Window): Promise<void> {
    try {
      mainWindow.setWindowDecorVisible(false);
    } catch (error) {
      console.error(`RustDesk hide window decor failed: ${this.errorMessage(error as Object)}`);
    }
    try {
      mainWindow.setWindowTitleButtonVisible(false, false, false);
    } catch (_) {
    }
    try {
      mainWindow.setWindowTitleMoveEnabled(false);
    } catch (_) {
    }
    try {
      await mainWindow.setTitleAndDockHoverShown(false, false);
    } catch (_) {
    }
  }

  private async restoreWindowCaption(mainWindow: window.Window): Promise<void> {
    try {
      mainWindow.setWindowDecorVisible(true);
    } catch (error) {
      console.error(`RustDesk restore window decor failed: ${this.errorMessage(error as Object)}`);
    }
    try {
      mainWindow.setWindowTitleButtonVisible(true, true, true);
    } catch (_) {
    }
    try {
      mainWindow.setWindowTitleMoveEnabled(true);
    } catch (_) {
    }
    try {
      await mainWindow.setTitleAndDockHoverShown(true, true);
    } catch (_) {
    }
  }

  private isMaximized(mainWindow: window.Window): boolean {
    const status = mainWindow.getWindowStatus();
    return status === window.WindowStatusType.MAXIMIZE || status === window.WindowStatusType.FULL_SCREEN;
  }

  private async setSystemBarsVisible(mainWindow: window.Window, visible: boolean): Promise<void> {
    try {
      await mainWindow.setSpecificSystemBarEnabled('status', visible);
      await mainWindow.setSpecificSystemBarEnabled('navigationIndicator', visible);
    } catch (error) {
      // Freeform and auxiliary windows cannot hide the system bars, so the session keeps
      // whatever the desktop shell shows.
      console.error(`RustDesk system bar toggle failed: ${String(error)}`);
    }
  }

  private async setHoverBarsEnabled(mainWindow: window.Window, enabled: boolean): Promise<void> {
    try {
      await mainWindow.setTitleAndDockHoverShown(enabled, enabled);
    } catch (_) {
    }
  }

  /// Fullscreen on a 2in1 also has to hide the desktop dock: only the immersive
  /// presentation does that, and the shell only keeps it while the window is maximized.
  private async enterImmersive(mainWindow: window.Window): Promise<void> {
    await mainWindow.maximize(window.MaximizePresentation.ENTER_IMMERSIVE_DISABLE_TITLE_AND_DOCK_HOVER);
    await mainWindow.setWindowLayoutFullScreen(true);
    mainWindow.setWindowDecorVisible(false);
    await this.setSystemBarsVisible(mainWindow, false);
    await this.setHoverBarsEnabled(mainWindow, false);
    this.observeWindowStatus(mainWindow);
  }

  private observeWindowStatus(mainWindow: window.Window): void {
    if (this.immersiveObserved) {
      return;
    }
    this.immersiveObserved = true;
    try {
      mainWindow.on('windowStatusChange', (status: window.WindowStatusType) => {
        if (status === window.WindowStatusType.MAXIMIZE && this.immersiveRequested) {
          mainWindow.maximize(window.MaximizePresentation.ENTER_IMMERSIVE_DISABLE_TITLE_AND_DOCK_HOVER)
            .catch((error: Error) => console.error(
              `RustDesk immersive re-entry failed: ${this.errorMessage(error)}`));
          this.setHoverBarsEnabled(mainWindow, false);
        }
      });
    } catch (error) {
      console.error(`RustDesk window status listener failed: ${String(error)}`);
    }
  }

  private immersiveRequested: boolean = false;
  private immersiveObserved: boolean = false;
  private landscapeMultiWindowEnabled: boolean = false;
  private windowDecorHidden: boolean = false;
  private captionRetryTimer: number = -1;

  /// Switches HarmonyOS floating/split multi-window orientation for the main
  /// window (requires `preferMultiWindowOrientation: "landscape_auto"` in
  /// module.json5). Ignored on 2in1 PC devices and secondary session windows.
  private async setLandscapeMultiWindow(mainWindow: window.Window, enabled: boolean): Promise<void> {
    if (deviceInfo.deviceType === '2in1' || this.sessionWindowId.length > 0) {
      return;
    }
    if (this.landscapeMultiWindowEnabled === enabled) {
      return;
    }
    try {
      if (enabled) {
        await mainWindow.enableLandscapeMultiWindow();
      } else {
        await mainWindow.disableLandscapeMultiWindow();
      }
      this.landscapeMultiWindowEnabled = enabled;
      console.info(`RustDesk landscape multi-window ${enabled ? 'enabled' : 'disabled'}`);
    } catch (error) {
      console.error(`RustDesk landscape multi-window update failed: ${this.errorMessage(error as Object)}`);
    }
  }

  private windowStatusName(mainWindow: window.Window): string {
    const status = mainWindow.getWindowStatus();
    if (status === window.WindowStatusType.FLOATING) {
      return 'floating';
    }
    if (status === window.WindowStatusType.SPLIT_SCREEN) {
      return 'split';
    }
    if (status === window.WindowStatusType.FULL_SCREEN) {
      return 'fullscreen';
    }
    if (status === window.WindowStatusType.MAXIMIZE) {
      return 'maximize';
    }
    return 'recover';
  }

  private isFreeWindowMode(mainWindow: window.Window): boolean {
    try {
      return mainWindow.isInFreeWindowMode();
    } catch (_) {
      return false;
    }
  }

  private windowModePayload(
    mainWindow: window.Window,
    freeWindowOverride?: boolean,
  ): Map<string, Object> {
    const payload = new Map<string, Object>();
    payload.set('status', this.windowStatusName(mainWindow));
    payload.set('freeform', freeWindowOverride ?? this.isFreeWindowMode(mainWindow));
    return payload;
  }

  /// Report window mode changes so the frontend can switch between the mobile and the
  /// desktop layout, and keep the 2in1 minimum size in place.
  private observeWindowMode(mainWindow: window.Window): void {
    if (this.windowModeObserved) {
      return;
    }
    this.windowModeObserved = true;
    try {
      mainWindow.on('windowStatusChange', (status: window.WindowStatusType) => {
        this.syncWindowCaption(mainWindow);
        if (this.usesCustomDesktopTitleBar(mainWindow)) {
          this.scheduleCaptionRetry(mainWindow);
        }
        this.channel?.invokeMethod('onWindowStatus', this.windowModePayload(mainWindow));
        // The caption APIs settle with the window state, so measure after the change.
        console.info(
          `RustDesk window status changed, decorHeight=${mainWindow.getWindowDecorHeight()}`);
      });
    } catch (error) {
      console.error(`RustDesk window mode listener failed: ${String(error)}`);
    }
    try {
      mainWindow.on('windowStatusDidChange', (_status: window.WindowStatusType) => {
        // Re-apply after SceneBoard finishes the transition (e.g. recover/maximize -> floating).
        this.syncWindowCaption(mainWindow);
        this.channel?.invokeMethod('onWindowStatus', this.windowModePayload(mainWindow));
      });
    } catch (error) {
      console.error(`RustDesk window status did-change listener failed: ${String(error)}`);
    }
    try {
      mainWindow.on('freeWindowModeChange', (inFreeWindowMode: boolean) => {
        // Hot-switching a tablet into free-multi-window may mount the system
        // caption bar a frame after the event; apply now and once more after settle.
        this.syncWindowCaption(mainWindow, inFreeWindowMode);
        if (inFreeWindowMode && deviceInfo.deviceType !== 'phone') {
          this.scheduleCaptionRetry(mainWindow);
        }
        this.channel?.invokeMethod('onWindowStatus', this.windowModePayload(mainWindow, inFreeWindowMode));
      });
    } catch (error) {
      console.error(`RustDesk free window mode listener failed: ${String(error)}`);
    }
  }

  private observeWindowFocus(mainWindow: window.Window): void {
    if (this.focusWindow !== mainWindow) {
      this.stopObservingWindowFocus();
      mainWindow.on('windowEvent', this.onWindowEvent);
      this.focusWindow = mainWindow;
    }
    this.channel?.invokeMethod('onWindowFocus', mainWindow.isFocused());
  }

  private stopObservingWindowFocus(): void {
    const observed = this.focusWindow;
    this.focusWindow = null;
    if (observed !== null) {
      try {
        observed.off('windowEvent', this.onWindowEvent);
      } catch (error) {
        console.error(`RustDesk window focus listener cleanup failed: ${String(error)}`);
      }
    }
  }

  private windowModeObserved: boolean = false;

  private getAudioDevices(flag: audio.DeviceFlag): Array<string> {
    const routingManager = audio.getAudioManager().getRoutingManager();
    const descriptors = routingManager.getDevicesSync(flag);
    const names: Array<string> = [];
    descriptors.forEach((descriptor: Readonly<audio.AudioDeviceDescriptor>) => {
      const name = this.audioDeviceName(descriptor);
      if (!names.includes(name)) {
        names.push(name);
      }
    });
    return names;
  }

  private selectAudioInputDevice(call: MethodCall, result: MethodResult): void {
    const requested = call.argument('device') as string | null;
    const deviceName = requested ?? '';
    const audioManager = audio.getAudioManager();
    const sessionManager = audioManager.getSessionManager();
    if (deviceName.length === 0) {
      sessionManager.clearSelectedMediaInputDevice()
        .then(() => result.success(null))
        .catch((error: Error) => result.error('OHOS_AUDIO_ERROR', this.errorMessage(error), null));
      return;
    }
    const descriptors = audioManager.getRoutingManager().getDevicesSync(audio.DeviceFlag.INPUT_DEVICES_FLAG);
    const selected = descriptors.find((descriptor: Readonly<audio.AudioDeviceDescriptor>) =>
      this.audioDeviceName(descriptor) === deviceName);
    if (selected === undefined) {
      result.error('OHOS_AUDIO_DEVICE_NOT_FOUND', `Audio input device is unavailable: ${deviceName}`, null);
      return;
    }
    sessionManager.selectMediaInputDevice(selected)
      .then(() => result.success(null))
      .catch((error: Error) => result.error('OHOS_AUDIO_ERROR', this.errorMessage(error), null));
  }

  private audioDeviceName(descriptor: Readonly<audio.AudioDeviceDescriptor>): string {
    if (descriptor.displayName.length > 0) {
      return descriptor.displayName;
    }
    if (descriptor.name.length > 0) {
      return descriptor.name;
    }
    return `Audio device ${descriptor.id}`;
  }

  private enforcePointerHidden(): void {
    try {
      if (pointer.isPointerVisibleSync()) {
        pointer.setPointerVisibleSync(false);
        this.pointerHidden = true;
      }
    } catch (error) {
      try {
        pointer.setPointerVisibleSync(false);
        this.pointerHidden = true;
      } catch (e2) {
        console.error(`RustDesk enforcePointerHidden failed: ${this.errorMessage(e2)}`);
      }
    }
  }

  private applyCustomCursor(
    mainWindow: window.Window,
    width: number,
    height: number,
    hotX: number,
    hotY: number,
    rgba: Uint8Array,
  ): void {
    try {
      const expectedLen = width * height * 4;
      if (rgba.byteLength < expectedLen || width > 256 || height > 256) {
        return;
      }
      const copy: Uint8Array = rgba.slice(0, expectedLen);
      const buffer: ArrayBuffer = copy.buffer.slice(copy.byteOffset, copy.byteOffset + expectedLen);
      const pixelMap = image.createPixelMapSync(buffer, {
        editable: true,
        size: { width, height },
        pixelFormat: image.PixelMapFormat.RGBA_8888,
        alphaType: image.AlphaType.UNPREMUL,
      });
      const cursorScale = 0.7;
      pixelMap.scaleSync(cursorScale, cursorScale);
      const windowId = mainWindow.getWindowProperties().id;
      const scaledW = Math.max(1, Math.round(width * cursorScale));
      const scaledH = Math.max(1, Math.round(height * cursorScale));
      const fx = Math.max(0, Math.min(scaledW - 1, Math.round(hotX * cursorScale)));
      const fy = Math.max(0, Math.min(scaledH - 1, Math.round(hotY * cursorScale)));
      pointer.setCustomCursorSync(windowId, pixelMap, fx, fy);
      pointer.setPointerVisibleSync(true);
      this.pointerHidden = false;
      this.keepPointerHidden = false;
      if (this.customCursorPixelMap !== null) {
        this.customCursorPixelMap.release().catch(() => {
        });
      }
      this.customCursorPixelMap = pixelMap;
    } catch (error) {
      console.error(`RustDesk applyCustomCursor failed: ${this.errorMessage(error)}`);
    }
  }

  private clearCustomCursor(mainWindow: window.Window): void {
    try {
      const windowId = mainWindow.getWindowProperties().id;
      pointer.setPointerStyleSync(windowId, pointer.PointerStyle.DEFAULT);
    } catch (error) {
      console.error(`RustDesk clearCustomCursor failed: ${this.errorMessage(error)}`);
    }
    if (this.customCursorPixelMap !== null) {
      this.customCursorPixelMap.release().catch(() => {
      });
      this.customCursorPixelMap = null;
    }
  }

  private setPointerVisible(visible: boolean): void {
    const nextHidden = !visible;
    this.keepPointerHidden = nextHidden;
    this.lastPointerEnforceMs = Date.now();
    try {
      pointer.setPointerVisibleSync(visible);
      this.pointerHidden = nextHidden;
    } catch (error) {
      console.error(`RustDesk setPointerVisible(${visible}) failed: ${this.errorMessage(error)}`);
    }
  }

  private errorMessage(error: Object): string {
    return error instanceof Error ? error.message : `${error}`;
  }
}
