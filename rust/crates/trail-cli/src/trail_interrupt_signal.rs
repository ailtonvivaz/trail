//! The person asking a long command to stop.

use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Cli, "interrupt");

/// Returns at the next Ctrl-C.
pub async fn interrupted() {
    if let Err(error) = tokio::signal::ctrl_c().await {
        LOG.warning("Interrupts cannot be observed.", &[("error", LogValue::private(error))]);
        std::future::pending::<()>().await;
    }
}
