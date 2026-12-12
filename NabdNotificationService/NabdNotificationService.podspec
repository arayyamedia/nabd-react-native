require 'json'

package = JSON.parse(File.read(File.join(__dir__, '..', 'package.json')))

# For the app's Notification Service Extension target (pictures, buttons, badge, «delivered»). Not autolinked: the
# README shows the Podfile line (this folder, so the app links only NabdReactNative.podspec). No React Native code in here: an extension stays small.
Pod::Spec.new do |s|
  s.name         = 'NabdNotificationService'
  s.version      = package['version']
  s.summary      = 'Nabd Notification Service Extension: pictures, buttons, badge count and delivered receipts.'
  s.homepage     = package['homepage']
  s.license      = package['license']
  s.authors      = package['author']
  s.platforms    = { :ios => '15.1' }
  s.source       = { :git => 'https://github.com/arayyamedia/nabd-react-native.git', :tag => "v#{s.version}" }
  s.source_files = 'Sources/*.swift'
  s.resource_bundles = { 'NabdNotificationServicePrivacy' => ['Sources/Resources/PrivacyInfo.xcprivacy'] }
  s.swift_version = '5.9'
  s.frameworks   = 'UserNotifications'
end
