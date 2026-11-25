import Foundation
import XCTest

// 固定动画驱动迁移(SPEC §5)。一次性、幂等,且**不得覆盖用户已存的滑动时长**。
//
// 这里断言的是 AppConfig.swift 里那条决策的**原样文本**(由
// Tests/run-appconfig-migration-tests.py 提取),对**真实 UserDefaults** 生效——
// 不是把规则抄一份到测试里。抄一份只是把同一个 bug 写进两个地方,两处一起错还测不出来。
final class AppConfigMigrationTests: XCTestCase {
    private let suiteName = "com.snowyy.ledge.AppConfigMigrationTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private var versionKey: String { AnimationDriverMigrationKeys.version }
    private var durationKey: String { AnimationDriverMigrationKeys.slideDurationMS }
    private var deprecatedEUIKey: String { AnimationDriverMigrationKeys.deprecatedEnhancedUI }
    private var pendingKey: String { "LedgeEnhancedUIRestorePending" }

    // MARK: - 不覆盖用户已存值(本次修复的核心)

    /// 0 是"关掉动画",是用户表达过的意图;迁移不得把它翻成基线值。
    func testExplicitZeroDurationIsPreserved() {
        defaults.set(0, forKey: durationKey)
        AnimationDriverMigration.apply(to: defaults)
        XCTAssertEqual(defaults.object(forKey: durationKey) as? Int, 0)
    }

    /// 220 只是"另一个已存值",不因为它是旧默认就享受覆盖特权。
    func testLegacyDefaultDurationIsPreserved() {
        defaults.set(220, forKey: durationKey)
        AnimationDriverMigration.apply(to: defaults)
        XCTAssertEqual(defaults.object(forKey: durationKey) as? Int, 220)
    }

    func testArbitraryCustomDurationIsPreserved() {
        defaults.set(37, forKey: durationKey)
        AnimationDriverMigration.apply(to: defaults)
        XCTAssertEqual(defaults.object(forKey: durationKey) as? Int, 37)
    }

    /// 从没存过这个键,才写入新的基线值。
    func testMissingDurationGetsBaseline() {
        XCTAssertNil(defaults.object(forKey: durationKey))
        AnimationDriverMigration.apply(to: defaults)
        // 需求值写死在这里:常量被改掉时,这条会连同 SPEC §5 一起失效(而不是默默跟着变)。
        XCTAssertEqual(AnimationDriverMigration.baselineDurationMS, 120)
        XCTAssertEqual(defaults.object(forKey: durationKey) as? Int, 120)
    }

    // MARK: - 幂等:版本推进后不再动任何值

    func testRepeatMigrationDoesNotOverwrite() {
        AnimationDriverMigration.apply(to: defaults)
        defaults.set(310, forKey: durationKey)
        AnimationDriverMigration.apply(to: defaults)
        XCTAssertEqual(defaults.object(forKey: durationKey) as? Int, 310)
        XCTAssertEqual(defaults.integer(forKey: versionKey), AnimationDriverMigration.currentVersion)
    }

    /// 版本已推进时,连"没设过 → 补基线"都不再做:否则第二次启动会凭空写一个值。
    func testRepeatMigrationDoesNotBackfillAnAbsentDuration() {
        defaults.set(AnimationDriverMigration.currentVersion, forKey: versionKey)
        AnimationDriverMigration.apply(to: defaults)
        XCTAssertNil(defaults.object(forKey: durationKey))
    }

    // MARK: - 键的清理边界

    func testDeprecatedEnhancedUIKeyIsRemoved() {
        defaults.set(true, forKey: deprecatedEUIKey)
        AnimationDriverMigration.apply(to: defaults)
        XCTAssertNil(defaults.object(forKey: deprecatedEUIKey))
    }

    /// 崩溃残留恢复键是**另一个进程级的账**(`EnhancedUIOwnership.pendingKey`):
    /// 迁移只碰弃用的开关键,绝不能顺手把恢复记录删掉。
    func testEnhancedUIRestorePendingKeyIsPreserved() {
        let pending = ["com.example.one", "com.example.two"]
        defaults.set(pending, forKey: pendingKey)
        AnimationDriverMigration.apply(to: defaults)
        XCTAssertEqual(defaults.stringArray(forKey: pendingKey), pending)
    }

    func testVersionIsAdvanced() {
        AnimationDriverMigration.apply(to: defaults)
        XCTAssertEqual(defaults.integer(forKey: versionKey), AnimationDriverMigration.currentVersion)
    }
}
