use trail_runtime::DevicePhysicalOrientation;

use crate::AndroidHeldGravity;

/// Each held orientation sets the accelerometer the guest turns by.
#[test]
fn sensor_values() {
    let acceleration = |orientation| AndroidHeldGravity::new(orientation).unwrap().acceleration();
    assert_eq!(acceleration(DevicePhysicalOrientation::Portrait), vec![0.0, 9.81, 0.0]);
    assert_eq!(acceleration(DevicePhysicalOrientation::LandscapeLeft), vec![9.81, 0.0, 0.0]);
    assert_eq!(acceleration(DevicePhysicalOrientation::LandscapeRight), vec![-9.81, 0.0, 0.0]);
    assert_eq!(acceleration(DevicePhysicalOrientation::PortraitUpsideDown), vec![0.0, -9.81, 0.0]);
    assert!(AndroidHeldGravity::new(DevicePhysicalOrientation::FaceUp).is_err());
}

/// A shake swings across the held axis and a flat reading shakes upright.
#[test]
fn shake_samples() {
    assert_eq!(
        AndroidHeldGravity::UPRIGHT.shake_samples(),
        vec![vec![12.0, 9.81, 0.0], vec![-12.0, 9.81, 0.0], vec![12.0, 9.81, 0.0], vec![-12.0, 9.81, 0.0]]
    );
    assert_eq!(
        AndroidHeldGravity::new(DevicePhysicalOrientation::LandscapeLeft).unwrap().shake_samples(),
        vec![vec![9.81, 12.0, 0.0], vec![9.81, -12.0, 0.0], vec![9.81, 12.0, 0.0], vec![9.81, -12.0, 0.0]]
    );
    assert_eq!(AndroidHeldGravity::reported(Some(DevicePhysicalOrientation::FaceUp)), AndroidHeldGravity::UPRIGHT);
    assert_eq!(AndroidHeldGravity::reported(None), AndroidHeldGravity::UPRIGHT);
}
