
import common from '@ohos.app.ability.common';
import { FlutterPage } from '@ohos/flutter_ohos'

let storage = LocalStorage.getShared()
const EVENT_BACK_PRESS = 'EVENT_BACK_PRESS'

@Entry(storage)
@Component
struct Index {
  private context = getContext(this) as common.UIAbilityContext
  @LocalStorageLink('viewId') viewId: string = "";

  build() {
    Column() {
      FlutterPage({ viewId: this.viewId })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.start_window_background'))
    .onMouse((event: MouseEvent): void => {
      if (event.action === MouseAction.Move) {
        const dx: number = event.rawDeltaX ?? 0;
        const dy: number = event.rawDeltaY ?? 0;
        if (dx !== 0 || dy !== 0) {
          this.context.eventHub.emit('EVENT_OHOS_MOUSE_DELTA', dx, dy);
        }
      }
    })
  }

  onBackPress(): boolean {
    this.context.eventHub.emit(EVENT_BACK_PRESS)
    return true
  }
}