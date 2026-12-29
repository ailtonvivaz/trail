//! Simulate the local handoff to the Firebase receiver of a developer's debug build.
//! Android enforces the app identity. A refused handoff is final.

use std::borrow::Cow;
use std::collections::BTreeMap;

use serde::Deserialize;
use trail_application::{NotificationOperation, PushContent, PushFields, PushMessage};
use uuid::Uuid;

use super::{
    AndroidApplicationParser, AndroidApplicationProvider, AndroidDeviceUser, AndroidPackageDetails, AndroidShellWord,
    COMMAND_OUTPUT_LIMIT_BYTES, COMMAND_TIMEOUT, INVENTORY_OUTPUT_LIMIT_BYTES, LOG, LogValue, TimeZone, TrailError,
    TrailErrorCode, TrailResult, is_private_runner_application, literals, shell,
};

const RECEIVER: &str = "com.google.firebase.iid.FirebaseInstanceIdReceiver";
const RECEIVE: &str = "com.google.android.c2dm.intent.RECEIVE";

impl AndroidApplicationProvider {
    pub async fn perform_notification(&self, operation: &NotificationOperation) -> TrailResult<Option<bool>> {
        match operation {
            NotificationOperation::SendPush(message) => self.send_push(message).await,
            NotificationOperation::OpenNotifications => {
                self.successful(shell(literals(["cmd", "statusbar", "expand-notifications"])), "openNotifications")
                    .await?;
                Ok(None)
            }
        }
    }

    /// An app details request can explain a known blocker without sending a message.
    /// A failed receiver query leaves the status unknown and the rest of the details intact.
    pub(super) async fn push_unavailable_reason(&self, app: &str, package: &AndroidPackageDetails) -> Option<String> {
        package.debuggable?;
        if let Err(error) = require_push_build(app, package) {
            return error.detail_value("reason").map(str::to_owned);
        }
        let user = AndroidDeviceUser::query(&self.adb_path, &self.serial, &self.runner).await?;
        match self.push_receiver(app, user).await {
            Ok(Some(_)) => None,
            Ok(None) => Some("push_requires_firebase".into()),
            Err(error) => {
                LOG.debug("android_push_receiver_query_failed", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }

    async fn push_receiver(&self, app: &str, user: AndroidDeviceUser) -> TrailResult<Option<String>> {
        let mut query = literals(["cmd", "package", "query-receivers", "--components"]);
        query.extend(user.words());
        query.extend(literals(["-a", RECEIVE, "-p"]));
        query.push(AndroidShellWord::value(app));
        let receivers = self.successful(shell(query), "sendPush").await?;
        Ok(enabled_receiver(app, &receivers.standard_output))
    }

    async fn send_push(&self, message: &PushMessage) -> TrailResult<Option<bool>> {
        let app = &message.application_id;
        let message = fields(&message.content)?;
        validate(app, &message)?;
        let user = AndroidDeviceUser::query(&self.adb_path, &self.serial, &self.runner).await.ok_or_else(|| {
            TrailError::new(TrailErrorCode::DeviceNotReady, "Could not identify the current Android user.")
        })?;
        self.require_installed(app, "sendPush").await?;
        let mut words = literals(["dumpsys", "package"]);
        words.push(AndroidShellWord::value(app));
        let dump = self.successful_adb(shell(words), "sendPush", COMMAND_TIMEOUT, INVENTORY_OUTPUT_LIMIT_BYTES).await?;
        let package = AndroidApplicationParser::package_details(&dump.standard_output, &TimeZone::UTC);
        require_push_build(app, &package)?;
        let target = self.push_receiver(app, user).await?.ok_or_else(|| {
            unavailable(
                "push_requires_firebase",
                "Install a test build with Firebase Cloud Messaging and its receiver enabled.",
            )
        })?;

        let allowed = notification_permission(&dump.standard_output, user);
        if Some(user) != AndroidDeviceUser::query(&self.adb_path, &self.serial, &self.runner).await {
            return Err(TrailError::new(
                TrailErrorCode::DeviceChanged,
                "The Android user changed. Start a new Session before sending a push.",
            ));
        }
        let arguments = broadcast(app, &message, user, &target);
        // Android prints the extras, including the caller's data. Keep both streams out of errors.
        let result = self
            .execute_adb(arguments, "sendPush", COMMAND_TIMEOUT, COMMAND_OUTPUT_LIMIT_BYTES)
            .await
            .map_err(|error| {
                TrailError::new(
                    TrailErrorCode::ActionOutcomeUnknown,
                    "The push command was interrupted. Check the app before sending another push.",
                )
                .detail("cause", error.code.as_str())
            })?;
        if !result.termination.succeeded() {
            return Err(unavailable(
                "push_run_as",
                "Android could not send the push as the test app. Check that the app allows run-as.",
            ));
        }
        check_result(&result.standard_output)?;
        Ok(allowed)
    }
}

fn require_push_build(app: &str, package: &AndroidPackageDetails) -> TrailResult<()> {
    if package.debuggable == Some(true) && !package.is_system && !is_private_runner_application(app) {
        return Ok(());
    }
    Err(unavailable("push_requires_debug", "Install a debuggable build of your Android test app to simulate a push."))
}

fn enabled_receiver(app: &str, output: &str) -> Option<String> {
    let target = format!("{app}/{RECEIVER}");
    output.lines().any(|line| line.trim() == target).then_some(target)
}

fn unavailable(reason: &str, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
        .detail("capability", "sendPush")
        .detail("reason", reason)
}

/// Only the notification and app data can come from a document. In particular,
/// the receiver, package, user and Firebase control extras are never caller-supplied.
fn fields(content: &PushContent) -> TrailResult<Cow<'_, PushFields>> {
    let document = match content {
        PushContent::Fields(fields) => return Ok(Cow::Borrowed(fields)),
        PushContent::Payload(document) => document,
    };
    // A missing alert field is allowed. If present it must be a string, including
    // when the document also has valid app data.
    fn text<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
        String::deserialize(deserializer).map(Some)
    }
    #[derive(Deserialize, Default)]
    #[serde(deny_unknown_fields)]
    struct Notification {
        #[serde(default, deserialize_with = "text")]
        title: Option<String>,
        #[serde(default, deserialize_with = "text")]
        body: Option<String>,
    }
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Document {
        #[serde(default)]
        notification: Notification,
        #[serde(default)]
        data: BTreeMap<String, String>,
    }
    let invalid = || {
        TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Use notification with title or body, data with string values, or both for Android.",
        )
        .detail("field", "payload")
        .detail("reason", "push_invalid_firebase")
    };
    // A derived struct also decodes positional arrays. Firebase requires a named object.
    if document.get("notification").is_some_and(|value| !value.is_object()) {
        return Err(invalid());
    }
    let value = serde_json::Value::Object(document.clone().into_iter().collect());
    let decoded: Document = serde_json::from_value(value).map_err(|_| invalid())?;
    Ok(Cow::Owned(PushFields {
        title: decoded.notification.title,
        body: decoded.notification.body,
        data: decoded.data,
    }))
}

fn validate(app: &str, message: &PushFields) -> TrailResult<()> {
    let invalid = |message: &str| {
        TrailError::new(TrailErrorCode::InvalidArgument, message).detail("reason", "push_invalid_firebase")
    };
    if !AndroidApplicationParser::is_valid_application_id(app)
        || !app.contains('.')
        || app.starts_with('-')
        || app.len() > 255
    {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Enter an Android package name."));
    }
    let mut bytes = 0;
    for (key, value) in &message.data {
        // The Firebase SDK interprets these namespaces as control fields.
        if key.is_empty()
            || key.len() > 128
            || !key.bytes().all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c))
            || key.starts_with("google.")
            || key.starts_with("gcm.")
            || matches!(
                key.as_str(),
                "from"
                    | "message_type"
                    | "collapse_key"
                    | "message_id"
                    | "rawData"
                    | "error"
                    | "registration_id"
                    | "unregistered"
                    | "wrapped_intent"
            )
        {
            return Err(invalid(
                "Use app data keys with letters, digits, underscores, periods or hyphens. Firebase control fields are reserved.",
            ));
        }
        bytes += key.len() + value.len();
    }
    for value in message.title.iter().chain(&message.body).chain(message.data.values()) {
        if value.contains('\0') {
            return Err(invalid("Push text cannot contain a null character."));
        }
    }
    bytes += message.title.as_ref().map_or(0, String::len) + message.body.as_ref().map_or(0, String::len);
    if bytes > 4096 || message.data.len() > 100 {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Use at most 4096 bytes and 100 data fields.")
            .detail("reason", "push_firebase_limit"));
    }
    if message.title.as_deref().is_none_or(str::is_empty)
        && message.body.as_deref().is_none_or(str::is_empty)
        && message.data.is_empty()
    {
        return Err(invalid("Provide a notification title, body or data."));
    }
    Ok(())
}

fn broadcast(app: &str, message: &PushFields, user: AndroidDeviceUser, target: &str) -> Vec<String> {
    let mut words = literals(["run-as"]);
    words.push(AndroidShellWord::value(app));
    words.extend(user.words());
    words.extend(literals(["/system/bin/am", "broadcast"]));
    words.extend(user.words());
    words.extend(literals(["-f", "0x20", "-a", RECEIVE, "-n"]));
    words.push(AndroidShellWord::value(target));
    let mut extra = |key: &str, value: &str| {
        words.extend(["--es".into(), AndroidShellWord::value(key), AndroidShellWord::value(value)]);
    };
    extra("google.message_id", &Uuid::new_v4().to_string());
    extra("from", "000000000000");
    if message.title.is_some() || message.body.is_some() {
        extra("gcm.n.e", "1");
    }
    if let Some(title) = &message.title {
        extra("gcm.n.title", title);
    }
    if let Some(body) = &message.body {
        extra("gcm.n.body", body);
    }
    for (key, value) in &message.data {
        extra(key, value);
    }
    shell(words)
}

fn check_result(output: &str) -> TrailResult<()> {
    match output.lines().rev().find_map(|line| line.trim().strip_prefix("Broadcast completed: result=")) {
        Some("-1") => Ok(()),
        Some("0") => Err(unavailable(
            "push_requires_firebase",
            "The Firebase receiver did not accept the push. Check the installed debug build and its messaging receiver.",
        )),
        _ => Err(TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            "Android did not confirm receipt. Check the app before sending another push.",
        )),
    }
}

/// On Android 13 and later, an app that has not requested notification permission
/// yet can have no entry in runtime permissions. Older devices have no such grant.
fn notification_permission(package: &str, user: AndroidDeviceUser) -> Option<bool> {
    let header = format!("User {}:", user.id);
    let lines = package.lines().map(str::trim).skip_while(|line| !line.starts_with(&header)).skip(1);
    lines.take_while(|line| !line.starts_with("User ")).find_map(|line| {
        line.strip_prefix("android.permission.POST_NOTIFICATIONS: granted=")?.split(',').next()?.parse().ok()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const APP: &str = "com.example.app";

    fn message() -> PushFields {
        PushFields {
            title: None,
            body: Some("Ada's order & $(example)".into()),
            data: [("order".into(), "42".into())].into(),
        }
    }

    #[test]
    fn extras_stay_in_one_argument_of_the_named_debug_app() {
        let target = format!("com.example.app/{RECEIVER}");
        let words = broadcast(APP, &message(), AndroidDeviceUser::new(10), &target);
        assert_eq!(
            &words[..8],
            ["shell", "run-as", "com.example.app", "--user", "10", "/system/bin/am", "broadcast", "--user"]
        );
        assert_eq!(&words[8..15], ["10", "-f", "0x20", "-a", RECEIVE, "-n", &target]);
        assert_eq!(words[24..], ["--es", "gcm.n.body", "'Ada'\\''s order & $(example)'", "--es", "order", "42"]);
    }

    #[test]
    fn invalid_targets_and_control_fields_are_rejected_before_dispatch() {
        for app in ["--user", "com.example/.Activity", "com.example;echo", "com.example.app\0"] {
            assert_eq!(validate(app, &message()).unwrap_err().code, TrailErrorCode::InvalidArgument);
        }
        for key in ["from", "gcm.n.link", "google.message_id", "message_type", "bad key"] {
            let mut push = message();
            push.data.insert(key.to_owned(), "x".to_owned());
            assert_eq!(validate(APP, &push).unwrap_err().code, TrailErrorCode::InvalidArgument);
        }
    }

    #[test]
    fn an_empty_or_oversized_message_is_refused_but_data_alone_is_valid() {
        let mut push = message();
        push.body = None;
        assert_eq!(validate(APP, &push), Ok(()));
        push.data.clear();
        assert_eq!(validate(APP, &push).unwrap_err().code, TrailErrorCode::InvalidArgument);
        push.body = Some("é".repeat(2048));
        assert_eq!(validate(APP, &push), Ok(()));
        push.body = Some("é".repeat(2049));
        let error = validate(APP, &push).unwrap_err();
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
        assert_eq!(error.detail_value("reason"), Some("push_firebase_limit"));
        push.body = None;
        push.data = (0..101).map(|index| (index.to_string(), "x".into())).collect();
        assert_eq!(validate(APP, &push).unwrap_err().detail_value("reason"), Some("push_firebase_limit"));
    }

    #[test]
    fn push_availability_checks_the_selected_build_and_its_exact_receiver() {
        let mut package = AndroidPackageDetails { debuggable: Some(true), ..Default::default() };
        assert_eq!(require_push_build(APP, &package), Ok(()));
        package.debuggable = Some(false);
        assert_eq!(require_push_build(APP, &package).unwrap_err().detail_value("reason"), Some("push_requires_debug"));
        package.debuggable = Some(true);
        package.is_system = true;
        assert!(require_push_build(APP, &package).is_err());
        assert_eq!(enabled_receiver(APP, &format!("  {APP}/{RECEIVER}\n")), Some(format!("{APP}/{RECEIVER}")));
        for output in ["No receivers found".into(), format!("other.app/{RECEIVER}"), format!("{APP}/{RECEIVER}Extra")] {
            assert_eq!(enabled_receiver(APP, &output), None);
        }
    }

    #[test]
    fn a_document_uses_the_same_receiver_and_data_rules_as_the_short_form() {
        use serde_json::json;
        let decode = |value| PushContent::Payload(serde_json::from_value(value).unwrap());
        let raw = decode(json!({"notification":{"title":"Ready","body":"Go"},"data":{"order":"42"}}));
        let parsed = fields(&raw).unwrap();
        assert_eq!(parsed.title.as_deref(), Some("Ready"));
        assert_eq!(parsed.body.as_deref(), Some("Go"));
        assert_eq!(parsed.data["order"], "42");
        assert_eq!(validate(APP, &parsed), Ok(()));
        for document in [json!({"notification":{"body":"Ready"}}), json!({"data":{"order":"42"}})] {
            assert!(validate(APP, &fields(&decode(document)).unwrap()).is_ok());
        }
        for document in [
            json!({"aps":{"alert":"Ready"}}),
            json!({"notification":["Ready","Collect it"]}),
            json!({"notification":[],"data":{"order":"42"}}),
            json!({"notification":{"title":"Ready","tag":"other"}}),
            json!({"notification":{"title":null,"body":"Ready"}}),
            json!({"notification":{"body":null},"data":{"order":"42"}}),
            json!({"notification":{"body":"Ready"},"to":"other"}),
            json!({"data":{"order":42}}),
            json!({"data":{"gcm.n.title":"private"}}),
            json!({"data":{"from":"private"}}),
            json!({}),
        ] {
            let raw = decode(document);
            let error = fields(&raw).and_then(|fields| validate(APP, &fields)).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::InvalidArgument);
            assert!(!error.message.contains("private"));
        }
    }

    #[test]
    fn only_an_explicit_receiver_result_confirms_the_handoff() {
        for (output, expected) in [
            ("Broadcast completed: result=-1", Ok(())),
            ("Broadcast completed: result=0", Err(TrailErrorCode::CapabilityUnavailable)),
            ("Broadcast completed: result=-10", Err(TrailErrorCode::ActionOutcomeUnknown)),
            ("Broadcasting: Intent { target }", Err(TrailErrorCode::ActionOutcomeUnknown)),
        ] {
            assert_eq!(check_result(output).map_err(|e| e.code), expected);
        }
    }

    #[test]
    fn a_notification_grant_only_applies_to_the_target_user() {
        let output = "User 0: installed=true\n android.permission.POST_NOTIFICATIONS: granted=false, flags=[]\nUser 10: installed=true\n android.permission.POST_NOTIFICATIONS: granted=true, flags=[]";
        assert_eq!(notification_permission(output, AndroidDeviceUser::OWNER), Some(false));
        assert_eq!(notification_permission(output, AndroidDeviceUser::new(10)), Some(true));
        assert_eq!(notification_permission(output, AndroidDeviceUser::new(11)), None);
    }
}
