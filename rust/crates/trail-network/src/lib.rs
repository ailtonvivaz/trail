//! Capturing, changing and exporting an app's network traffic.
//!
//! A traffic reads one app's requests on one device, from Trail's intercepting proxy or, for a
//! React Native app in Debug, from its JavaScript inspector. Every observation goes through one
//! bounded pump into an append-only journal with content-addressed bodies, from which the live
//! stream, flow queries and HAR export are read. Network conditions shape the proxy's traffic.

#![forbid(unsafe_code)]

pub mod application;
pub mod network;
mod support;
pub mod tools;

pub use application::network_event_broker::{
    NetworkEventBroker, NetworkEventBrokerLimits, NetworkEventDelivery, NetworkEventRetention,
    NetworkEventStreamCloseReason, NetworkEventSubscriber, NetworkEventSubscription,
};

pub use network::network_body_capture::{
    NetworkBodyCapture, NetworkProxyObservation, NetworkTrafficLimits, NetworkTrafficdBody,
};
pub use network::network_body_store::{
    NetworkBodyStore, NetworkBodyStoreError, NetworkBodyStoreLimits, NetworkBodyStoreStatistics,
};
pub use network::network_conditioner::{
    NetworkAggregateBandwidthGate, NetworkConditionCoordinator, NetworkConditionRejection,
    NetworkConditionRuntimeState, NetworkConditionTimingRecorder, NetworkConditionWait, NetworkConditionWaitScheduler,
    NetworkFlowConditioner,
};
pub use network::network_har_exporter::{
    NetworkHARBody, NetworkHARCookie, NetworkHARExporter, NetworkHARExporterError, NetworkHARFlow, NetworkHARHeader,
    NetworkHARQueryItem, NetworkHARRequest, NetworkHARResponse, NetworkHARTimings,
};
pub use network::network_proxy_event_pump::{
    NetworkProxyDroppedEventSink, NetworkProxyEventOffer, NetworkProxyEventPump, NetworkProxyEventSink,
};
pub use network::network_traffic_artifact_store::{
    NetworkTrafficArtifactError, NetworkTrafficArtifactRegistry, NetworkTrafficArtifactStore,
};
pub use tools::network_condition_models::{NetworkCondition, NetworkConditionProfile, NetworkConditionState};
pub use tools::network_event_models::{
    NetworkBodyReference, NetworkBodySummary, NetworkEvent, NetworkEventKind, NetworkFailureKind, NetworkFailureStage,
    NetworkHeaders, NetworkTiming, NetworkTimingPhase, NetworkTimingPhaseKind,
};
pub use tools::network_models::{
    NetworkProxyClearResult, NetworkProxyConfiguration, NetworkProxyConfigurationPayload,
    NetworkProxyConfigurationResult, NetworkProxyProbePayload, NetworkProxyProbeRequest, NetworkProxyProbeResult,
    NetworkToolLimits,
};
pub use tools::network_traffic_models::{
    NetworkTrafficInspector, NetworkTrafficLifecycle, NetworkTrafficSource, NetworkTrafficStartRequest,
    NetworkTrafficState,
};
