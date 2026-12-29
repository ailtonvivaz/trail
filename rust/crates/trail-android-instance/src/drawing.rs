use std::sync::Arc;

use trail_instance::{Drawing, invalid_reply};

use crate::channel::Channel;

/// The engine starts at `Drawing::UNWATCHED`.
pub(crate) fn control(port: u16, token: String) -> Arc<Drawing> {
    Drawing::new(Some(Drawing::UNWATCHED), move |rate| {
        let token = token.clone();
        Box::pin(async move {
            let command = format!("maxfps {rate}");
            if Channel::authenticate(port, &token).await?.command(&command).await? != command {
                return Err(invalid_reply("android_drawing_rate"));
            }
            Ok(())
        })
    })
}
