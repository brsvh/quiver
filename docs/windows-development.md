# Native Windows renderer development

Windows support began with a strict graphical feasibility probe.
The installed renderer now shares that validated native implementation.
Emacs 30.2 exposes its real frame HWND as the decimal string
`(frame-parameter FRAME 'window-id)` (see the versioned
[frame implementation](https://github.com/emacs-mirror/emacs/blob/emacs-30.2/src/frame.c)).
Use that documented frame parameter plus the Emacs process ID; do not
guess windows from titles or call private Emacs symbols.

## Architecture

The standalone C++ Win32 helper owns its own message loop. It creates a
non-topmost, owned layered popup with WS_EX_TRANSPARENT,
WS_EX_NOACTIVATE and WS_EX_TOOLWINDOW and composites a GDI+ antialiased
premultiplied BGRA DIB via UpdateLayeredWindow. Microsoft's
[layered-window documentation](https://learn.microsoft.com/en-us/windows/win32/winmsg/window-features#layered-windows)
specifies that WS_EX_TRANSPARENT passes mouse events to underlying
windows even where alpha is nonzero. Real input and composited pixels
are tested rather than inferring compatibility from those flags.

Emacs generates actual window-inside geometry and a cubic using the
shared Quiver routing functions. The helper stays per-monitor-v2 aware and obtains physical client
bounds using GetWindowInfo. It maps Emacs client-local pixels using
the ratio of the overlay's actual DPI to the owning HWND's DPI.
This avoids assuming a newly created helper's system-awareness context
has the same system DPI as an older Emacs process. It draws
the shared path and stroke width into a physical premultiplied bitmap.
The overlay uses per-monitor-v2 DPI awareness, and a geometry or
monitor transition retires its old raster. The helper verifies the HWND, owning PID and client bounds,
tracks screen position while the frame remains active, hides on
deactivation/minimization, and retires on owner loss or a geometry/DPI
change instead of painting stale coordinates. No global topmost overlay,
injection, subclassing, private symbol or Emacs patch.

## Run

From PowerShell on an interactive Windows 10/11 or Windows Server
desktop with Visual C++ build tools and Python 3:

```powershell
./dev/windows/run-gui.ps1 -OutputDirectory "$env:TEMP/quiver-win32"
# Or reuse an installed native Emacs 30.2:
./dev/windows/run-gui.ps1 -OutputDirectory "$env:TEMP/quiver-win32" -EmacsExe 'C:\Emacs\bin\emacs.exe'
```

The script downloads the official GNU Emacs 30.2 Windows archive when
needed, verifies its published SHA256, builds the helper with MSVC, and
runs a real desktop capture/input test. The new Windows CI lane collects
compiler logs, geometry, the premultiplied surface, and before/overlay/
after screenshots. It requires actual foreground Emacs focus and
physical input; a noninteractive runner must fail clearly rather than
pass an offscreen rendering substitute.

Acceptance for this first probe:

- Actual Win32 frame geometry, real visible native overlay, nonzero
  antialiased stroke coverage and correct desktop source-over blend.
- No focus theft; baseline and overlay physical clicks land at the
  intended buffer ranges, and a genuinely painted pixel hit-tests to
  the underlying frame.
- Closing the overlay removes its window and leaves the desktop
  pixels unchanged within the existing small screenshot noise budget.

The initial 96-DPI probe passed on the Windows 2025 hosted runner:
707 stroke pixels, 314 antialiased, no blend errors or background
changes, no residual pixels, and successful physical click-through.

## Lifecycle acceptance

The extended probe keeps the same worker while moving the real Emacs
frame, forcing parent redraw, activating an independent opaque window,
and minimizing/restoring the frame. It repeats the strict composited
pixel and input checks and verifies actual foreground ownership and
overlay visibility. A resize must retire the old helper; the fixture
then obtains new shared Lisp geometry and starts a fresh helper. The
test destroys the actual owning frame while keeping Emacs alive, then
terminates the dedicated test Emacs process with a replacement frame's
overlay still active. Both loss cases require independent native
window and worker cleanup. All Windows lifecycle tests passed on the
hosted Windows 2025 desktop at 100% scaling.

## Real scaled desktops

The separate 125% and 150% CI lanes require the actual overlay HWND to
report 120 or 144 DPI. They exercise the same screenshot composition,
physical input and cleanup assertions as the baseline, plus independent
sampling of the transformed cubic. They do not change bitmap scale in
isolation and call that a desktop DPI test.

For disposable hosted CI desktops only, dpi-lab.cpp uses the private
DisplayConfig scale-control packets described by the
[Windows DPI scaling sample](https://github.com/lihas/windows-DPI-scaling-sample).
The build checks the packet sizes, requires one active display source,
checks the supported scale range, and restores the previous scale and
resolution in a finally block. The original 1024x768 runner supported
125% but rejected 150%. The lab now tries larger advertised display
modes using the documented ChangeDisplaySettings API without persisting
the mode. It still fails explicitly if no available mode supports the
requested scale; it does not substitute a different scale. No private DPI-control API belongs to the installed
renderer. For local testing, set Windows Display Settings to the
desired scale yourself and pass -ScalePercent 125 or 150, without
-ConfigureDpi. The test verifies the real scale even in manual mode.

Real 125% passed: 852 stroke pixels, 374 antialiased pixels, zero
blend errors and unrelated changes, all 91 physical cubic samples
covered, physical clicks and cleanup. At 100%, restoring from minimize
exposed a transient invalid client rectangle/transform. The helper
hides while waiting for geometry to settle (at most 500 ms) and still
retires persistent invalidation or a genuine DPI/monitor change.
The updated 100% lifecycle and both 125%/150% static lanes passed.
At 150%, the runner switched to 1920x1080 and exposed a real 144-DPI
desktop. Rendering produced 982 stroke pixels, 432 antialiased, zero
blend errors or unrelated changes, 91/91 physical cubic samples and
zero residual pixels, with successful physical clicks.

## Live DPI invalidation and reattachment

The 150% CI lane additionally changes the real desktop scale to 125%
and back to 150% with the same Emacs process and frame still alive.
It requires retirement of each old raster, unchanged HWND/PID, new
shared Lisp geometry and a freshly attached helper. The new overlay's
DPI and the owner-to-physical pixel ratio are asserted independently;
pixel composition, cubic placement, click-through and cleanup are
rechecked at each scale. The existing CI-only scale setter is reused,
and the outer PowerShell finally block restores the original display
scale and mode. The first live run retired the old raster but encountered
a point-conversion error after the desktop DPI changed. The revised
mapping avoids converting exclusive or virtualized client corners with
LogicalToPhysicalPointForPerMonitorDPI. A separate 125% test exposed a
Windows file-sharing race in the point reporter: the temporary file
contained the correct clicked position, but replacing the old file
failed. The fixture now retries publication on the next timer tick.
All three Windows jobs passed, including live 150% -> 125% -> 150%
on one HWND while Emacs retained its original 144-DPI coordinates.

A live change on one display is not a mixed-monitor movement test.
Actual two-monitor transitions, full lifecycle at high DPI and
additional Windows/Emacs versions remain separate milestones.

## Installed renderer

The production executable and direct probe share
native/quiver-win32-surface.h. The executable accepts bounded numbered
draw/hide commands on a private pipe; a single GUI thread owns the
popup and processes commands and native messages. Lisp acknowledges
only the latest serial and retains fallback highlights while the
first update is pending. Worker exit or timeout feeds the existing
semantic recovery path; clearing a session retires its worker and
ignores late replies. No developer-only DPI setter, Python dependency,
or automatic compiler invocation is part of the installed renderer.

Run M-x quiver-build-native on Windows with Visual C++ x64 build tools.
The CI lab invokes the same explicit build script. At each tested scale
it exercises normal semantic activation, real desktop pixels against
the direct probe, physical input, worker reuse across changed styles,
deliberate worker termination, fallback highlights, recovery without
another provider query, and mode cleanup.

The integrated renderer passed [all 17 CI jobs](https://github.com/vidjuheffex/quiver/actions/runs/49077108970)
before the 0.4.0 release preparation. On the native Emacs 30.2 Windows
Server 2025 desktop, installed drawing and recovered drawing matched
the direct pixel reference at every tested scale: 707 stroke pixels
at 100%, 852 at 125%, and 982 at 150%, with zero blending errors or
unrelated background changes. The tests changed stroke width without
replacing the worker and terminated the real worker, verifying fallback
highlights and native reattachment with the original single provider
request.

The live DPI transition test exercises direct native reattachment;
automatic recovery across the same transition in the installed
semantic controller is not yet independently tested. Physical
mixed-monitor moves, other Windows/Emacs GUI versions and native
ARM64 also remain unverified.


### Independent top-level frames

The installed helper's version 2 protocol distinguishes ordinary foreground
HWND drawings from the opt-in automatic application-focus policy. In
visible frame scope it permits a background owner's raster only while the
foreground HWND belongs to the same Emacs process. The owned, nonactivating
popup stays in its actual owner's stacking group rather than being raised
over another frame. The original direct probe and manual/default
selected-frame rendering retain the foreground-HWND guard.

A `presented` notification reports autonomous visibility and position
changes for the current acknowledged raster, independently of Lisp
redisplay. Old generation notifications cannot change a replacement
drawing. Version 1 helpers still work in window-local/selected-frame mode;
rebuild with `M-x quiver-build-native` to enable visible frame scope.
