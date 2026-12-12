package com.nabdexample

import android.app.Application
import com.arayya.nabd.android.Nabd
import com.facebook.react.PackageList
import com.facebook.react.ReactApplication
import com.facebook.react.ReactHost
import com.facebook.react.ReactNativeApplicationEntryPoint.loadReactNative
import com.facebook.react.defaults.DefaultReactHost.getDefaultReactHost

class MainApplication : Application(), ReactApplication {

  override val reactHost: ReactHost by lazy {
    getDefaultReactHost(
      context = applicationContext,
      packageList =
        PackageList(this).packages,
    )
  }

  override fun onCreate() {
    super.onCreate()
    // your app id from the Nabd dashboard; here, before React Native, so a tap that started the app is kept
    Nabd.start(this, appId = "YOUR-APP-ID")
    loadReactNative(this)
  }
}
