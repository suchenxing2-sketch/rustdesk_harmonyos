
import common from '@ohos.app.ability.common';
import { FlutterPage } from '@ohos/flutter_ohos'

let storage = LocalStorage.getShared()
const EVENT_BACK_PRESS = 'EVENT_BACK_PRESS'

@Entry(storage)
@Component
struct Index {
  private context = getContext(this) as common.UIAbilityContext
  @LocalStorageLink('viewId') viewId: string = "";

  private mouseDeltaLogCount: number = 0

  build() {
    Stack() {
      FlutterPage({ viewId: this.viewId })
        .width('100%')
        .height('100%')
      // Transparent sibling overlay observes raw hardware mouse deltas without
      // blocking FlutterPage's XComponent hit-testing.
      Row()
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.Transparent)
        .onMouse((event: MouseEvent): void => {
          if (event.action === MouseAction.Move) {
            const dx: number = event.rawDeltaX ?? 0;
            const dy: number = event.rawDeltaY ?? 0;
            if (Number.isFinite(dx) && Number.isFinite(dy) && (dx !== 0 || dy !== 0)) {
              if (this.mouseDeltaLogCount < 5 || this.mouseDeltaLogCount % 500 === 0) {
                console.warn(`ReskMouseDelta #${this.mouseDeltaLogCount}: rawDelta=(${dx}, ${dy})`);
              }
              this.mouseDeltaLogCount++;
              this.context.eventHub.emit('EVENT_OHOS_MOUSE_DELTA', dx, dy);
            } else if (this.mouseDeltaLogCount < 3) {
              console.warn(`ReskMouseDelta #${this.mouseDeltaLogCount}: zero/invalid rawDelta=(${event.rawDeltaX}, ${event.rawDeltaY}) win=(${event.windowX}, ${event.windowY})`);
              this.mouseDeltaLogCount++;
            }
          }
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.start_window_background'))
  }

  onBackPress(): boolean {
    this.context.eventHub.emit(EVENT_BACK_PRESS)
    return true
  }
}