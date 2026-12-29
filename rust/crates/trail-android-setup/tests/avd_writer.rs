use crate::support;

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use reqwest::Url;
use support::{names_in, read, temp_directory};
use trail_android_setup::*;

fn spec(skin: Option<PathBuf>) -> AndroidAVDSpec {
    AndroidAVDSpec {
        name: "Trail_Pixel_9".to_owned(),
        display_name: "Pixel 9".to_owned(),
        image_version: ImageVersion::base(36),
        tag: "google_apis".to_owned(),
        abi: "arm64-v8a".to_owned(),
        profile_id: "pixel_9".to_owned(),
        screen_width: 1080,
        screen_height: 2424,
        density: 420,
        ram_mb: 4096,
        data_partition: "6G".to_owned(),
        skin_path: skin,
    }
}

fn config(home: &Path, name: &str) -> String {
    read(&home.join(format!("{name}.avd/config.ini")))
}

#[test]
fn writes_the_exact_files_with_a_skin() {
    let home = temp_directory();
    let writer = AndroidAVDWriter::new(home.path());
    let name = writer.write(&spec(Some(PathBuf::from("/sdk/skins/pixel_9/")))).unwrap();
    assert_eq!(name, "Trail_Pixel_9");
    // The host's own separators, as the emulator reads them there.
    let skin: PathBuf = Path::new("/sdk/skins/pixel_9").components().collect();
    let folder = home.path().join("Trail_Pixel_9.avd");
    assert_eq!(
        read(&home.path().join("Trail_Pixel_9.ini")),
        format!(
            "avd.ini.encoding=UTF-8\npath={}\npath.rel=avd/Trail_Pixel_9.avd\ntarget=android-36\n",
            folder.display()
        )
    );
    assert_eq!(
        config(home.path(), "Trail_Pixel_9"),
        "AvdId=Trail_Pixel_9
avd.ini.displayname=Pixel 9
avd.ini.encoding=UTF-8
PlayStore.enabled=false
abi.type=arm64-v8a
hw.cpu.arch=arm64
hw.cpu.ncore=4
hw.ramSize=4096
disk.dataPartition.size=6G
image.sysdir.1=system-images/android-36/google_apis/arm64-v8a/
tag.id=google_apis
tag.display=Google APIs
target=android-36
hw.lcd.width=1080
hw.lcd.height=2424
hw.lcd.density=420
hw.keyboard=yes
hw.gpu.enabled=yes
hw.gpu.mode=auto
hw.audioInput=no
hw.audioOutput=yes
fastboot.forceColdBoot=no
hw.device.name=pixel_9
hw.device.manufacturer=Google
skin.name=pixel_9
skin.path=/sdk/skins/pixel_9
showDeviceFrame=yes
"
        .replace("/sdk/skins/pixel_9", &skin.display().to_string())
    );
    assert!(!names_in(home.path()).iter().any(|name| name.starts_with('.')));
}

#[test]
fn without_a_skin_the_frame_is_hidden() {
    let home = temp_directory();
    AndroidAVDWriter::new(home.path()).write(&spec(None)).unwrap();
    let config = config(home.path(), "Trail_Pixel_9");
    assert!(config.ends_with("hw.device.manufacturer=Google\nshowDeviceFrame=no\n"));
    assert!(!config.contains("skin."));
}

#[test]
fn fold_hardware_follows_the_profile_even_without_a_skin() {
    let home = temp_directory();
    let writer = AndroidAVDWriter::new(home.path());
    let model = AndroidDeviceModels::model("pixel_9_pro_fold").unwrap();
    let fold = AndroidAVDSpec {
        name: "Test_Device".to_owned(),
        display_name: "Test Device".to_owned(),
        profile_id: model.id.to_owned(),
        screen_width: model.screen_width,
        screen_height: model.screen_height,
        density: model.density,
        abi: "x86_64".to_owned(),
        ..spec(None)
    };
    let name = writer.write(&fold).unwrap();
    let config = config(home.path(), &name);
    for setting in [
        "hw.lcd.width=2076",
        "hw.lcd.height=2152",
        "hw.displayRegion.0.1.width=1080",
        "hw.displayRegion.0.1.height=2424",
        "hw.displayRegion.0.1.xOffset=0",
        "hw.displayRegion.0.1.yOffset=0",
        "hw.sensor.hinge=yes",
        "hw.sensor.hinge.count=1",
        "hw.sensor.hinge.type=1",
        "hw.sensor.hinge.sub_type=1",
        "hw.sensor.hinge.areas=1038-0-0-2152",
        "hw.sensor.hinge.ranges=0-180",
        "hw.sensor.hinge.defaults=180",
        "hw.sensor.posture_list=1, 2, 3",
        "hw.sensor.hinge_angles_posture_definitions=0-30, 30-150, 150-180",
        "hw.sensor.hinge.fold_to_displayRegion.0.1_at_posture=1",
    ] {
        assert!(config.lines().any(|line| line == setting), "missing {setting}");
    }
}

#[test]
fn fold_in_a_phone_name_does_not_enable_a_hinge() {
    let home = temp_directory();
    let phone = AndroidAVDSpec { display_name: "Pixel 9 Pro Fold".to_owned(), ..spec(None) };
    let name = AndroidAVDWriter::new(home.path()).write(&phone).unwrap();
    let config = config(home.path(), &name);
    assert!(!config.contains("hw.sensor.hinge"));
    assert!(!config.contains("hw.displayRegion"));
}

#[test]
fn a_collision_appends_a_suffix() {
    let home = temp_directory();
    let writer = AndroidAVDWriter::new(home.path());
    for expected in ["Trail_Pixel_9", "Trail_Pixel_9_2", "Trail_Pixel_9_3"] {
        assert_eq!(writer.write(&spec(None)).unwrap(), expected);
    }
    assert!(config(home.path(), "Trail_Pixel_9_2").contains("AvdId=Trail_Pixel_9_2\n"));
    assert!(home.path().join("Trail_Pixel_9_3.ini").exists());
}

#[test]
fn a_display_name_cannot_add_a_key() {
    let home = temp_directory();
    let spec = AndroidAVDSpec { display_name: "Ada\r\nhw.ramSize=1\u{200B}".to_owned(), ..spec(None) };
    AndroidAVDWriter::new(home.path()).write(&spec).unwrap();
    assert!(config(home.path(), "Trail_Pixel_9").contains("avd.ini.displayname=Adahw.ramSize=1\n"));
}

#[test]
fn avd_identifiers_keep_only_safe_characters() {
    assert_eq!(AndroidDeviceModels::avd_identifier("Ada's phone!"), "Ada_s_phone");
    assert_eq!(AndroidDeviceModels::avd_identifier("***"), "Trail_Device");
}

/// Answers a skin archive, or fails like an offline host.
struct Skin(Option<Vec<u8>>);

#[async_trait]
impl SkinSource for Skin {
    async fn fetch(&self, _: Url) -> Result<Vec<u8>, AndroidPackageDownloadError> {
        self.0.clone().ok_or_else(|| AndroidPackageDownloadError::Network { detail: "offline".to_owned() })
    }
}

fn tarball(name: &str) -> Vec<u8> {
    let mut builder = tar::Builder::new(flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast()));
    let mut header = tar::Header::new_gnu();
    header.set_size(6);
    header.set_mode(0o644);
    header.set_cksum();
    builder.append_data(&mut header, name, b"layout".as_slice()).unwrap();
    let mut encoder = builder.into_inner().unwrap();
    encoder.flush().unwrap();
    encoder.finish().unwrap()
}

async fn fetch(sdk: &Path, data: Option<Vec<u8>>) -> Option<PathBuf> {
    AndroidSkinFetcher::new(Arc::new(Skin(data))).fetch_skin("pixel_9", sdk).await
}

#[tokio::test]
async fn a_skin_that_cannot_be_obtained_is_none() {
    for data in [None, Some(vec![1, 2]), Some(tarball("mask"))] {
        let sdk = temp_directory();
        assert_eq!(fetch(sdk.path(), data).await, None);
        assert!(!sdk.path().join("skins/pixel_9").exists());
        assert!(names_in(&sdk.path().join(".temp")).is_empty());
    }
}

#[tokio::test]
async fn a_fetched_skin_is_installed_and_not_fetched_again() {
    let sdk = temp_directory();
    let skin = fetch(sdk.path(), Some(tarball("layout"))).await;
    assert_eq!(skin, Some(sdk.path().join("skins/pixel_9")));
    assert!(sdk.path().join("skins/pixel_9/layout").exists());
    assert_eq!(fetch(sdk.path(), None).await, skin);
}
