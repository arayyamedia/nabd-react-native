# Changelog

## 1.0.1

- The default API address is now `https://push.trynabd.com` (the same Nabd service; apps that pass their own address are not affected).

## 1.0.0

- First release: React Native 0.80+ (New Architecture TurboModule) over the Nabd iOS and Android SDKs, carried inside
  the package. Registration, identity-verified login, tags (kept and re-sent until accepted), language, the person's
  own switch, taps and buttons (a tap that launched the app is kept until JS listens), arrivals on screen, login
  requests, iPhone Live Activities, and the Notification Service Extension pod for pictures, buttons, badge and
  «delivered».
- Errors come back as `NabdError` with Nabd's code and HTTP status.
