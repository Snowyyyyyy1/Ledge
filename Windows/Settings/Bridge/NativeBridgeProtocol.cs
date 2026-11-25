using Ledge.Settings.Models;

namespace Ledge.Settings.Bridge;

public static class NativeBridgeProtocol
{
    public const int Version = 1;
    public const uint CopyDataId = 0x4C454447; // "LEDG"
    public const string ApplyPrefix = "LEDGE_SETTINGS_APPLY_V1\n";
    public const string ResetCommand = "LEDGE_SETTINGS_RESET_V1";
    public const string AddForegroundManagedAppCommand = "LEDGE_SETTINGS_ADD_FOREGROUND_MANAGED_APP_V1";
    public const string StowPreviousForegroundCommand = "LEDGE_SETTINGS_STOW_PREVIOUS_FOREGROUND_V1";
    public const string ApplyStatusCommand = "LEDGE_SETTINGS_APPLY_STATUS_V1";
    public const int MaxPayloadBytes = 64 * 1024;

    // Mirror of ledge::settings_protocol::SettingsApplyResult. The apply
    // command still answers with a plain Boolean, so this enum stays a
    // separate query a current companion can make and an older native simply
    // answers with 0 ("no information").
    public enum SettingsApplyResult : ulong
    {
        None = 0,
        Applied = 1,
        AppliedHotkeysUnavailable = 2,
        AppliedLaunchAtLoginUnavailable = 3,
        RejectedNotReady = 4,
        RejectedMalformedPayload = 5,
        RejectedHotkeyConflict = 6,
        RejectedHotkeyRegistration = 7,
        RejectedLaunchAtLogin = 8,
        RejectedConfigSave = 9,
    }

    public static string BuildApplyPayload(AppConfig config) =>
        ApplyPrefix + config.ToNativeKeyValue();

    // Mirror of ledge::settings_protocol::StowPreviousForegroundResult. The
    // stow command is the one action where "0" is a meaningful answer rather
    // than a rejection: a native older than this command does not know the
    // payload at all and answers 0, and the companion must say that instead of
    // claiming a window was stowed.
    public enum StowPreviousForegroundResult : ulong
    {
        Unsupported = 0,
        Stowed = 1,
        NoUsableTarget = 2,
    }

    // Returns null when there is nothing worth reporting (a plain success, or
    // an unknown value from a newer native build).
    public static string? DescribeApplyResult(SettingsApplyResult result) => result switch
    {
        SettingsApplyResult.AppliedHotkeysUnavailable =>
            Strings.Get("SettingsAppliedButGlobalShortcutsCouldNot"),
        SettingsApplyResult.AppliedLaunchAtLoginUnavailable =>
            Strings.Get("SettingsAppliedButTheSystemDidNot"),
        SettingsApplyResult.RejectedNotReady =>
            Strings.Get("LedgeNativeIsNotReadyOrIs"),
        SettingsApplyResult.RejectedHotkeyConflict =>
            Strings.Get("TheTwoActionsNeedDifferentShortcutsChoose"),
        SettingsApplyResult.RejectedHotkeyRegistration =>
            Strings.Get("GlobalShortcutsCouldNotBeRegisteredAnother"),
        SettingsApplyResult.RejectedLaunchAtLogin =>
            Strings.Get("TheSystemRefusedTheStartupChangePolicy"),
        SettingsApplyResult.RejectedConfigSave =>
            Strings.Get("TheNativeConfigurationFileCouldNotBe"),
        SettingsApplyResult.RejectedMalformedPayload =>
            Strings.Get("NativeRejectedTheSettingsPayload"),
        _ => null,
    };

    // Every value is a reportable outcome, including Unsupported: that is what
    // a native older than this command answers, and it must never be presented
    // as a successful stow.
    public static string DescribeStowPreviousForegroundResult(StowPreviousForegroundResult result) =>
        result switch
        {
            StowPreviousForegroundResult.Stowed => Strings.Get("StowedTheWindowThatWasActiveBefore"),
            StowPreviousForegroundResult.NoUsableTarget =>
                Strings.Get("NoWindowCanBeStowedItMay"),
            _ => Strings.Get("TheStowResultCouldNotBeConfirmed"),
        };
}
