namespace Ledge.Settings.Bridge;

/// <summary>
/// Decides how startup should interpret a readiness wait that returned false.
/// A terminal native run is handled by RunCompleted; it is not a startup error.
/// </summary>
public static class NativeRuntimeStartupPolicy
{
    public static NativeRuntimeStartupDecision Decide(bool ready, NativeRuntimeState state)
    {
        if (ready)
        {
            return NativeRuntimeStartupDecision.Ready;
        }

        // StopRequested is a clean exit already under way, not a readiness failure.
        return state is NativeRuntimeState.StopRequested or NativeRuntimeState.Stopped or
            NativeRuntimeState.Destroyed
            ? NativeRuntimeStartupDecision.CompletedBeforeReady
            : NativeRuntimeStartupDecision.Failed;
    }
}

public enum NativeRuntimeStartupDecision
{
    Ready,
    CompletedBeforeReady,
    Failed,
}

/// <summary>
/// Claims the single managed shutdown path when callbacks and startup awaits
/// become ready at the same time.
/// </summary>
public sealed class NativeRuntimeShutdownGate
{
    private int _claimed;

    public bool IsClaimed => Volatile.Read(ref _claimed) != 0;

    public bool TryClaim() => Interlocked.Exchange(ref _claimed, 1) == 0;
}

public sealed record NativeRuntimeResult(NativeRuntimeHostResult Result,
                                          NativeRuntimeState State,
                                          string? Message = null);

public enum NativeRuntimeHostResult
{
    Ok = 0,
    InvalidArgument = 1,
    NotReady = 2,
    AlreadyRunning = 3,
    Stopping = 4,
    Timeout = 5,
    Rejected = 6,
    InternalError = 7,
}

/// <summary>
/// Portable completion signal shared by the host and protocol tests. Waiting on
/// this barrier means the native Run call has returned; it is not a timeout or
/// a presentation-state marker.
/// </summary>
public sealed class NativeRuntimeCompletionBarrier
{
    private readonly TaskCompletionSource<NativeRuntimeResult> _completion =
        new(TaskCreationOptions.RunContinuationsAsynchronously);

    public Task<NativeRuntimeResult> WaitAsync() => _completion.Task;

    public bool TrySetResult(NativeRuntimeResult result) => _completion.TrySetResult(result);
}
