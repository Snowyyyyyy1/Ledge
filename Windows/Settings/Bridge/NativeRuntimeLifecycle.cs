namespace Ledge.Settings.Bridge;

/// <summary>
/// Portable lifecycle guard for the embedded native runtime. The native loop
/// owns its resources until it has returned; the managed host must never
/// destroy the handle while it is running.
/// </summary>
public sealed class NativeRuntimeLifecycle
{
    public NativeRuntimeState State { get; private set; } = NativeRuntimeState.Created;

    public bool TryStart()
    {
        if (State != NativeRuntimeState.Created)
        {
            return false;
        }

        State = NativeRuntimeState.Starting;
        return true;
    }

    public bool MarkRunning()
    {
        if (State != NativeRuntimeState.Starting)
        {
            return false;
        }

        State = NativeRuntimeState.Running;
        return true;
    }

    public bool TryRequestStop()
    {
        if (State is NativeRuntimeState.Stopped or NativeRuntimeState.Destroyed)
        {
            return false;
        }

        if (State is NativeRuntimeState.Created or NativeRuntimeState.Failed)
        {
            return false;
        }

        State = NativeRuntimeState.StopRequested;
        return true;
    }

    public bool MarkStopped()
    {
        if (State is not (NativeRuntimeState.Starting or NativeRuntimeState.Running or
            NativeRuntimeState.StopRequested))
        {
            return false;
        }

        State = NativeRuntimeState.Stopped;
        return true;
    }

    public bool MarkFailed()
    {
        if (State is NativeRuntimeState.Stopped or NativeRuntimeState.Destroyed)
        {
            return false;
        }

        State = NativeRuntimeState.Failed;
        return true;
    }

    public bool TryDestroy()
    {
        if (State is not (NativeRuntimeState.Stopped or NativeRuntimeState.Failed))
        {
            return false;
        }

        State = NativeRuntimeState.Destroyed;
        return true;
    }
}

public enum NativeRuntimeState
{
    Created,
    Starting,
    Running,
    StopRequested,
    Stopped,
    Failed,
    Destroyed,
}
