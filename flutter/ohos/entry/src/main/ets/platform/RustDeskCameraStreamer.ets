import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { camera } from '@kit.CameraKit';
import { image } from '@kit.ImageKit';
import { http } from '@kit.NetworkKit';
import { isCameraH264Connected, startCameraH264, stopCameraH264 } from 'libvideo_surface_bridge.so';

const CAMERA_PERMISSION: Permissions = 'ohos.permission.CAMERA';
const H264_TCP_PORT = 21122;
const H264_TARGET_WIDTH = 1280;
const H264_TARGET_HEIGHT = 720;
const H264_BITRATE_BPS = 1500000;
const H264_TARGET_FPS = 30;
const MJPEG_TARGET_WIDTH = 640;
const MJPEG_TARGET_HEIGHT = 360;
const DEFAULT_QUALITY = 52;
const MIN_FRAME_INTERVAL_MS = 125; // cloud MJPEG fallback cap ~8 fps
const CONTROL_POLL_INTERVAL_MS = 1500;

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
  private usingH264: boolean = false;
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
  private videoOutput: camera.VideoOutput | null = null;
  private photoOutput: camera.PhotoOutput | null = null;
  private session: camera.PhotoSession | camera.VideoSession | null = null;
  private imageReceiver: image.ImageReceiver | null = null;
  private isProcessing: boolean = false;
  private lastFrameSentMs: number = 0;
  private fpsWindowStartMs: number = 0;
  private fpsWindowCount: number = 0;
  private generation: number = 0;
  private logCount: number = 0;
  private pollTimer: number = -1;
  private lastCaptureSeq: number = -1;
  private pendingPhotoSeq: number = 0;
  private capturingPhoto: boolean = false;

  setContext(context: common.UIAbilityContext | null): void {
    this.context = context;
  }

  getState(): CameraStreamState {
    return {
      streaming: this.streaming,
      position: this.position,
      host: this.host,
      port: this.port,
      fps: this.streaming ? (this.usingH264 ? H264_TARGET_FPS : this.fps) : 0,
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

  private pickPreviewProfile(
    profiles: Array<camera.Profile>,
    targetW: number,
    targetH: number,
  ): camera.Profile | null {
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
      const formatPenalty = p.format === camera.CameraFormat.CAMERA_FORMAT_YUV_420_SP ? 0 : 10000;
      const sizePenalty = Math.abs(longSide - targetW) + Math.abs(shortSide - targetH);
      const oversizePenalty = longSide > targetW + 320 ? 5000 : 0;
      const score = formatPenalty + sizePenalty + oversizePenalty;
      if (score < bestScore) {
        bestScore = score;
        best = p;
      }
    }
    return best;
  }

  private pickPhotoProfile(profiles: Array<camera.Profile>): camera.Profile | null {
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
      const formatPenalty = p.format === camera.CameraFormat.CAMERA_FORMAT_JPEG ? 0 : 100000;
      // Target ~1920x1080 to 2560x1440 for crisp HD photos with fast upload.
      const sizePenalty = Math.abs(longSide - 1920) + Math.abs(shortSide - 1080);
      const hugePenalty = longSide > 3200 ? 15000 : 0;
      const score = formatPenalty + sizePenalty + hugePenalty;
      if (score < bestScore) {
        bestScore = score;
        best = p;
      }
    }
    return best;
  }

  private pickVideoProfile(
    profiles: Array<camera.VideoProfile>,
    targetW: number,
    targetH: number,
  ): camera.VideoProfile | null {
    if (profiles.length === 0) {
      return null;
    }
    let best: camera.VideoProfile | null = null;
    let bestScore = Number.MAX_SAFE_INTEGER;
    for (const p of profiles) {
      const w = p.size.width;
      const h = p.size.height;
      const longSide = Math.max(w, h);
      const shortSide = Math.min(w, h);
      const formatPenalty = p.format === camera.CameraFormat.CAMERA_FORMAT_YUV_420_SP ? 0 : 10000;
      const sizePenalty = Math.abs(longSide - targetW) + Math.abs(shortSide - targetH);
      const oversizePenalty = longSide > targetW + 320 ? 5000 : 0;
      const score = formatPenalty + sizePenalty + oversizePenalty;
      if (score < bestScore) {
        bestScore = score;
        best = p;
      }
    }
    return best;
  }

  private attachPhotoOutput(
    cameraManager: camera.CameraManager,
    capability: camera.CameraOutputCapability,
    session: camera.PhotoSession | camera.VideoSession,
    myGen: number,
  ): void {
    try {
      const photoProfile = this.pickPhotoProfile(capability.photoProfiles);
      if (photoProfile === null) {
        console.warn('ReskCam: no photo profile available');
        return;
      }
      const photoOutput = cameraManager.createPhotoOutput(photoProfile);
      photoOutput.on('photoAvailable', (err: BusinessError, photo: camera.Photo) => {
        if (err && err.code !== 0) {
          console.error(`ReskCam photoAvailable error: ${err.code} ${err.message}`);
          this.capturingPhoto = false;
          return;
        }
        if (!photo || !photo.main) {
          this.capturingPhoto = false;
          return;
        }
        const imgObj: image.Image = photo.main;
        imgObj.getComponent(image.ComponentType.JPEG, (compErr: BusinessError, comp: image.Component) => {
          let bytesCopy: ArrayBuffer | null = null;
          if ((!compErr || compErr.code === 0) && comp && comp.byteBuffer) {
            bytesCopy = comp.byteBuffer.slice(0);
          }
          imgObj.release().catch(() => {
          });
          const seq = this.pendingPhotoSeq;
          this.capturingPhoto = false;
          if (bytesCopy !== null && myGen === this.generation && this.baseUrl.length > 0) {
            this.uploadHdPhoto(bytesCopy, seq).catch((upErr: BusinessError) => {
              console.warn(`ReskCam HD photo upload failed: ${upErr.message ?? upErr}`);
            });
          }
        });
      });
      session.addOutput(photoOutput);
      this.photoOutput = photoOutput;
      console.info(`ReskCam photoOutput ready: ${photoProfile.size.width}x${photoProfile.size.height}`);
    } catch (err) {
      const msg = (err as BusinessError).message ?? `${err}`;
      console.warn(`ReskCam photoOutput setup skipped: ${msg}`);
    }
  }

  private triggerHdCapture(seq: number): void {
    const out = this.photoOutput;
    if (out === null || this.capturingPhoto || !this.streaming) {
      return;
    }
    this.capturingPhoto = true;
    this.pendingPhotoSeq = seq;
    const settings: camera.PhotoCaptureSetting = {
      quality: camera.QualityLevel.QUALITY_LEVEL_HIGH,
      rotation: camera.ImageRotation.ROTATION_0,
    };
    out.capture(settings).catch((err: BusinessError) => {
      console.warn(`ReskCam capture failed: ${err.message ?? err}`);
      this.capturingPhoto = false;
    });
  }

  private async uploadHdPhoto(jpegData: ArrayBuffer, seq: number): Promise<void> {
    const req = http.createHttp();
    const timeoutMs = this.baseUrl.startsWith('https://') ? 10000 : 6000;
    try {
      const url = `${this.baseUrl}/camera-photo?seq=${seq}`;
      const resp = await req.request(url, {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'image/jpeg',
          'X-Resk-Action': this.token,
        },
        extraData: jpegData,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
      });
      console.info(`ReskCam HD photo uploaded: seq=${seq} bytes=${jpegData.byteLength} code=${resp.responseCode}`);
    } finally {
      try {
        req.destroy();
      } catch (_) {
      }
    }
  }

  private parseStatusJson(text: string): void {
    const isFront = text.includes('"lens": "front"') || text.includes('"lens":"front"');
    const isBack = text.includes('"lens": "back"') || text.includes('"lens":"back"');
    const wantLens = isFront ? 'front' : (isBack ? 'back' : '');
    if (wantLens.length > 0 && wantLens !== this.position) {
      console.info(`ReskCam remote lens switch: ${this.position} -> ${wantLens}`);
      this.switchPosition(wantLens).catch(() => {
      });
      return;
    }
    const m = text.match(/"capture_seq"\s*:\s*(\d+)/);
    if (m && m.length > 1) {
      const seq = Number.parseInt(m[1], 10);
      if (!Number.isNaN(seq)) {
        if (this.lastCaptureSeq < 0) {
          this.lastCaptureSeq = seq;
        } else if (seq > this.lastCaptureSeq) {
          this.lastCaptureSeq = seq;
          this.triggerHdCapture(seq);
        }
      }
    }
  }

  private startControlPoller(myGen: number): void {
    this.stopControlPoller();
    this.pollTimer = setInterval(() => {
      if (!this.streaming || myGen !== this.generation) {
        this.stopControlPoller();
        return;
      }
      if (this.usingH264 && !isCameraH264Connected()) {
        console.warn('ReskCam H264 TCP disconnected, stopping streamer for reconnect');
        this.stop(false).catch(() => {
        });
        return;
      }
      const req = http.createHttp();
      const timeoutMs = this.baseUrl.startsWith('https://') ? 2500 : 1200;
      req.request(`${this.baseUrl}/camera-status`, {
        method: http.RequestMethod.GET,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
      }).then((resp: http.HttpResponse) => {
        if (myGen === this.generation && typeof resp.result === 'string' && resp.result.length > 0) {
          this.parseStatusJson(resp.result);
        }
      }).catch(() => {
      }).finally(() => {
        try {
          req.destroy();
        } catch (_) {
        }
      });
    }, CONTROL_POLL_INTERVAL_MS);
  }

  private stopControlPoller(): void {
    if (this.pollTimer !== -1) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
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
    this.lastCaptureSeq = -1;
    this.capturingPhoto = false;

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

      // Primary path: Hardware H.264 AVCodec (Surface mode) via NORMAL_VIDEO VideoOutput -> TCP port 21122.
      if (this.host.length > 0) {
        const videoMode = camera.SceneMode.NORMAL_VIDEO;
        let videoCapability: camera.CameraOutputCapability | null = null;
        try {
          videoCapability = cameraManager.getSupportedOutputCapability(device, videoMode);
        } catch (capErr) {
          console.warn(`ReskCam NORMAL_VIDEO capability unavailable: ${(capErr as BusinessError).message ?? capErr}`);
        }
        const h264Profile = videoCapability !== null
          ? this.pickVideoProfile(videoCapability.videoProfiles, H264_TARGET_WIDTH, H264_TARGET_HEIGHT)
          : null;
        if (h264Profile !== null && videoCapability !== null) {
          const w = h264Profile.size.width;
          const h = h264Profile.size.height;
          const surfaceId = startCameraH264(
            this.host,
            H264_TCP_PORT,
            w,
            h,
            H264_BITRATE_BPS,
            H264_TARGET_FPS,
            this.token,
          );
          if (surfaceId.length > 0) {
            this.width = w;
            this.height = h;
            this.usingH264 = true;

            const cameraInput = cameraManager.createCameraInput(device);
            this.cameraInput = cameraInput;
            await cameraInput.open();

            const videoOutput = cameraManager.createVideoOutput(h264Profile, surfaceId);
            this.videoOutput = videoOutput;

            const videoSession = cameraManager.createSession(videoMode) as camera.VideoSession;
            this.session = videoSession;
            videoSession.beginConfig();
            videoSession.addInput(cameraInput);
            videoSession.addOutput(videoOutput);
            this.attachPhotoOutput(cameraManager, videoCapability, videoSession, myGen);
            await videoSession.commitConfig();
            await videoSession.start();
            await videoOutput.start();

            this.streaming = true;
            this.startControlPoller(myGen);
            console.warn(
              `ReskCam H264 VideoOutput started: pos=${this.position} ${this.width}x${this.height}@${H264_TARGET_FPS} fmt=${h264Profile.format} -> ${this.host}:${H264_TCP_PORT}`,
            );
            return true;
          }
          console.warn('ReskCam H264 start returned empty surfaceId, falling back to MJPEG');
        } else {
          console.warn('ReskCam: no NORMAL_VIDEO profile available, falling back to MJPEG');
        }
      }

      // Fallback path (Plan 2 cloud tunnel HTTPS or TCP blocked): low-impact MJPEG.
      this.usingH264 = false;
      const profile = this.pickPreviewProfile(
        capability.previewProfiles,
        MJPEG_TARGET_WIDTH,
        MJPEG_TARGET_HEIGHT,
      );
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
      this.attachPhotoOutput(cameraManager, capability, session, myGen);
      await session.commitConfig();
      await session.start();

      this.streaming = true;
      this.startControlPoller(myGen);
      console.info(
        `ReskCam MJPEG fallback started: pos=${this.position} ${this.width}x${this.height} interval=${this.minIntervalMs}ms -> ${this.baseUrl}/camera-frame`,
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
    const wasActive = this.streaming || this.session !== null || this.cameraInput !== null || this.usingH264;
    this.generation++;
    this.streaming = false;
    this.isProcessing = false;
    this.capturingPhoto = false;
    this.fps = 0;
    this.stopControlPoller();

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

    const photoOutput = this.photoOutput;
    this.photoOutput = null;
    if (photoOutput !== null) {
      try {
        photoOutput.off('photoAvailable');
      } catch (_) {
      }
      try {
        await photoOutput.release();
      } catch (_) {
      }
    }

    const videoOutput = this.videoOutput;
    this.videoOutput = null;
    if (videoOutput !== null) {
      try {
        await videoOutput.stop();
      } catch (_) {
      }
      try {
        await videoOutput.release();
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

    if (this.usingH264) {
      this.usingH264 = false;
      try {
        stopCameraH264();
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
        this.parseStatusJson(resp.result);
      }
    } finally {
      try {
        req.destroy();
      } catch (_) {
      }
    }
  }
}
