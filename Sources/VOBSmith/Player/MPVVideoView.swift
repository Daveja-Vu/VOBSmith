import SwiftUI
import AppKit
import OpenGL.GL3
import CVOBSmithBridge

struct MPVVideoView: NSViewRepresentable {
    let controller: MPVPlayerController
    var onDoubleClick: (() -> Void)? = nil
    var onFrameStep: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> MPVHostView {
        let view = MPVHostView(frame: .zero, controller: controller)
        view.onDoubleClick = onDoubleClick
        view.onFrameStep = onFrameStep
        return view
    }

    func updateNSView(_ nsView: MPVHostView, context: Context) {
        nsView.onDoubleClick = onDoubleClick
        nsView.onFrameStep = onFrameStep
        nsView.updateBackingScale()
    }

    static func dismantleNSView(_ nsView: MPVHostView, coordinator: ()) {
        nsView.tearDownRenderContext()
    }
}

final class MPVHostView: NSView {
    private let glLayer: MPVOpenGLLayer
    private var lastLayoutSize: CGSize = .zero
    private var preciseScrollAccumulator: CGFloat = 0
    var onDoubleClick: (() -> Void)?
    var onFrameStep: ((Bool) -> Void)?

    init(frame frameRect: NSRect, controller: MPVPlayerController) {
        self.glLayer = MPVOpenGLLayer(controller: controller)
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer = glLayer
        self.glLayer.isAsynchronous = false
        self.glLayer.needsDisplayOnBoundsChange = true
        self.glLayer.contentsGravity = .resizeAspect
        self.glLayer.masksToBounds = true
        self.glLayer.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScale()
        if window != nil {
            glLayer.setNeedsDisplay()
        }
    }

    override func layout() {
        super.layout()
        if bounds.size != lastLayoutSize {
            lastLayoutSize = bounds.size
            glLayer.setNeedsDisplay()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
        } else {
            super.mouseDown(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let onFrameStep else {
            super.scrollWheel(with: event)
            return
        }

        // Ignore inertial coasting on trackpads/Magic Mouse so stepping stops when fingers lift.
        if event.momentumPhase != [] {
            return
        }

        let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            ? event.scrollingDeltaY
            : event.scrollingDeltaX
        guard delta != 0 else { return }

        if event.hasPreciseScrollingDeltas {
            if event.phase == .began {
                preciseScrollAccumulator = 0
            }
            preciseScrollAccumulator += delta
            let threshold: CGFloat = 12.0
            while abs(preciseScrollAccumulator) >= threshold {
                let forward = preciseScrollAccumulator < 0
                preciseScrollAccumulator += forward ? threshold : -threshold
                onFrameStep(forward)
            }
        } else {
            onFrameStep(delta < 0)
        }
    }

    func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if glLayer.contentsScale != scale {
            glLayer.contentsScale = scale
        }
    }

    func tearDownRenderContext() {
        glLayer.tearDown()
    }
}

private final class MPVOpenGLLayer: CAOpenGLLayer {
    private weak var controller: MPVPlayerController?
    private var renderContext: OpaquePointer?
    private var cglContext: CGLContextObj?
    private let renderLock = NSLock()
    private var isTornDown = false

    init(controller: MPVPlayerController) {
        self.controller = controller
        super.init()
    }

    override init(layer: Any) {
        if let other = layer as? MPVOpenGLLayer {
            self.controller = other.controller
        }
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        let attrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAColorSize, CGLPixelFormatAttribute(24),
            kCGLPFAAlphaSize, CGLPixelFormatAttribute(8),
            kCGLPFADoubleBuffer,
            kCGLPFAAccelerated,
            kCGLPFAAllowOfflineRenderers,
            CGLPixelFormatAttribute(0)
        ]
        var pix: CGLPixelFormatObj?
        var num: GLint = 0
        CGLChoosePixelFormat(attrs, &pix, &num)
        if let pix {
            return pix
        }
        return super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        let ctx = super.copyCGLContext(forPixelFormat: pf)
        CGLSetCurrentContext(ctx)
        ensureRenderContextCreated(cglContext: ctx)
        return ctx
    }

    private func ensureRenderContextCreated(cglContext ctxObj: CGLContextObj) {
        renderLock.lock()
        guard renderContext == nil, !isTornDown else {
            renderLock.unlock()
            return
        }
        guard let controller = self.controller, let mpv = controller.mpv else {
            renderLock.unlock()
            return
        }

        var ctx: OpaquePointer?
        let status = vobsmith_create_gl_render_context(&ctx, mpv)
        if status >= 0, let ctx {
            self.renderContext = ctx
            self.cglContext = CGLRetainContext(ctxObj)
            let unmanaged = Unmanaged.passUnretained(self).toOpaque()
            mpv_render_context_set_update_callback(ctx, { pointer in
                guard let pointer else { return }
                let layer = Unmanaged<MPVOpenGLLayer>.fromOpaque(pointer).takeUnretainedValue()
                DispatchQueue.main.async {
                    if !layer.isTornDown {
                        layer.setNeedsDisplay()
                    }
                }
            }, unmanaged)
            renderLock.unlock()

            // Register teardown hook so MPVPlayerController frees renderContext BEFORE mpv_terminate_destroy.
            DispatchQueue.main.async { [weak self, weak controller] in
                controller?.onBeforeShutdown = { [weak self] in
                    self?.tearDown()
                }
                controller?.handleRenderContextAttached()
            }
        } else {
            renderLock.unlock()
        }
    }

    override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        CGLSetCurrentContext(ctx)
        if renderContext == nil && !isTornDown {
            ensureRenderContextCreated(cglContext: ctx)
        }

        renderLock.lock()
        defer { renderLock.unlock() }

        var fbo: GLint = 0
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fbo)

        let width = max(1, Int32(bounds.width * contentsScale))
        let height = max(1, Int32(bounds.height * contentsScale))

        if !isTornDown, let rCtx = renderContext {
            _ = mpv_render_context_update(rCtx)
            vobsmith_render_gl_frame(rCtx, fbo, width, height, 1)
            super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
            mpv_render_context_report_swap(rCtx)
        } else {
            glClearColor(0.06, 0.06, 0.08, 1.0)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
            super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
        }
    }

    func tearDown() {
        let ctrl = controller
        renderLock.lock()
        isTornDown = true
        let rCtx = renderContext
        let glCtx = cglContext
        renderContext = nil
        cglContext = nil
        renderLock.unlock()

        if let rCtx {
            mpv_render_context_set_update_callback(rCtx, nil, nil)
            let prevCtx = CGLGetCurrentContext()
            if let glCtx {
                CGLSetCurrentContext(glCtx)
            }
            mpv_render_context_free(rCtx)
            if let glCtx, prevCtx != glCtx {
                CGLSetCurrentContext(prevCtx)
            }
            if let glCtx {
                CGLReleaseContext(glCtx)
            }
            DispatchQueue.main.async {
                ctrl?.handleRenderContextDetached()
            }
        } else if let glCtx {
            CGLReleaseContext(glCtx)
        }
    }
}
