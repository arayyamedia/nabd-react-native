// Nabd for React Native. Start it in native code first (README: AppDelegate + MainApplication), then use `Nabd`.
import NativeNabd from './NativeNabd'
import { createNabd } from './core'

export { NabdError } from './core'
export type { NabdOpened, NabdPermission, NabdSubscription, NabdApi } from './core'

export const Nabd = createNabd(NativeNabd)
export default Nabd
