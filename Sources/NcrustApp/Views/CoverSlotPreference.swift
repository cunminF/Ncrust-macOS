import SwiftUI

/// 记录迷你条封面槽位（window 坐标）与播放页大封面槽位（FullPlayer 本地坐标）的位置。
struct CoverSlotFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}
