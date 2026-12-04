Pod::Spec.new do |s|
  s.name             = 'iforevents'
  s.version          = '0.2.0'
  s.summary          = 'IForevents for Flutter: native crash reporting for iOS.'
  s.description      = <<-DESC
Records iOS crashes (signals and uncaught NSExceptions) with the loaded
images, so the Dart side of IForevents can send them on the next launch.
                       DESC
  s.homepage         = 'https://github.com/innovafour/flutter_iforevents'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Innovafour SAS' => 'https://iforevents.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'iforevents/Sources/iforevents/**/*.swift'
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
  s.resource_bundles = { 'iforevents_privacy' => ['iforevents/Sources/iforevents/PrivacyInfo.xcprivacy'] }
end
