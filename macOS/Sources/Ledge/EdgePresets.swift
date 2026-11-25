import Foundation

// 「边缘」页的档位(EdgeSettingsView)。纯数据,编进测试 target 单测。
// 档位不另存配置:它只是几个已有数值的组合,数值对不上任何一档时界面显示「自定义」。

/// 手感档位:悬停展开延迟、移出后收起延迟、悬停容差三者一起定。
/// 「均衡」就是出厂默认值(`AppConfig.resetEdgeDefaults`)。
enum EdgeFeel: CaseIterable, Identifiable {
    case quick, balanced, steady

    var id: Self { self }

    var hoverDelayMS: Int {
        switch self {
        case .quick: return 0
        case .balanced: return 150
        case .steady: return 300
        }
    }

    var collapseDwellMS: Int {
        switch self {
        case .quick: return 150
        case .balanced: return 220
        case .steady: return 450
        }
    }

    var tolerance: Double {
        switch self {
        case .quick: return 8
        case .balanced: return 12
        case .steady: return 24
        }
    }

    static func matching(hoverDelayMS: Int, collapseDwellMS: Int, toleranceX: Double, toleranceY: Double) -> EdgeFeel? {
        allCases.first {
            $0.hoverDelayMS == hoverDelayMS && $0.collapseDwellMS == collapseDwellMS
                && $0.tolerance == toleranceX.rounded() && $0.tolerance == toleranceY.rounded()
        }
    }
}

/// 动画速度档位,只改滑动时长;曲线留在「高级」。「快」是出厂默认值。
enum EdgeMotion: CaseIterable, Identifiable {
    case off, fast, medium, slow

    var id: Self { self }

    var milliseconds: Int {
        switch self {
        case .off: return 0
        // 与 AnimationDriverMigration.baselineDurationMS 同值;那边在 AppConfig.swift,
        // 而这个文件要能单独编进测试 target
        case .fast: return 120
        case .medium: return 220
        case .slow: return 360
        }
    }

    static func matching(_ milliseconds: Int) -> EdgeMotion? {
        allCases.first { $0.milliseconds == milliseconds }
    }
}
