use crate::support;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use trail_android_setup::*;

// Trimmed copies of Google's `repository2-3.xml` and `sys-img/google_apis/sys-img2-3.xml` (license
// texts shortened).
const REPOSITORY: &str = r#"<?xml version='1.0' encoding='utf-8'?>
<sdk:sdk-repository xmlns:sdk="http://schemas.android.com/sdk/android/repo/repository2/03" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:generic="http://schemas.android.com/repository/android/generic/02">
  <license id="android-sdk-license" type="text">Terms and Conditions

This is the Android Software Development Kit License Agreement (short).</license>
  <license id="android-sdk-preview-license" type="text">Preview terms (short).</license>
  <channel id="channel-0">stable</channel>
  <channel id="channel-2">dev</channel>
  <remotePackage path="platform-tools">
    <type-details xsi:type="generic:genericDetailsType"/>
    <revision><major>37</major><minor>0</minor><micro>3</micro></revision>
    <display-name>Android SDK Platform-Tools</display-name>
    <uses-license ref="android-sdk-license"/>
    <channelRef ref="channel-0"/>
    <archives>
      <archive>
        <complete><size>9571024</size><checksum type="sha1">e1579b288a7ae4e9bc28dedec6a154d78b3c04ed</checksum><url>platform-tools_r37.0.3-linux.zip</url></complete>
        <host-os>linux</host-os>
      </archive>
      <archive>
        <complete><size>16597626</size><checksum type="sha1">d48920e2650321710b4d15d3acd9e277d59cd55b</checksum><url>platform-tools_r37.0.3-darwin.zip</url></complete>
        <host-os>macosx</host-os>
      </archive>
    </archives>
  </remotePackage>
  <remotePackage path="emulator">
    <type-details xsi:type="generic:genericDetailsType"/>
    <revision><major>37</major><minor>4</minor><micro>2</micro></revision>
    <display-name>Android Emulator</display-name>
    <uses-license ref="android-sdk-preview-license"/>
    <channelRef ref="channel-2"/>
    <archives>
      <archive>
        <complete><size>417157541</size><checksum type="sha1">c147386c2d621e956ea508a9eb289e06ad7aafc4</checksum><url>emulator-darwin_aarch64-16982698.zip</url></complete>
        <host-os>macosx</host-os><host-arch>aarch64</host-arch>
      </archive>
    </archives>
  </remotePackage>
  <remotePackage path="emulator">
    <type-details xsi:type="generic:genericDetailsType"/>
    <revision><major>37</major><minor>3</minor><micro>10</micro></revision>
    <display-name>Android Emulator</display-name>
    <uses-license ref="android-sdk-license"/>
    <channelRef ref="channel-0"/>
    <archives>
      <archive>
        <complete><size>487638528</size><checksum type="sha1">8845fc2dd60325425e3013dd0ed2c50e0beb68c0</checksum><url>emulator-darwin_x64-16970787.zip</url></complete>
        <host-os>macosx</host-os><host-arch>x64</host-arch>
      </archive>
      <archive>
        <complete><size>420629851</size><checksum type="sha1">3ec739595d44092e835f006d806dd380bc8d6dd7</checksum><url>emulator-darwin_aarch64-16970787.zip</url></complete>
        <host-os>macosx</host-os><host-arch>aarch64</host-arch>
      </archive>
    </archives>
  </remotePackage>
</sdk:sdk-repository>"#;

const SYSTEM_IMAGES: &str = r#"<?xml version='1.0' encoding='utf-8'?>
<sys-img:sdk-sys-img xmlns:sys-img="http://schemas.android.com/sdk/android/repo/sys-img2/03" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <license id="android-sdk-license" type="text">Terms and Conditions (short, from the image manifest).</license>
  <license id="android-sdk-arm-dbt-license" type="text">Arm binary translation terms (short).</license>
  <channel id="channel-0">stable</channel>
  <remotePackage path="system-images;android-36;google_apis;arm64-v8a">
    <type-details xsi:type="sys-img:sysImgDetailsType">
      <api-level>36</api-level>
      <tag><id>google_apis</id><display>Google APIs</display></tag>
      <vendor><id>google</id><display>Google Inc.</display></vendor>
      <abi>arm64-v8a</abi>
    </type-details>
    <revision><major>7</major></revision>
    <display-name>Google APIs ARM 64 v8a System Image</display-name>
    <uses-license ref="android-sdk-arm-dbt-license"/>
    <dependencies>
      <dependency path="emulator">
        <min-revision><major>35</major><minor>4</minor><micro>9</micro></min-revision>
      </dependency>
    </dependencies>
    <channelRef ref="channel-0"/>
    <archives>
      <archive>
        <complete><size>1872691175</size><checksum type="sha1">5a99183b6d924da606260e45fd41a3eb8eca6eb7</checksum><url>arm64-v8a-36_r07.zip</url></complete>
      </archive>
    </archives>
  </remotePackage>
  <remotePackage path="system-images;android-33;google_apis;arm64-v8a">
    <type-details xsi:type="sys-img:sysImgDetailsType">
      <api-level>33</api-level>
      <abi>arm64-v8a</abi>
    </type-details>
    <revision><major>17</major></revision>
    <display-name>Google APIs ARM 64 v8a System Image</display-name>
    <uses-license ref="android-sdk-arm-dbt-license"/>
    <dependencies>
      <dependency path="emulator">
        <min-revision><major>30</major><minor>7</minor><micro>3</micro></min-revision>
      </dependency>
    </dependencies>
    <channelRef ref="channel-0"/>
    <archives>
      <archive>
        <complete><size>1761582980</size><checksum type="sha1">47516ccb88230c42965940a929f51053562ee351</checksum><url>arm64-v8a-33_r17.zip</url></complete>
      </archive>
    </archives>
  </remotePackage>
  <remotePackage path="system-images;android-36;google_apis;x86_64">
    <type-details xsi:type="sys-img:sysImgDetailsType">
      <api-level>36</api-level>
      <abi>x86_64</abi>
    </type-details>
    <revision><major>7</major></revision>
    <display-name>Google APIs Intel x86_64 Atom System Image</display-name>
    <uses-license ref="android-sdk-license"/>
    <channelRef ref="channel-0"/>
    <archives>
      <archive>
        <complete><size>1895447397</size><checksum type="sha1">c6bf44bdcd885bb902b4ba752d111a073ad7a817</checksum><url>x86_64-36_r07.zip</url></complete>
        <host-arch>x64</host-arch>
      </archive>
    </archives>
  </remotePackage>
</sys-img:sdk-sys-img>"#;

const HOST: AndroidRepositoryHost = AndroidRepositoryHost::APPLE_SILICON;
const IMAGE_36: &str = "system-images;android-36;google_apis;arm64-v8a";

fn parse(xml: &str) -> Result<AndroidRepositoryManifest, AndroidRepositoryManifestError> {
    AndroidRepositoryManifest::parse(xml.as_bytes(), AndroidRepositoryManifest::REPOSITORY_BASE_URL)
}

fn parse_all() -> AndroidRepositoryManifest {
    let images = AndroidRepositoryManifest::parse(
        SYSTEM_IMAGES.as_bytes(),
        AndroidRepositoryManifest::GOOGLE_APIS_SYSTEM_IMAGES_BASE_URL,
    );
    parse(REPOSITORY).unwrap().merging(images.unwrap())
}

#[test]
fn platform_tools_resolves_to_the_macos_archive() {
    let manifest = parse_all();
    let tools = manifest.latest("platform-tools", HOST).unwrap();
    assert_eq!(tools.revision, AndroidRepositoryRevision::new(37, 0, 3));
    let archive = tools.archive("macosx", "aarch64").unwrap();
    assert_eq!(archive.size_bytes, 16_597_626);
    assert_eq!(archive.sha1, "d48920e2650321710b4d15d3acd9e277d59cd55b");
    assert_eq!(archive.url.as_str(), "https://dl.google.com/android/repository/platform-tools_r37.0.3-darwin.zip");
}

#[test]
fn emulator_takes_the_stable_channel_not_the_newer_dev_one() {
    let manifest = parse_all();
    let emulator = manifest.latest("emulator", HOST).unwrap();
    assert_eq!(emulator.revision, AndroidRepositoryRevision::new(37, 3, 10));
    assert_eq!(emulator.channel, "channel-0");
    assert_eq!(emulator.license_id.as_deref(), Some("android-sdk-license"));
    let archive = emulator.archive("macosx", "aarch64").unwrap();
    assert!(archive.url.path().ends_with("/emulator-darwin_aarch64-16970787.zip"));
    assert_eq!(manifest.packages.iter().filter(|package| package.path == "emulator").count(), 2);
}

#[test]
fn system_image_keeps_its_license_dependency_and_absolute_url() {
    let manifest = parse_all();
    let image = manifest.latest(IMAGE_36, HOST).unwrap();
    assert_eq!(image.revision, AndroidRepositoryRevision::new(7, 0, 0));
    assert_eq!(image.license_id.as_deref(), Some("android-sdk-arm-dbt-license"));
    assert_eq!(
        image.dependencies,
        [AndroidRepositoryDependency {
            path: "emulator".to_owned(),
            min_revision: Some(AndroidRepositoryRevision::new(35, 4, 9)),
        }]
    );
    let archive = image.archive("macosx", "aarch64").unwrap();
    assert_eq!(archive.size_bytes, 1_872_691_175);
    assert_eq!(
        archive.url.as_str(),
        "https://dl.google.com/android/repository/sys-img/google_apis/arm64-v8a-36_r07.zip"
    );
    assert!(manifest.latest("system-images;android-33;google_apis;arm64-v8a", HOST).is_some());
}

#[test]
fn an_archive_for_another_architecture_is_not_chosen_for_apple_silicon() {
    let manifest = parse_all();
    let x86 = "system-images;android-36;google_apis;x86_64";
    assert!(manifest.latest(x86, HOST).is_none());
    assert!(manifest.latest(x86, AndroidRepositoryHost::new("macosx", "x64")).is_some());
    assert!(manifest.latest("does-not-exist", HOST).is_none());
}

#[test]
fn license_texts_are_collected_by_id() {
    let manifest = parse_all();
    assert!(manifest.licenses["android-sdk-license"].starts_with("Terms and Conditions"));
    assert_eq!(manifest.licenses["android-sdk-preview-license"], "Preview terms (short).");
    let image = manifest.latest(IMAGE_36, HOST).unwrap();
    assert_eq!(manifest.license_text(image), Some("Arm binary translation terms (short)."));
}

#[test]
fn license_text_normalizes_line_ends_and_entities() {
    let manifest = parse("<r><license id=\"l\">a\r\n&lt;b&gt; &amp; &#65;</license></r>").unwrap();
    assert_eq!(manifest.licenses["l"], "a\n<b> & A");
}

#[test]
fn a_stable_release_outranks_its_preview() {
    let preview = AndroidRepositoryRevision { preview: Some(4), ..AndroidRepositoryRevision::new(1, 2, 3) };
    assert!(preview < AndroidRepositoryRevision::new(1, 2, 3));
    assert!(AndroidRepositoryRevision::new(1, 9, 0) < AndroidRepositoryRevision::new(2, 0, 0));
    assert_eq!(preview.to_string(), "1.2.3-rc4");
}

#[test]
fn an_external_entity_is_not_resolved() {
    let xml = concat!(
        "<?xml version=\"1.0\"?>\n<!DOCTYPE sdk [<!ENTITY xxe SYSTEM \"file:///etc/hosts\">]>\n",
        "<sdk:sdk-repository xmlns:sdk=\"x\"><license id=\"l\" type=\"text\">&xxe;</license></sdk:sdk-repository>"
    );
    // Refusing the document is also a safe outcome.
    if let Ok(manifest) = parse(xml) {
        assert!(!manifest.licenses.get("l").is_some_and(|text| text.contains("localhost")));
    }
}

#[test]
fn malformed_xml_fails() {
    for xml in ["<sdk:sdk-repository><remotePackage path=\"x\">", "", "<a></b>"] {
        assert!(matches!(parse(xml), Err(AndroidRepositoryManifestError::MalformedXml(_))), "{xml}");
    }
}

struct Network {
    calls: Mutex<Vec<(String, Option<SystemTime>)>>,
    not_modified: AtomicBool,
    failing: AtomicBool,
    time: Mutex<SystemTime>,
}

fn last_modified() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_000)
}

#[async_trait]
impl RepositoryFetch for Network {
    async fn fetch(
        &self,
        url: &str,
        since: Option<SystemTime>,
    ) -> Result<RepositoryResponse, AndroidPackageDownloadError> {
        self.calls.lock().unwrap().push((url.to_owned(), since));
        if self.failing.load(Ordering::SeqCst) {
            return Err(AndroidPackageDownloadError::Network { detail: "offline".to_owned() });
        }
        if self.not_modified.load(Ordering::SeqCst) {
            return Ok(RepositoryResponse { data: None, last_modified: None });
        }
        let name = url.rsplit('/').next().unwrap_or_default();
        Ok(RepositoryResponse {
            data: Some(format!("<xml url=\"{name}\"/>").into_bytes()),
            last_modified: Some(last_modified()),
        })
    }
}

impl Network {
    fn advance(&self, seconds: u64) {
        *self.time.lock().unwrap() += Duration::from_secs(seconds);
    }

    fn count(&self) -> usize {
        self.calls.lock().unwrap().len()
    }
}

fn cache() -> (AndroidRepositoryManifestCache, Arc<Network>, tempfile::TempDir) {
    let directory = support::temp_directory();
    let network = Arc::new(Network {
        calls: Mutex::default(),
        not_modified: AtomicBool::new(false),
        failing: AtomicBool::new(false),
        time: Mutex::new(UNIX_EPOCH + Duration::from_secs(1_000_000)),
    });
    let clock = network.clone();
    let cache = AndroidRepositoryManifestCache::new(
        directory.path().join("cache"),
        network.clone(),
        Arc::new(move || *clock.time.lock().unwrap()),
    );
    (cache, network, directory)
}

const SOURCE: AndroidRepositorySource = AndroidRepositorySource::REPOSITORY;
const HOUR: u64 = 60 * 60;

#[tokio::test]
async fn refreshes_at_most_once_a_day_unless_forced() {
    let (cache, network, _directory) = cache();
    let first = cache.load(SOURCE, false).await.unwrap();
    cache.load(SOURCE, false).await.unwrap();
    assert_eq!(network.count(), 1);

    network.advance(HOUR);
    cache.load(SOURCE, false).await.unwrap();
    assert_eq!(network.count(), 1);

    cache.load(SOURCE, true).await.unwrap();
    assert_eq!(network.count(), 2);
    assert_eq!(network.calls.lock().unwrap()[1].1, Some(last_modified()));

    network.advance(25 * HOUR);
    assert_eq!(cache.load(SOURCE, false).await.unwrap(), first);
    assert_eq!(network.count(), 3);
}

#[tokio::test]
async fn not_modified_keeps_the_cached_bytes_and_restarts_the_day() {
    let (cache, network, _directory) = cache();
    let source = AndroidRepositorySource::GOOGLE_APIS_SYSTEM_IMAGES;
    let first = cache.load(source, false).await.unwrap();
    network.not_modified.store(true, Ordering::SeqCst);
    network.advance(25 * HOUR);
    assert_eq!(cache.load(source, false).await.unwrap(), first);
    assert_eq!(network.count(), 2);

    network.advance(60);
    cache.load(source, false).await.unwrap();
    assert_eq!(network.count(), 2);
}

#[tokio::test]
async fn not_modified_or_offline_without_a_cached_copy_fails() {
    let (cache, network, _directory) = cache();
    network.not_modified.store(true, Ordering::SeqCst);
    assert!(matches!(cache.load(SOURCE, false).await, Err(AndroidRepositoryManifestError::NoCachedManifest(_))));

    network.not_modified.store(false, Ordering::SeqCst);
    network.failing.store(true, Ordering::SeqCst);
    assert!(matches!(cache.load(SOURCE, false).await, Err(AndroidRepositoryManifestError::Fetch(_))));
}

#[tokio::test]
async fn a_failed_refresh_backs_off_then_tries_again_and_force_always_tries() {
    let (cache, network, _directory) = cache();
    let first = cache.load(SOURCE, false).await.unwrap();
    let baseline = network.count();
    network.failing.store(true, Ordering::SeqCst);
    network.advance(48 * HOUR);
    assert_eq!(cache.load(SOURCE, false).await.unwrap(), first);
    assert_eq!(network.count(), baseline + 1);

    // Within the retry interval the stale copy answers without touching the network.
    let interval = AndroidRepositoryManifestCache::FAILED_REFRESH_RETRY_INTERVAL.as_secs();
    network.advance(interval - 1);
    assert_eq!(cache.load(SOURCE, false).await.unwrap(), first);
    assert_eq!(network.count(), baseline + 1);

    cache.load(SOURCE, true).await.unwrap();
    assert_eq!(network.count(), baseline + 2);

    network.advance(interval + 1);
    assert_eq!(cache.load(SOURCE, false).await.unwrap(), first);
    assert_eq!(network.count(), baseline + 3);
}
