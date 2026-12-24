Pod::Spec.new do |s|
  s.name = 'BilimOmrNative'
  s.version = '2.0.0'
  s.summary = 'BilimOMR shared OpenCV scanner for iOS.'
  s.homepage = 'https://nistest.bilim.trade'
  s.license = { :type => 'Proprietary' }
  s.author = 'BilimOMR'
  s.source = { :git => 'https://github.com/Ayan-Shekerbay/my_app.git' }
  s.platform = :ios, '15.0'
  s.source_files = 'omr.{hpp,cpp}', 'ios/*.{h,mm}'
  s.public_header_files = 'ios/BilimOmrPlugin.h'
  s.vendored_libraries = 'ios/vendor/libopencv2.a'
  s.static_framework = true
  s.frameworks = 'Accelerate', 'CoreGraphics', 'ImageIO', 'Vision'
  s.libraries = 'c++'
  s.dependency 'Flutter'
  s.pod_target_xcconfig = {
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++17',
    'HEADER_SEARCH_PATHS' => '"$(PODS_TARGET_SRCROOT)/ios/vendor/include"',
  }
end
