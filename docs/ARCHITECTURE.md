# Architecture

## Product boundary

StagePane is a presentation canvas implemented as a normal `NSWindow`. It is
intended to appear in meeting applications' *window* share pickers. It is not an
`NSScreen`, is not listed in macOS Display Settings, and cannot host or directly
reparent arbitrary application windows. It is not a general remote desktop or
alternate input system: StagePane never forwards clicks, keys, or drags to a
source application and does not request Accessibility or Input Monitoring
permission.

The project explicitly excludes undocumented `CGVirtualDisplay` APIs, kernel or
DriverKit display drivers, raw mouse/keyboard event synthesis, keyboard/drag
forwarding, event taps, audio capture, recording, unattended remote control, and
a Finder/Dock-like alternate desktop.

## Components

```text
StagePaneApplication
└── StagePaneAppDelegate
    └── AppController ─────────────── settings / actions / lifecycle
        ├── StageWorkspaceWindowController
        │   └── StageWorkspaceView    private unified working window
        │       ├── StageLayoutEditor Arrange / per-layer Crop / Draw / Magnify
        │       ├── Layer list        persistent, front-to-back lifecycle controls
        │       └── StageInspectorPanel
        ├── StagePrivateWindowController
        │   └── Settings / Pro / About Screen Sharing
        ├── StageWindowController
        │   └── StageView             chrome-free public share surface
        ├── StageWindowSnapshotter    explicit clean Stage PNG copy/save
        ├── StatusItemController      menu-bar recovery path
        ├── StageScreenGroup[1...10]   editor and audience selection are separate
        │   ├── StageAnnotationStore  session-only vector ink
        │   └── CaptureCoordinator
        │       ├── SCContentSharingPicker (shared event router)
        │       ├── StageLayout       normalized frame / z-order by SourceID
        │       └── CaptureSession[0...]  one per layer
        │           ├── CaptureStreamLease → shared input pool
        │           └── CaptureSourceRenderers
        │               ├── Stage SampleBufferRenderer
        │               └── Workspace Preview SampleBufferRenderer
        └── SharedCaptureStreamPool   compatible picker-authorized inputs
            └── SCStream → SharedCaptureStreamOutput → active leases
```

`StagePaneCore` contains platform-light preset, message, pointer
projection, bounded annotation, and normalized multi-source layout rules. It is
tested without creating windows.
The executable target owns AppKit, SwiftUI, and ScreenCaptureKit integration.

## Data flow and privacy invariant

1. A person invokes **Add Source**. Only one picker request may be active.
2. `SCContentSharingPicker.shared` presents macOS-owned consent UI. StagePane's
   bundle identifier is excluded to prevent recursive self-selection. The
   returned approval is scoped to the chosen content and capture session;
   this path works without optional app-wide Mac Screen Recording Access.
3. The returned `SCContentFilter` represents one window, application, or
   display. StagePane obtains a logical `CaptureStreamLease` backed by an input
   in `SharedCaptureStreamPool` at up to 30 fps. On macOS 15.2+, single-window
   filters with the same authorized window ID and owning process ID share one
   native `SCStream`. Earlier macOS versions and unidentifiable/application/
   display filters reuse only the exact filter object; title or geometry never
   establish identity, and deduplication does not enumerate unrelated windows.
   Native cursor inclusion is part of the key because it is baked into pixels.
   Repeating this flow adds up to four sources per group in Free. StagePane Pro removes
   the app's source-count limit, although the practical total depends on Mac
   performance and operating-system constraints. Multiple-selection picker modes
   are deliberately disabled so every source can be configured and removed
   independently. Audio and microphone capture are disabled.
4. Each input fans out the same `CMSampleBuffer` to its active layer leases.
   Each layer enqueues it into two macOS 14
   `AVSampleBufferVideoRenderer` surfaces: one in the public Stage composition
   and one in the private Stage Workspace editor. Both consume the same
   ScreenCaptureKit buffer; there is no pixel copy or encoded preview path.
   Each layer requests a bounded surface fitted to its tile's pixel budget and
   crop, tracking source aspect within the reconfiguration deadband below. The
   pool takes the maximum requested width and height across active leases, so
   a smaller layer does not trigger an unnecessary native update. Crop, color
   effects, and destination size stay independent in each layer. The display layer performs
   the letterbox fit that positions the tile; any residual padding the deadband
   leaves inside the IOSurface is masked out by `surfaceCropRect` and never
   reaches a viewer. Complete-frame `contentRect`,
   `contentScale`, and display-scale metadata are debounced to follow live
   source-window aspect changes. A dimension-only reconfiguration keeps the
   last valid frame visible until its replacement arrives instead of flushing
   a static slide to black. Reconfiguration is decided against the surface
   actually requested from the stream, inside a relative deadband, so
   frame-metadata rounding cannot drive a repeating resize loop and an
   unrelated configuration change never re-fits the surface as a side effect.
   A complete frame whose presentation geometry is projection-equivalent to the
   published one — the same surface aspect and the same normalized
   `contentRect` — is enqueued through the layout already committed for it,
   because absolute surface size cancels out of the crop projection. Any other
   geometry change still suppresses the tile until AppKit acknowledges the new
   layout.
5. `StageLayout` maps each stable source ID to a top-left-origin normalized
   destination rectangle, an applied normalized source crop, and an ordered
   z-position. Arrange-mode drag and resize update destination placement without
   changing z-order. `AppController` owns a private selected source ID shared by
   the Canvas and persistent layer list; selecting a layer does not mutate
   `StageLayout`. Only explicit Move Forward, Move Backward, Bring to Front, and
   Send to Back commands change the stack. The list presents that stack from
   front to back, including retained hidden and disconnected layers. Only the
   selected tile displays private editing chrome; lifting that chrome for access
   does not lift its source pixels in the Workspace or audience composition.
   The selected title badge and resize handle provide editing hit targets for
   covered or hidden layers. The selected overlay's transparent interior passes
   clicks through to visible foreground layers, preserving natural selection.
   `StageContentGeometry` derives the visible aspect-fitted source or applied
   crop rectangle inside each destination. Arrange uses that rectangle for
   selection, source hit targets, title placement, and resize handles; empty
   letterbox margins pass through to lower layers. The first move compacts the
   destination to this visible extent without changing displayed position or
   scale, then translates and clamps its visible edges. User resizing preserves
   the displayed aspect ratio and fixes the visible upper-left corner; keyboard
   and accessibility actions use the same geometry. Layout presets can still
   assign arbitrary destination rectangles. Hidden layers retain their last
   presentation geometry without retaining source pixels.
   `AppController` separately owns one layer-scoped Crop editing source ID and
   one draft. The Crop editor, entered only from that layer's action, shows only
   that source uncropped in the private Workspace while
   the public Stage, laser overlay, and Audience PNG continue using the applied
   layout. Apply writes the draft to `StageLayout`; Cancel, a mode change, or
   source loss discards it. Neither the draft nor applied crop is persisted.
   Each renderer stores an accepted frame's pixel buffer and presentation
   geometry together; the crop projection passes through that frame's actual
   `contentRect` before expanding and offsetting the source child view inside a
   clipped tile. The ScreenCaptureKit stream remains full-source; cropping does
   not narrow the picker-approved capture scope. Applying a crop can raise the
   full-source IOSurface budget so the visible region retains detail, bounded by
   native source resolution, 3,840 pixels per dimension, and 8.3 megapixels.
6. Draw mode stores one bounded, normalized vector-ink document in memory. Both
   the private Workspace and public Stage render that document, while the Curtain
   covers it on the public Stage. Undo/Clear mutate the document; Stop All or
   removal of the final source clears it. No ink is serialized or logged. Draw
   also applies an effective hidden pointer style without replacing the saved
   preference; Arrange and Crop restore the latest user-selected style.
7. In laser-pointer mode, the native captured pointer is disabled for every
   stream. One local `CAShapeLayer` overlay is enabled only for the frontmost
   source in `StageLayout`; it maps the current pointer through that frame's
   `screenRect`, `contentRect`, and scale metadata into its aspect-fit
   rectangle. If the frontmost source is paused, no pointer overlay is enabled
   and ownership does not fall through to a lower source. Draw mode removes the
   overlay, stops pointer-location sampling, and configures streams without a
   captured system cursor. Video frames remain on the zero-copy display path.
8. The direct per-layer **Hide** action uses **Pause** to suspend that lease
   and clear its presented
   pixels from both renderers, and keeps its tile, crop, and z-order in
   `StageLayout`. The layer is transparent in the Stage, private Workspace, and
   Audience PNG output. The layer remains selectable in the persistent list.
   The last active lease stops the native input. **Show** resumes the lease;
   the pool replays its current complete frame if another lease kept capture
   running. Otherwise native capture restarts and waits for a new complete
   frame. Visibility reopens only after that frame is accepted for the layer's
   current presentation generation. The input's single retained buffer is
   cleared on blank, inactive, stop, or failure boundaries, and suspended leases
   receive no frame fan-out.
9. A screenshot is created only after a person explicitly chooses **Copy
    Audience Image** or **Save Audience Image…** in the private Workspace.
    `StageWindowSnapshotter`
    rasterizes the clean Stage content view at the selected preset's exact pixel
    dimensions. It temporarily substitutes immutable images of the latest
    picker-authorized source frames while rendering, then restores the live
    layers synchronously. The result therefore includes the current audience
    Curtain or content, ink, watermark, the safe-area guide when enabled, and
    the pointer when visible, but never Workspace navigation, controls, or
    title-bar chrome. Copy writes the one PNG to the macOS pasteboard; Save
    writes it only to the location selected in `NSSavePanel`.
    The Store sandbox grants user-selected read/write access solely for that
    explicit destination.
    Cancel writes nothing. No new screen-capture permission or unrelated-window
    enumeration is used.
10. There is no `AVAssetWriter`, `VideoToolbox` recording encoder, automatic
    screenshot or file writer, OCR, network session, analytics SDK, or telemetry
    client. The explicit one-shot screenshot path above is the only frame export.
11. Per-source **Remove**, **Stop All**, app termination, or stream failure first
   invalidates output, releases the corresponding subscription, and
   waits for both display renderers to drain and discard their last image.
   The last active subscription stops the input; its final release removes the
   native output. Stop All and app termination cover every group. An app-level
   replacement migrates only that lease; a macOS picker update for a shared
   native stream migrates all its layers. Native sharing-stop errors revoke
   snapshots for every affected layer immediately, and an ended input can never
   be reused by a later selection.
   Selected source metadata and layout are not persisted.

The Privacy Curtain hides the public Stage but intentionally does not stop its
streams; the UI says so. The private Workspace remains visible so a layout can
be prepared safely. **Stop All** is the explicit
complete-capture termination control. Toggling the Curtain changes the public content in place;
it does not order the Stage window to the front.

## Permission model

**Settings → Access & Privacy** describes picker-scoped sharing and shows
app-wide access status without presenting a custom permission guide.

- Each `SCContentSharingPicker` interaction authorizes the selected window,
  application, or display for that capture session. Cancel grants nothing;
  removing the source or stopping all sources ends the scoped access.
- Launch does not check or request broad access. Opening the native Access &
  Privacy settings pane starts `CGPreflightScreenCaptureAccess` checks; app
  activation refreshes that status only after this point. A false result does
  not diagnose an individual source error or gate the picker.
- **Request Screen Recording Access…** calls `CGRequestScreenCaptureAccess`
  directly. There is no intermediate app-controlled Allow/Continue dialog.
  After a request, the pane offers **Open System Settings**; denial and later
  activation do not automatically repeat the request.
- No permission status or onboarding flag is written to preferences.
  Snapshot-only startup uses synthetic settings states without permission API
  calls. Source errors remain in Workspace until dismissed or resolved.

StagePane contains no cross-application input path and requests neither
Accessibility nor Input Monitoring permission.

## Window invariants

- Stage is an opaque, borderless, resizable window with a stable instance and
  share-picker title. Its title bar is absent; dragging its content explicitly
  moves the window, including over captured source content, without depending
  on SwiftUI background-drag hit testing. It contains no editing toolbar or
  private controls. `sharingType = .readOnly` communicates shareability to
  compatible APIs.
- Stage Workspace has an explicit “Keep Private” title. Its name and in-product
  warning, not an unsupported `sharingType = .none` capture-exclusion hint, are
  the boundary. Application sharing, full-display sharing, or a meeting app may
  include the private window.
- Stage Workspace enforces a 1040×620-point minimum for its Canvas, navigation,
  source management, and settings. The layer list remains beside the Canvas at
  that minimum; source controls do not require switching away from the composition.
- Canvas and layer-list selection have no audience-side effect. An obscured
  layer can be selected in the list without reordering it. Selection is private,
  session-only state and is cleared when its layer is removed or all sources stop.
- The user-facing workflow always instructs people to select the exact Stage
  window by name, never the StagePane application or full display when the
  Workspace must remain private.
- Closing Workspace ends an in-progress ink stroke, but does not close Stage,
  clear completed ink, or stop capture.
  Closing the public Stage covers audience output but retains source layers,
  capture bindings, layout, and crop in the private Workspace. **Stop All** is
  the explicit action that ends every binding and clears every session layer.
- Aspect presets use `contentAspectRatio`; changing shape does not recreate the
  window or change its `CGWindowID`. Stage content minima follow the selected
  aspect ratio. Hosting and sizing constraints are installed before restoring
  the saved frame, preserving the intended initial or restored size.
- Preset pixel dimensions are the source-capture budget and exact Audience PNG
  export size. Live Stage artwork is fitted to the current window bounds;
  Stage Settings reports its measured backing pixel dimensions separately and
  refreshes them after resizing or changing displays/backing properties.
  **Enlarge Stage for Sharing** grows the same window toward the preset pixel
  size with its target limited to the current screen's visible frame, preserves
  its aspect ratio, and never reduces an already larger Stage. A large Stage
  can coexist with the smaller
  private Workspace preview. The meeting app independently chooses its capture
  and transmitted resolution; Stage rendering size does not guarantee either.
- Always-on-top and all-Spaces behaviors are opt-in. Defaults match a normal
  document window.
- Stage-only native full screen uses the existing share window in a dedicated
  macOS Space; Workspace remains a separate private window. Workspace and the
  Stage menu expose Enter/Exit, with Control-Command-F targeting Stage even when
  Workspace is key. Command-1 returns to Workspace. Enter full screen before
  selecting the exact Stage in a meeting app; window recreation is unnecessary,
  but meeting-app sharing continuity and transmitted resolution are not guaranteed.
- Full-screen artwork uses one preset-aspect canvas for sources, crop, ink,
  pointer, background, safe area, watermark, and Curtain, with black outer
  margins when needed. The drawing-size readout measures that canvas, while
  Audience PNG export retains preset dimensions without the outer margins.
  Native entry/exit and failure callbacks own transition state. Repeated toggle
  and ordinary frame changes are suppressed during transitions; full screen
  temporarily suspends always-on-top and all-Spaces behavior, then restores the
  latest normal window settings. Windowed enlargement is unavailable in full screen.
- Presentation Lock prevents accidental close/minimize; it never traps input.
  It does not prevent exiting Stage full screen.

## Threading

ScreenCaptureKit delivers each input's video buffers on a dedicated serial
queue. The input fans out references to each active layer's coordinator queue.
Both `AVSampleBufferVideoRenderer` instances for a layer are enqueued and
flushed through its coordinator queue; there is no per-frame hop to the main queue.
Only AppKit view/layer hierarchy, normalized placement, and observable UI state
run on the main actor. Stable source IDs are separate from stream-generation
tokens, preventing callbacks from a retiring stream from affecting another
source or replacement.

The pool serializes native start, stop, migration, and configuration operations.
Binding IDs fence queued deliveries after a lease migrates to a different input.
Content-filter and configuration intents are serialized per layer. A later
system-picker update replaces any pending filter, and output-size changes keep
the last valid image visible until a frame from the new surface arrives. Removal
sets a durable output-suppressed state before asking ScreenCaptureKit to stop,
so no late completion can reveal a source after a failed stop. Surface size is
chosen from the size the stream was last asked for rather than from a value
recomputed on each observation, so repeated even-pixel rounding cannot alternate
between two configurations. While a frame is accepted through an already
committed layout the published presentation geometry is held at its
acknowledged value, so the comparison baseline cannot drift and no main-actor
work is added to the video path.

Pause and resume use explicit transition states. A Pause request advances the
presentation generation, immediately suppresses output, and flushes both
renderers while retaining layout, crop, and z-order. Resume reactivates the same
input subscription but remains transparent until activation and a complete frame for
the current generation have both succeeded; either arrival order is safe.
Removal and Stop All additionally delete the retained logical layer state.
Teardown revokes snapshot acceptance before waiting for ScreenCaptureKit's
stop completion. A terminal stream callback fences later samples on the output
queues of all subscribers and clears their surfaces through the paired presentation barrier, without
waiting for the main actor to process the session outcome. Final deactivation
joins that barrier before a retained layer can be reconnected.

Pointer geometry is scoped to the same stream generation and cleared on stop,
blank/suspended frames, or flush. Source replacement updates that geometry only
when a replacement frame is actually displayed, preserving the prior image in
the meantime. A 60 Hz main-run-loop ticker runs only while a red-dot snapshot is
active and moves only the lightweight overlay layer. During a live
system-to-red-dot change, the overlay remains disabled until ScreenCaptureKit
accepts the cursorless configuration and a later complete frame is displayed;
the previous image remains visible instead of being flushed to black.
Front-to-back order alone selects the red-dot owner. Pausing that owner disables
its overlay without reassigning the dot to another source; resuming restores its
eligibility while preserving the same z-order.

Each renderer also retains a lock-protected reference to its latest complete
frame solely so an explicit screenshot can rasterize the already-authorized
pixels. The reference is replaced as playback advances and cleared at Pause,
teardown, deactivate, or flush. A paused layer is omitted from Audience PNG
output until Resume accepts a current complete frame. Bitmap conversion carries the
accepted presentation revision and checks it again after conversion; the final
composition rechecks every source before returning the PNG. A concurrent
revocation or geometry change therefore rejects an in-progress export.
Screenshot layer substitution and restoration run synchronously on the main
actor. Once returned, the explicitly requested PNG is independent of the live
sources, including while its Save panel remains open.

Geometry delivery across Resume, source replacement, and a failed Pause is
held on the stream-output queue until the coordinator commits the operation on
the main actor. The latest complete-frame geometry is then delivered even if
no further frame arrives. Operation IDs fence delayed completions; presentation
generations and FIFO main-queue delivery fence geometry from an older source
presentation. A failed Resume advances to a fresh empty paused generation and
clears both renderers through their paired flush barrier before any later
Resume can present new pixels.

Capture-progress diagnostics use one low-frequency, queue-confined monitor per
active renderer. Local unified-log events under `CaptureProgress` distinguish
input silence from a pending frame that has not advanced, and count explicit
decoder recovery. Events contain only counts, state, and an ephemeral renderer
identifier. Each quiet condition is reported once until presentation progresses;
Pause, replacement, and teardown reset the monitor. No content or source title
is logged. A silent static source is not evidence of failure: the diagnostic
monitor does not flush, restart capture, or change visible/pointer state.

Separately, a renderer can remain unready despite continuing complete frames
and no reported decoder failure. When valid current input is refused for one
second with gaps no larger than half a second, the render queue requests a
single decoder recovery. It retains the displayed image, keeps only the latest
pending frame and clears pointer eligibility until fresh acceptance. An enqueue
or invalidation rearms this fallback. Readiness callbacks, idle frames and
geometry acknowledgements alone never trigger it. Explicit decoder errors
continue to use their immediate recovery path.

## Failure behavior

- Picker cancellation keeps all existing sources, or returns to idle if there
  were none.
- Selection and start errors appear in Workspace with retry and details and
  remain until dismissed or resolved; no separate error window opens. Source
  rows retain their **Needs Attention** details for runtime or lifecycle errors.
  A failure in one source does not stop another healthy source.
- Removing a source hides its output immediately. If ScreenCaptureKit refuses
  to stop it, the row remains in a capture-active warning state for an explicit
  retry; StagePane does not silently claim that capture ended.
- Picker cancellation is not an error. Loss of a selected source keeps its
  layer available for **Select Again**, preserving layout and crop. Reselection
  uses the picker and does not require app-wide Screen Recording access.
- A source that is minimized may stop producing frames because this is a
  ScreenCaptureKit limitation; StagePane does not misrepresent it as a virtual
  display.
- Screenshot actions fail visibly rather than exporting a black source when a
  visible tile has not produced a complete frame. Canceling Save does not write
  a file or alter the clipboard.

## Compatibility test matrix

Release acceptance requires signed-app testing on current macOS 14, 15, and 26
updates, Apple Silicon and Intel where available, Retina and non-Retina screens,
multiple Spaces, Stage Manager, external display attach/detach, sleep/wake, and
at least Zoom, Microsoft Teams, Google Meet in Safari and Chrome, Webex, Slack
Huddles, Discord, and OBS.

Mac App Store acceptance requires a sandboxed, consistently signed candidate
that contains no cross-application input or Accessibility implementation and
requests no Accessibility permission on any supported OS.
Access & Privacy must distinguish picker-scoped sharing from optional app-wide
access. Verify no launch-time pre-alert, the direct system request from Settings,
status refresh, denial without repeated requests, and System Settings recovery.
Arrange and Draw remain available.
The private Workspace must host those modes with a persistent layer list while
the public Stage stays chrome-free. Acceptance includes selecting fully covered
and hidden layers, selection/drag/resize preserving z-order, all four explicit
ordering commands including boundary no-ops, selected-only editing chrome, and
title-badge/keyboard movement of a rear layer while its transparent selected
interior permits foreground selection. Hide/Show must preserve geometry while
waiting for a fresh frame. Square, portrait, and cropped sources must have
content-sized editing bounds, pass-through empty margins, movement without a
first-gesture jump, and proportional resize anchored at the visible upper-left.
Crop drafts must not enter Arrange geometry until Apply. Screenshot acceptance covers
every preset's exact dimensions, clean-Stage-only content, Curtain/content,
ink, watermark and effective pointer visibility parity, Copy, Save, and cancel,
without another screen permission or any automatic/network path.
Draw-mode acceptance must cover Stage/Workspace alignment, Curtain
non-disclosure, Undo/Clear, bounds, intermediate-source removal preservation,
and final-source/Stop All clearing.

TCC consent and third-party meeting pickers are not stable CI automation
surfaces. Core state and build checks run in CI; signed manual acceptance uses
the checklist in `docs/RELEASE.md`.
