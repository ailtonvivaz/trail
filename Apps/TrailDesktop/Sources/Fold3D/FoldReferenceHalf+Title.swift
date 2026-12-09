import Foundation
import TrailMedia

extension FoldReferenceHalf {
    var title: LocalizedStringResource {
        switch self {
        case .left: "fold3d.reference.left"
        case .middle: "fold3d.reference.middle"
        case .right: "fold3d.reference.right"
        }
    }
}
