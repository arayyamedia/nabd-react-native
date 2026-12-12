// Everything the app calls, over any object shaped like the native module (tests pass a fake one).

/** The person's answer to the notification prompt. `provisional` is iPhone only. */
export type NabdPermission = 'granted' | 'provisional' | 'denied' | 'not_asked'

/** A notification the person pressed (or one of its buttons), or one that arrived while the app was on screen. */
export interface NabdOpened {
  /** The Nabd message id (matches the dashboard and the server API). */
  messageId: string
  /** The link to open: the button's own link when a button was pressed, else the message link. Check it first. */
  url: string | null
  /** «Data for the app» from the message. */
  data: Record<string, unknown> | null
  /** The id of the pressed button, or null when the notification itself was pressed (always null for onReceived). */
  actionId: string | null
}

export interface NabdSubscription {
  remove(): void
}

/** A call Nabd refused, with Nabd's error code (https://trynabd.com/docs/api-reference). */
export class NabdError extends Error {
  /** e.g. `identity_expired`, `invalid_argument`, `not_registered`, `not_sent`, `not_started`. */
  readonly code: string
  /** The HTTP status from Nabd, 0 when Nabd was not reached. */
  readonly status: number
  constructor(code: string, message: string, status = 0) {
    super(message)
    this.name = 'NabdError'
    this.code = code
    this.status = status
  }
}

type Payload = { [key: string]: unknown }
// codegen's UnsafeObject is `Object`: any object
// eslint-disable-next-line @typescript-eslint/no-wrapper-object-types
type Emitter = (handler: (p: Object) => void) => { remove(): void }

/** The native module, as React Native exposes it. */
export interface NabdNative {
  promptForPermission(): Promise<string>
  permission(): Promise<string>
  login(externalId: string, identityToken: string): Promise<void>
  logout(): Promise<void>
  linkedExternalId(): Promise<string | null>
  setTags(tags: Payload): Promise<void>
  setLanguage(lang: string): Promise<void>
  setPushEnabled(on: boolean): Promise<void>
  tagsSynced(): Promise<boolean>
  reachable(externalId: string | null): Promise<boolean>
  deviceId(): Promise<string | null>
  clearBadge(): void
  stopLiveActivities(): Promise<boolean>
  clearLiveActivities(): Promise<boolean>
  resumeLiveActivities(): Promise<void>
  listenOpened(): void
  stopListeningOpened(): void
  readonly onOpened: Emitter
  readonly onReceived: Emitter
  readonly onLoginNeeded: Emitter
}

const PERMISSIONS: readonly string[] = ['granted', 'provisional', 'denied', 'not_asked']

function permissionOf(s: unknown): NabdPermission {
  return typeof s === 'string' && PERMISSIONS.includes(s) ? (s as NabdPermission) : 'denied'
}

function str(v: unknown): string | null {
  return typeof v === 'string' ? v : null
}

function openedOf(o: Object | null | undefined): NabdOpened {
  const p = o as Payload | null | undefined
  const d = p?.data
  return {
    messageId: str(p?.messageId) ?? '',
    url: str(p?.url),
    data: d && typeof d === 'object' && !Array.isArray(d) ? (d as Record<string, unknown>) : null,
    actionId: str(p?.actionId),
  }
}

/** A rejection from the native side → NabdError (React Native puts our code on `code`, the status in `userInfo`). */
function errorOf(e: unknown): NabdError {
  if (e instanceof NabdError) return e
  const o = (e ?? {}) as { code?: unknown; message?: unknown; userInfo?: { status?: unknown } | null }
  const status = typeof o.userInfo?.status === 'number' ? o.userInfo.status : 0
  const code = typeof o.code === 'string' && o.code ? o.code : 'unknown'
  return new NabdError(code, typeof o.message === 'string' ? o.message : String(e), status)
}

async function call<T>(f: () => Promise<T>): Promise<T> {
  try {
    return await f()
  } catch (e) {
    throw errorOf(e)
  }
}

export function createNabd(native: NabdNative) {
  // taps go to JS only while it has a handler; with none, the native side keeps them (none is lost)
  let openedHandlers = 0
  return {
    /** Shows the system prompt when it can still be shown (Android 13+ and iPhone). Returns the answer. */
    promptForPermission: async (): Promise<NabdPermission> =>
      permissionOf(await call(() => native.promptForPermission())),

    /** The current answer, without asking. */
    permission: async (): Promise<NabdPermission> => permissionOf(await call(() => native.permission())),

    /**
     * Links this phone to your user. `identityToken` is signed by your server (see README). Throws a NabdError:
     * `identity_*` when Nabd refuses the token, `not_registered` before the phone has a push token, `not_sent` when
     * Nabd could not be reached (it is retried while the token is valid).
     */
    login: (externalId: string, identityToken: string): Promise<void> => {
      if (typeof externalId !== 'string' || !externalId || typeof identityToken !== 'string' || !identityToken) {
        return Promise.reject(new NabdError('invalid_argument', 'externalId and identityToken are required.'))
      }
      return call(() => native.login(externalId, identityToken))
    },

    /** On sign-out: the phone is linked to nobody, and its tags are cleared. */
    logout: (): Promise<void> => call(() => native.logout()),

    /** The user this phone is linked to, or null. */
    linkedExternalId: (): Promise<string | null> => call(() => native.linkedExternalId()),

    /** Sets tags for segments; null removes a tag. Kept and sent again until Nabd has them. */
    setTags: (tags: Record<string, string | number | boolean | null>): Promise<void> => {
      if (!tags || typeof tags !== 'object' || Array.isArray(tags)) {
        return Promise.reject(new NabdError('invalid_argument', 'tags must be an object.'))
      }
      const out: Payload = {}
      for (const [k, v] of Object.entries(tags)) {
        if (v === null || v === undefined) out[k] = null
        else if (typeof v === 'string' || typeof v === 'number' || typeof v === 'boolean') out[k] = String(v)
        else return Promise.reject(new NabdError('invalid_argument', `tag ${k}: a string, a number, true/false or null.`))
      }
      return call(() => native.setTags(out))
    },

    /** "ar" or "en". Default: the phone's language. */
    setLanguage: (lang: string): Promise<void> => call(() => native.setLanguage(lang)),

    /** The person's own switch in your app's settings. */
    setPushEnabled: (on: boolean): Promise<void> => call(() => native.setPushEnabled(on === true)),

    /** True when every tag change was accepted by Nabd. */
    tagsSynced: (): Promise<boolean> => call(() => native.tagsSynced()),

    /** True when Nabd can reach this phone now, linked to that user (null: any phone, for «everyone» messages). */
    reachable: (externalId: string | null): Promise<boolean> => call(() => native.reachable(externalId ?? null)),

    /** This phone's Nabd id, for support and «Add as test device». Null before the first registration. */
    deviceId: (): Promise<string | null> => call(() => native.deviceId()),

    /** Resets Nabd's badge count. */
    clearBadge: (): void => native.clearBadge(),

    /** iPhone: ends Nabd's Live Activities on this phone (false on Android). */
    stopLiveActivities: (): Promise<boolean> => call(() => native.stopLiveActivities()),
    /** iPhone: ends them and forgets their tokens on Nabd (false on Android). */
    clearLiveActivities: (): Promise<boolean> => call(() => native.clearLiveActivities()),
    /** iPhone: reports Live Activity tokens again after stop (nothing on Android). */
    resumeLiveActivities: (): Promise<void> => call(() => native.resumeLiveActivities()),

    /**
     * A notification (or one of its buttons) was pressed. A tap that launched the app, or one that came while no
     * handler was set, is kept and delivered to the next handler. Check `url` like any outside link before you navigate.
     */
    onOpened(handler: (opened: NabdOpened) => void): NabdSubscription {
      const sub = native.onOpened((p) => handler(openedOf(p)))
      if (openedHandlers++ === 0) native.listenOpened()
      let removed = false
      return {
        remove() {
          if (removed) return
          removed = true
          sub.remove()
          if (--openedHandlers === 0) native.stopListeningOpened()
        },
      }
    },

    /** A Nabd push that arrived while the app is on screen (shown or not). */
    onReceived(handler: (received: NabdOpened) => void): NabdSubscription {
      return native.onReceived((p) => handler(openedOf(p)))
    },

    /** Nabd needs a fresh login: get a new identity token from your server and call login again. */
    onLoginNeeded(handler: () => void): NabdSubscription {
      return native.onLoginNeeded(() => handler())
    },
  }
}

export type NabdApi = ReturnType<typeof createNabd>
