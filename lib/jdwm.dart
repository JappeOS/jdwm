library;

export 'src/window_manager.dart'
    show
        WindowManager,
        WindowManagerState,
        MonitorConfig,
        JdwmBackendSession,
        WindowVisibilityStatus,
        WindowVisibilityState,
        ManagedWindowProtocol,
        ManagedWindowInfo;
export 'src/window.dart' show WindowDragRegion;
export 'src/window_entry.dart'
    show WindowEntry, WindowEntryId, WindowDock, WindowChromeMode;
export 'src/window_metadata.dart' show ClientWindowMetadata, ClientIconImage;
export 'src/ui/common/window_preview.dart' show WindowPreview;
export 'src/ui/common/window_motion.dart' show WindowMinimizeTargetResolver;
export 'src/ui/common/window_shadow.dart'
    show WindowShadow, ReusableShadowConfig;
