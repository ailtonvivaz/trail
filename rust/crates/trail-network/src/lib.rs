//! Capturing, changing and exporting an app's network traffic.
//!
//! A traffic reads one app's requests on one device, from Trail's intercepting proxy or, for a
//! React Native app in Debug, from its JavaScript inspector. Every observation goes through one
//! bounded pump into an append-only journal with content-addressed bodies, from which the live
//! stream, flow queries and HAR export are read. Network conditions shape the proxy's traffic.

#![forbid(unsafe_code)]

pub mod application;
pub mod network;
pub mod sharing;
mod support;
pub mod tools;

pub use application::network_event_broker::{
    NetworkEventBroker, NetworkEventBrokerLimits, NetworkEventDelivery, NetworkEventRetention,
    NetworkEventStreamCloseReason, NetworkEventSubscriber, NetworkEventSubscription,
};

pub use application::network_flow_filter::NetworkFlowFilter;
pub use network::debug_traffic::{DebugTraffic, http_archive_entry};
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
pub use network::network_direct_dns::{
    AddressClassification, DnsDecodeError, Nameserver, ResolutionSource, classify, decode_a_response, decode_name,
    encode_a_query, is_ip_literal, is_local_or_literal, is_public_only, nameservers_from, parse_resolv_conf,
    resolve_direct_a, system_nameservers,
};
pub use network::network_har_exporter::{
    NetworkHARBody, NetworkHARCookie, NetworkHARExporter, NetworkHARExporterError, NetworkHARFlow, NetworkHARHeader,
    NetworkHARQueryItem, NetworkHARRequest, NetworkHARResponse, NetworkHARTimings,
};
pub use network::network_proxy_certificate_authority::{
    NetworkProxyCertificateAuthority, NetworkProxyCertificateAuthorityError, NetworkProxyCertificateAuthorityStore,
    NetworkProxyTLSIdentity,
};
pub use network::network_proxy_event_pump::{
    NetworkProxyDroppedEventSink, NetworkProxyEventOffer, NetworkProxyEventPump, NetworkProxyEventSink,
};
pub use network::network_proxy_pipeline::{NetworkFlowOutcome, NetworkProxyTarget, NetworkProxyTargetError};
pub use network::network_proxy_server::{
    NetworkProxyServer, NetworkProxyServerConfiguration, NetworkProxyServerEndpoint, NetworkProxyServerError,
    NetworkProxyServerProbe,
};
pub use network::network_traffic_artifact_store::{
    NetworkTrafficArtifactError, NetworkTrafficArtifactRegistry, NetworkTrafficArtifactStore,
};
pub use network::react_native::react_native_network_mapper::{
    CdpResponseBody, ReactNativeNetworkMapper, ReactNativeNetworkMappingError,
};
pub use network::react_native::react_native_traffic_source::{
    ReactNativeStatusChange, ReactNativeTrafficConnect, ReactNativeTrafficRelocate, ReactNativeTrafficSource,
    ReactNativeTrafficSourceConfiguration, ReactNativeTrafficStatus,
};
pub use sharing::network_sharing_domains::NetworkSharingDomains;
pub use sharing::network_sharing_listener::{
    NetworkSharingListener, NetworkSharingListenerConfiguration, is_this_mac_only,
};
pub use sharing::network_sharing_page::{NetworkSharingPage, NetworkSharingSetup};
pub use sharing::network_sharing_request::{NetworkSharingAnswer, NetworkSharingRequest, NetworkSharingTarget};
pub use sharing::network_sharing_response::NetworkSharingResponse;
pub use sharing::network_sharing_service::{
    NETWORK_SHARING_PORT_IN_USE_REASON, NetworkSharingDeviceEntry, NetworkSharingInvitation, NetworkSharingIssue,
    NetworkSharingListening, NetworkSharingNameResolver, NetworkSharingService, NetworkSharingServiceConfiguration,
    NetworkSharingSnapshot,
};
pub use sharing::network_sharing_store::{
    NetworkSharingDevice, NetworkSharingDeviceKind, NetworkSharingSettings, NetworkSharingStore,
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
