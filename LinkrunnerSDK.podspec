require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))

Pod::Spec.new do |s|
  s.name           = 'LinkrunnerSDK'
  s.version        = package['version']
  s.summary        = package['description']
  s.description    = package['description']
  s.license        = package['license']
  s.author         = package['author']
  s.homepage       = package['homepage']
  s.authors        = { "Linkrunner" => "support@linkrunner.io" }
  s.platforms      = { :ios => "15.0" }
  s.swift_version  = '5.9'
  s.source         = { :git => package['repository']['url'].gsub('git+', ''), :tag => "#{s.version}" }

  # The iOS SDK is vendored in ios/LinkrunnerKit (see VERSION there) and compiled into this pod.
  s.source_files     = "ios/*.{h,c,m,swift}", "ios/LinkrunnerKit/*.swift"
  s.resource_bundles = { 'LinkrunnerSDK_LinkrunnerKitPrivacy' => ['ios/LinkrunnerKit/PrivacyInfo.xcprivacy'] }
  s.frameworks       = 'Foundation', 'UIKit', 'Network'
  s.libraries        = 'sqlite3'
  s.requires_arc     = true
  s.pod_target_xcconfig = { 'SWIFT_OPTIMIZATION_LEVEL' => '-Osize' }

  s.dependency "React"
end
