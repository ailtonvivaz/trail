//! The broker's bounds and order: a stream that falls behind reads its exact loss before the
//! events that follow, a late stream replays what the traffic retains, traffics never cross, and
//! the end of a traffic, a stream or the daemon ends the streams it should.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_network::{
    NetworkEvent, NetworkEventBroker, NetworkEventBrokerLimits, NetworkEventDelivery, NetworkEventStreamCloseReason,
    NetworkHeaders,
};

const WAIT: Duration = Duration::from_secs(10);

fn device_id(suffix: &str) -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, format!("broker-{suffix}")).unwrap()
}

fn event(index: u64) -> NetworkEvent {
    let headers = NetworkHeaders::from([("accept".to_owned(), vec!["application/json".to_owned()])]);
    NetworkEvent::request(
        format!("flow-{index}"),
        format!("2026-08-02T12:00:0{index}Z"),
        Some(index),
        "GET",
        format!("https://example.test/{index}"),
        headers,
        None,
    )
    .unwrap()
}

fn broker(limits: impl FnOnce(&mut NetworkEventBrokerLimits)) -> NetworkEventBroker {
    let mut chosen = NetworkEventBrokerLimits::default();
    limits(&mut chosen);
    NetworkEventBroker::with_limits(chosen).unwrap()
}

async fn next(subscription: &trail_network::NetworkEventSubscription) -> Option<NetworkEventDelivery> {
    tokio::time::timeout(WAIT, subscription.subscriber.next()).await.expect("no delivery")
}

#[tokio::test]
async fn an_overflow_reports_the_exact_loss_before_the_events_it_kept() {
    let device = device_id("bounded");
    let broker = broker(|limits| {
        limits.maximum_events_per_subscriber = 2;
        limits.maximum_bytes_per_subscriber = 1_024 * 1_024;
    });
    broker.activate(&device, "traffic-bounded").unwrap();
    let subscription = broker.subscribe(&device, "traffic-bounded").unwrap();
    let (first, second, third) = (event(1), event(2), event(3));

    broker.publish(&first, &device, "traffic-bounded").unwrap();
    broker.publish(&second, &device, "traffic-bounded").unwrap();
    broker.publish(&third, &device, "traffic-bounded").unwrap();

    assert_eq!(next(&subscription).await, Some(NetworkEventDelivery::Dropped(1)));
    assert_eq!(next(&subscription).await, Some(NetworkEventDelivery::Event(Arc::new(second))));
    assert_eq!(next(&subscription).await, Some(NetworkEventDelivery::Event(Arc::new(third))));

    broker.close_traffic(&device, "traffic-bounded", NetworkEventStreamCloseReason::TrafficStopped);
    assert_eq!(
        next(&subscription).await,
        Some(NetworkEventDelivery::Closed(NetworkEventStreamCloseReason::TrafficStopped))
    );
    assert_eq!(next(&subscription).await, None);
}

#[tokio::test]
async fn a_late_stream_replays_the_retained_events_then_the_live_ones_in_order() {
    let device = device_id("replay");
    // A per-stream bound smaller than the replay: the replay still arrives whole.
    let broker = broker(|limits| {
        limits.maximum_events_per_subscriber = 1;
        limits.maximum_bytes_per_subscriber = 1_024 * 1_024;
    });
    broker.activate(&device, "traffic-replay").unwrap();
    let (first, second, third) = (event(1), event(2), event(3));
    broker.publish(&first, &device, "traffic-replay").unwrap();
    broker.publish(&second, &device, "traffic-replay").unwrap();

    let subscription = broker.subscribe(&device, "traffic-replay").unwrap();
    assert_eq!(next(&subscription).await, Some(NetworkEventDelivery::Event(Arc::new(first))));
    broker.publish(&third, &device, "traffic-replay").unwrap();
    assert_eq!(next(&subscription).await, Some(NetworkEventDelivery::Event(Arc::new(second))));
    assert_eq!(next(&subscription).await, Some(NetworkEventDelivery::Event(Arc::new(third))));

    broker.unsubscribe(&subscription, NetworkEventStreamCloseReason::ClientRequest);
    assert_eq!(
        next(&subscription).await,
        Some(NetworkEventDelivery::Closed(NetworkEventStreamCloseReason::ClientRequest))
    );
}

#[tokio::test]
async fn an_event_larger_than_the_byte_budget_is_counted_as_lost() {
    let device = device_id("bytes");
    let broker = broker(|limits| {
        limits.maximum_events_per_subscriber = 4;
        limits.maximum_bytes_per_subscriber = 1;
    });
    broker.activate(&device, "traffic-bytes").unwrap();
    let subscription = broker.subscribe(&device, "traffic-bytes").unwrap();

    broker.publish(&event(1), &device, "traffic-bytes").unwrap();
    assert_eq!(next(&subscription).await, Some(NetworkEventDelivery::Dropped(1)));

    broker.unsubscribe(&subscription, NetworkEventStreamCloseReason::ClientRequest);
    assert_eq!(
        next(&subscription).await,
        Some(NetworkEventDelivery::Closed(NetworkEventStreamCloseReason::ClientRequest))
    );
    assert_eq!(next(&subscription).await, None);
}

#[tokio::test]
async fn shutdown_ends_every_stream_and_forgets_its_traffic() {
    let device = device_id("shutdown");
    let broker = NetworkEventBroker::new();
    broker.activate(&device, "traffic-shutdown").unwrap();
    let first = broker.subscribe(&device, "traffic-shutdown").unwrap();
    let second = broker.subscribe(&device, "traffic-shutdown").unwrap();

    broker.shutdown();

    let shutdown = Some(NetworkEventDelivery::Closed(NetworkEventStreamCloseReason::DaemonShutdown));
    assert_eq!(next(&first).await, shutdown);
    assert_eq!(next(&second).await, shutdown);
    let refused = broker.subscribe(&device, "traffic-shutdown").err().unwrap();
    assert_eq!(refused.code, TrailErrorCode::TargetNotFound);
    assert_eq!(refused.message, "The Network traffic is not active.");
    assert_eq!(refused.detail_value("trafficId"), Some("traffic-shutdown"));
}

#[tokio::test]
async fn the_same_traffic_id_on_two_devices_never_crosses() {
    let (first_device, second_device) = (device_id("first"), device_id("second"));
    let broker = NetworkEventBroker::new();
    broker.activate(&first_device, "shared-traffic").unwrap();
    broker.activate(&second_device, "shared-traffic").unwrap();
    let first = broker.subscribe(&first_device, "shared-traffic").unwrap();
    let second = broker.subscribe(&second_device, "shared-traffic").unwrap();
    let (first_event, second_event) = (event(1), event(2));

    broker.publish(&first_event, &first_device, "shared-traffic").unwrap();
    broker.publish(&second_event, &second_device, "shared-traffic").unwrap();
    broker.close_traffic(&first_device, "shared-traffic", NetworkEventStreamCloseReason::TrafficStopped);
    broker.close_traffic(&second_device, "shared-traffic", NetworkEventStreamCloseReason::TrafficStopped);

    let stopped = Some(NetworkEventDelivery::Closed(NetworkEventStreamCloseReason::TrafficStopped));
    assert_eq!(next(&first).await, Some(NetworkEventDelivery::Event(Arc::new(first_event))));
    assert_eq!(next(&first).await, stopped);
    assert_eq!(next(&second).await, Some(NetworkEventDelivery::Event(Arc::new(second_event))));
    assert_eq!(next(&second).await, stopped);

    let ambiguous = broker.device_id_owning_traffic("shared-traffic").err().unwrap();
    assert_eq!(ambiguous.code, TrailErrorCode::DeviceAmbiguous);
    assert_eq!(ambiguous.message, "More than one device retains this traffic id; pass the device.");
    let details: Vec<(&str, &str)> =
        ambiguous.details.iter().map(|detail| (detail.key.as_str(), detail.value.as_str())).collect();
    assert_eq!(
        details,
        [("trafficId", "shared-traffic"), ("candidate", first_device.as_str()), ("candidate", second_device.as_str())]
    );
}

#[tokio::test]
async fn retention_is_bounded_and_outlives_the_traffic() {
    let device = device_id("retained");
    let broker = broker(|limits| {
        limits.maximum_retained_events = 2;
        limits.maximum_retained_bytes = 1_024 * 1_024;
    });
    broker.activate(&device, "traffic-retained").unwrap();
    let request = NetworkEvent::request(
        "flow-final",
        "2026-08-02T12:00:01Z",
        Some(1),
        "POST",
        "https://example.test/final",
        NetworkHeaders::from([("authorization".to_owned(), vec!["bearer-private".to_owned()])]),
        None,
    )
    .unwrap();
    let response = NetworkEvent::response(
        "flow-final",
        "2026-08-02T12:00:02Z",
        Some(2),
        201,
        None,
        NetworkHeaders::from([("set-cookie".to_owned(), vec!["bearer-private".to_owned()])]),
        None,
    )
    .unwrap();
    broker.publish(&event(0), &device, "traffic-retained").unwrap();
    broker.publish(&request, &device, "traffic-retained").unwrap();
    broker.publish(&response, &device, "traffic-retained").unwrap();
    broker.publish_dropped(2, &device, "traffic-retained");
    broker.close_traffic(&device, "traffic-retained", NetworkEventStreamCloseReason::TrafficStopped);

    let retained = broker.retained(&device, "traffic-retained").unwrap();
    assert_eq!(retained.events, [request, response]);
    assert_eq!(retained.dropped_count, 3);
    assert!(!retained.active);
    assert_eq!(broker.device_id_owning_traffic("traffic-retained").unwrap(), device);

    // A stopped traffic takes no more events and no new streams.
    broker.publish(&event(4), &device, "traffic-retained").unwrap();
    assert_eq!(broker.retained(&device, "traffic-retained").unwrap().events.len(), 2);
    assert_eq!(broker.subscribe(&device, "traffic-retained").err().unwrap().code, TrailErrorCode::TargetNotFound);
}

#[tokio::test]
async fn a_traffic_nobody_retains_is_not_found() {
    let broker = NetworkEventBroker::new();
    let device = device_id("missing");
    let missing = broker.retained(&device, "traffic-missing").err().unwrap();
    assert_eq!(missing.code, TrailErrorCode::TargetNotFound);
    assert_eq!(missing.message, "The Network traffic has no retained flows.");
    assert_eq!(missing.detail_value("trafficId"), Some("traffic-missing"));
    let unowned = broker.device_id_owning_traffic("traffic-missing").err().unwrap();
    assert_eq!((unowned.code, unowned.message.as_str()), (missing.code, missing.message.as_str()));
    let empty = broker.activate(&device, "").err().unwrap();
    assert_eq!(empty.code, TrailErrorCode::InvalidArgument);
    assert_eq!(empty.message, "Network traffic ID must not be empty.");
    // Publishing to a traffic that does not exist changes nothing.
    broker.publish(&event(1), &device, "traffic-missing").unwrap();
    broker.publish_dropped(1, &device, "traffic-missing");
    assert!(broker.retained(&device, "traffic-missing").is_err());
}

#[tokio::test]
async fn a_waiting_reader_gets_the_event_as_it_comes_even_when_more_follow_at_once() {
    let device = device_id("hand-off");
    let broker = Arc::new(broker(|limits| {
        limits.maximum_events_per_subscriber = 1;
        limits.maximum_bytes_per_subscriber = 1_024 * 1_024;
    }));
    broker.activate(&device, "traffic-hand-off").unwrap();
    let subscription = broker.subscribe(&device, "traffic-hand-off").unwrap();
    let reader = tokio::spawn({
        let subscription = subscription.clone();
        async move { subscription.subscriber.next().await }
    });
    // The reader is waiting before the events come.
    for _ in 0..16 {
        tokio::task::yield_now().await;
    }
    let (first, second, third) = (event(1), event(2), event(3));
    broker.publish(&first, &device, "traffic-hand-off").unwrap();
    broker.publish(&second, &device, "traffic-hand-off").unwrap();
    broker.publish(&third, &device, "traffic-hand-off").unwrap();

    // The first was the waiting reader's as it came; of the two after it, one fits the bound.
    assert_eq!(
        tokio::time::timeout(WAIT, reader).await.unwrap().unwrap(),
        Some(NetworkEventDelivery::Event(Arc::new(first)))
    );
    assert_eq!(next(&subscription).await, Some(NetworkEventDelivery::Dropped(1)));
    assert_eq!(next(&subscription).await, Some(NetworkEventDelivery::Event(Arc::new(third))));
}

#[tokio::test]
async fn a_loss_reported_upstream_reaches_every_stream_once() {
    let device = device_id("upstream-loss");
    let broker = NetworkEventBroker::new();
    broker.activate(&device, "traffic-loss").unwrap();
    let first = broker.subscribe(&device, "traffic-loss").unwrap();
    let second = broker.subscribe(&device, "traffic-loss").unwrap();

    broker.publish_dropped(0, &device, "traffic-loss");
    broker.publish_dropped(2, &device, "traffic-loss");
    broker.publish_dropped(3, &device, "traffic-loss");
    broker.publish(&event(1), &device, "traffic-loss").unwrap();

    for subscription in [&first, &second] {
        assert_eq!(next(subscription).await, Some(NetworkEventDelivery::Dropped(5)));
        assert_eq!(next(subscription).await, Some(NetworkEventDelivery::Event(Arc::new(event(1)))));
    }
    assert_eq!(broker.retained(&device, "traffic-loss").unwrap().dropped_count, 5);
}

#[test]
fn limits_must_be_positive() {
    for zero in 0..4 {
        let mut limits = NetworkEventBrokerLimits::default();
        match zero {
            0 => limits.maximum_events_per_subscriber = 0,
            1 => limits.maximum_bytes_per_subscriber = 0,
            2 => limits.maximum_retained_events = 0,
            _ => limits.maximum_retained_bytes = 0,
        }
        assert_eq!(NetworkEventBroker::with_limits(limits).err().unwrap().code, TrailErrorCode::InvalidArgument);
    }
}

#[test]
fn close_reasons_are_written_as_the_contract_names_them() {
    let names: Vec<&str> = [
        NetworkEventStreamCloseReason::ClientRequest,
        NetworkEventStreamCloseReason::Disconnected,
        NetworkEventStreamCloseReason::Cancelled,
        NetworkEventStreamCloseReason::TrafficStopped,
        NetworkEventStreamCloseReason::DaemonShutdown,
        NetworkEventStreamCloseReason::Invalidated,
    ]
    .into_iter()
    .map(NetworkEventStreamCloseReason::as_str)
    .collect();
    assert_eq!(
        names,
        ["clientRequest", "disconnected", "cancelled", "trafficStopped", "daemonShutdown", "invalidated"]
    );
}
