// The native module's shape (React Native codegen reads this file). Apps use `Nabd` from the package, not this.
import type { CodegenTypes, TurboModule } from 'react-native'
import { TurboModuleRegistry } from 'react-native'

export interface Spec extends TurboModule {
  promptForPermission(): Promise<string>
  permission(): Promise<string>
  login(externalId: string, identityToken: string): Promise<void>
  logout(): Promise<void>
  linkedExternalId(): Promise<string | null>
  setTags(tags: CodegenTypes.UnsafeObject): Promise<void>
  setLanguage(lang: string): Promise<void>
  setPushEnabled(on: boolean): Promise<void>
  tagsSynced(): Promise<boolean>
  reachable(externalId: string | null): Promise<boolean>
  deviceId(): Promise<string | null>
  clearBadge(): void
  stopLiveActivities(): Promise<boolean>
  clearLiveActivities(): Promise<boolean>
  resumeLiveActivities(): Promise<void>
  /** JS is ready for taps: the native side hands over the taps it kept (one that launched the app included). */
  listenOpened(): void
  /** No JS handler for taps any more: the native side keeps them again until the next listenOpened. */
  stopListeningOpened(): void
  readonly onOpened: CodegenTypes.EventEmitter<CodegenTypes.UnsafeObject>
  readonly onReceived: CodegenTypes.EventEmitter<CodegenTypes.UnsafeObject>
  readonly onLoginNeeded: CodegenTypes.EventEmitter<CodegenTypes.UnsafeObject>
}

export default TurboModuleRegistry.getEnforcing<Spec>('NabdReactNative')
