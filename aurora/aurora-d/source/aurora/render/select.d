module aurora.render.select;

import aurora.platform.base : NativeWindow, WindowOptions;
import aurora.render.base : RenderBackend, RendererPreference;
import aurora.render.software : SoftwareRenderer;
import aurora.types : Size;

version (AuroraHeadless) {}
else version (Windows) version = ParallelWin32;

/// One startup per window. The worker exclusively owns the Vulkan renderer
/// during instance creation and pipeline compilation. Only the UI thread
/// touches a native surface or creates or destroys presentation resources.
package(aurora) final class RenderStartup
{
    version (ParallelWin32)
    {
        import core.thread : Thread;
        import aurora.platform.base : NativeSurfaceInfo, NativeSurfaceKind;
        import aurora.render.vulkan : VulkanRenderer;

        private Thread worker;
        private VulkanRenderer renderer;
        private Exception failureReason;

        private this(WindowOptions options)
        {
            worker = new Thread({
                try renderer = new VulkanRenderer(options,
                    NativeSurfaceInfo(NativeSurfaceKind.win32));
                catch (Exception problem) failureReason = problem;
            });
            worker.start();
        }
    }

    static RenderStartup start(WindowOptions options)
    {
        version (ParallelWin32)
        {
            if (options.parallelRendererStartup &&
                options.renderer == RendererPreference.automatic)
            {
                try return new RenderStartup(options);
                catch (Exception) {} // Use the ordinary synchronous path.
            }
        }
        return null;
    }

    RenderBackend poll(NativeWindow window, Size size)
    {
        version (ParallelWin32)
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
                    catch (Exception problem) failureReason = problem;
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

    private bool preparingDevice;

    void discard()
    {
        version (ParallelWin32)
        {
            if (worker !is null) worker.join();
            if (renderer !is null) renderer.shutdown();
        }
    }
}

RenderBackend createRenderBackend(WindowOptions options, NativeWindow window,
    Size size, ref string fallbackReason)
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
        try
        {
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
