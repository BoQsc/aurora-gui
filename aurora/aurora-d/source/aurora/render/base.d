module aurora.render.base;

import aurora.render.drawlist : DrawList;
import aurora.render.scene : RenderScene;
import aurora.surface : Surface;
import aurora.types : Size;
import aurora.platform.base : NativeSurfaceInfo;

enum RendererPreference : ubyte
{
    automatic,
    vulkan,
    software
}

/** Backend work counters used by compositor regression tests and diagnostics. */
struct RendererStats
{
    ulong frames;
    ulong frameDeferrals;
    ulong geometryUploads;
    ulong geometryUploadBytes;
    ulong cachedSurfaceBuilds;
    ulong atlasUploads;
    ulong layerDraws;
    ulong fullSceneRedraws;
    ulong partialSceneRedraws;
    ulong dirtyRegionCount;
    ulong dirtyPixels;
}

interface RenderBackend
{
    string name() const;
    bool hardwareAccelerated() const;
    /** Whether live native resizing can keep presenting without rebuilding the swapchain. */
    bool supportsLiveResizeScaling() const;
    /** Notify the backend that native interactive resizing has started or ended. */
    void setLiveResize(bool active);
    /** Finalize native-resolution resources once drag-time presentation is idle. */
    bool finalizeLiveResize();
    void resize(Size size);
    /** False means presentation is pending and must be retried. Actual backend
        failures throw; elapsed retries alone do not establish device failure. */
    bool render(DrawList list);
    bool renderScene(RenderScene scene);
    Surface softwareSurface();
    RendererStats stats() const;
    void resetStats();
    void shutdown();
}

/** Optional diagnostics for a frame deferred by real presentation backpressure.
    Unavailability is not an error: backend failures are reported by exceptions. */
interface FrameProgressBackend
{
    string frameDeferralReason() const;
    int frameDeferralCode() const;
}

/** Optional atomic resize path: finish target-size GPU work before the HWND
    commit, then submit only presentation from the matching WM_SIZE handler. */
interface PreparedResizeBackend
{
    bool prepareResizeScene(RenderScene scene);
    bool presentPreparedResize();
    string resizePreparationFallbackReason() const;
    Size presentationCapacity() const;
}

/** Prepare a new native surface on the same GPU device, then release the old
    one only after the native geometry/visibility transaction has committed. */
interface PreparedPresentationBackend
{
    bool preparePresentationScene(RenderScene scene, NativeSurfaceInfo target);
    void cancelPresentationScene();
    bool finishPresentationCommit();
}
