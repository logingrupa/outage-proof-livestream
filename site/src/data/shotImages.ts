import type { DashboardShot } from '@/copy/types'
import catchingUp1680 from '@/assets/dashboard-catching-up-1680w.png'
import catchingUp840 from '@/assets/dashboard-catching-up-840w.png'
import streaming1680 from '@/assets/dashboard-streaming-1680w.png'
import streaming840 from '@/assets/dashboard-streaming-840w.png'
import internetDown1680 from '@/assets/dashboard-internet-down-1680w.png'
import internetDown840 from '@/assets/dashboard-internet-down-840w.png'
import finished1680 from '@/assets/dashboard-finished-1680w.png'
import finished840 from '@/assets/dashboard-finished-840w.png'

export interface ShotImage {
  small: string
  large: string
  width: number
  height: number
}

// Intrinsic size of each 840 px picture, so nothing shifts while the images load. The page is
// cropped below the last part each picture is about.
export const shotImages: Record<DashboardShot['id'], ShotImage> = {
  catchingUp: { small: catchingUp840, large: catchingUp1680, width: 840, height: 987 },
  streaming: { small: streaming840, large: streaming1680, width: 840, height: 663 },
  internetDown: { small: internetDown840, large: internetDown1680, width: 840, height: 1071 },
  finished: { small: finished840, large: finished1680, width: 840, height: 408 },
}
