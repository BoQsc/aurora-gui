module aurora.render.select;

import aurora.platform.base : NativeWindow, WindowOptions;
import aurora.render.base : RenderBackend, RendererPreference;
import aurora.render.software : SoftwareRenderer;
import aurora.types : Size;

version (AuroraHeadless) {}
else version (Windows) version = Win32Presentation;

version (Win32Presentation)
{
    import core.sys.windows.winuser : GetSystemMetrics, SM_REMOTESESSION;
    import core.thread : Thread;
    import aurora.platform.base : NativeSurfaceInfo, NativeSurfaceKind;
    import aurora.render.vulkan : VulkanRenderer;
}

/// Single-use startup work. The native window remains on its owner thread.
/// On failure, join the worker before discarding its unclaimed instance.
package(aurora) final class RenderStartup
{
    version (Win32Presentation)
    {
        private Thread worker;
        private VulkanRenderer renderer;
        private Exception failureReason;
        private bool preparingDevice;

        private this(WindowOptions options)
        {
            worker = new Thread({
                try renderer = new VulkanRenderer(options,
                    NativeSurfaceInfo(NativeSurfaceKind.win32));
                catch (Exception error) failureReason = error;
            });
            worker.start();
        }

        private VulkanRenderer take()
        {
            worker.join();
            worker = null;
            if (failureReason !is null) throw failureReason;
            auto result = renderer;
            renderer = null;
            return result;
        }
    }

    static RenderStartup start(WindowOptions options)
    {
        version (Win32Presentation)
        {
            if (options.parallelRendererStartup &&
                options.renderer != RendererPreference.software &&
                !GetSystemMetrics(SM_REMOTESESSION))
            {
                try return new RenderStartup(options);
                catch (Exception) {} // Use the normal synchronous path.
            }
        }
        return null;
    }

    /// Advance automatic startup only between frames. All window-system
    /// calls stay on the owner thread. The worker exclusively owns the
    /// renderer during instance and device creation, never during a paint.
    RenderBackend poll(NativeWindow window, Size size)
    {
        version (Win32Presentation)
        {
            if (worker.isRunning) return null;
            worker.join();
            worker = null;
            if (failureReason !is null) throw failureReason;
            if (!preparingDevice)
            {
                renderer.prepareSurface(window.nativeSurfaceInfo());
                preparingDevice = true;
                auto next = new Thread({
                    try renderer.prepareDevice(true);
                    catch (Exception error) failureReason = error;
                });
                next.start();
                worker = next;
                return null;
            }
            renderer.preparePresentation(size);
            auto ready = renderer;
            renderer = null;
            return ready;
        }
        else return null;
    }

    void discard()
    {
        version (Win32Presentation)
        {
            if (worker !is null) worker.join();
            if (renderer !is null) renderer.shutdown();
        }
    }
}

RenderBackend createRenderBackend(WindowOptions options, NativeWindow window,
    Size size, ref string fallbackReason, RenderStartup startup = null)
{
    version (AuroraHeadless)
    {
        fallbackReason = options.renderer == RendererPreference.vulkan ?
            "Vulkan presentation is unavailable in AuroraHeadless" : "";
        if (options.renderer == RendererPreference.vulkan)
            throw new Exception(fallbackReason);
        return new SoftwareRenderer(size);
    }
    else
    {
        if (options.renderer == RendererPreference.software)
            return new SoftwareRenderer(size);
        version (Windows)
        {
            // Remote and virtual displays can expose a Vulkan surface that
            // initializes but never shows a frame, which looks like a black
            // window with working input. Prefer the reliable software path
            // there; an explicit vulkan preference still overrides this.
            if (startup is null && GetSystemMetrics(SM_REMOTESESSION) != 0)
                return new SoftwareRenderer(size);
        }
        try
        {
            version (Win32Presentation)
            {
                if (startup !is null)
                {
                    auto info = window.nativeSurfaceInfo();
                    auto renderer = startup.take();
                    renderer.attachSurface(info, size);
                    return renderer;
                }
            }
            import aurora.render.vulkan : VulkanRenderer;
            return new VulkanRenderer(options, window.nativeSurfaceInfo(), size);
        }
        catch (Exception error)
        {
            if (options.renderer == RendererPreference.vulkan)
                throw error;
            fallbackReason = error.msg;
            return new SoftwareRenderer(size);
        }
    }
}
