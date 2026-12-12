require 'json'

package = JSON.parse(File.read(File.join(__dir__, 'package.json')))

# The app's pod (autolinked): the nabd-ios SDK (ios/Nabd, unchanged) + the React Native module.
Pod::Spec.new do |s|
  s.name         = 'NabdReactNative'
  s.version      = package['version']
  s.summary      = package['description']
  s.homepage     = package['homepage']
  s.license      = package['license']
  s.authors      = package['author']
  s.platforms    = { :ios => '15.1' }
  s.source       = { :git => 'https://github.com/arayyamedia/nabd-react-native.git', :tag => "v#{s.version}" }
  s.source_files = 'ios/*.{h,mm,swift}', 'ios/Nabd/*.swift'
  s.resource_bundles = { 'NabdPrivacy' => ['ios/Nabd/Resources/PrivacyInfo.xcprivacy'] }
  s.swift_version = '5.9'
  s.frameworks   = 'UserNotifications', 'Security'
  s.weak_frameworks = 'ActivityKit'

  install_modules_dependencies(s)
end
