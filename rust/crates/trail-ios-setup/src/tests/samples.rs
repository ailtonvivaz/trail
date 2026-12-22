//! Trimmed samples captured from a Mac with Xcode 27.2.

pub const MATCH_LIST: &str = r#"{
  "appletvos27.2" : {
    "chosenRuntimeBuild" : "24K117", "defaultBuild" : "24K117",
    "platform" : "com.apple.platform.appletvos", "sdkVersion" : "27.2"
  },
  "iphoneos27.2" : {
    "chosenRuntimeBuild" : "24B114", "defaultBuild" : "24B113",
    "platform" : "com.apple.platform.iphoneos", "sdkBuild" : "24B113", "sdkVersion" : "27.2"
  }
}"#;

pub const RUNTIME_LIST_READY: &str = r#"{
  "0DF395DE-B181-4821-9511-F3481B41C871" : {
    "build" : "24B114", "identifier" : "0DF395DE-B181-4821-9511-F3481B41C871",
    "kind" : "Patchable Cryptex Disk Image",
    "platformIdentifier" : "com.apple.platform.iphonesimulator",
    "runtimeIdentifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
    "sizeBytes" : 8311163745, "state" : "Ready", "version" : "27.2"
  },
  "E1229531-CE81-4D6A-A9F8-DA619132C923" : {
    "build" : "24B91016s", "platformIdentifier" : "com.apple.platform.iphonesimulator",
    "runtimeIdentifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4",
    "state" : "Ready", "version" : "27.2"
  }
}"#;

pub const SIMCTL_RUNTIMES_INSTALLED: &str = r#"{
  "runtimes" : [
    {
      "isAvailable" : true, "version" : "27.2", "buildversion" : "24B114",
      "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "name" : "iOS 27.2",
      "supportedDeviceTypes" : [
        { "name" : "iPhone 18 Pro", "productFamily" : "iPhone",
          "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro" },
        { "name" : "iPhone 18 Pro Max", "productFamily" : "iPhone",
          "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max" },
        { "name" : "iPhone 17 Pro", "productFamily" : "iPhone",
          "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro" }
      ]
    }
  ]
}"#;

pub const SIMCTL_RUNTIMES_EMPTY: &str = r#"{ "runtimes" : [] }"#;

pub const DEVICES_WITH_ONE: &str = r#"{
  "devices" : {
    "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4" : [],
    "com.apple.CoreSimulator.SimRuntime.iOS-27-2" : [
      {
        "udid" : "FBA8F2F1-FDF6-4A47-8384-62624DF12EE6", "isAvailable" : true,
        "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
        "state" : "Booted", "name" : "iPhone 18 Pro Example"
      }
    ]
  }
}"#;

pub const DEVICES_NONE: &str = r#"{ "devices" : { "com.apple.CoreSimulator.SimRuntime.iOS-27-2" : [] } }"#;

pub const RUNTIME_LIST_OTHER_IOS: &str = r#"{
  "11111111-1111-1111-1111-111111111111" : {
    "build" : "23E246", "identifier" : "11111111-1111-1111-1111-111111111111",
    "kind" : "Patchable Cryptex Disk Image",
    "platformIdentifier" : "com.apple.platform.iphonesimulator",
    "runtimeIdentifier" : "com.apple.CoreSimulator.SimRuntime.iOS-26-4",
    "sizeBytes" : 7800000000, "state" : "Ready", "version" : "26.4"
  }
}"#;

pub const SIMCTL_RUNTIMES_OTHER_IOS: &str = r#"{
  "runtimes" : [
    {
      "isAvailable" : true, "version" : "26.4", "buildversion" : "23E246",
      "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-26-4", "name" : "iOS 26.4",
      "supportedDeviceTypes" : [
        { "name" : "iPhone 17 Pro", "productFamily" : "iPhone",
          "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro" }
      ]
    }
  ]
}"#;

pub const DEVICES_OTHER_IOS: &str = r#"{
  "devices" : {
    "com.apple.CoreSimulator.SimRuntime.iOS-26-4" : [
      {
        "udid" : "11111111-2222-3333-4444-555555555555", "isAvailable" : true,
        "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
        "state" : "Shutdown", "name" : "iPhone 17 Pro"
      }
    ],
    "com.apple.CoreSimulator.SimRuntime.iOS-27-2" : []
  }
}"#;

pub const DEVICES_UNAVAILABLE_AND_NON_IOS: &str = r#"{
  "devices" : {
    "com.apple.CoreSimulator.SimRuntime.iOS-26-4" : [
      {
        "udid" : "11111111-2222-3333-4444-555555555555", "isAvailable" : false,
        "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
        "state" : "Shutdown", "name" : "Unavailable iPhone"
      }
    ],
    "com.apple.CoreSimulator.SimRuntime.tvOS-27-2" : [
      {
        "udid" : "22222222-2222-3333-4444-555555555555", "isAvailable" : true,
        "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K",
        "state" : "Shutdown", "name" : "Apple TV 4K"
      }
    ]
  }
}"#;

pub const DEVICE_TYPES: &str = r#"{
  "devicetypes" : [
    { "productFamily" : "iPhone", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
      "minRuntimeVersion" : 1769472, "maxRuntimeVersion" : 4294967295, "name" : "iPhone 18 Pro" },
    { "productFamily" : "iPhone", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max",
      "minRuntimeVersion" : 1769472, "maxRuntimeVersion" : 4294967295, "name" : "iPhone 18 Pro Max" },
    { "productFamily" : "iPhone", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
      "minRuntimeVersion" : 1703936, "maxRuntimeVersion" : 4294967295, "name" : "iPhone 17 Pro" },
    { "productFamily" : "iPad", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPad-Pro",
      "minRuntimeVersion" : 1769472, "maxRuntimeVersion" : 4294967295, "name" : "iPad Pro" }
  ]
}"#;

pub const INDEX_PLIST: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>refreshInterval</key><integer>86400</integer>
  <key>downloadables</key><array>
    <dict>
      <key>platform</key><string>com.apple.platform.iphoneos</string>
      <key>simulatorVersion</key><dict>
        <key>buildUpdate</key><string>24B114</string><key>version</key><string>27.2</string></dict>
      <key>fileSize</key><integer>8321588736</integer>
      <key>architectures</key><array><string>arm64</string></array>
    </dict>
    <dict>
      <key>platform</key><string>com.apple.platform.appletvos</string>
      <key>simulatorVersion</key><dict>
        <key>buildUpdate</key><string>24K117</string><key>version</key><string>27.2</string></dict>
      <key>fileSize</key><integer>5000000000</integer>
    </dict>
  </array>
</dict></plist>"#;

pub const COMBINED_RUNTIMES: &str = r#"{
  "runtimes" : [
    {
      "isAvailable" : true, "version" : "27.2", "buildversion" : "24B114",
      "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "name" : "iOS 27.2",
      "supportedDeviceTypes" : [
        { "name" : "iPhone 18 Pro", "productFamily" : "iPhone",
          "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro" }
      ]
    },
    {
      "isAvailable" : true, "version" : "26.4", "buildversion" : "23E246",
      "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-26-4", "name" : "iOS 26.4",
      "supportedDeviceTypes" : [
        { "name" : "iPhone 17 Pro", "productFamily" : "iPhone",
          "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro" }
      ]
    }
  ]
}"#;

pub const RUNTIME_LIST_EMPTY: &str = "{}";
