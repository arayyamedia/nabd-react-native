package com.arayya.nabd.android

import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

/** FCM is only the pipe: every Nabd push arrives as a data message and Nabd draws it. */
class NabdMessagingService : FirebaseMessagingService() {
    override fun onMessageReceived(message: RemoteMessage) {
        val raw = message.data["nabd"] ?: return // not ours
        NabdNotifier.handle(applicationContext, raw)
        if (NabdForeground.isResumed()) Nabd.received(raw) // the app is on screen: Nabd.onReceived
    }

    override fun onNewToken(token: String) {
        Nabd.tokenChanged(applicationContext, token)
    }
}
