import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { socket } from '@kit.NetworkKit';

const MIC_PERMISSION: Permissions = 'ohos.permission.MICROPHONE';
const DEFAULT_MIC_PORT = 21123;

export interface MicStreamConfig {
  host: string;
  port: number;
  token: string;
}

export interface MicStreamState {
  streaming: boolean;
  host: string;
  port: number;
  error: string;
}

export class RustDeskMicStreamer {
  private context: common.UIAbilityContext | null = null;
  private streaming: boolean = false;
  private host: string = '';
  private port: number = DEFAULT_MIC_PORT;
  private lastError: string = '';
  private capturer: audio.AudioCapturer | null = null;
  private tcp: socket.TCPSocket | null = null;
  private generation: number = 0;
  private bytesSent: number = 0;

  setContext(context: common.UIAbilityContext | null): void {
    this.context = context;
  }

  getState(): MicStreamState {
    return {
      streaming: this.streaming,
      host: this.host,
      port: this.port,
      error: this.lastError,
    };
  }

  private async ensureMicPermission(context: common.UIAbilityContext): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const bundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION,
      );
      const tokenId = bundleInfo.appInfo.accessTokenId;
      const status = await atManager.checkAccessToken(tokenId, MIC_PERMISSION);
      if (status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        return true;
      }
      const res = await atManager.requestPermissionsFromUser(context, [MIC_PERMISSION]);
      return res.authResults.length > 0 && res.authResults[0] === 0;
    } catch (err) {
      const msg = (err as BusinessError).message ?? `${err}`;
      console.error(`ReskMic permission error: ${msg}`);
      this.lastError = `permission error: ${msg}`;
      return false;
    }
  }

  async start(cfg: MicStreamConfig): Promise<boolean> {
    await this.stop();
    const myGen = ++this.generation;
    this.lastError = '';
    this.bytesSent = 0;
    this.host = cfg.host.trim();
    this.port = cfg.port > 0 ? cfg.port : DEFAULT_MIC_PORT;
    const token = cfg.token || 'reboot-2026';

    if (!this.host) {
      this.lastError = 'empty host';
      return false;
    }
    const ctx = this.context;
    if (ctx === null) {
      this.lastError = 'no ability context';
      return false;
    }

    const granted = await this.ensureMicPermission(ctx);
    if (myGen !== this.generation) {
      return false;
    }
    if (!granted) {
      this.lastError = 'microphone permission denied';
      return false;
    }

    let tcp: socket.TCPSocket | null = null;
    let capturer: audio.AudioCapturer | null = null;
    try {
      tcp = socket.constructTCPSocketInstance();
      const addr: socket.NetAddress = {
        address: this.host,
        port: this.port,
      };
      const connOpts: socket.TCPConnectOptions = {
        address: addr,
        timeout: 3000,
      };
      await tcp.connect(connOpts);
      if (myGen !== this.generation) {
        tcp.close().catch(() => {
        });
        return false;
      }
      const header = `RESKMIC1 token=${token} rate=16000 ch=1\n`;
      await tcp.send({ data: header });
      this.tcp = tcp;

      const streamInfo: audio.AudioStreamInfo = {
        samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
        channels: audio.AudioChannel.CHANNEL_1,
        sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
      };
      const capturerInfo: audio.AudioCapturerInfo = {
        source: audio.SourceType.SOURCE_TYPE_MIC,
        capturerFlags: 0,
      };
      const options: audio.AudioCapturerOptions = {
        streamInfo: streamInfo,
        capturerInfo: capturerInfo,
      };
      capturer = await audio.createAudioCapturer(options);
      if (myGen !== this.generation) {
        await capturer.release();
        await this.stop();
        return false;
      }
      this.capturer = capturer;

      tcp.on('close', () => {
        if (myGen === this.generation && this.streaming) {
          console.warn('ReskMic TCP closed by remote');
          this.stop().catch(() => {
          });
        }
      });
      tcp.on('error', (err: BusinessError) => {
        if (myGen === this.generation && this.streaming) {
          console.error(`ReskMic TCP error: ${err.message}`);
          this.lastError = err.message ?? 'tcp error';
          this.stop().catch(() => {
          });
        }
      });

      capturer.on('readData', (buffer: ArrayBuffer) => {
        if (myGen !== this.generation || !this.streaming || this.tcp === null) {
          return;
        }
        if (buffer.byteLength <= 0) {
          return;
        }
        const activeTcp = this.tcp;
        activeTcp.send({ data: buffer }).catch((err: BusinessError) => {
          if (myGen === this.generation && this.streaming) {
            this.lastError = err.message ?? 'send error';
            this.stop().catch(() => {
            });
          }
        });
        this.bytesSent += buffer.byteLength;
      });

      await capturer.start();
      if (myGen !== this.generation) {
        await this.stop();
        return false;
      }
      this.streaming = true;
      console.info(`ReskMic streaming started -> ${this.host}:${this.port}`);
      return true;
    } catch (err) {
      const msg = (err as BusinessError).message ?? `${err}`;
      console.error(`ReskMic start failed: ${msg}`);
      this.lastError = msg;
      await this.stop();
      return false;
    }
  }

  async stop(): Promise<void> {
    this.generation++;
    this.streaming = false;
    const cap = this.capturer;
    this.capturer = null;
    if (cap !== null) {
      try {
        cap.off('readData');
      } catch (_) {
      }
      try {
        await cap.stop();
      } catch (_) {
      }
      try {
        await cap.release();
      } catch (_) {
      }
    }
    const t = this.tcp;
    this.tcp = null;
    if (t !== null) {
      try {
        t.off('close');
        t.off('error');
      } catch (_) {
      }
      try {
        await t.close();
      } catch (_) {
      }
    }
  }
}
