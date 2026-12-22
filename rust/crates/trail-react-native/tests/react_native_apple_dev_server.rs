use plist::{Dictionary, Value};
use trail_react_native::ReactNativeAppleDevServer;

fn dictionary<const N: usize>(entries: [(&str, Value); N]) -> Value {
    Value::Dictionary(entries.into_iter().map(|(key, value)| (key.to_owned(), value)).collect::<Dictionary>())
}

fn binary(value: Value) -> Vec<u8> {
    let mut data = Vec::new();
    value.to_writer_binary(&mut data).unwrap();
    data
}

fn server(url: &str, timestamp: i64) -> Value {
    dictionary([
        ("isEASUpdate", false.into()),
        ("name", "Example App".into()),
        ("timestamp", timestamp.into()),
        ("url", url.into()),
    ])
}

/// Expo's dev launcher: the dev server opened last, as the iPhone stored it live.
#[test]
fn expo_recently_opened() {
    let data = binary(dictionary([
        ("EXDevLauncherTryToLaunchLastBundle", false.into()),
        (
            "expo.devlauncher.recentlyopenedapps",
            dictionary([
                ("http://192.0.2.104:8081", server("http://192.0.2.104:8081", 1_795_892_457_544)),
                ("http://192.0.2.104:8090", server("http://192.0.2.104:8090", 1_795_000_000_000)),
            ]),
        ),
    ]));
    assert_eq!(ReactNativeAppleDevServer::port(&data), Some(8081));
}

#[test]
fn js_location_wins_and_a_host_alone_is_the_default_port() {
    let data = binary(dictionary([
        ("RCT_jsLocation", "192.0.2.4:8082".into()),
        (
            "expo.devlauncher.recentlyopenedapps",
            dictionary([("http://x:8081", server("http://x:8081", 1))]),
        ),
    ]));
    assert_eq!(ReactNativeAppleDevServer::port(&data), Some(8082));
    let host_alone = binary(dictionary([("RCT_jsLocation", "192.0.2.4".into())]));
    assert_eq!(ReactNativeAppleDevServer::port(&host_alone), Some(8081));
}

#[test]
fn preferences_that_name_no_dev_server_give_none() {
    let menu = binary(dictionary([("RCTDevMenu", dictionary([("shakeToShow", true.into())]))]));
    assert_eq!(ReactNativeAppleDevServer::port(&menu), None);
    let blank = binary(dictionary([("RCT_jsLocation", " ".into())]));
    assert_eq!(ReactNativeAppleDevServer::port(&blank), None);
    assert_eq!(ReactNativeAppleDevServer::port(b"not a plist"), None);
}
