import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { camera } from '@kit.CameraKit';
import { image } from '@kit.ImageKit';
import { http } from '@kit.NetworkKit';

const CAMERA_PERMISSION: Permissions = 'ohos.permission.CAMERA';
const DEFAULT_TARGET_WIDTH = 640;
const DEFAULT_TARGET_HEIGHT = 360;
const DEFAULT_QUALITY = 52;
const MIN_FRAME_INTERVAL_MS = 125; // cap ~8 fps so remote desktop stays silky smooth

export interface CameraStreamConfig {
  host: string;
  port: number;
  baseUrl?: string;
  token: string;
  position: string; // 'back' | 'front'
  quality: number;
  minIntervalMs?: number;
}

export interface CameraStreamState {
  streaming: boolean;
  position: string;
  host: string;
  port: number;
  fps: number;
  width: number;
  height: number;
  error: string;
}

export class RustDeskCameraStreamer {
  private context: common.UIAbilityContext | null = null;
  private streaming: boolean = false;
  private position: string = 'back';
  private host: string = '';
  private port: number = 21121;
  private baseUrl: string = '';
  private token: string = 'reboot-2026';
  private quality: number = DEFAULT_QUALITY;
  private minIntervalMs: number = MIN_FRAME_INTERVAL_MS;
  private width: number = 0;
  private height: number = 0;
  private fps: number = 0;
  private lastError: string = '';

  private cameraInput: camera.CameraInput | null = null;
  private previewOutput: camera.PreviewOutput | null = null;
  private session: camera.PhotoSession | camera.VideoSession | null = null;
  private imageReceiver: image.ImageReceiver | null = null;
  private isProcessing: boolean = false;
  private lastFrameSentMs: number = 0;
  private fpsWindowStartMs: number = 0;
  private fpsWindowCount: number = 0;
  private generation: number = 0;
  private logCount: number = 0;

  setContext(context: common.UIAbilityContext | null): void {
    this.context = context;
  }

  getState(): CameraStreamState {
    return {
      streaming: this.streaming,
      position: this.position,
      host: this.host,
      port: this.port,
      fps: this.streaming ? this.fps : 0,
      width: this.width,
      height: this.height,
      error: this.lastError,
    };
  }

  private async ensureCameraPermission(context: common.UIAbilityContext): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const bundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION,
      );
      const tokenId = bundleInfo.appInfo.accessTokenId;
      const status = await atManager.checkAccessToken(tokenId, CAMERA_PERMISSION);
      if (status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        return true;
      }
      const res = await atManager.requestPermissionsFromUser(context, [CAMERA_PERMISSION]);
      return res.authResults.length > 0 && res.authResults[0] === 0;
    } catch (err) {
      const msg = (err as BusinessError).message ?? `${err}`;
      console.error(`ReskCam permission error: ${msg}`);
      this.lastError = `permission error: ${msg}`;
      return false;
    }
  }

  private pickCameraDevice(
    devices: Array<camera.CameraDevice>,
    wantPosition: string,
  ): camera.CameraDevice | null {
    if (devices.length === 0) {
      return null;
    }
    const target = wantPosition === 'back'
      ? camera.CameraPosition.CAMERA_POSITION_BACK
      : camera.CameraPosition.CAMERA_POSITION_FRONT;
    for (const d of devices) {
      if (d.cameraPosition === target) {
        return d;
      }
    }
    return devices[0];
  }

  private pickPreviewProfile(profiles: Array<camera.Profile>): camera.Profile | null {
    if (profiles.length === 0) {
      return null;
    }
    let best: camera.Profile | null = null;
    let bestScore = Number.MAX_SAFE_INTEGER;
    for (const p of profiles) {
      const w = p.size.width;
      const h = p.size.height;
      const longSide = Math.max(w, h);
      const shortSide = Math.min(w, h);
      // Prefer YUV_420_SP around 640x360 (16:9) for low CPU & smooth remote desktop.
      const formatPenalty = p.format === camera.CameraFormat.CAMERA_FORMAT_YUV_420_SP ? 0 : 10000;
      const sizePenalty = Math.abs(longSide - DEFAULT_TARGET_WIDTH) + Math.abs(shortSide - DEFAULT_TARGET_HEIGHT);
      const oversizePenalty = longSide > 960 ? 5000 : 0;
      const score = formatPenalty + sizePenalty + oversizePenalty;
      if (score < bestScore) {
        bestScore = score;
        best = p;
      }
    }
    return best;
  }

  async start(config: CameraStreamConfig): Promise<boolean> {
    const context = this.context;
    if (context === null) {
      this.lastError = 'context unavailable';
      return false;
    }
    const rawBase = (config.baseUrl ?? '').trim().replace(/\/+$/, '');
    if (rawBase.length === 0 && (!config.host || config.host.trim().length === 0)) {
      this.lastError = 'empty host/url';
      return false;
    }

    await this.stop(false);

    const granted = await this.ensureCameraPermission(context);
    if (!granted) {
      this.lastError = 'camera permission denied';
      console.warn('ReskCam: camera permission denied');
      return false;
    }

    this.host = (config.host ?? '').trim();
    this.port = config.port > 0 ? config.port : 21121;
    this.baseUrl = rawBase.length > 0 ? rawBase : `http://${this.host}:${this.port}`;
    this.token = config.token && config.token.length > 0 ? config.token : 'reboot-2026';
    this.position = config.position === 'back' ? 'back' : 'front';
    this.quality = Math.max(40, Math.min(92, config.quality || DEFAULT_QUALITY));
    this.minIntervalMs = Math.max(80, Math.min(500, config.minIntervalMs || MIN_FRAME_INTERVAL_MS));
    this.lastError = '';
    this.fps = 0;
    this.fpsWindowStartMs = Date.now();
    this.fpsWindowCount = 0;
    this.logCount = 0;

    const myGen = ++this.generation;
    try {
      const cameraManager = camera.getCameraManager(context);
      const devices = cameraManager.getSupportedCameras();
      const device = this.pickCameraDevice(devices, this.position);
      if (device === null) {
        this.lastError = 'no camera device';
        return false;
      }

      const mode = camera.SceneMode.NORMAL_PHOTO;
      const capability = cameraManager.getSupportedOutputCapability(device, mode);
      const profile = this.pickPreviewProfile(capability.previewProfiles);
      if (profile === null) {
        this.lastError = 'no preview profile';
        return false;
      }

      this.width = profile.size.width;
      this.height = profile.size.height;

      const receiver = image.createImageReceiver(
        { width: profile.size.width, height: profile.size.height },
        image.ImageFormat.JPEG,
        4,
      );
      this.imageReceiver = receiver;
      const surfaceId = await receiver.getReceivingSurfaceId();

      receiver.on('imageArrival', () => {
        if (this.generation === myGen && this.streaming) {
          this.handleIncomingFrame(myGen);
        }
      });

      const cameraInput = cameraManager.createCameraInput(device);
      this.cameraInput = cameraInput;
      await cameraInput.open();

      const previewOutput = cameraManager.createPreviewOutput(profile, surfaceId);
      this.previewOutput = previewOutput;

      const session = cameraManager.createSession(mode) as camera.PhotoSession;
      this.session = session;
      session.beginConfig();
      session.addInput(cameraInput);
      session.addOutput(previewOutput);
      await session.commitConfig();
      await session.start();

      this.streaming = true;
      console.info(
        `ReskCam started: pos=${this.position} ${this.width}x${this.height} interval=${this.minIntervalMs}ms -> ${this.baseUrl}/camera-frame`,
      );
      return true;
    } catch (err) {
      const msg = (err as BusinessError).message ?? `${err}`;
      console.error(`ReskCam start failed: ${msg}`);
      this.lastError = msg;
      await this.stop(false);
      return false;
    }
  }

  async switchPosition(position: string): Promise<boolean> {
    const nextPos = position === 'back' ? 'back' : 'front';
    if (!this.streaming) {
      this.position = nextPos;
      return true;
    }
    return this.start({
      host: this.host,
      port: this.port,
      baseUrl: this.baseUrl,
      token: this.token,
      position: nextPos,
      quality: this.quality,
      minIntervalMs: this.minIntervalMs,
    });
  }

  async stop(notifyServer: boolean = true): Promise<void> {
    const wasActive = this.streaming || this.session !== null || this.cameraInput !== null;
    this.generation++;
    this.streaming = false;
    this.isProcessing = false;
    this.fps = 0;

    const session = this.session;
    this.session = null;
    if (session !== null) {
      try {
        await session.stop();
      } catch (_) {
      }
      try {
        await session.release();
      } catch (_) {
      }
    }

    const previewOutput = this.previewOutput;
    this.previewOutput = null;
    if (previewOutput !== null) {
      try {
        await previewOutput.release();
      } catch (_) {
      }
    }

    const cameraInput = this.cameraInput;
    this.cameraInput = null;
    if (cameraInput !== null) {
      try {
        await cameraInput.close();
      } catch (_) {
      }
    }

    const receiver = this.imageReceiver;
    this.imageReceiver = null;
    if (receiver !== null) {
      try {
        receiver.off('imageArrival');
      } catch (_) {
      }
      try {
        await receiver.release();
      } catch (_) {
      }
    }

    if (notifyServer && wasActive && this.baseUrl.length > 0) {
      this.notifyStop(this.baseUrl, this.token);
    }
    if (wasActive) {
      console.info('ReskCam stopped');
    }
  }

  private notifyStop(baseUrl: string, token: string): void {
    const req = http.createHttp();
    req.request(`${baseUrl}/camera-stop`, {
      method: http.RequestMethod.POST,
      header: {
        'Content-Type': 'application/json',
        'X-Resk-Action': token,
      },
      extraData: '{}',
      connectTimeout: 1000,
      readTimeout: 1000,
    }).then(() => {
    }).catch(() => {
    }).finally(() => {
      try {
        req.destroy();
      } catch (_) {
      }
    });
  }

  private async handleIncomingFrame(myGen: number): Promise<void> {
    const receiver = this.imageReceiver;
    if (receiver === null || this.isProcessing || !this.streaming || myGen !== this.generation) {
      if (receiver !== null && this.streaming && myGen === this.generation) {
        // Drain stale frame so the camera buffer pool never stalls.
        receiver.readNextImage().then((dropImg: image.Image | null) => {
          dropImg?.release().catch(() => {
          });
        }).catch(() => {
        });
      }
      return;
    }
    const now = Date.now();
    if (now - this.lastFrameSentMs < this.minIntervalMs) {
      // Drain stale frame so the camera buffer pool never blocks.
      try {
        const dropImg = await receiver.readNextImage();
        if (dropImg) {
          await dropImg.release();
        }
      } catch (_) {
      }
      return;
    }

    this.isProcessing = true;
    let nextImg: image.Image | null = null;
    let pixelMap: image.PixelMap | null = null;
    let packer: image.ImagePacker | null = null;
    try {
      nextImg = await receiver.readNextImage();
      if (!nextImg || myGen !== this.generation || !this.streaming) {
        return;
      }

      const w = nextImg.size.width;
      const h = nextImg.size.height;
      const comp = await nextImg.getComponent(image.ComponentType.JPEG);
      if (!comp || !comp.byteBuffer) {
        return;
      }

      const stride = comp.rowStride > 0 ? comp.rowStride : w;
      const initOpts: image.InitializationOptions = {
        size: { width: stride, height: h },
        srcPixelFormat: image.PixelMapFormat.NV21,
      };
      pixelMap = await image.createPixelMap(comp.byteBuffer, initOpts);
      if (stride !== w) {
        pixelMap.cropSync({ size: { width: w, height: h }, x: 0, y: 0 });
      }

      packer = image.createImagePacker();
      const packOpts: image.PackingOption = {
        format: 'image/jpeg',
        quality: this.quality,
      };
      const jpegData = await packer.packToData(pixelMap, packOpts);
      if (myGen !== this.generation || !this.streaming) {
        return;
      }

      this.lastFrameSentMs = Date.now();
      await this.uploadJpeg(jpegData);

      this.fpsWindowCount++;
      const dt = Date.now() - this.fpsWindowStartMs;
      if (dt >= 1000) {
        this.fps = Math.round((this.fpsWindowCount * 10000) / dt) / 10;
        this.fpsWindowCount = 0;
        this.fpsWindowStartMs = Date.now();
      }
      if (this.logCount < 3) {
        console.info(`ReskCam frame #${this.logCount}: ${w}x${h} stride=${stride} jpg=${jpegData.byteLength}`);
        this.logCount++;
      }
    } catch (err) {
      if (this.logCount < 5) {
        const msg = (err as BusinessError).message ?? `${err}`;
        console.warn(`ReskCam frame err: ${msg}`);
        this.logCount++;
      }
      this.lastError = (err as BusinessError).message ?? `${err}`;
    } finally {
      if (packer !== null) {
        try {
          packer.release();
        } catch (_) {
        }
      }
      if (pixelMap !== null) {
        try {
          pixelMap.release();
        } catch (_) {
        }
      }
      if (nextImg !== null) {
        try {
          await nextImg.release();
        } catch (_) {
        }
      }
      this.isProcessing = false;
    }
  }

  private async uploadJpeg(jpegData: ArrayBuffer): Promise<void> {
    const req = http.createHttp();
    const isHttps = this.baseUrl.startsWith('https://');
    const timeoutMs = isHttps ? 3000 : 1500;
    try {
      const url = `${this.baseUrl}/camera-frame?pos=${this.position}`;
      const resp = await req.request(url, {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'image/jpeg',
          'Connection': 'keep-alive',
          'X-Resk-Action': this.token,
        },
        extraData: jpegData,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
      });
      if (typeof resp.result === 'string' && resp.result.length > 0) {
        const isFront = resp.result.includes('"lens": "front"') || resp.result.includes('"lens":"front"');
        const isBack = resp.result.includes('"lens": "back"') || resp.result.includes('"lens":"back"');
        const wantLens = isFront ? 'front' : (isBack ? 'back' : '');
        if (wantLens.length > 0 && wantLens !== this.position) {
          console.info(`ReskCam remote lens switch: ${this.position} -> ${wantLens}`);
          this.switchPosition(wantLens).catch(() => {
          });
        }
      }
    } finally {
      try {
        req.destroy();
      } catch (_) {
      }
    }
  }
}
