use crate::support::{FakeAppium, Fixture, KEY, Reply, new_device};
use serde_json::{Value, json};
use trail_appium::{AppiumCredentialsCheck, AppiumRegistry, NewAppiumServer, Secret};
use trail_base::{DevicePlatform, TrailError, TrailErrorCode};

fn server(url: &str) -> NewAppiumServer {
    NewAppiumServer {
        name: "farm".to_owned(),
        url: url.to_owned(),
        username: Some("ada".to_owned()),
        access_key: Some(Secret::new(KEY)),
        allow_plain_http: false,
    }
}

fn refused(error: TrailError) -> (TrailErrorCode, String) {
    let field = error.details.iter().find(|detail| detail.key == "field").map(|detail| detail.value.clone());
    (error.code, field.unwrap_or_default())
}

#[test]
fn an_address_that_carries_or_exposes_the_key_is_refused() {
    let directory = tempfile::tempdir().unwrap();
    let registry = AppiumRegistry::new(directory.path());
    for url in [
        "https://ada:secret@appium.example.com",
        "http://appium.example.com",
        "https://appium.example.com/wd/hub?key=1",
        "ftp://appium.example.com",
    ] {
        let error = registry.add_server(server(url)).unwrap_err();
        assert!(!error.message.contains("secret"), "{url}");
        assert_eq!(refused(error), (TrailErrorCode::InvalidArgument, "url".to_owned()), "{url}");
    }
    registry.add_server(server("http://192.0.2.1:4723")).unwrap_err();
    registry.add_server(server("http://192.168.1.10:4723")).unwrap();
}

#[tokio::test]
async fn an_option_given_twice_or_a_key_in_the_options_is_refused_naming_it() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    let add = |options: Value| {
        let mut device = new_device("Grace", DevicePlatform::Ios);
        device.capabilities = options.as_object().unwrap().clone();
        fixture.registry.add_device(device).unwrap_err()
    };
    let repeated = add(json!({ "appium:platformVersion": "16", "vendor:options": { "deviceName": "Other" } }));
    assert!(repeated.message.contains("appium:platformVersion"), "{}", repeated.message);
    assert!(repeated.message.contains("deviceName"), "{}", repeated.message);
    let key = add(json!({ "vendor:options": { "accessKey": KEY } }));
    assert_eq!(refused(key.clone()), (TrailErrorCode::InvalidArgument, "capabilities".to_owned()));
    assert!(!key.message.contains(KEY));
    let deep = add(json!({ "vendor:options": { "tunnel": [{ "access_key": KEY }] } }));
    assert_eq!(refused(deep), (TrailErrorCode::InvalidArgument, "capabilities".to_owned()));
}

#[tokio::test]
async fn checking_a_server_reads_its_status_and_opens_no_session() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    let open = fixture.registry.check_server("local").await.unwrap();
    assert_eq!(open.credentials, AppiumCredentialsCheck::ProvedOnlyByASession);
    fake.answer("GET", "/status", |request| {
        request.authorization.is_none().then(|| Reply::Error(401, "unauthorized", "who?".into()))
    });
    let guarded = fixture.registry.check_server("local").await.unwrap();
    assert_eq!(guarded.credentials, AppiumCredentialsCheck::Accepted);
    assert_eq!(fake.count("POST", "/session"), 0);
}

#[tokio::test]
async fn the_key_is_in_no_error_even_when_the_server_echoes_it() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    fake.answer("GET", "/status", |request| {
        let sent = request.authorization.clone().unwrap_or_default();
        Some(Reply::Error(500, "unknown error", format!("bad {KEY} {sent}")))
    });
    let error = fixture.registry.check_server("local").await.unwrap_err();
    let shown = format!("{error:?} {:?}", fixture.registry.servers().unwrap());
    assert!(!shown.contains(KEY), "{shown}");
    assert!(!shown.contains("YWRhOm5vdC1hLXJlYWwta2V5"), "{shown}");
}
