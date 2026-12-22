use trail_runtime::{DevicePhysicalOrientation, DevicePosture};

use crate::{
    DeviceFoldChangeRequest, DeviceFoldDrive, DeviceFoldState, DeviceFoldTarget, DevicePose,
    DevicePosePreset,
};

const SWEEP: u64 = DeviceFoldChangeRequest::DEFAULT_SWEEP_MILLISECONDS;

fn request(
    target: DeviceFoldTarget,
    orientation: Option<DevicePhysicalOrientation>,
) -> DeviceFoldChangeRequest {
    DeviceFoldChangeRequest::new(target, orientation, SWEEP).unwrap()
}

#[test]
fn fold_targets_map_postures_and_poses_and_validate_angles() {
    use DeviceFoldTarget as T;
    assert_eq!(T::Posture(DevicePosture::Folded).angle_degrees(), 0.0);
    assert_eq!(T::Posture(DevicePosture::Unfolded).angle_degrees(), 180.0);
    assert_eq!(
        T::Posture(DevicePosture::Unfolded).expected_posture(),
        Some(DevicePosture::Unfolded)
    );
    assert_eq!(T::Posture(DevicePosture::Unfolded).orientation(), None);
    assert_eq!(T::Angle(95.0).expected_posture(), None);
    assert_eq!(T::Pose(DevicePose::Laptop).angle_degrees(), 110.0);
    assert_eq!(
        T::Pose(DevicePose::Laptop).expected_posture(),
        Some(DevicePosture::Unfolded)
    );
    assert_eq!(
        T::Pose(DevicePose::Laptop).orientation(),
        Some(DevicePhysicalOrientation::LandscapeLeft)
    );
    assert!(T::Pose(DevicePose::Tent).is_reached_from_closed());
    assert!(!T::Pose(DevicePose::Closed).is_reached_from_closed());
    assert!(!T::Posture(DevicePosture::Folded).is_reached_from_closed());
    assert!(DeviceFoldChangeRequest::new(T::Angle(181.0), None, SWEEP).is_err());
    assert!(DeviceFoldChangeRequest::new(T::Angle(f64::NAN), None, SWEEP).is_err());
    assert!(DeviceFoldChangeRequest::new(T::Angle(90.0), None, 5_001).is_err());
    assert!(
        DeviceFoldDrive::Hinge { degrees: 181.0 }
            .validated()
            .is_err()
    );
    assert!(
        DeviceFoldState::new(
            DevicePosture::Folded,
            Some(0.0),
            1,
            1,
            None,
            DevicePose::ALL
        )
        .is_err()
    );
}

#[test]
fn pose_presets_are_the_five_fold_shapes() {
    use DevicePosture::{Folded, Unfolded};
    let landscape = Some(DevicePhysicalOrientation::LandscapeLeft);
    let table = [
        (DevicePose::Closed, 0.0, None, Folded),
        (DevicePose::Tent, 50.0, landscape, Folded),
        (DevicePose::Laptop, 110.0, landscape, Unfolded),
        (DevicePose::Book, 130.0, None, Unfolded),
        (DevicePose::Open, 180.0, None, Unfolded),
    ];
    assert_eq!(table.map(|row| row.0).as_slice(), DevicePose::ALL);
    for (pose, angle, orientation, panel) in table {
        assert_eq!(pose.preset().hinge_angle_degrees, angle);
        assert_eq!(pose.preset().orientation, orientation);
        assert_eq!(pose.preset().lit_panel, panel);
    }
    for &first in DevicePose::ALL {
        for &second in DevicePose::ALL.iter().filter(|&&second| second != first) {
            let (a, b) = (first.preset(), second.preset());
            let separated = a.lit_panel != b.lit_panel
                || (a.hinge_angle_degrees - b.hinge_angle_degrees).abs()
                    > 2.0 * DevicePosePreset::MATCH_TOLERANCE_DEGREES;
            assert!(separated, "{first:?} and {second:?} overlap");
        }
    }
}

#[test]
fn a_pose_leaves_the_device_held_as_it_is_unless_put_down_on_its_side() {
    use DevicePhysicalOrientation as O;
    let pose = |pose, orientation| request(DeviceFoldTarget::Pose(pose), orientation).orientation;
    assert_eq!(pose(DevicePose::Open, None), None);
    assert_eq!(pose(DevicePose::Book, None), None);
    assert_eq!(pose(DevicePose::Closed, None), None);
    assert_eq!(pose(DevicePose::Tent, None), Some(O::LandscapeLeft));
    assert_eq!(pose(DevicePose::Laptop, None), Some(O::LandscapeLeft));
    assert_eq!(
        pose(DevicePose::Open, Some(O::LandscapeRight)),
        Some(O::LandscapeRight)
    );
    assert_eq!(
        pose(DevicePose::Laptop, Some(O::Portrait)),
        Some(O::Portrait)
    );
}

#[test]
fn a_fold_state_lists_its_poses_once_each_in_pose_order() {
    use DevicePose as P;
    let state = DeviceFoldState::new(
        DevicePosture::Unfolded,
        Some(180.0),
        0,
        2,
        None,
        &[P::Open, P::Closed, P::Book, P::Open, P::Laptop],
    )
    .unwrap();
    assert_eq!(
        state.supported_poses,
        [P::Closed, P::Laptop, P::Book, P::Open]
    );
}

#[test]
fn a_fold_state_names_the_pose_it_rests_in_however_it_is_held() {
    use DevicePhysicalOrientation as O;
    use DevicePosture::{Folded, Unfolded};
    let pose = |posture, angle: Option<f64>, orientation| {
        let display = if posture == Folded { 1 } else { 3 };
        DeviceFoldState::new(posture, angle, display, 2, orientation, DevicePose::ALL)
            .unwrap()
            .pose()
    };
    assert_eq!(
        pose(Folded, Some(2.6), Some(O::Portrait)),
        Some(DevicePose::Closed)
    );
    assert_eq!(
        pose(Folded, Some(51.0), Some(O::LandscapeLeft)),
        Some(DevicePose::Tent)
    );
    assert_eq!(
        pose(Unfolded, Some(108.0), Some(O::LandscapeLeft)),
        Some(DevicePose::Laptop)
    );
    assert_eq!(
        pose(Unfolded, Some(130.0), Some(O::Portrait)),
        Some(DevicePose::Book)
    );
    assert_eq!(
        pose(Unfolded, Some(179.5), Some(O::Portrait)),
        Some(DevicePose::Open)
    );
    assert_eq!(pose(Unfolded, Some(70.0), Some(O::LandscapeLeft)), None);
    assert_eq!(pose(Unfolded, Some(120.0), Some(O::Portrait)), None);
    assert_eq!(pose(Folded, None, Some(O::Portrait)), None);
    for orientation in [
        None,
        Some(O::Portrait),
        Some(O::LandscapeLeft),
        Some(O::LandscapeRight),
        Some(O::PortraitUpsideDown),
        Some(O::FaceUp),
        Some(O::Unknown),
    ] {
        assert_eq!(
            pose(Unfolded, Some(180.0), orientation),
            Some(DevicePose::Open)
        );
        assert_eq!(
            pose(Unfolded, Some(130.0), orientation),
            Some(DevicePose::Book)
        );
        assert_eq!(
            pose(Unfolded, Some(110.0), orientation),
            Some(DevicePose::Laptop)
        );
        assert_eq!(
            pose(Folded, Some(50.0), orientation),
            Some(DevicePose::Tent)
        );
        assert_eq!(
            pose(Folded, Some(0.0), orientation),
            Some(DevicePose::Closed)
        );
    }
}
